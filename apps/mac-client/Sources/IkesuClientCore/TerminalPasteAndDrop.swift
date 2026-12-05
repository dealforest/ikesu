import Foundation

/// Escapes file paths for POSIX shell insertion (matching Ghostty / Terminal.app behavior).
public enum TerminalShellPathEscaper {
    private static let charactersToEscape: Set<Character> = [
        "\\", "'", "\"", "`", "$", "!", " ", "\t", "\n", "\r",
        "(", ")", "[", "]", "{", "}", ";", "&", "|", "<", ">",
        "*", "?", "#", "~", "=", "%"
    ]

    public static func escapePath(_ path: String) -> String {
        guard !path.isEmpty else { return "''" }
        var out = ""
        out.reserveCapacity(path.count + 8)
        for ch in path {
            if charactersToEscape.contains(ch) {
                out.append("\\")
            }
            out.append(ch)
        }
        return out
    }

    public static func formatPaths(_ paths: [String]) -> String {
        paths
            .filter { !$0.isEmpty }
            .map(escapePath)
            .joined(separator: " ")
    }

    public static func formatDropped(
        fileURLs: [URL],
        webURLs: [URL] = [],
        fallbackText: String? = nil
    ) -> String? {
        let validFilePaths = fileURLs.filter(\.isFileURL).map(\.path).filter { !$0.isEmpty }
        if !validFilePaths.isEmpty {
            return formatPaths(validFilePaths)
        }
        let nonFileURLs = webURLs.filter { !$0.isFileURL }.map(\.absoluteString).filter { !$0.isEmpty }
        if !nonFileURLs.isEmpty {
            return nonFileURLs.joined(separator: " ")
        }
        if let fallbackText, !fallbackText.isEmpty {
            return fallbackText
        }
        return nil
    }
}

/// Persists raw clipboard image bytes (e.g. screenshots) to a temporary PNG file
/// so CLI tools and AI agents can receive an absolute file path on Cmd+V.
public enum TerminalClipboardImageStore {
    public static func savePNGData(
        _ pngData: Data,
        directory: URL = FileManager.default.temporaryDirectory,
        now: Date = Date(),
        id: String = UUID().uuidString
    ) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: now)
        let shortID = String(id.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let filename = "ikesu-paste-\(stamp)-\(shortID).png"
        let url = directory.appendingPathComponent(filename, isDirectory: false)
        try pngData.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }
}

/// Resolves clipboard paste contents for the terminal surface:
/// 1. File URLs (e.g. Finder Cmd+C) -> shell-escaped absolute path(s)
/// 2. Plain text -> verbatim text
/// 3. Raw clipboard image (e.g. screenshot) -> saved temporary PNG path
public enum TerminalClipboardResolver {
    public static func resolvePasteText(
        fileURLs: [URL],
        plainText: String?,
        imagePNGData: (() -> Data?)? = nil,
        saveImage: ((Data) throws -> URL)? = { try TerminalClipboardImageStore.savePNGData($0) }
    ) -> String? {
        let validFilePaths = fileURLs.filter(\.isFileURL).map(\.path).filter { !$0.isEmpty }
        if !validFilePaths.isEmpty {
            return TerminalShellPathEscaper.formatPaths(validFilePaths)
        }
        if let plainText, !plainText.isEmpty {
            return plainText
        }
        if let data = imagePNGData?(), !data.isEmpty, let saveImage {
            if let savedURL = try? saveImage(data) {
                return TerminalShellPathEscaper.escapePath(savedURL.path)
            }
        }
        return nil
    }
}

/// Represents OSC 9;4 terminal progress reports from libghostty.
public enum TerminalProgressState: Equatable, Sendable {
    case hidden
    case determinate(Double)
    case error(Double?)
    case indeterminate
    case paused(Double?)

    /// Maps `ghostty_action_progress_report_state_e` raw values (0..4) and progress (-1..100).
    public init(rawState: Int32, progress: Int8) {
        let normalized: Double? = progress >= 0 ? min(max(Double(progress) / 100.0, 0.0), 1.0) : nil
        switch rawState {
        case 0: // GHOSTTY_PROGRESS_STATE_REMOVE
            self = .hidden
        case 1: // GHOSTTY_PROGRESS_STATE_SET
            self = .determinate(normalized ?? 0.0)
        case 2: // GHOSTTY_PROGRESS_STATE_ERROR
            self = .error(normalized)
        case 3: // GHOSTTY_PROGRESS_STATE_INDETERMINATE
            self = .indeterminate
        case 4: // GHOSTTY_PROGRESS_STATE_PAUSE
            self = .paused(normalized)
        default:
            self = .hidden
        }
    }

    public var isVisible: Bool {
        if case .hidden = self { return false }
        return true
    }
}
