import CoreGraphics
import Foundation

public enum GhosttyConfigOverlayBuilder {
    public static func hexString(_ color: ThemeColor) -> String {
        String(format: "#%02x%02x%02x", color.r, color.g, color.b)
    }

    public static func commandLine(executable: String, args: [String]) -> String {
        let tokens = [executable] + args
        let hasWhitespaceOrQuotes = tokens.contains { token in
            token.isEmpty || token.contains(where: { $0.isWhitespace || $0 == "'" || $0 == "\"" || $0 == "\\" })
        }
        if !hasWhitespaceOrQuotes {
            return "direct:" + tokens.joined(separator: " ")
        }
        return tokens.map(shellQuote).joined(separator: " ")
    }

    private static func shellQuote(_ token: String) -> String {
        if token.isEmpty {
            return "''"
        }
        let escaped = token.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

    public static func build(
        theme: IkesuTheme,
        executable: String,
        args: [String],
        termName: String = "xterm-ghostty",
        terminfoDir: String? = nil,
        extraEnv: [String: String] = [:]
    ) -> String {
        var lines: [String] = [
            "background = \(hexString(theme.terminalBG))",
            "foreground = \(hexString(theme.text))",
            "window-padding-x = 0",
            "window-padding-y = 0",
            "confirm-close-surface = false",
            "wait-after-command = false",
            "term = \(termName)",
            "env = TERM_PROGRAM=ghostty",
            "keybind = ctrl+tab=text:\\x1b[9;5u",
            "keybind = ctrl+shift+tab=text:\\x1b[9;6u",
        ]
        if let terminfoDir, !terminfoDir.isEmpty {
            lines.append("env = TERMINFO=\(terminfoDir)")
        }
        for key in extraEnv.keys.sorted() {
            if key == "TERM_PROGRAM" || key == "TERMINFO" { continue }
            if let value = extraEnv[key] {
                lines.append("env = \(key)=\(value)")
            }
        }
        if !executable.isEmpty {
            lines.append("command = \(commandLine(executable: executable, args: args))")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

public enum GhosttyScrollModsEncoder {
    public static func encode(precision: Bool, momentum: UInt8) -> Int32 {
        var value: Int32 = 0
        if precision {
            value |= 0b0000_0001
        }
        let clampedMomentum = Int32(momentum & 0b0000_0111)
        value |= (clampedMomentum << 1)
        return value
    }
}

public enum GhosttyMouseCoordinate {
    public static func topLeftPoint(localPoint: CGPoint, boundsHeight: CGFloat) -> CGPoint {
        CGPoint(x: localPoint.x, y: boundsHeight - localPoint.y)
    }

    public static func clampedTopLeftPoint(localPoint: CGPoint, boundsSize: CGSize) -> CGPoint {
        let raw = topLeftPoint(localPoint: localPoint, boundsHeight: boundsSize.height)
        let maxX = max(0, boundsSize.width - 1)
        let maxY = max(0, boundsSize.height - 1)
        return CGPoint(
            x: min(max(raw.x, 0), maxX),
            y: min(max(raw.y, 0), maxY)
        )
    }
}

public enum GhosttyControlTabAction: Equatable {
    case nextTab
    case previousTab

    public var kittyEscapeSequence: String {
        switch self {
        case .nextTab:
            return "\u{1b}[9;5u"
        case .previousTab:
            return "\u{1b}[9;6u"
        }
    }
}

public enum GhosttyControlTabPolicy {
    public static let tabKeyCode: UInt16 = 0x30

    public static func action(
        keyCode: UInt16,
        hasControl: Bool,
        hasShift: Bool,
        hasCommand: Bool,
        hasOption: Bool
    ) -> GhosttyControlTabAction? {
        guard keyCode == tabKeyCode, hasControl, !hasCommand, !hasOption else {
            return nil
        }
        return hasShift ? .previousTab : .nextTab
    }
}

public enum GhosttySurfaceEnvVars {
    /// Extracts KEY=VALUE overrides (such as IKESU_DESKTOP_APP=1) from a child environment array
    /// relative to the current process environment so they can be injected into Ghostty's overlay config.
    public static func extractOverrides(
        from environment: [String]?,
        base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        guard let environment else { return [:] }
        var result: [String: String] = [:]
        for entry in environment {
            guard let eq = entry.firstIndex(of: "=") else { continue }
            let key = String(entry[..<eq])
            guard !key.isEmpty else { continue }
            let value = String(entry[entry.index(after: eq)...])
            if base[key] != value {
                result[key] = value
            }
        }
        return result
    }
}

public struct DesktopNotificationPayload: Equatable {
    public let title: String
    public let body: String
    public let paneID: String?
    public let machineID: String?

    public init(title: String, body: String, paneID: String? = nil, machineID: String? = nil) {
        self.title = title
        self.body = body
        self.paneID = paneID
        self.machineID = machineID
    }

    /// Parses optional `[ikesu:pane=p5]` or `[ikesu:pane=p5,machine=mini] ` prefix added by ikesu CLI
    /// when `IKESU_DESKTOP_APP=1` so Ikesu.app can focus the source pane when the notification is clicked.
    public static func parse(title: String, body: String) -> DesktopNotificationPayload {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "[ikesu:"
        guard trimmedTitle.hasPrefix(prefix),
              let closeIdx = trimmedTitle.firstIndex(of: "]") else {
            return DesktopNotificationPayload(
                title: trimmedTitle.isEmpty ? "ikesu" : trimmedTitle,
                body: body
            )
        }
        let metaStart = trimmedTitle.index(trimmedTitle.startIndex, offsetBy: prefix.count)
        let metaRaw = String(trimmedTitle[metaStart..<closeIdx])
        var paneID: String?
        var machineID: String?
        for pair in metaRaw.split(separator: ",") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            let val = parts[1].trimmingCharacters(in: .whitespaces)
            guard !val.isEmpty else { continue }
            if key == "pane" {
                paneID = val
            } else if key == "machine" && val != "local" {
                machineID = val
            }
        }
        let restStart = trimmedTitle.index(after: closeIdx)
        let cleanTitle = trimmedTitle[restStart...].trimmingCharacters(in: .whitespacesAndNewlines)
        return DesktopNotificationPayload(
            title: cleanTitle.isEmpty ? "ikesu" : cleanTitle,
            body: body,
            paneID: paneID,
            machineID: machineID
        )
    }
}
