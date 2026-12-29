import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures

/// 押せないキー（入力欄の ⏎ の「改行」など）は、文字を薄くして、押せない見た目にする（無効の🎤と同じ薄さ）。地は変えない。
@MainActor final class DisabledKeyTextTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var keys: ExtraKeysModel!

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
        @FocusState private var focused: Bool
        var body: some View {
            InputLineView(input: input, keys: keys, placeholder: "打つ", enabled: enabled, focus: $focused) {
                Text("音声")
            }
            .padding(8)
            .background(DarkChrome())
        }
    }

    /// 目印（識別子）の view を、窓の中から探す（同期。描けるまでは nil）
    private func findView(_ id: String, in window: UIWindow) -> UIView? {
        var stack: [UIView] = [window]
        while let v = stack.popLast() {
            if v.accessibilityIdentifier == id { return v }
            stack.append(contentsOf: v.subviews)
        }
        return nil
    }

    /// ⏎ の「改行」の文字の、一番明るい画素の明るさ（0〜255）。描けてから（文字の画素が出てから）測る
    private func brightestLabelPixel(enabled: Bool) async throws -> Double {
        let input = InputLineModel(app: app, keys: keys)
        let window = try mountForTest(Host(input: input, keys: keys, enabled: enabled).frame(width: 390, height: 120))
        defer { window.isHidden = true }
        let pixels = try await pixelsWhenReady({ self.findView("mark.screen.enter", in: window) }, in: window, ready: { Set($0).count > 1 })
        return brightestLuma(try XCTUnwrap(pixels, "⏎ の文字の画素が出る"))
    }

    func testDisabledEnterTextIsFainterThanEnabled() async throws {
        let enabled = try await brightestLabelPixel(enabled: true)
        let disabled = try await brightestLabelPixel(enabled: false)
        XCTAssertGreaterThan(enabled, 150, "前提: 押せる時の文字は明るい")
        XCTAssertLessThan(disabled, enabled * 0.6, "押せない時の「改行」は、文字が薄い（押せる時の \(Int(enabled)) に対し \(Int(disabled))）")
    }

    /// 色を決める関数も、押せる時は今と同じ色、押せない時は薄くする（地は触らない）
    func testTextColorKeepsPendingAndFadesOnlyWhenDisabled() {
        XCTAssertEqual(ExtraKeyButton.textColor(pending: false, enabled: true), Color.primary)
        XCTAssertEqual(ExtraKeyButton.textColor(pending: true, enabled: true), Color.onAccent)
        XCTAssertEqual(ExtraKeyButton.textColor(pending: false, enabled: false), Color.primary.opacity(ExtraKeyButton.disabledTextOpacity))
        XCTAssertEqual(ExtraKeyButton.textColor(pending: true, enabled: false), Color.onAccent.opacity(ExtraKeyButton.disabledTextOpacity))
    }
}
