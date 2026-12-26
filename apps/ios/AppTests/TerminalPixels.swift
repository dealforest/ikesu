import UIKit
@testable import Ikesu

/// 端末の包みを描き、左上から (cols, rows) マスの位置の画素を (R, G, B) で返す。マスの大きさは、端末の実際の大きさ。
/// 画像が描かれたかを、画素で見るための唯一の読み方（試験はこれだけを使う）。
@MainActor func terminalPixel(_ view: TerminalHostView, cols: Double, rows: Double) -> (r: UInt8, g: UInt8, b: UInt8)? {
    guard let cell = view.terminalView?.caretFrame.size else { return nil }
    let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
        view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
    }
    guard let cg = image.cgImage else { return nil }
    let w = cg.width, h = cg.height
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    let drawn: Bool = bytes.withUnsafeMutableBytes { raw in
        guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    guard drawn else { return nil }
    let x = Int(cols * Double(cell.width) * Double(image.scale))
    let y = Int(rows * Double(cell.height) * Double(image.scale))
    let i = (y * w + x) * 4
    return (bytes[i], bytes[i + 1], bytes[i + 2])
}
