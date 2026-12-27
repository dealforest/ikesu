import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink

/// 下の段（盆・キー・送るボタンの題・低い場所）の試験（P5）。送る値と識別子は、今と同じ物を見る
@MainActor final class ScreenTrayTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var models: ScreenModels!
    private var window: UIWindow!

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        _ = try await addOperableWithScreen(app, w, "a", terminal: FakeTerminal(w.rec))
        models = ScreenModels(app: app)
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        models = nil
        world = nil
        app = nil
    }

    /// 入力の行（ESC・欄・⏎）。焦点は、この試験の中だけの FocusState で持つ
    private struct InputHost: View {
        let models: ScreenModels
        let low: Bool
        @FocusState private var focus: Bool
        var body: some View {
            InputLineView(input: models.input, keys: models.keys, placeholder: "入力", enabled: true, low: low, focus: $focus) {
                EmptyView()
            }
        }
    }

    /// 低い場所の決まり。横向きの iPhone、または、低い iPad の窓（列が 400 より低い）だけ。400 は今の段（試験 399 と 400）
    func testLowAreaOnlyForShortOrLowPadWindow() {
        XCTAssertTrue(ScreenView.isLowArea(shortHeight: true, pad: false, columnHeight: 900), "横向きの iPhone は低い場所")
        XCTAssertTrue(ScreenView.isLowArea(shortHeight: false, pad: true, columnHeight: 399), "低い iPad の窓（399）は低い場所")
        XCTAssertFalse(ScreenView.isLowArea(shortHeight: false, pad: true, columnHeight: 400), "iPad の窓が 400 なら、今の段")
        XCTAssertFalse(ScreenView.isLowArea(shortHeight: false, pad: false, columnHeight: 399), "iPhone の縦は、列が低くても低い場所にしない")
    }

    /// 送るボタンの題: 欄が空なら「改行」、文字があれば「送信」。読み上げの名前も同じ
    func testSubmitTitleFollowsTheField() {
        XCTAssertEqual(InputLineView<EmptyView>.submitTitle(empty: true), "改行")
        XCTAssertEqual(InputLineView<EmptyView>.submitTitle(empty: false), "送信")
    }

    /// 低い場所では、ESC・⏎・追加のキーの全部が 40 の高さ。ほかは 44（InputLineView と ExtraKeysView の両方が low を受ける）
    func testLowMakesEveryKeyFortyAndOtherwiseFortyFour() async throws {
        let m = models!
        m.keys.open = true
        for (low, height) in [(true, CGFloat(40)), (false, CGFloat(44))] {
            window?.isHidden = true
            window = try mountForTest(VStack(spacing: 6) {
                ExtraKeysView(keys: m.keys, layout: .rows, low: low)
                InputHost(models: m, low: low)
            })
            let firstLabel = try XCTUnwrap(ExtraKeys.rows.first?.first?.label, "追加のキーの段が空")
            for id in ["mark.screen.key.\(firstLabel)", "mark.screen.key.ESC", "mark.screen.enter"] {
                let found = await testMarkAppears(id, in: window)
                let view = try XCTUnwrap(found, "\(low): \(id) が出る")
                XCTAssertEqual(view.bounds.height, height, accuracy: 0.5, "\(low): \(id) の高さが \(height) でない")
            }
        }
    }

    /// 題の幅: 実際に出ている題（「改行」「送信」、待っている修飾キーの印付きの「CTRL」）が、一番大きい文字（上限）でも、縮めて入る（最も縮めて半分）
    func testShownTitlesFitAtTheLargestAllowedSize() async throws {
        let m = models!
        m.keys.touchDown(ExtraKey(label: "CTRL", main: .modifier(.ctrl)), y: 0)   // 待っている修飾キーにする（印が付く）
        m.keys.touchUp()
        let cell: CGFloat = 94
        let category: UIContentSizeCategory = .accessibilityExtraLarge   // DynamicTypeSize.accessibility3（ExtraKeyButton.largestType）
        let font = UIFont.preferredFont(forTextStyle: .callout, compatibleWith: UITraitCollection(preferredContentSizeCategory: category))
        let check = UIImage(systemName: "checkmark")?.size.width ?? 0
        let cases: [(label: String, title: String, id: String, pending: Bool)] = [
            ("改行", "改行", "screen.enter", false),
            ("送信", "送信", "screen.enter", false),
            ("CTRL", "CTRL", "screen.key.CTRL", true),
        ]
        for c in cases {
            window?.isHidden = true
            let key: ExtraKey = c.pending ? ExtraKey(label: "CTRL", main: .modifier(.ctrl)) : ExtraKeys.fixedRow.first { if case .action(.submit) = $0.main { return true } else { return false } } ?? ExtraKey(label: "⏎", main: .action(.submit))
            window = try mountForTest(ExtraKeyButton(key: key, keys: m.keys, identifier: c.id, title: c.title, spokenName: c.title, low: true)
                .frame(width: cell, height: 40)
                .dynamicTypeSize(.accessibility5))
            let found = await testMarkAppears(c.id.hasPrefix("screen.key.") ? "mark.\(c.id)" : "mark.screen.enter", in: window)
            let view = try XCTUnwrap(found, "\(c.label): 目印が出る")
            let drawn = ExtraKeyButton.displayTitle(key: key, title: c.title)   // 画面に描く文字と同じ値の幅を測る
            let textWidth = (drawn as NSString).size(withAttributes: [.font: font]).width
            let needed = (c.pending ? check + 3 : 0) + textWidth
            XCTAssertLessThanOrEqual(needed * ExtraKeyButton.smallestScale, view.bounds.width, "\(c.label): 最大の文字で、縮めても欠ける（必要 \(needed * ExtraKeyButton.smallestScale)・幅 \(view.bounds.width)）")
        }
    }

    /// 追加のキーの目印（ESC は入力の行の物なので除く）。出ている組の中の、いちばん先の1つ
    private func firstExtraKeyMark(_ view: UIView) -> UIView? {
        if let id = view.accessibilityIdentifier, id.hasPrefix("mark.screen.key."), id != "mark.screen.key.ESC" { return view }
        for sub in view.subviews { if let found = firstExtraKeyMark(sub) { return found } }
        return nil
    }

    /// 低い窓（列の高さ 399。横向きの iPhone の低い場所と同じ決まり）は、キーの段が1段（取っ手と同じ行）になり、帯と取っ手の間に端末が2行ぶん（30 超）残る
    func testLowWindowIsOneStripAndKeepsTheTerminal() async throws {
        let m = models!
        m.keys.open = true
        window = try mountForTest(VStack(spacing: 0) {
            ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                       files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                       touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
                .frame(height: 399)
                .environment(\.verticalSizeClass, .compact)
            Color.clear
        }.ignoresSafeArea())
        let handleFound = await testMarkAppears("mark.screen.keys.handle", in: window)
        let handle = try XCTUnwrap(handleFound, "取っ手が出る")
        let handleFrame = handle.convert(handle.bounds, to: window)
        try await waitFor { self.firstExtraKeyMark(self.window) != nil }
        let key = try XCTUnwrap(firstExtraKeyMark(window), "追加のキーが出る")
        XCTAssertEqual(key.convert(key.bounds, to: window).midY, handleFrame.midY, accuracy: 2, "低い窓で、キーの段が1段（取っ手と同じ行）になっていない")
        let menuFound = await testMarkAppears("mark.screen.menu", in: window)
        let menu = try XCTUnwrap(menuFound, "上の帯の ≡ が出る")
        let barBottom = menu.convert(menu.bounds, to: window).maxY
        XCTAssertGreaterThan(handleFrame.minY - barBottom, 30, "低い窓で、帯と取っ手の間に端末が2行ぶん残らない")
    }
}
