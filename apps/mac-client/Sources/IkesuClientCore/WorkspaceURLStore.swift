import Foundation

public enum URLNormalizer {
    /// Normalizes user-entered URLs or local paths into a loadable URL string.
    public static func normalize(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return trimmed
        }
        if trimmed.hasPrefix("file://") {
            if URL(string: trimmed) != nil {
                return trimmed
            }
            let path = String(trimmed.dropFirst("file://".count))
            return URL(fileURLWithPath: path).absoluteString
        }
        if trimmed.hasPrefix("~/") {
            let expanded = NSString(string: trimmed).expandingTildeInPath
            return URL(fileURLWithPath: expanded).absoluteString
        }
        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed).absoluteString
        }
        if trimmed.hasPrefix("localhost") || trimmed.hasPrefix("127.0.0.1") || trimmed.hasPrefix("[::1]") {
            return "http://" + trimmed
        }
        if trimmed.contains("://") {
            return trimmed
        }
        return "https://" + trimmed
    }

    /// Extracts the first http(s) URL from arbitrary text.
    public static func extractFirstHTTPURL(from text: String) -> String? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        for match in detector.matches(in: text, options: [], range: range) {
            if let url = match.url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                return url.absoluteString
            }
        }
        return nil
    }
}

public final class WorkspaceURLStore {
    private let fileURL: URL
    private var mapping: [String: String] = [:]
    private let lock = NSLock()

    public static func defaultFileURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent("IkesuClientDev", isDirectory: true)
            .appendingPathComponent("workspace-urls.json", isDirectory: false)
    }

    public init(fileURL: URL = WorkspaceURLStore.defaultFileURL()) {
        self.fileURL = fileURL
        load()
    }

    public func urlString(for workspaceID: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return mapping[workspaceID]
    }

    public func setURLString(_ urlString: String, for workspaceID: String) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !workspaceID.isEmpty, !trimmed.isEmpty else { return }

        lock.lock()
        let changed = mapping[workspaceID] != trimmed
        mapping[workspaceID] = trimmed
        let snapshot = mapping
        lock.unlock()

        if changed {
            persist(snapshot)
        }
    }

    public func allMappings() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return mapping
    }

    private func load() {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            mapping = [:]
            return
        }
        mapping = decoded
    }

    private func persist(_ snapshot: [String: String]) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
