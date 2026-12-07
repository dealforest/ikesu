import AppKit
import Foundation
import IkesuClientCore

final class AppUpdater {
    private static let releasesAPIURL = URL(string: "https://api.github.com/repos/kazuph/ikesu/releases?per_page=20")!
    private static let signingRequirement =
        "=anchor apple generic and certificate leaf[subject.OU] = \"67M8FDFZ28\" " +
        "and certificate leaf[subject.CN] = \"Developer ID Application: KAZUHIRO HOMMA (67M8FDFZ28)\""
    private static let checkInterval: TimeInterval = 6 * 60 * 60

    var onUpdateAvailable: ((AppReleaseInfo) -> Void)?

    private var timer: Timer?
    private var isChecking = false
    private var isInstalling = false
    private(set) var availableUpdate: AppReleaseInfo?
    private var dismissedTagInSession: String?

    var currentVersion: AppSemanticVersion {
        let raw = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
        return AppSemanticVersion.parse(raw) ?? AppSemanticVersion(major: 0, minor: 0, patch: 0)
    }

    var canSelfUpdate: Bool {
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app" else { return false }
        return FileManager.default.isWritableFile(atPath: bundleURL.deletingLastPathComponent().path)
    }

    func startBackgroundChecks() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            self?.checkForUpdates(interactive: false)
        }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
            self?.checkForUpdates(interactive: false)
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func checkForUpdates(interactive: Bool) {
        if isInstalling {
            if interactive {
                presentInfoAlert(title: "アップデート進行中", message: "現在アップデートをダウンロード・検証しています。")
            }
            return
        }
        if isChecking { return }
        isChecking = true

        var request = URLRequest(url: Self.releasesAPIURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("ikesu-mac-client/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20

        let current = currentVersion
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isChecking = false

                if let error {
                    if interactive {
                        self.presentInfoAlert(
                            title: "アップデート確認に失敗しました",
                            message: error.localizedDescription
                        )
                    }
                    return
                }
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    if interactive {
                        self.presentInfoAlert(
                            title: "アップデート確認に失敗しました",
                            message: "GitHub API returned HTTP \(http.statusCode)."
                        )
                    }
                    return
                }
                guard let data else { return }
                do {
                    if let release = try AppUpdateSelector.selectLatestUpdate(
                        fromReleasesJSON: data,
                        currentVersion: current
                    ) {
                        self.availableUpdate = release
                        self.onUpdateAvailable?(release)
                        if interactive || self.dismissedTagInSession != release.tagName {
                            self.promptToInstall(release)
                        }
                    } else if interactive {
                        self.promptCompanionUpgradeWhenAppIsLatest(currentVersion: current)
                    }
                } catch {
                    if interactive {
                        self.presentInfoAlert(
                            title: "アップデート情報の解析に失敗しました",
                            message: error.localizedDescription
                        )
                    }
                }
            }
        }.resume()
    }

    func promptToInstall(_ release: AppReleaseInfo) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "ikesu v\(release.version) が利用可能です"
        if canSelfUpdate {
            alert.informativeText = "現在 v\(currentVersion) を使用中です。署名と SHA256 を検証して Ikesu.app を更新し、あわせて ikesu 本体（全マシン）と mac-dialog も最新化してから再起動します。（実行中の ikesu セッションは維持されます）"
            alert.addButton(withTitle: "すべてアップデートして再起動")
            alert.addButton(withTitle: "あとで")
        } else {
            alert.informativeText = "現在 v\(currentVersion) を使用中です。この配置先には直接書き込めないため、GitHub Release ページを開きます。"
            alert.addButton(withTitle: "Release ページを開く")
            alert.addButton(withTitle: "あとで")
        }

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            if canSelfUpdate {
                installUpdate(release)
            } else if let htmlURL = release.htmlURL {
                NSWorkspace.shared.open(htmlURL)
            }
        } else {
            dismissedTagInSession = release.tagName
        }
    }

    private func installUpdate(_ release: AppReleaseInfo) {
        guard !isInstalling else { return }
        isInstalling = true

        let targetAppURL = Bundle.main.bundleURL
        let currentPID = ProcessInfo.processInfo.processIdentifier

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let workDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ikesu-autoupdate-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

                let sumsData = try Data(contentsOf: release.sha256SumsURL)
                guard let sumsText = String(data: sumsData, encoding: .utf8) else {
                    throw Self.updateError("SHA256SUMS の読み取りに失敗しました。")
                }

                let zipData = try Data(contentsOf: release.zipURL)
                guard AppUpdateChecksum.verify(
                    data: zipData,
                    fileName: AppUpdateSelector.zipAssetName,
                    sumsText: sumsText
                ) else {
                    throw Self.updateError("ダウンロードしたアーカイブの SHA256 検証に失敗しました。")
                }

                let zipPath = workDir.appendingPathComponent(AppUpdateSelector.zipAssetName)
                try zipData.write(to: zipPath, options: .atomic)

                let extractDir = workDir.appendingPathComponent("extract", isDirectory: true)
                try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
                try Self.runTool("/usr/bin/ditto", arguments: ["-xk", zipPath.path, extractDir.path])

                let stagedApp = extractDir.appendingPathComponent("Ikesu.app")
                guard FileManager.default.fileExists(atPath: stagedApp.path) else {
                    throw Self.updateError("展開されたアーカイブに Ikesu.app が見つかりません。")
                }

                try Self.runTool(
                    "/usr/bin/codesign",
                    arguments: ["--verify", "--deep", "--strict", "-R", Self.signingRequirement, stagedApp.path]
                )

                let plistURL = stagedApp.appendingPathComponent("Contents/Info.plist")
                let plistData = try Data(contentsOf: plistURL)
                let plist = try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
                let stagedVersion = plist?["CFBundleShortVersionString"] as? String ?? ""
                guard stagedVersion == release.version.description else {
                    throw Self.updateError("展開アプリのバージョン不一致 (expected \(release.version), got \(stagedVersion))。")
                }

                // Also upgrade ikesu CLI (all machines) and mac-dialog so all components stay in sync.
                _ = Self.upgradeCLIAndMacDialog()

                try Self.launchReplacementHelper(
                    oldPID: currentPID,
                    stagedApp: stagedApp,
                    targetApp: targetAppURL,
                    workDir: workDir
                )

                DispatchQueue.main.async {
                    NSApp.terminate(nil)
                }
            } catch {
                DispatchQueue.main.async {
                    self.isInstalling = false
                    self.presentInfoAlert(
                        title: "アップデートに失敗しました",
                        message: error.localizedDescription
                    )
                }
            }
        }
    }

    private static func launchReplacementHelper(
        oldPID: Int32,
        stagedApp: URL,
        targetApp: URL,
        workDir: URL
    ) throws {
        let script = """
        old_pid="$1"
        staged_app="$2"
        target_app="$3"
        work_dir="$4"
        i=0
        while kill -0 "$old_pid" 2>/dev/null && [ "$i" -lt 100 ]; do
          sleep 0.1
          i=$((i + 1))
        done
        /usr/bin/ditto "$staged_app" "$target_app"
        /usr/bin/open -a "$target_app"
        /bin/rm -rf "$work_dir"
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", script, "ikesu-updater", "\(oldPID)", stagedApp.path, targetApp.path, workDir.path]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
    }

    private static func runTool(_ path: String, arguments: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        let stderr = Pipe()
        proc.standardError = stderr
        proc.standardOutput = Pipe()
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let msg = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw updateError("\(URL(fileURLWithPath: path).lastPathComponent) failed: \(msg)")
        }
    }

    private static func updateError(_ message: String) -> NSError {
        NSError(domain: "com.kazuph.ikesu.updater", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func promptCompanionUpgradeWhenAppIsLatest(currentVersion: AppSemanticVersion) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Ikesu.app (v\(currentVersion)) は最新です"
        alert.informativeText = "ikesu 本体（全マシン）と mac-dialog もあわせて最新に更新しますか？（実行中のセッションは維持されます）"
        alert.addButton(withTitle: "すべて最新にする")
        alert.addButton(withTitle: "閉じる")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        guard !isInstalling else { return }
        isInstalling = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let summary = Self.upgradeCLIAndMacDialog()
            DispatchQueue.main.async {
                guard let self else { return }
                self.isInstalling = false
                self.presentInfoAlert(
                    title: "コンポーネントの更新結果",
                    message: summary
                )
            }
        }
    }

    /// Runs `ikesu upgrade --all-machines` and `ikesu mac-dialog install` so CLI,
    /// bridges, and mac-dialog stay up to date alongside Ikesu.app.
    static func upgradeCLIAndMacDialog() -> String {
        let ikesuBin = IkesuBridge.resolveIkesuBin(explicit: nil)
        guard FileManager.default.isExecutableFile(atPath: ikesuBin) else {
            return "ikesu CLI が見つからなかったため、CLI / mac-dialog の更新をスキップしました (\(ikesuBin))。"
        }
        var lines: [String] = []
        let cliResult = runCompanionCommand(ikesuBin, arguments: ["upgrade", "--all-machines"])
        if cliResult.exitCode == 0 {
            let tail = cliResult.output.split(separator: "\n").suffix(4).joined(separator: "\n")
            lines.append("✅ ikesu 本体（全マシン）:\n\(tail.isEmpty ? "最新です" : tail)")
        } else {
            lines.append("⚠️ ikesu 本体更新: \(cliResult.output.isEmpty ? "exit \(cliResult.exitCode)" : cliResult.output)")
        }
        let dialogResult = runCompanionCommand(ikesuBin, arguments: ["mac-dialog", "install"])
        if dialogResult.exitCode == 0 {
            lines.append("✅ mac-dialog: \(dialogResult.output.isEmpty ? "最新をインストールしました" : dialogResult.output)")
        } else {
            lines.append("⚠️ mac-dialog 更新: \(dialogResult.output.isEmpty ? "exit \(dialogResult.exitCode)" : dialogResult.output)")
        }
        return lines.joined(separator: "\n\n")
    }

    private static func runCompanionCommand(_ executable: String, arguments: [String]) -> (exitCode: Int32, output: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extraPaths = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        let currentPath = env["PATH"] ?? ""
        env["PATH"] = (extraPaths + currentPath.split(separator: ":").map(String.init))
            .reduce(into: [String]()) { acc, item in
                if !item.isEmpty && !acc.contains(item) { acc.append(item) }
            }
            .joined(separator: ":")
        proc.environment = env
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let outStr = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let errStr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let combined = [outStr, errStr].filter { !$0.isEmpty }.joined(separator: "\n")
        return (proc.terminationStatus, combined)
    }

    private func presentInfoAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
