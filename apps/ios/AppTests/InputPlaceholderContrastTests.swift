import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures

/// 入力欄の案内文（状態を伝える文）の対比。案内文は .secondary の既定色だと、暗い地で 2:1 台になったため、色を明示する。
/// 文字の見え方は画素で測る（UITextField.placeholder の文字は、色を付けても変わらないことも確かめる）。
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

    /// 欄が有効・空・最初の応答者でない時だけ、欄を返す（それ以外は nil）
    private func emptyField(in window: UIWindow, enabled: Bool) -> UITextField? {
        var field: UITextField?
        var stack: [UIView] = [window]
        while let v = stack.popLast() { if let f = v as? UITextField { field = f }; stack.append(contentsOf: v.subviews) }
        guard let f = field, f.isEnabled == enabled, f.text?.isEmpty ?? true, !f.isFirstResponder else { return nil }
        return f
    }

    /// 案内文の対比。地（最も多い色）に対して、上位1%の境の値で決める
    private func placeholderContrast(enabled: Bool) async throws -> Double {
        let input = InputLineModel(app: app, keys: keys)
        let window = try mountForTest(Host(input: input, keys: keys, enabled: enabled, text: text).frame(width: 390, height: 120))
        defer { window.isHidden = true }
        var field: UITextField?
        let pixels = try await pixelsWhenReady({ field = self.emptyField(in: window, enabled: enabled); return field },
                                               in: window, ready: { Set($0).count > 1 })
        let f = try XCTUnwrap(field, "有効=\(enabled): 欄が空・有効で、最初の応答者でない")
        XCTAssertEqual(f.placeholder, text, "色を付けても、UITextField.placeholder の文字は同じ（変換の見分けに使う）")
        let background = try XCTUnwrap(dominantPixel(try XCTUnwrap(pixels, "案内文の画素が出る")))
        return upperPercentileContrast(pixels ?? [], background: background)
    }

    func testPlaceholderReadsAtContrastWhenEnabledAndDisabled() async throws {
        let enabled = try await placeholderContrast(enabled: true)
        let disabled = try await placeholderContrast(enabled: false)
        XCTAssertGreaterThanOrEqual(enabled, 4.5, "有効な欄の案内文の対比（黒の上）")
        XCTAssertGreaterThanOrEqual(disabled, 4.5, "無効な欄の案内文の対比（OS がさらに薄くしない）")
    }
}
