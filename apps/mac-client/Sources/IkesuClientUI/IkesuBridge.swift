import Darwin
import Foundation
import IkesuClientCore

final class IkesuBridge {
    let ikesuBin: String
    let sessionName: String

    var onFocusedWorkspaceChanged: ((WorkspaceItem) -> Void)?
    var onActiveContextChanged: ((BrowserTabContext) -> Void)?
    var onActiveTabPanesChanged: (([TabPaneTarget]) -> Void)?
    var onDecisionEvent: ((DecisionWatchEvent) -> Void)?
    var onBrowserEvent: ((BrowserWatchEvent) -> Void)?

    private var pollTimer: DispatchSourceTimer?
    private let pollQueue = DispatchQueue(label: "com.kazuph.ikesu.client.poll", qos: .utility)
    private let watchQueue = DispatchQueue(label: "com.kazuph.ikesu.client.watch", qos: .utility)
    private let browserWatchQueue = DispatchQueue(label: "com.kazuph.ikesu.client.browserwatch", qos: .utility)
    private var isPollingInFlight = false

    private var viewResolver = ActiveClientViewResolver()
    private var lastViewSignature: String?
    private var lastFullPollAt: Date = .distantPast
    private var lastFocusedKey: String?
    private var lastActiveContextSignature: String?
    private var lastActiveTabPanes: [TabPaneTarget] = []
    private var isNudgeScheduled = false
    private var watchProcess: Process?
    private var browserWatchProcess: Process?
    private var stopped = false

    init(explicitBin: String?, sessionName: String) {
        self.ikesuBin = Self.resolveIkesuBin(explicit: explicitBin)
        self.sessionName = sessionName
    }

    static func resolveIkesuBin(
        explicit: String?,
        searchCandidates: [String]? = nil,
        bundleExecutableDir: URL? = Bundle.main.executableURL?.deletingLastPathComponent(),
        fileManager: FileManager = .default
    ) -> String {
        if let explicit, !explicit.isEmpty, fileManager.isExecutableFile(atPath: explicit) {
            return explicit
        }
        let home = fileManager.homeDirectoryForCurrentUser.path
        let candidates = searchCandidates ?? [
            "\(home)/.local/bin/ikesu",
            "/opt/homebrew/bin/ikesu",
            "/usr/local/bin/ikesu"
        ]
        for path in candidates where fileManager.isExecutableFile(atPath: path) {
            return path
        }
        if let bundled = bundledIkesuBinPath(bundleExecutableDir: bundleExecutableDir, fileManager: fileManager) {
            return bundled
        }
        return "ikesu"
    }

    static func bundledIkesuBinPath(
        bundleExecutableDir: URL? = Bundle.main.executableURL?.deletingLastPathComponent(),
        fileManager: FileManager = .default
    ) -> String? {
        guard let dir = bundleExecutableDir else { return nil }
        let candidate = dir.appendingPathComponent("ikesu").path
        return fileManager.isExecutableFile(atPath: candidate) ? candidate : nil
    }

    /// Removes nested ikesu parent environment variables so the client attaches cleanly to the target session.
    static func sanitizedChildEnvironmentDict(
        base: [String: String] = ProcessInfo.processInfo.environment,
        bundleExecutableDir: URL? = Bundle.main.executableURL?.deletingLastPathComponent(),
        fileManager: FileManager = .default
    ) -> [String: String] {
        var env = base
        for key in ["IKESU_PANE_ID", "IKESU_SOCKET_PATH", "IKESU_SESSION", "IKESU_BIN_PATH"] {
            env.removeValue(forKey: key)
        }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        if env["LANG"] == nil {
            env["LANG"] = "en_US.UTF-8"
        }
        // Append the app bundle's Contents/MacOS directory to PATH when a bundled `ikesu` CLI exists,
        // so standalone .dmg users can run `ikesu` inside child shells while external installs still win.
        if let dir = bundleExecutableDir,
           bundledIkesuBinPath(bundleExecutableDir: dir, fileManager: fileManager) != nil {
            let dirPath = dir.path
            let current = env["PATH"] ?? ""
            let parts = current.split(separator: ":").map(String.init)
            if !parts.contains(dirPath) {
                env["PATH"] = current.isEmpty ? dirPath : "\(current):\(dirPath)"
            }
        }
        return env
    }

    static func sanitizedChildEnvironmentArray(base: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        sanitizedChildEnvironmentDict(base: base).map { "\($0.key)=\($0.value)" }
    }

    func start() {
        stopped = false
        startWorkspacePolling()
        startDecisionWatch()
        startBrowserWatch()
    }

    func stop() {
        stopped = true
        pollTimer?.cancel()
        pollTimer = nil
        watchQueue.async { [weak self] in
            if let proc = self?.watchProcess, proc.isRunning {
                proc.terminate()
            }
            self?.watchProcess = nil
        }
        browserWatchQueue.async { [weak self] in
            if let proc = self?.browserWatchProcess, proc.isRunning {
                proc.terminate()
            }
            self?.browserWatchProcess = nil
        }
    }

    func capturePreLaunchClientIDs() {
        guard let views = queryClientViews() else { return }
        let ids = views.map(\.clientID)
        pollQueue.sync {
            viewResolver.recordPreLaunchClientIDs(ids)
        }
    }

    func startWorkspacePolling() {
        pollTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: pollQueue)
        timer.schedule(deadline: .now() + .milliseconds(80), repeating: .milliseconds(50), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            self?.pollWorkspacesOnce(forceRefresh: false)
        }
        pollTimer = timer
        timer.resume()
    }

    func nudgeContextPoll() {
        pollQueue.async { [weak self] in
            guard let self, !self.stopped, !self.isNudgeScheduled else { return }
            self.isNudgeScheduled = true
            self.pollQueue.asyncAfter(deadline: .now() + .milliseconds(15)) { [weak self] in
                guard let self else { return }
                self.isNudgeScheduled = false
                self.pollWorkspacesOnce(forceRefresh: false)
            }
        }
    }

    func refreshActiveTabPanes() {
        pollQueue.async { [weak self] in
            self?.pollWorkspacesOnce(forceRefresh: true)
        }
    }

    private func socketPath() -> String {
        let env = ProcessInfo.processInfo.environment
        let stateRoot: String
        if let explicitDir = env["IKESU_STATE_DIR"], !explicitDir.isEmpty {
            stateRoot = explicitDir
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            stateRoot = "\(home)/.local/state/ikesu"
        }
        return "\(stateRoot)/\(sessionName)/ikesu.sock"
    }

    static func querySocketRPC(method: String, socketPath: String) -> Data? {
        let pathBytes = Array(socketPath.utf8)
        guard !pathBytes.isEmpty else { return nil }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var timeout = timeval(tv_sec: 1, tv_usec: 500_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard pathBytes.count <= maxLen else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, byte) in pathBytes.enumerated() {
                rawBuf[i] = byte
            }
        }

        let connectRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectRes == 0 else { return nil }

        let reqBytes = Array("{\"id\":\"mac-client:\(method)\",\"method\":\"\(method)\",\"params\":{}}\n".utf8)
        var sent = 0
        while sent < reqBytes.count {
            let n = reqBytes.withUnsafeBytes { rawBuf in
                Darwin.send(fd, rawBuf.baseAddress!.advanced(by: sent), reqBytes.count - sent, 0)
            }
            if n <= 0 { return nil }
            sent += n
        }

        var responseData = Data()
        var chunk = [UInt8](repeating: 0, count: 32_768)
        while responseData.count < 4_194_304 {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { break }
            let slice = chunk[0..<n]
            responseData.append(contentsOf: slice)
            if slice.contains(0x0A) { break }
        }
        if let nl = responseData.firstIndex(of: 0x0A) {
            responseData = responseData.subdata(in: responseData.startIndex..<nl)
        }
        return responseData.isEmpty ? nil : responseData
    }

    private func querySocketRPC(method: String) -> Data? {
        Self.querySocketRPC(method: method, socketPath: socketPath())
    }

    private func queryClientViews() -> [ClientViewItem]? {
        guard let responseData = querySocketRPC(method: "client.view.list"),
              let envelope = try? JSONDecoder().decode(ClientViewListEnvelope.self, from: responseData) else {
            return nil
        }
        return envelope.result.views
    }

    private func queryWorkspaces() -> [WorkspaceItem]? {
        let decoder = JSONDecoder()
        if let data = querySocketRPC(method: "workspace.list"),
           let env = try? decoder.decode(WorkspaceListEnvelope.self, from: data) {
            return env.result.workspaces
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ikesuBin)
        proc.arguments = ["--session", sessionName, "workspace", "list", "--json"]
        proc.environment = Self.sanitizedChildEnvironmentDict()

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0,
                  let env = try? decoder.decode(WorkspaceListEnvelope.self, from: data) else {
                return nil
            }
            return env.result.workspaces
        } catch {
            return nil
        }
    }

    private func queryPanes() -> [PaneItem]? {
        let decoder = JSONDecoder()
        if let data = querySocketRPC(method: "pane.list"),
           let env = try? decoder.decode(PaneListEnvelope.self, from: data) {
            return env.result.panes
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ikesuBin)
        // `ikesu pane list` always outputs JSON and rejects `--json`.
        proc.arguments = ["--session", sessionName, "pane", "list"]
        proc.environment = Self.sanitizedChildEnvironmentDict()

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0,
                  let env = try? decoder.decode(PaneListEnvelope.self, from: data) else {
                return nil
            }
            return env.result.panes
        } catch {
            return nil
        }
    }

    private func pollWorkspacesOnce(forceRefresh: Bool) {
        if stopped || isPollingInFlight { return }
        isPollingInFlight = true
        defer { isPollingInFlight = false }

        let views = queryClientViews()
        let activeView = views.flatMap { viewResolver.resolve(views: $0) }
        let viewSignature = activeView.map {
            "\($0.clientID)|\($0.workspaceID)|\($0.paneIDs.joined(separator: ","))"
        } ?? "none"
        let now = Date()
        if !forceRefresh,
           viewSignature == lastViewSignature,
           now.timeIntervalSince(lastFullPollAt) < 2.5 {
            return
        }

        guard let workspaces = queryWorkspaces(),
              let focused = ActiveClientViewResolver.selectWorkspace(
                  workspaces: workspaces,
                  activeView: activeView
              ) else {
            return
        }
        lastViewSignature = viewSignature
        lastFullPollAt = now
        let key = "\(focused.workspaceID)|\(focused.label)"
        if key != lastFocusedKey {
            lastFocusedKey = key
            DispatchQueue.main.async { [weak self] in
                self?.onFocusedWorkspaceChanged?(focused)
            }
        }
        pollActiveTabPanesOnce(for: focused, activeView: activeView)
    }

    private func emitContextIfChanged(workspace: WorkspaceItem, tabID: String) {
        let context = BrowserTabContext(
            workspaceID: workspace.workspaceID,
            workspaceLabel: workspace.label,
            tabID: tabID
        )
        let signature = "\(context.key)|\(context.workspaceLabel)"
        guard signature != lastActiveContextSignature else { return }
        lastActiveContextSignature = signature
        DispatchQueue.main.async { [weak self] in
            self?.onActiveContextChanged?(context)
        }
    }

    private func pollActiveTabPanesOnce(for focused: WorkspaceItem, activeView: ClientViewItem?) {
        if stopped { return }
        guard let panes = queryPanes() else {
            emitContextIfChanged(
                workspace: focused,
                tabID: focused.activeTabID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            )
            return
        }
        let targets = ActiveClientViewResolver.filterVisiblePanes(
            panes: panes,
            focusedWorkspace: focused,
            activeView: activeView
        )
        let activeTabID = ActiveClientViewResolver.resolveActiveTabID(
            visiblePanes: targets,
            focusedWorkspace: focused
        )
        emitContextIfChanged(workspace: focused, tabID: activeTabID)
        if targets != lastActiveTabPanes {
            lastActiveTabPanes = targets
            DispatchQueue.main.async { [weak self] in
                self?.onActiveTabPanesChanged?(targets)
            }
        }
    }

    func startDecisionWatch() {
        watchQueue.async { [weak self] in
            self?.runDecisionWatchLoop()
        }
    }

    private func runDecisionWatchLoop() {
        while !stopped {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ikesuBin)
            proc.arguments = ["--session", sessionName, "decision", "watch", "--all-machines"]
            proc.environment = Self.sanitizedChildEnvironmentDict()

            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            watchProcess = proc

            var buffer = Data()
            let bufferLock = NSLock()
            let decoder = JSONDecoder()

            outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    return
                }
                bufferLock.lock()
                buffer.append(chunk)
                while let nlIndex = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: buffer.startIndex..<nlIndex)
                    buffer.removeSubrange(buffer.startIndex...nlIndex)
                    if !lineData.isEmpty, let event = try? decoder.decode(DecisionWatchEvent.self, from: lineData) {
                        DispatchQueue.main.async {
                            self?.onDecisionEvent?(event)
                        }
                    }
                }
                bufferLock.unlock()
            }

            do {
                try proc.run()
                proc.waitUntilExit()
            } catch {
                // Retry after short pause.
            }

            outPipe.fileHandleForReading.readabilityHandler = nil
            watchProcess = nil

            if stopped { break }
            Thread.sleep(forTimeInterval: 2.0)
        }
    }

    func startBrowserWatch() {
        browserWatchQueue.async { [weak self] in
            self?.runBrowserWatchLoop()
        }
    }

    private func runBrowserWatchLoop() {
        while !stopped {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ikesuBin)
            proc.arguments = ["--session", sessionName, "browser", "watch"]
            proc.environment = Self.sanitizedChildEnvironmentDict()

            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            browserWatchProcess = proc

            var buffer = Data()
            let bufferLock = NSLock()
            let decoder = JSONDecoder()

            outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    return
                }
                bufferLock.lock()
                buffer.append(chunk)
                while let nlIndex = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: buffer.startIndex..<nlIndex)
                    buffer.removeSubrange(buffer.startIndex...nlIndex)
                    if !lineData.isEmpty, let event = try? decoder.decode(BrowserWatchEvent.self, from: lineData) {
                        DispatchQueue.main.async {
                            self?.onBrowserEvent?(event)
                        }
                    }
                }
                bufferLock.unlock()
            }

            var terminationStatus: Int32 = -1
            do {
                try proc.run()
                proc.waitUntilExit()
                terminationStatus = proc.terminationStatus
            } catch {
                // Retry after short pause.
            }

            outPipe.fileHandleForReading.readabilityHandler = nil
            browserWatchProcess = nil

            // Older ikesu binaries without the `browser` subcommand exit with status 2; stop retrying quietly.
            if stopped || terminationStatus == 2 { break }
            Thread.sleep(forTimeInterval: 2.0)
        }
    }

    func sendBrowserCommand(subcommand: String, args: [String] = []) {
        DispatchQueue.global(qos: .utility).async { [ikesuBin, sessionName] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ikesuBin)
            proc.arguments = ["--session", sessionName, "browser", subcommand] + args
            proc.environment = Self.sanitizedChildEnvironmentDict()
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            try? proc.run()
            proc.waitUntilExit()
        }
    }

    func focusPane(paneID: String, machineID: String? = nil) {
        let trimmedPane = paneID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPane.isEmpty else { return }
        DispatchQueue.global(qos: .userInitiated).async { [ikesuBin, sessionName] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ikesuBin)
            var args = ["--session", sessionName]
            if let machineID, !machineID.isEmpty, machineID != "local" {
                args += ["--machine", machineID]
            }
            args += ["pane", "focus", trimmedPane]
            proc.arguments = args
            proc.environment = Self.sanitizedChildEnvironmentDict()
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            try? proc.run()
            proc.waitUntilExit()
        }
    }

    func sendTextToPane(
        paneID: String,
        text: String,
        completion: @escaping (Bool, String) -> Void
    ) {
        runCLICommand(
            arguments: ["--session", sessionName, "pane", "run", paneID, text],
            completion: completion
        )
    }

    func fetchDecisionSpec(
        decisionID: String,
        machineID: String? = nil,
        queueRemaining: Int,
        completion: @escaping (Data?, String?) -> Void
    ) {
        var args = [
            "--session", sessionName,
            "decision", "spec", decisionID,
            "--queue-remaining", "\(max(0, queueRemaining))"
        ]
        if let machineID, !machineID.isEmpty, machineID != "local" {
            args.append(contentsOf: ["--machine", machineID])
        }
        DispatchQueue.global(qos: .userInitiated).async { [ikesuBin] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ikesuBin)
            proc.arguments = args
            proc.environment = Self.sanitizedChildEnvironmentDict()

            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            do {
                try proc.run()
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                let errMsg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let ok = proc.terminationStatus == 0 && !outData.isEmpty
                DispatchQueue.main.async {
                    completion(ok ? outData : nil, ok ? nil : (errMsg?.isEmpty == false ? errMsg : "decision spec の取得に失敗しました"))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(nil, error.localizedDescription)
                }
            }
        }
    }

    func answerDecision(
        decisionID: String,
        machineID: String? = nil,
        optionIDs: [String],
        text: String?,
        completion: @escaping (Bool, String) -> Void
    ) {
        var args = ["--session", sessionName, "decision", "answer", decisionID]
        args.append(contentsOf: optionIDs)
        if let machineID, !machineID.isEmpty, machineID != "local" {
            args.append(contentsOf: ["--machine", machineID])
        }
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args.append(contentsOf: ["--text", text])
        }
        args.append(contentsOf: ["--responder", "mac-client"])
        runCLICommand(arguments: args, completion: completion)
    }

    private func runCLICommand(
        arguments: [String],
        completion: @escaping (Bool, String) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async { [ikesuBin] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ikesuBin)
            proc.arguments = arguments
            proc.environment = Self.sanitizedChildEnvironmentDict()

            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            do {
                try proc.run()
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()

                let outStr = String(data: outData, encoding: .utf8) ?? ""
                let errStr = String(data: errData, encoding: .utf8) ?? ""
                let msg = [outStr, errStr].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n")
                let ok = proc.terminationStatus == 0
                DispatchQueue.main.async {
                    completion(ok, msg)
                }
            } catch {
                DispatchQueue.main.async {
                    completion(false, error.localizedDescription)
                }
            }
        }
    }
}
