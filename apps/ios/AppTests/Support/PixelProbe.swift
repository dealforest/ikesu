import UIKit
import XCTest

// 文字の見え方を画素で測る道具（試験の共通）。窓を描いて、ある view の範囲の画素（0xRRGGBB）を取る。

/// view の範囲（窓の座標を、inset だけ内側へ）の画素を、今の描画で取る
@MainActor func drawnPixels(of view: UIView, in window: UIWindow, inset: CGFloat = 0) throws -> [UInt32] {
    window.layoutIfNeeded()
    let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
        window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
    }
    let rect = view.convert(view.bounds, to: window).insetBy(dx: inset, dy: inset)
    let cgImage = try XCTUnwrap(image.cgImage)
    let crop = try XCTUnwrap(cgImage.cropping(to: CGRect(x: rect.minX * image.scale, y: rect.minY * image.scale,
                                                         width: rect.width * image.scale, height: rect.height * image.scale)))
    let w = crop.width, h = crop.height
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    bytes.withUnsafeMutableBytes { raw in
        let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    var pixels: [UInt32] = []
    pixels.reserveCapacity(w * h)
    for i in stride(from: 0, to: bytes.count, by: 4) {
        pixels.append(UInt32(bytes[i]) << 16 | UInt32(bytes[i + 1]) << 8 | UInt32(bytes[i + 2]))
    }
    return pixels
}

/// 対象の view が見つかり、画素が条件を満たすまで、状態を見て待つ（決まった時間では待たない）。満たせば画素を返す
@MainActor func pixelsWhenReady(_ find: () -> UIView?, in window: UIWindow, ready: ([UInt32]) -> Bool) async throws -> [UInt32]? {
    var result: [UInt32]?
    let ok = await settle {
        guard let view = find(), let pixels = try? drawnPixels(of: view, in: window) else { return false }
        result = pixels
        return ready(pixels)
    }
    return ok ? result : nil
}

/// 画素の相対輝度（WCAG）
func relativeLuminance(_ k: UInt32) -> Double {
    func lin(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    return 0.2126 * lin(Double(k >> 16) / 255) + 0.7152 * lin(Double((k >> 8) & 255) / 255) + 0.0722 * lin(Double(k & 255) / 255)
}

/// 2つの画素の対比（WCAG）
func contrastRatio(_ a: UInt32, _ b: UInt32) -> Double {
    let la = relativeLuminance(a), lb = relativeLuminance(b)
    return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
}

/// 最も多い画素の色（地とみなす）
func dominantPixel(_ pixels: [UInt32]) -> UInt32? {
    var counts: [UInt32: Int] = [:]
    for p in pixels { counts[p, default: 0] += 1 }
    return counts.max { $0.value < $1.value }?.key
}

/// 地に対する対比の、上位 percent（例 0.01 = 1%）の境の値。1つの飛び抜けた画素で決めない
func upperPercentileContrast(_ pixels: [UInt32], background: UInt32, percent: Double = 0.01) -> Double {
    let sorted = pixels.map { contrastRatio($0, background) }.sorted(by: >)
    guard !sorted.isEmpty else { return 1 }
    return sorted[min(sorted.count - 1, Int(Double(sorted.count) * percent))]
}

/// 画素の明るさ（0〜255、輝度の近似）の、一番明るい値
func brightestLuma(_ pixels: [UInt32]) -> Double {
    pixels.reduce(0.0) { best, k in
        let r = Double(k >> 16), g = Double((k >> 8) & 255), b = Double(k & 255)
        return max(best, 0.299 * r + 0.587 * g + 0.114 * b)
    }
}
