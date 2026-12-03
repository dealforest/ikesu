import Foundation

public struct ThemeColor: Equatable {
    public let r: UInt8
    public let g: UInt8
    public let b: UInt8

    public init(r: UInt8, g: UInt8, b: UInt8) {
        self.r = r
        self.g = g
        self.b = b
    }

    public init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") {
            s.removeFirst()
        }
        guard s.count == 6, let val = UInt32(s, radix: 16) else {
            return nil
        }
        self.r = UInt8((val >> 16) & 0xff)
        self.g = UInt8((val >> 8) & 0xff)
        self.b = UInt8(val & 0xff)
    }

    public var isLightLuminance: Bool {
        let luminance = (0.299 * Double(r) + 0.587 * Double(g) + 0.114 * Double(b)) / 255.0
        return luminance > 0.55
    }

    public var hexString: String {
        String(format: "#%02x%02x%02x", r, g, b)
    }
}

public struct IkesuTheme: Equatable {
    public var name: String
    public var isDark: Bool
    public var chromeBG: ThemeColor
    public var terminalBG: ThemeColor
    public var surface: ThemeColor
    public var divider: ThemeColor
    public var text: ThemeColor
    public var subtle: ThemeColor
    public var accent: ThemeColor

    public init(
        name: String,
        isDark: Bool,
        chromeBG: ThemeColor,
        terminalBG: ThemeColor,
        surface: ThemeColor,
        divider: ThemeColor,
        text: ThemeColor,
        subtle: ThemeColor,
        accent: ThemeColor
    ) {
        self.name = name
        self.isDark = isDark
        self.chromeBG = chromeBG
        self.terminalBG = terminalBG
        self.surface = surface
        self.divider = divider
        self.text = text
        self.subtle = subtle
        self.accent = accent
    }
}

public enum IkesuThemeLoader {
    private static let builtInThemes: [String: IkesuTheme] = [
        "catppuccin": IkesuTheme(
            name: "catppuccin", isDark: true,
            chromeBG: ThemeColor(r: 0x18, g: 0x18, b: 0x25),
            terminalBG: ThemeColor(r: 0x1e, g: 0x1e, b: 0x2e),
            surface: ThemeColor(r: 0x31, g: 0x32, b: 0x44),
            divider: ThemeColor(r: 69, g: 71, b: 90),
            text: ThemeColor(r: 0xcd, g: 0xd6, b: 0xf4),
            subtle: ThemeColor(r: 0xa6, g: 0xad, b: 0xc8),
            accent: ThemeColor(r: 0x89, g: 0xb4, b: 0xfa)
        ),
        "catppuccin-latte": IkesuTheme(
            name: "catppuccin-latte", isDark: false,
            chromeBG: ThemeColor(r: 0xef, g: 0xf1, b: 0xf5),
            terminalBG: ThemeColor(r: 230, g: 233, b: 239),
            surface: ThemeColor(r: 0xcc, g: 0xd0, b: 0xda),
            divider: ThemeColor(r: 188, g: 192, b: 204),
            text: ThemeColor(r: 0x4c, g: 0x4f, b: 0x69),
            subtle: ThemeColor(r: 0x6c, g: 0x6f, b: 0x85),
            accent: ThemeColor(r: 0x1e, g: 0x66, b: 0xf5)
        ),
        "tokyo-night": IkesuTheme(
            name: "tokyo-night", isDark: true,
            chromeBG: ThemeColor(r: 0x1a, g: 0x1b, b: 0x26),
            terminalBG: ThemeColor(r: 0x1a, g: 0x1b, b: 0x26),
            surface: ThemeColor(r: 0x24, g: 0x28, b: 0x3b),
            divider: ThemeColor(r: 65, g: 72, b: 104),
            text: ThemeColor(r: 0xc0, g: 0xca, b: 0xf5),
            subtle: ThemeColor(r: 0xa9, g: 0xb1, b: 0xd6),
            accent: ThemeColor(r: 0x7a, g: 0xa2, b: 0xf7)
        ),
        "tokyo-night-day": IkesuTheme(
            name: "tokyo-night-day", isDark: false,
            chromeBG: ThemeColor(r: 0xe1, g: 0xe2, b: 0xe7),
            terminalBG: ThemeColor(r: 210, g: 211, b: 218),
            surface: ThemeColor(r: 0xc4, g: 0xc8, b: 0xda),
            divider: ThemeColor(r: 168, g: 174, b: 203),
            text: ThemeColor(r: 0x37, g: 0x60, b: 0xbf),
            subtle: ThemeColor(r: 0x61, g: 0x72, b: 0xb0),
            accent: ThemeColor(r: 0x2e, g: 0x7d, b: 0xe9)
        ),
        "dracula": IkesuTheme(
            name: "dracula", isDark: true,
            chromeBG: ThemeColor(r: 0x28, g: 0x2a, b: 0x36),
            terminalBG: ThemeColor(r: 40, g: 42, b: 54),
            surface: ThemeColor(r: 0x44, g: 0x47, b: 0x5a),
            divider: ThemeColor(r: 98, g: 114, b: 164),
            text: ThemeColor(r: 0xf8, g: 0xf8, b: 0xf2),
            subtle: ThemeColor(r: 0xd2, g: 0xd2, b: 0xdc),
            accent: ThemeColor(r: 0xbd, g: 0x93, b: 0xf9)
        ),
        "nord": IkesuTheme(
            name: "nord", isDark: true,
            chromeBG: ThemeColor(r: 0x2e, g: 0x34, b: 0x40),
            terminalBG: ThemeColor(r: 46, g: 52, b: 64),
            surface: ThemeColor(r: 0x3b, g: 0x42, b: 0x52),
            divider: ThemeColor(r: 67, g: 76, b: 94),
            text: ThemeColor(r: 0xec, g: 0xef, b: 0xf4),
            subtle: ThemeColor(r: 0xd8, g: 0xde, b: 0xe9),
            accent: ThemeColor(r: 0x88, g: 0xc0, b: 0xd0)
        ),
        "gruvbox": IkesuTheme(
            name: "gruvbox", isDark: true,
            chromeBG: ThemeColor(r: 0x28, g: 0x28, b: 0x28),
            terminalBG: ThemeColor(r: 40, g: 40, b: 40),
            surface: ThemeColor(r: 0x3c, g: 0x38, b: 0x36),
            divider: ThemeColor(r: 80, g: 73, b: 69),
            text: ThemeColor(r: 0xeb, g: 0xdb, b: 0xb2),
            subtle: ThemeColor(r: 0xd5, g: 0xc4, b: 0xa1),
            accent: ThemeColor(r: 0xd7, g: 0x99, b: 0x21)
        ),
        "gruvbox-light": IkesuTheme(
            name: "gruvbox-light", isDark: false,
            chromeBG: ThemeColor(r: 0xfb, g: 0xf1, b: 0xc7),
            terminalBG: ThemeColor(r: 242, g: 229, b: 188),
            surface: ThemeColor(r: 0xeb, g: 0xdb, b: 0xb2),
            divider: ThemeColor(r: 213, g: 196, b: 161),
            text: ThemeColor(r: 0x3c, g: 0x38, b: 0x36),
            subtle: ThemeColor(r: 0x50, g: 0x49, b: 0x45),
            accent: ThemeColor(r: 0x07, g: 0x66, b: 0x78)
        ),
        "one-dark": IkesuTheme(
            name: "one-dark", isDark: true,
            chromeBG: ThemeColor(r: 0x28, g: 0x2c, b: 0x34),
            terminalBG: ThemeColor(r: 40, g: 44, b: 52),
            surface: ThemeColor(r: 0x2c, g: 0x31, b: 0x3a),
            divider: ThemeColor(r: 62, g: 68, b: 81),
            text: ThemeColor(r: 0xab, g: 0xb2, b: 0xbf),
            subtle: ThemeColor(r: 0x96, g: 0x9c, b: 0xa8),
            accent: ThemeColor(r: 0x61, g: 0xaf, b: 0xef)
        ),
        "one-light": IkesuTheme(
            name: "one-light", isDark: false,
            chromeBG: ThemeColor(r: 0xfa, g: 0xfa, b: 0xfa),
            terminalBG: ThemeColor(r: 245, g: 245, b: 246),
            surface: ThemeColor(r: 0xf0, g: 0xf0, b: 0xf1),
            divider: ThemeColor(r: 229, g: 229, b: 230),
            text: ThemeColor(r: 0x38, g: 0x3a, b: 0x42),
            subtle: ThemeColor(r: 0x68, g: 0x6b, b: 0x77),
            accent: ThemeColor(r: 0x40, g: 0x78, b: 0xf2)
        ),
        "solarized": IkesuTheme(
            name: "solarized", isDark: true,
            chromeBG: ThemeColor(r: 0x00, g: 0x2b, b: 0x36),
            terminalBG: ThemeColor(r: 0, g: 43, b: 54),
            surface: ThemeColor(r: 0x07, g: 0x36, b: 0x42),
            divider: ThemeColor(r: 88, g: 110, b: 117),
            text: ThemeColor(r: 0x93, g: 0xa1, b: 0xa1),
            subtle: ThemeColor(r: 0x83, g: 0x94, b: 0x96),
            accent: ThemeColor(r: 0x26, g: 0x8b, b: 0xd2)
        ),
        "solarized-light": IkesuTheme(
            name: "solarized-light", isDark: false,
            chromeBG: ThemeColor(r: 0xfd, g: 0xf6, b: 0xe3),
            terminalBG: ThemeColor(r: 238, g: 232, b: 213),
            surface: ThemeColor(r: 0xee, g: 0xe8, b: 0xd5),
            divider: ThemeColor(r: 147, g: 161, b: 161),
            text: ThemeColor(r: 0x65, g: 0x7b, b: 0x83),
            subtle: ThemeColor(r: 0x83, g: 0x94, b: 0x96),
            accent: ThemeColor(r: 0x26, g: 0x8b, b: 0xd2)
        ),
        "kanagawa": IkesuTheme(
            name: "kanagawa", isDark: true,
            chromeBG: ThemeColor(r: 31, g: 31, b: 40),
            terminalBG: ThemeColor(r: 31, g: 31, b: 40),
            surface: ThemeColor(r: 42, g: 42, b: 55),
            divider: ThemeColor(r: 54, g: 54, b: 70),
            text: ThemeColor(r: 220, g: 215, b: 186),
            subtle: ThemeColor(r: 200, g: 195, b: 170),
            accent: ThemeColor(r: 126, g: 156, b: 216)
        ),
        "rose-pine": IkesuTheme(
            name: "rose-pine", isDark: true,
            chromeBG: ThemeColor(r: 25, g: 23, b: 36),
            terminalBG: ThemeColor(r: 25, g: 23, b: 36),
            surface: ThemeColor(r: 31, g: 29, b: 46),
            divider: ThemeColor(r: 38, g: 35, b: 58),
            text: ThemeColor(r: 224, g: 222, b: 244),
            subtle: ThemeColor(r: 200, g: 197, b: 220),
            accent: ThemeColor(r: 196, g: 167, b: 231)
        ),
        "vesper": IkesuTheme(
            name: "vesper", isDark: true,
            chromeBG: ThemeColor(r: 16, g: 16, b: 16),
            terminalBG: ThemeColor(r: 16, g: 16, b: 16),
            surface: ThemeColor(r: 35, g: 35, b: 35),
            divider: ThemeColor(r: 40, g: 40, b: 40),
            text: ThemeColor(r: 255, g: 255, b: 255),
            subtle: ThemeColor(r: 160, g: 160, b: 160),
            accent: ThemeColor(r: 255, g: 199, b: 153)
        )
    ]

    public static func palette(named name: String) -> IkesuTheme {
        builtInThemes[name] ?? builtInThemes["catppuccin"]!
    }

    public static func defaultConfigURL() -> URL {
        if let envPath = ProcessInfo.processInfo.environment["IKESU_CONFIG"], !envPath.isEmpty {
            return URL(fileURLWithPath: envPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("ikesu", isDirectory: true)
            .appendingPathComponent("config.toml", isDirectory: false)
    }

    public static func loadFromDefaultConfig() -> IkesuTheme {
        let url = defaultConfigURL()
        guard let toml = try? String(contentsOf: url, encoding: .utf8) else {
            return palette(named: "catppuccin")
        }
        return load(fromConfigTOML: toml)
    }

    public static func load(fromConfigTOML toml: String) -> IkesuTheme {
        var section = ""
        var themeName = "catppuccin"
        var custom: [String: String] = [:]

        for rawLine in toml.components(separatedBy: .newlines) {
            let line = stripTOMLComment(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }

            if line.hasPrefix("[") && line.hasSuffix("]") {
                section = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                continue
            }

            guard let eqIdx = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eqIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let rawVal = String(line[line.index(after: eqIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            let val = unquoteTOMLString(rawVal)

            if section == "theme" && key == "name" && !val.isEmpty {
                themeName = val
            } else if section == "theme.custom" {
                custom[key] = val
            }
        }

        var theme = palette(named: themeName)

        if let val = custom["surface_dim"], let color = parseOpaqueColor(val) {
            theme.chromeBG = color
            theme.isDark = !color.isLightLuminance
        }
        if let val = custom["panel_bg"], let color = parseOpaqueColor(val) {
            theme.terminalBG = color
        } else if let val = custom["popup_bg"], let color = parseOpaqueColor(val) {
            theme.terminalBG = color
        }
        if let val = custom["surface0"], let color = parseOpaqueColor(val) {
            theme.surface = color
        }
        if let val = custom["navigator_divider"], let color = parseOpaqueColor(val) {
            theme.divider = color
        }
        if let val = custom["text"], let color = parseOpaqueColor(val) {
            theme.text = color
        }
        if let val = custom["overlay1"], let color = parseOpaqueColor(val) {
            theme.subtle = color
        }
        if let val = custom["accent"] ?? custom["blue"], let color = parseOpaqueColor(val) {
            theme.accent = color
        }

        return theme
    }

    private static func parseOpaqueColor(_ raw: String) -> ThemeColor? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "transparent" || trimmed == "none" {
            return nil
        }
        return ThemeColor(hex: trimmed)
    }

    private static func stripTOMLComment(_ line: String) -> String {
        var inSingle = false
        var inDouble = false
        var prevBackslash = false
        for idx in line.indices {
            let ch = line[idx]
            if ch == "\"" && !inSingle && !prevBackslash {
                inDouble.toggle()
            } else if ch == "'" && !inDouble {
                inSingle.toggle()
            } else if ch == "#" && !inSingle && !inDouble {
                return String(line[..<idx])
            }
            prevBackslash = (ch == "\\" && inDouble && !prevBackslash)
        }
        return line
    }

    private static func unquoteTOMLString(_ raw: String) -> String {
        if raw.count >= 2 {
            if (raw.hasPrefix("\"") && raw.hasSuffix("\"")) || (raw.hasPrefix("'") && raw.hasSuffix("'")) {
                return String(raw.dropFirst().dropLast())
            }
        }
        return raw
    }
}
