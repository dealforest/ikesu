import CoreGraphics
import Foundation

public struct MouseHitResult: Equatable {
    public let col: Int
    public let row: Int
    public let pixelX: Int
    public let pixelY: Int

    public init(col: Int, row: Int, pixelX: Int, pixelY: Int) {
        self.col = col
        self.row = row
        self.pixelX = pixelX
        self.pixelY = pixelY
    }
}

public enum XTermMouseButton: Int {
    case left = 0
    case middle = 1
    case right = 2
}

public enum MouseCoordinateMapper {
    /// Maps an AppKit view-local point (bottom-left origin, in points) to 0-based grid coordinates
    /// and 1-based physical pixel coordinates (top-left origin, scaled by backingScale) for SGR 1016.
    public static func map(
        localPoint: CGPoint,
        bounds: CGSize,
        backingScale: CGFloat,
        cellSizeInPixels: (width: Int, height: Int),
        cols: Int,
        rows: Int
    ) -> MouseHitResult {
        let safeScale = max(1.0, backingScale)
        let safeWidth = max(1.0, bounds.width)
        let safeHeight = max(1.0, bounds.height)

        let clampedX = min(max(0.0, localPoint.x), safeWidth)
        let clampedY = min(max(0.0, localPoint.y), safeHeight)
        let topDownY = safeHeight - clampedY

        let cellPtW = max(1.0, CGFloat(max(1, cellSizeInPixels.width)) / safeScale)
        let cellPtH = max(1.0, CGFloat(max(1, cellSizeInPixels.height)) / safeScale)

        let maxCol = max(0, cols - 1)
        let maxRow = max(0, rows - 1)
        let col = min(max(0, Int(floor(clampedX / cellPtW))), maxCol)
        let row = min(max(0, Int(floor(topDownY / cellPtH))), maxRow)

        let pixelX = max(1, Int((clampedX * safeScale).rounded()))
        let pixelY = max(1, Int((topDownY * safeScale).rounded()))

        return MouseHitResult(col: col, row: row, pixelX: pixelX, pixelY: pixelY)
    }
}
