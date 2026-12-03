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
