import Foundation

public enum BrowserZoomAction: Equatable {
    case zoomIn
    case zoomOut
    case reset
}

public enum BrowserZoomPolicy {
    public static let defaultZoom: Double = 1.0
    public static let levels: [Double] = [0.5, 0.67, 0.75, 0.8, 0.9, 1.0, 1.1, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]

    public static func clamped(_ zoom: Double) -> Double {
        let minZoom = levels.first ?? 0.5
        let maxZoom = levels.last ?? 3.0
        guard zoom.isFinite else { return defaultZoom }
        return min(max(zoom, minZoom), maxZoom)
    }

    public static func nextZoomIn(from current: Double) -> Double {
        levels.first(where: { $0 > current + 0.001 }) ?? levels.last!
    }

    public static func nextZoomOut(from current: Double) -> Double {
        levels.last(where: { $0 < current - 0.001 }) ?? levels.first!
    }

    public static func percentLabel(for zoom: Double) -> String {
        "\(Int((zoom * 100.0).rounded()))%"
    }

    public static func action(
        characters: String?,
        charactersIgnoringModifiers: String?,
        hasCommand: Bool,
        hasControl: Bool,
        hasOption: Bool,
        hasShift: Bool,
        keyCode: UInt16
    ) -> BrowserZoomAction? {
        guard hasCommand && !hasControl && !hasOption else { return nil }

        if characters == "+"
            || charactersIgnoringModifiers == "+"
            || charactersIgnoringModifiers == "="
            || keyCode == 0x45 {
            return .zoomIn
        }

        if characters == "-"
            || charactersIgnoringModifiers == "-"
            || keyCode == 0x4E {
            return .zoomOut
        }

        if !hasShift && (
            characters == "0"
                || charactersIgnoringModifiers == "0"
                || keyCode == 0x52
        ) {
            return .reset
        }

        return nil
    }
}
