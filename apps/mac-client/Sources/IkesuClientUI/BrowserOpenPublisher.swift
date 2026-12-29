import Foundation
import IkesuClientCore

/// Window-local hints for the embedded terminal. Only publish live IDs, never URLs.
final class BrowserOpenPublisher {
    struct Snapshot: Codable, Equatable {
        let scope: BrowserScope
        let workspaces: [String]
        let tabs: [String]
    }

    let file: URL
    private var last: Snapshot?

    init(instance: String) {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("ikesu-browser-open-" + instance)
    }

    func publish(_ prefs: ClientPreferences, liveTabs: [String: Set<String>], pending: [String: Bool]) {
        var spaces = Set<String>()
        var tabs = [String]()
        for (space, ids) in liveTabs {
            if prefs.browserScope == .space {
                if pending[space] ?? (prefs.tabBrowsers[space]?.open == true) { spaces.insert(space) }
            } else {
                for id in ids where prefs.tabBrowsers["\(space)::\(id)"]?.open == true {
                    spaces.insert(space)
                    tabs.append(id)
                }
            }
        }
        let snapshot = Snapshot(scope: prefs.browserScope, workspaces: spaces.sorted(), tabs: tabs.sorted())
        guard snapshot != last else { return }
        do {
            if spaces.isEmpty {
                if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            } else {
                try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
            }
            last = snapshot
        } catch { return } // Retry on the next pane poll.
    }

    deinit { try? FileManager.default.removeItem(at: file) }
}
