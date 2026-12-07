import AppKit
import Foundation
import IkesuClientCore

/// Presents pending decisions using the exact same canonical AppKit `DialogController`
/// implementation as `apps/mac-dialog-decisions/dialog.swift`.
final class DecisionDialogWindowController {
    var onSubmitAnswer: ((_ decisionID: String, _ machineID: String?, _ optionIDs: [String], _ text: String?) -> Void)?
    var onFetchSpec: ((_ decisionID: String, _ machineID: String?, _ queueRemaining: Int, _ completion: @escaping (Data?, String?) -> Void) -> Void)?
    var onOpenURL: ((String) -> Void)?

    private struct PendingKey: Hashable {
        let machineID: String
        let decisionID: String

        var safeDirName: String {
            let raw = "\(machineID)_\(decisionID)"
            return raw.map { ch in
                (ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_")) ? ch : "_"
            }.reduce(into: "") { $0.append($1) }
        }
    }

    private var pendingByKey: [PendingKey: DecisionPayload] = [:]
    private var pendingOrder: [PendingKey] = []
    private var openControllers: [PendingKey: DialogController] = [:]
    private var loadingKeys: Set<PendingKey> = []
    private var draftsByKey: [PendingKey: [String: Any]] = [:]
    private var keyMonitor: Any?
    let inbox = DecisionInboxWindow()

    init(theme: IkesuTheme = IkesuThemeLoader.palette(named: "tokyo-night")) {
        _ = theme
        inbox.onWindowShouldClose = { [weak self] in
            self?.dismissInboxWindow()
        }
        // Mirror apps/mac-dialog-decisions/main.swift key monitoring so ⌘1..⌘9, ⌘↩, Esc,
        // ⌘[/⌘], and ⌘V/C/X/A/Z work identically inside Ikesu.app's single inbox window.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.window === self.inbox.panel {
                return self.inbox.handleKey(event)
            }
            return event
        }
    }

    deinit {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
    }

    var pendingCount: Int { pendingOrder.count }

    func present(relativeTo parentWindow: NSWindow?) {
        _ = parentWindow
        guard !pendingOrder.isEmpty else { return }

        var broughtAny = false
        if !inbox.isEmpty {
            inbox.bringToFront()
            broughtAny = true
        }

        for key in pendingOrder {
            guard let decision = pendingByKey[key] else { continue }
            if openControllers[key] != nil || loadingKeys.contains(key) {
                continue
            }
            openPanel(for: key, decision: decision, bringToFront: !broughtAny)
            broughtAny = true
        }

        if broughtAny {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func dismissInboxWindow() {
        for controller in Array(openControllers.values) {
            controller.close()
        }
    }

    func applyEvent(_ event: DecisionWatchEvent) {
        let machineID = (event.machine?.id.isEmpty == false) ? event.machine!.id : "local"
        if event.event == "machine_down" {
            let doomed = pendingOrder.filter { $0.machineID == machineID }
            for key in doomed {
                closeAndPurge(key: key, purgeDraftDir: false)
                removePending(key: key)
            }
            refreshOpenWindowCounts()
            return
        }
        guard let d = event.decision else { return }
        let key = PendingKey(machineID: machineID, decisionID: d.decisionID)

        let isTerminal = event.event == "resolved"
            || event.event == "decision_resolved"
            || event.event == "cancelled"
            || event.event == "expired"
            || d.status != "pending"

        if isTerminal {
            removePending(key: key)
            closeAndPurge(key: key, purgeDraftDir: true)
        } else {
            let isNew = pendingByKey[key] == nil
            if isNew {
                pendingOrder.append(key)
            }
            pendingByKey[key] = d
            // If the consolidated inbox is already open, append newly arriving decisions
            // to the left list immediately without interrupting the current selection.
            if isNew, inbox.panel.isVisible, openControllers[key] == nil, !loadingKeys.contains(key) {
                openPanel(for: key, decision: d, bringToFront: false)
            }
        }
        refreshOpenWindowCounts()
    }

    func setSubmissionResult(success: Bool, message: String, decisionID: String, machineID: String? = nil) {
        let resolvedMachine = (machineID?.isEmpty == false) ? machineID! : "local"
        let key = PendingKey(machineID: resolvedMachine, decisionID: decisionID)
        if success {
            removePending(key: key)
            closeAndPurge(key: key, purgeDraftDir: true)
            refreshOpenWindowCounts()
        } else {
            let text = message.isEmpty ? "回答の送信に失敗しました。" : message
            openControllers[key]?.respond(["status": "error", "message": text])
        }
    }

    private func removePending(key: PendingKey) {
        pendingByKey.removeValue(forKey: key)
        pendingOrder.removeAll { $0 == key }
    }

    private func closeAndPurge(key: PendingKey, purgeDraftDir: Bool) {
        loadingKeys.remove(key)
        draftsByKey.removeValue(forKey: key)
        inbox.remove(key: key.safeDirName)
        if let controller = openControllers.removeValue(forKey: key) {
            // Suppress all emit output (including close()'s saveDraft()) so resolved/closed
            // dialogs never resurrect drafts or write draft contents to stdout.
            controller.onEmit = { _ in }
            controller.close()
        }
        if purgeDraftDir {
            try? FileManager.default.removeItem(at: draftDirectoryURL(for: key))
        }
    }

    private func openPanel(for key: PendingKey, decision: DecisionPayload, bringToFront: Bool = true) {
        loadingKeys.insert(key)
        let queueRemaining = max(0, openControllers.count)
        let machineArg: String? = (key.machineID == "local") ? nil : key.machineID

        let finishWithSpecData: (Data?, String?) -> Void = { [weak self] data, errorMessage in
            guard let self else { return }
            self.loadingKeys.remove(key)
            guard self.pendingByKey[key] != nil, self.openControllers[key] == nil else {
                return
            }

            guard let data,
                  let enrichedData = self.enrichSpecData(data, for: key),
                  let spec = try? JSONDecoder().decode(DialogSpec.self, from: enrichedData) else {
                self.presentSpecLoadError(
                    for: key,
                    decision: decision,
                    message: errorMessage ?? "正規の判断待ち仕様 (decision spec) を取得できませんでした。"
                )
                return
            }

            let controller = DialogController(spec: spec, specPath: "/tmp/ikesu-client-\(key.safeDirName).json")
            controller.onEmit = { [weak self, weak controller] event in
                guard let self else { return }
                if let eventName = event["event"] as? String, eventName == "draft",
                   let draft = event["draft"] as? [String: Any] {
                    if self.pendingByKey[key] != nil {
                        self.draftsByKey[key] = draft
                    }
                    return
                }
                guard let result = event["result"] as? String else { return }
                if result == "answer" {
                    let optionIDs = event["option_ids"] as? [String] ?? []
                    var text = (event["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if let attachments = event["attachments"] as? [[String: Any]] {
                        let sourcePaths = attachments.compactMap { $0["path"] as? String }.filter { !$0.isEmpty }
                        if !sourcePaths.isEmpty {
                            guard key.machineID == "local" else {
                                controller?.respond(["status": "error", "message": "別マシンへの画像添付は未対応です。テキストまたは選択肢で回答してください。"])
                                return
                            }
                            do {
                                let persisted = try self.persistAttachments(sourcePaths, for: key)
                                let lines = persisted.map { "添付画像: \($0)" }.joined(separator: "\n")
                                text = text.isEmpty ? lines : "\(text)\n\(lines)"
                            } catch {
                                controller?.respond(["status": "error", "message": "添付画像の保存に失敗しました: \(error.localizedDescription)"])
                                return
                            }
                        }
                    }
                    self.onSubmitAnswer?(key.decisionID, machineArg, optionIDs, text.isEmpty ? nil : text)
                } else if result == "later" {
                    controller?.close()
                }
            }
            controller.onClose = { [weak self] closedController in
                if self?.openControllers[key] === closedController {
                    self?.openControllers.removeValue(forKey: key)
                }
                self?.inbox.remove(key: key.safeDirName)
                self?.refreshOpenWindowCounts()
            }
            controller.embeddedInHost = true
            controller.build()
            self.openControllers[key] = controller
            self.inbox.add(
                key: key.safeDirName,
                controller: controller,
                selectIfEmpty: true,
                bringToFront: bringToFront
            )
            Self.hydrateLocalRichMedia(controller: controller, isLocalMachine: key.machineID == "local")
            self.refreshOpenWindowCounts()
        }

        if let onFetchSpec {
            onFetchSpec(key.decisionID, machineArg, queueRemaining, finishWithSpecData)
        } else {
            finishWithSpecData(nil, "decision spec 取得ハンドラが未設定です。")
        }
    }

    private func presentSpecLoadError(for key: PendingKey, decision: DecisionPayload, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "判断待ちダイアログを開けませんでした"
        alert.informativeText = "\(decision.title)\n\n\(message)\n確認情報が欠けた画面を防ぐため、再試行するか端末側で確認してください。"
        alert.addButton(withTitle: "再試行")
        alert.addButton(withTitle: "閉じる")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            if let stillPending = pendingByKey[key] {
                openPanel(for: key, decision: stillPending)
            }
        }
    }

    private func refreshOpenWindowCounts() {
        let openCount = openControllers.values.filter { !$0.closed }.count
        let remaining = max(0, openCount - 1)
        for controller in openControllers.values where !controller.closed {
            controller.respond(["status": "windows", "queue_remaining": remaining])
        }
    }

    private func draftDirectoryURL(for key: PendingKey) -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home
            .appendingPathComponent(".local/state/ikesu/mac-client-drafts", isDirectory: true)
            .appendingPathComponent(key.safeDirName, isDirectory: true)
    }

    private func attachmentsDirectoryURL(for key: PendingKey) -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home
            .appendingPathComponent(".local/state/ikesu/mac-client-attachments", isDirectory: true)
            .appendingPathComponent(key.safeDirName, isDirectory: true)
    }

    private func persistAttachments(_ sourcePaths: [String], for key: PendingKey) throws -> [String] {
        let destDir = attachmentsDirectoryURL(for: key)
        try FileManager.default.createDirectory(
            at: destDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var persisted: [String] = []
        for (idx, srcPath) in sourcePaths.enumerated() {
            let srcURL = URL(fileURLWithPath: srcPath)
            let name = srcURL.lastPathComponent.isEmpty ? "image-\(idx).png" : srcURL.lastPathComponent
            let dstURL = destDir.appendingPathComponent("\(idx)-\(name)")
            if FileManager.default.fileExists(atPath: dstURL.path) {
                try FileManager.default.removeItem(at: dstURL)
            }
            try FileManager.default.copyItem(at: srcURL, to: dstURL)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dstURL.path)
            persisted.append(dstURL.path)
        }
        return persisted
    }

    /// Dispatches local video, HTML page, and image `rich_*` events into `DialogController`
    /// so `Ikesu.app` renders the exact same rich media previews, scene timelines, and
    /// embedded HTML comment tools as the standalone `mac-dialog` bridge.
    static func hydrateLocalRichMedia(controller: DialogController, isLocalMachine: Bool) {
        guard isLocalMachine, let sources = controller.spec.media_sources, !sources.isEmpty else { return }
        let imageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp"]
        for source in sources where source.hasPrefix("/") {
            var st = stat()
            guard stat(source, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }
            if isVideoSource(source) {
                controller.respond(["status": "rich_video", "source": source, "path": source])
            } else if isPageSource(source) {
                controller.respond(["status": "rich_page", "source": source, "path": source])
            } else if imageExts.contains((source as NSString).pathExtension.lowercased()) {
                controller.respond(["status": "rich_image", "source": source, "path": source])
            }
        }
    }

    private func enrichSpecData(_ data: Data, for key: PendingKey) -> Data? {
        guard var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        if key.machineID == "local" {
            let dir = draftDirectoryURL(for: key)
            try? FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            obj["draft_directory"] = dir.path
        }
        if let draft = draftsByKey[key] {
            obj["draft"] = draft
        }
        return try? JSONSerialization.data(withJSONObject: obj)
    }
}
