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

    private struct Sample {
        let field: UITextField
        let pixels: [UInt32]
    }

    /// 入力欄の案内文の画素を、窓から取る。欄が有効・空・最初の応答者でない時だけ採る（違えば nil）
    private func sample(_ window: UIWindow, enabled: Bool) throws -> Sample? {
        var field: UITextField?
        var stack: [UIView] = [window]
        while let v = stack.popLast() { if let f = v as? UITextField { field = f }; stack.append(contentsOf: v.subviews) }
        guard let f = field, f.isEnabled == enabled, f.text?.isEmpty ?? true, !f.isFirstResponder else { return nil }
        window.layoutIfNeeded()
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
        var pixels: [UInt32] = []
        pixels.reserveCapacity(w * h)
        for i in stride(from: 0, to: px.count, by: 4) {
            pixels.append(UInt32(px[i]) << 16 | UInt32(px[i + 1]) << 8 | UInt32(px[i + 2]))
        }
        return Sample(field: f, pixels: pixels)
    }

    private func luminance(_ k: UInt32) -> Double {
        func lin(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(Double(k >> 16) / 255) + 0.7152 * lin(Double((k >> 8) & 255) / 255) + 0.0722 * lin(Double(k & 255) / 255)
    }

    /// 案内文の対比。地（最も多い色）に対して、画素ごとの対比を並べ、上位1%の境の値を返す（1つの飛び抜けた画素で決めない）
    private func placeholderContrast(enabled: Bool) async throws -> Double {
        let input = InputLineModel(app: app, keys: keys)
        let window = try mountForTest(Host(input: input, keys: keys, enabled: enabled, text: text).frame(width: 390, height: 120))
        defer { window.isHidden = true }
        var found: Sample?
        let drawn = await settle {
            found = try? self.sample(window, enabled: enabled)
            guard let s = found else { return false }
            return Set(s.pixels).count > 1   // 欄の地と違う色の画素（案内文）が出た
        }
        XCTAssertTrue(drawn, "有効=\(enabled): 欄が空・有効で、案内文の画素が出る")
        let s = try XCTUnwrap(found)
        XCTAssertEqual(s.field.placeholder, text, "色を付けても、UITextField.placeholder の文字は同じ（変換の見分けに使う）")
        var counts: [UInt32: Int] = [:]
        for p in s.pixels { counts[p, default: 0] += 1 }
        let background = try XCTUnwrap(counts.max { $0.value < $1.value }?.key)
        let bl = luminance(background)
        let contrasts = s.pixels.map { p -> Double in
            let l = luminance(p)
            return (max(l, bl) + 0.05) / (min(l, bl) + 0.05)
        }.sorted(by: >)
        return contrasts[min(contrasts.count - 1, contrasts.count / 100)]
    }

    func testPlaceholderReadsAtContrastWhenEnabledAndDisabled() async throws {
        let enabled = try await placeholderContrast(enabled: true)
        let disabled = try await placeholderContrast(enabled: false)
        XCTAssertGreaterThanOrEqual(enabled, 4.5, "有効な欄の案内文の対比（黒の上）")
        XCTAssertGreaterThanOrEqual(disabled, 4.5, "無効な欄の案内文の対比（OS がさらに薄くしない）")
    }
}
