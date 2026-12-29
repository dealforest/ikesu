import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures

/// 入力欄の案内文（状態を伝える文）の対比。案内文は .secondary の既定色だと、暗い地で 2:1 台になったため、色を明示する。
/// 文字の見え方は画面の画素で測る（UITextField.placeholder の文字は、色を付けても変わらないことも確かめる）。
@MainActor final class InputPlaceholderContrastTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var keys: ExtraKeysModel!
    private let text = "再接続中（送信できません）"

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        _ = try await addOperableWithScreen(app, w, "a", terminal: FakeTerminal(w.rec))
        keys = ExtraKeysModel(app: app)
    }

    override func tearDown() async throws {
        keys = nil
        world = nil
        app = nil
    }

    private struct Host: View {
        @Bindable var input: InputLineModel
        let keys: ExtraKeysModel
        let enabled: Bool
        let text: String
        @FocusState private var focused: Bool
        var body: some View {
            InputLineView(input: input, keys: keys, placeholder: text, enabled: enabled, focus: $focused) {
                Text("音声")
            }
            .padding(8)
            .background(DarkChrome())
        }
    }

    /// 入力欄の案内文を画素で測り、地に対する最も濃い文字の対比を返す
    private func placeholderContrast(enabled: Bool) async throws -> Double {
        let input = InputLineModel(app: app, keys: keys)
        let window = try mountForTest(Host(input: input, keys: keys, enabled: enabled, text: text).frame(width: 390, height: 120))
        defer { window.isHidden = true }
        var field: UITextField?
        let ready = await settle {
            field = nil
            var stack: [UIView] = [window]
            while let v = stack.popLast() { if let f = v as? UITextField { field = f }; stack.append(contentsOf: v.subviews) }
            return field != nil
        }
        let f = try XCTUnwrap(field, "入力欄が見つかる")
        XCTAssertTrue(ready)
        XCTAssertEqual(f.placeholder, text, "色を付けても、UITextField.placeholder の文字は同じ（変換の見分けに使う）")
        window.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 300_000_000)
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let rect = f.convert(f.bounds, to: window).insetBy(dx: 2, dy: 2)
        let cgImage = try XCTUnwrap(image.cgImage)
        let crop = try XCTUnwrap(cgImage.cropping(to: CGRect(x: rect.minX * image.scale, y: rect.minY * image.scale,
                                                             width: rect.width * image.scale, height: rect.height * image.scale)))
        let w = crop.width, h = crop.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        px.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        var counts: [UInt32: Int] = [:]
        for i in stride(from: 0, to: px.count, by: 4) {
            counts[UInt32(px[i]) << 16 | UInt32(px[i + 1]) << 8 | UInt32(px[i + 2]), default: 0] += 1
        }
        let background = try XCTUnwrap(counts.max { $0.value < $1.value }?.key)
        func lin(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        func lum(_ k: UInt32) -> Double {
            0.2126 * lin(Double(k >> 16) / 255) + 0.7152 * lin(Double((k >> 8) & 255) / 255) + 0.0722 * lin(Double(k & 255) / 255)
        }
        let bl = lum(background)
        var best = 1.0
        for key in counts.keys {
            let l = lum(key)
            best = max(best, (max(l, bl) + 0.05) / (min(l, bl) + 0.05))
        }
        return best
    }

    func testPlaceholderReadsAtContrastWhenEnabledAndDisabled() async throws {
        let enabled = try await placeholderContrast(enabled: true)
        let disabled = try await placeholderContrast(enabled: false)
        XCTAssertGreaterThanOrEqual(enabled, 4.5, "有効な欄の案内文の対比（黒の上）")
        XCTAssertGreaterThanOrEqual(disabled, 4.5, "無効な欄の案内文の対比（OS がさらに薄くしない）")
    }
}
