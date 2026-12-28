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
    // Serialize command replies and watch delivery: watch may arrive before
    // stdout. A confirmed revision supersedes older events only in its space.
    private let browserCommandQueue = DispatchQueue(label: "com.kazuph.ikesu.client.browserCommands", qos: .utility)
    private var syncedWorkspaces: [String: (revision: UInt64, open: Bool)] = [:]
    private var isPollingInFlight = false

    /// Given to the terminal this app runs (IKESU_DESKTOP_APP_INSTANCE), which reports it back in its client view.
    let desktopAppInstance: String
    private var viewResolver: ActiveClientViewResolver
    private var lastViewSignature: String?
    private var lastFullPollAt: Date = .distantPast
    private var lastFocusedKey: String?
    // Main queue only. Keep the terminal selection even when its browser is shared.
    private var selection: (workspace: WorkspaceItem, tabID: String)?
    private var lastBrowserContext: BrowserTabContext?
    var onLiveTabsPolled: (([String: Set<String>]) -> Void)?
    var browserScope: BrowserScope = .space {
        didSet {
            if oldValue != browserScope, let selection {
                updateBrowserSelection(workspace: selection.workspace, tabID: selection.tabID, targets: lastActiveTabPanes)
            }
        }
    }
    private var lastActiveTabPanes: [TabPaneTarget] = []
    private(set) var activeFocusedPaneID: String?
    private var isNudgeScheduled = false
    private var watchProcess: Process?
    private var browserWatchProcess: Process?
    private var stopped = false

    init(explicitBin: String?, sessionName: String) {
        self.ikesuBin = Self.resolveIkesuBin(explicit: explicitBin)
        self.sessionName = sessionName
        let instance = UUID().uuidString
        self.desktopAppInstance = instance
        self.viewResolver = ActiveClientViewResolver(ownInstance: instance)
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

    /// One connection to the server, for requests that follow each other.
    final class SocketConnection {
        private let fd: Int32
        private var pending = Data()

        init?(path: String, seconds: Double) {
            let pathBytes = Array(path.utf8)
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            guard !pathBytes.isEmpty, pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
            withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: pathBytes) }

            fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            // Not for the programs this app starts.
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            var noSigPipe: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: Int(seconds), tv_usec: Int32(seconds.truncatingRemainder(dividingBy: 1) * 1_000_000))
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let connected = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard connected == 0 else { return nil }
        }

        deinit { if fd >= 0 { close(fd) } }

        func request(_ method: String, params: [String: Any] = [:], proof: String? = nil) -> Data? {
            var body: [String: Any] = ["id": "mac-client:\(method)", "method": method, "params": params]
            if let proof { body["proof"] = proof }
            guard let json = try? JSONSerialization.data(withJSONObject: body) else { return nil }
            let bytes = Array(json) + [0x0A]
            var sent = 0
            while sent < bytes.count {
                let n = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!.advanced(by: sent), bytes.count - sent, 0) }
                if n <= 0 { return nil }
                sent += n
            }
            var chunk = [UInt8](repeating: 0, count: 32_768)
            while !pending.contains(0x0A), pending.count < 4_194_304 {
                let n = Darwin.recv(fd, &chunk, chunk.count, 0)
                if n <= 0 { break }
                pending.append(contentsOf: chunk[0..<n])
            }
            let end = pending.firstIndex(of: 0x0A) ?? pending.endIndex
            let reply = Data(pending[pending.startIndex..<end])
            pending = end < pending.endIndex ? Data(pending[pending.index(after: end)...]) : Data()
            return reply.isEmpty ? nil : reply
        }
    }

    static func querySocketRPC(method: String, socketPath: String) -> Data? {
        SocketConnection(path: socketPath, seconds: 1.5)?.request(method)
    }

    /// Sends a person's choice as this app. The server checks the signature of
    /// the connected process first and gives it a proof; only a request that
    /// carries the proof counts as the app's. An older server gives none, and
    /// answers as it always did.
    static func requestAsApp(_ method: String, params: [String: Any], socketPath: String) -> Data? {
        // Without a reply to the hello, a late one would pass for the answer's.
        guard let connection = SocketConnection(path: socketPath, seconds: 15),
              let hello = connection.request("guard.approver", params: ["op": "hello"]) else { return nil }
        return connection.request(method, params: params, proof: resultString("proof", in: hello))
    }

    static func resultString(_ key: String, in reply: Data) -> String? {
        let body = try? JSONSerialization.jsonObject(with: reply) as? [String: Any]
        return (body?["result"] as? [String: Any])?[key] as? String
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
        // `ikesu workspace list` always outputs JSON and rejects `--json`.
        proc.arguments = ["--session", sessionName, "workspace", "list"]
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

        guard let workspaces = queryWorkspaces() else { return }
        guard let focused = ActiveClientViewResolver.selectWorkspace(workspaces: workspaces, activeView: activeView) else {
            DispatchQueue.main.async { [weak self] in
                self?.onLiveTabsPolled?([:])
            }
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

    func updateBrowserSelection(workspace: WorkspaceItem, tabID: String, targets: [TabPaneTarget]) {
        selection = (workspace, tabID)
        let context = BrowserTabContext(workspaceID: workspace.workspaceID, workspaceLabel: workspace.label,
                                        tabID: tabID, scope: browserScope)
        let changed = lastBrowserContext?.key != context.key || lastBrowserContext?.scope != context.scope
        if changed || lastBrowserContext?.workspaceLabel != workspace.label {
            lastBrowserContext = context
            onActiveContextChanged?(context)
        }
        // Activating a new browser also resets its comment picker, even on a scope-only switch.
        if changed || targets != lastActiveTabPanes {
            lastActiveTabPanes = targets
            activeFocusedPaneID = targets.first(where: { $0.focused })?.paneID ?? targets.first?.paneID
            onActiveTabPanesChanged?(targets)
        }
    }

    private func pollActiveTabPanesOnce(for focused: WorkspaceItem, activeView: ClientViewItem?) {
        if stopped { return }
        let panes = queryPanes()
        let targets = ActiveClientViewResolver.filterVisiblePanes(
            panes: panes ?? [], focusedWorkspace: focused, activeView: activeView
        )
        let tabID = ActiveClientViewResolver.resolveActiveTabID(visiblePanes: targets, focusedWorkspace: focused)
        let tabs = panes.map { items in
            items.reduce(into: [String: Set<String>]()) { result, pane in
                result[pane.workspaceID, default: []].insert(pane.tabID)
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let tabs { self.onLiveTabsPolled?(tabs) }
            self.updateBrowserSelection(workspace: focused, tabID: tabID, targets: targets)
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

            var decodeErrorCount = 0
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
                    if !lineData.isEmpty {
                        if let event = try? decoder.decode(BrowserWatchEvent.self, from: lineData) {
                            self?.receiveBrowserWatchEvent(event)
                        } else {
                            decodeErrorCount += 1
                            if decodeErrorCount == 1 || decodeErrorCount % 50 == 0 {
                                LinkOpenLog.log("bridge.watch", ["event": .id("decode_error"), "count": .int(decodeErrorCount)])
                            }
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
                let nsError = error as NSError
                LinkOpenLog.log("bridge.watch", [
                    "event": .id("launch_failed"), "error_domain": .id(nsError.domain), "error_code": .int(nsError.code),
                ])
            }

            outPipe.fileHandleForReading.readabilityHandler = nil
            browserWatchProcess = nil

            // Older ikesu binaries without the `browser` subcommand exit with status 2; stop retrying quietly.
            if stopped || terminationStatus == 2 {
                if !stopped && terminationStatus == 2 {
                    LinkOpenLog.log("bridge.watch", ["event": .id("stopped"), "exit_code": .int(terminationStatus)])
                }
                break
            }
            if terminationStatus != -1 {
                LinkOpenLog.log("bridge.watch", ["event": .id("exited"), "exit_code": .int(terminationStatus)])
            }
            Thread.sleep(forTimeInterval: 2.0)
        }
    }

    private struct BrowserCommandReply: Decodable {
        struct Result: Decodable {
            let browser: BrowserStateModel
        }
        let result: Result
    }

    private func receiveBrowserWatchEvent(_ event: BrowserWatchEvent) {
        browserCommandQueue.async { [weak self] in
            guard let self else { return }
            let state = event.browser
            if event.event == "snapshot" {
                // A disconnected watcher may have missed layout reports.
                // Keep newer replies if the snapshot was read before stdout.
                self.syncedWorkspaces = self.syncedWorkspaces.filter { $0.value.revision >= state.revision }
            } else if let ws = state.workspaceID, state.revision > 0 {
                if let known = self.syncedWorkspaces[ws], state.revision <= known.revision { return }
                self.syncedWorkspaces[ws] = (state.revision, state.open)
            }
            DispatchQueue.main.async { [weak self] in self?.onBrowserEvent?(event) }
        }
    }

    func syncBrowserLayout(workspaceID: String, open: Bool) {
        sendBrowserCommand(subcommand: "sync", args: [open ? "open" : "close", "--workspace", workspaceID],
                           syncOpen: open)
    }

    func sendBrowserCommand(subcommand: String, args: [String], syncOpen: Bool? = nil) {
        let parsed = LinkOpenLog.parseBrowserCommandArgs(args)
        browserCommandQueue.async { [weak self, ikesuBin, sessionName] in
            // Compare after preceding commands have completed, even on rapid
            // switches. A failed command must never count as a successful sync.
            if let syncOpen, let ws = parsed.workspace, self?.syncedWorkspaces[ws]?.open == syncOpen { return }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ikesuBin)
            proc.arguments = ["--session", sessionName, "browser", subcommand] + args
            proc.environment = Self.sanitizedChildEnvironmentDict()
            let reply = Pipe()
            proc.standardOutput = reply
            let errPipe = Pipe()
            proc.standardError = errPipe

            let maxCapture = 4096
            let errLock = NSLock()
            var errSample = Data()
            var totalErrBytes = 0
            var eofSignaled = false
            let errEOF = DispatchSemaphore(value: 0)
            errPipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    errLock.lock()
                    let shouldSignal = !eofSignaled
                    eofSignaled = true
                    errLock.unlock()
                    if shouldSignal { errEOF.signal() }
                    return
                }
                errLock.lock()
                totalErrBytes += chunk.count
                if errSample.count < maxCapture {
                    errSample.append(chunk.prefix(maxCapture - errSample.count))
                }
                errLock.unlock()
            }

            LinkOpenLog.log("bridge.browser_command.start", [
                "sub": .id(subcommand), "side": .id(parsed.side), "ws": .id(parsed.workspace), "url": .link(parsed.url),
            ])
            do {
                try proc.run()
            } catch {
                errPipe.fileHandleForReading.readabilityHandler = nil
                let nsError = error as NSError
                LinkOpenLog.log("bridge.browser_command", [
                    "sub": .id(subcommand), "side": .id(parsed.side), "ws": .id(parsed.workspace),
                    "status": .id("launch_failed"), "error_domain": .id(nsError.domain), "error_code": .int(nsError.code),
                ])
                return
            }
            let output = reply.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            if proc.terminationStatus == 0,
               let reply = try? JSONDecoder().decode(BrowserCommandReply.self, from: output),
               let ws = reply.result.browser.workspaceID, reply.result.browser.revision > 0 {
                let state = reply.result.browser
                self?.syncedWorkspaces[ws] = (state.revision, state.open)
            }
            let eofReached = errEOF.wait(timeout: .now() + .milliseconds(200)) == .success
            errPipe.fileHandleForReading.readabilityHandler = nil
            errLock.lock()
            let sample = errSample
            let byteCount = totalErrBytes
            errLock.unlock()
            LinkOpenLog.log("bridge.browser_command", [
                "sub": .id(subcommand), "side": .id(parsed.side), "ws": .id(parsed.workspace), "url": .link(parsed.url),
                "exit_code": .int(proc.terminationStatus),
                "stderr_class": .id(LinkOpenLog.stderrClass(sample)),
                "stderr_bytes": .int(byteCount),
                "stderr_eof": .bool(eofReached),
            ])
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
        let isLocal = machineID?.isEmpty != false || machineID == "local"
        let words = text.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        if isLocal {
            // Sent by the app itself, not through the CLI: the server takes a
            // command approval from no program the app starts.
            var params: [String: Any] = ["decision_id": decisionID, "responder": "mac-client"]
            if optionIDs.count == 1 { params["option_id"] = optionIDs[0] } else if !optionIDs.isEmpty {
                params["option_id"] = optionIDs[0]
                params["option_ids"] = optionIDs
            }
            if let words { params["text"] = words }
            let path = socketPath()
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Self.answerResult(Self.requestAsApp("decision.answer", params: params, socketPath: path))
                DispatchQueue.main.async { completion(result.ok, result.message) }
            }
            return
        }
        var args = ["--session", sessionName, "decision", "answer", decisionID]
        args.append(contentsOf: optionIDs)
        args.append(contentsOf: ["--machine", machineID ?? ""])
        if let words { args.append(contentsOf: ["--text", words]) }
        args.append(contentsOf: ["--responder", "mac-client"])
        let path = socketPath()
        DispatchQueue.global(qos: .userInitiated).async { [weak self, args] in
            // Another machine takes an approval signed with this Mac's key. The
            // local server lets the CLI sign this one answer for the app.
            var environment: [String: String] = [:]
            if optionIDs.count == 1, let reply = Self.requestAsApp("guard.approver", params: [
                "op": "ticket", "decision": decisionID, "option": optionIDs[0], "text": words ?? "",
            ], socketPath: path), let ticket = Self.resultString("ticket", in: reply) {
                environment["IKESU_APPROVAL_TICKET"] = ticket
            }
            self?.runCLICommand(arguments: args, environment: environment, completion: completion)
        }
    }

    static func answerResult(_ reply: Data?) -> (ok: Bool, message: String) {
        guard let reply, let body = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else {
            return (false, "ikesu サーバーから返事がありません")
        }
        if let error = body["error"] as? [String: Any] {
            return (false, error["message"] as? String ?? "回答を送れませんでした")
        }
        return (body["result"] != nil, String(decoding: reply, as: UTF8.self))
    }

    private func runCLICommand(
        arguments: [String],
        environment: [String: String] = [:],
        completion: @escaping (Bool, String) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async { [ikesuBin] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ikesuBin)
            proc.arguments = arguments
            proc.environment = Self.sanitizedChildEnvironmentDict().merging(environment) { $1 }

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
