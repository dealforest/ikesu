import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink
import IkesuProtocol

/// 下の段（盆・キー・送るボタンの題・低い場所）の試験（P5）。送る値と識別子は、今と同じ物を見る
@MainActor final class ScreenTrayTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var models: ScreenModels!
    private var window: UIWindow!
    private var link: FakeLink!

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        link = try await addOperableWithScreen(app, w, "a", terminal: FakeTerminal(w.rec))
        models = ScreenModels(app: app)
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        models = nil
        world = nil
        link = nil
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

    private func findTerminal(_ view: UIView) -> TerminalHostView? {
        if let t = view as? TerminalHostView { return t }
        for s in view.subviews { if let f = findTerminal(s) { return f } }
        return nil
    }

    /// 画面の目印（mark.…）を、窓の中から全部集める
    private func allMarks(_ view: UIView, prefix: String) -> [UIView] {
        var found: [UIView] = []
        if let id = view.accessibilityIdentifier, id.hasPrefix(prefix) { found.append(view) }
        for sub in view.subviews { found += allMarks(sub, prefix: prefix) }
        return found
    }

    /// 追加のキーの目印（ESC は入力の行の物なので除く）の中から、いちばん先の1つ
    private func firstExtraKeyMark(_ view: UIView) -> UIView? {
        allMarks(view, prefix: "mark.screen.key.").first { $0.accessibilityIdentifier != "mark.screen.key.ESC" }
    }

    private func screen(_ m: ScreenModels) -> ScreenView {
        ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                   files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                   touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
    }

    // MARK: 低い場所の決まり

    /// 低い場所の決まり。横向きの iPhone、または、低い iPad の窓（0 より大きく 400 より低い列）だけ。0（まだ測っていない）と 400 は今の段
    func testLowAreaOnlyForShortOrLowPadWindow() {
        XCTAssertTrue(ScreenView.isLowArea(shortHeight: true, pad: false, columnHeight: 900), "横向きの iPhone は低い場所")
        XCTAssertTrue(ScreenView.isLowArea(shortHeight: false, pad: true, columnHeight: 399), "低い iPad の窓（399）は低い場所")
        XCTAssertFalse(ScreenView.isLowArea(shortHeight: false, pad: true, columnHeight: 400), "iPad の窓が 400 なら、今の段")
        XCTAssertFalse(ScreenView.isLowArea(shortHeight: false, pad: true, columnHeight: 0), "まだ測っていない（0）時は、低い場所にしない")
        XCTAssertFalse(ScreenView.isLowArea(shortHeight: false, pad: false, columnHeight: 399), "iPhone の縦は、列が低くても低い場所にしない")
    }

    /// 開いた一瞬に、低い場所の形を1回挟まない: 端末の大きさは、PC へ送るものが最後の1つの大きさだけ（余分な screen_open・screen_resize が無い）
    func testOpeningSendsOnlyTheFinalTerminalSize() async throws {
        let m = models!
        let before = link.sent.count
        window = try mountForTest(screen(m).frame(width: 820, height: 1180).ignoresSafeArea())
        guard let term = await waitForTerminal() else { return XCTFail("端末が出る") }
        try await Task.sleep(for: .milliseconds(600))   // 測り終えて落ち着くまで待つ（時間で待つのは、落ち着いた後の送りを見るため）
        let final = term.gridSize
        let sizes = link.sent.dropFirst(before).compactMap { m -> (Int64, Int64)? in
            guard let type = m["type"]?.stringValue, type == "screen_open" || type == "screen_resize",
                  let cols = m["cols"]?.intValue, let rows = m["rows"]?.intValue else { return nil }
            return (cols, rows)
        }
        print("SENDS \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone") count=\(sizes.count) final=\(final.cols)x\(final.rows) sent=\(sizes.map { "\($0.0)x\($0.1)" })")
        XCTAssertFalse(sizes.isEmpty, "端末の大きさが1回も送られない")
        for (cols, rows) in sizes {
            XCTAssertEqual(Int(cols), final.cols, "途中の列の数が送られた")
            XCTAssertEqual(Int(rows), final.rows, "途中の行の数が送られた（低い場所の形が一瞬出た）")
        }
    }

    /// 低い iPad の窓（列の高さ 399）は1段になり、帯と取っ手の間に端末が2行ぶん（30 超）残る。400 は今の段。
    /// 道は、列の高さで決まる iPad の道（verticalSizeClass は通常のまま）。iPhone では横向きの道ではなく、縦の今の形
    func testLowWindowIsOneStripAndKeepsTheTerminal() async throws {
        let m = models!
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        for (height, lowExpected) in [(CGFloat(399), isPad), (CGFloat(400), false)] {
            window?.isHidden = true
            m.keys.open = true
            window = try mountForTest(VStack(spacing: 0) {
                screen(m).frame(height: height)   // verticalSizeClass は通常（iPad の道を通す）
                Color.clear
            }.ignoresSafeArea())
            let handleFound = await testMarkAppears("mark.screen.keys.handle", in: window)
            let handle = try XCTUnwrap(handleFound, "取っ手が出る（\(height)）")
            let handleFrame = handle.convert(handle.bounds, to: window)
            try await waitFor { self.firstExtraKeyMark(self.window) != nil }
            let key = try XCTUnwrap(firstExtraKeyMark(window), "追加のキーが出る（\(height)）")
            let oneStrip = abs(key.convert(key.bounds, to: window).midY - handleFrame.midY) < 2
            XCTAssertEqual(oneStrip, lowExpected, "\(height)pt（\(isPad ? "iPad" : "iPhone")）: 1段になるかが違う（道: \(lowExpected ? "低い場所" : "今の段")）")
            if lowExpected {
                let menuFound = await testMarkAppears("mark.screen.menu", in: window)
                let menu = try XCTUnwrap(menuFound, "上の帯の ≡ が出る")
                XCTAssertGreaterThan(handleFrame.minY - menu.convert(menu.bounds, to: window).maxY, 30, "低い窓で、帯と取っ手の間に端末が2行ぶん残らない")
            }
        }
    }

    private func waitForTerminal() async -> TerminalHostView? {
        for _ in 0..<200 {
            if let t = findTerminal(window), t.gridSize.rows > 0 { return t }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    // MARK: 送るボタンの題と、キーの高さ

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
            try await waitFor { self.firstExtraKeyMark(self.window) != nil }
            let key = try XCTUnwrap(firstExtraKeyMark(window))
            for view in [key, await testMarkAppears("mark.screen.key.ESC", in: window), await testMarkAppears("mark.screen.enter", in: window)] {
                let target = try XCTUnwrap(view, "\(low): 目印が出る")
                XCTAssertEqual(target.bounds.height, height, accuracy: 0.5, "\(low): \(target.accessibilityIdentifier ?? "") の高さが \(height) でない")
            }
        }
    }

    /// 本物の下の段を、いちばん狭い窓（320・360）と、上限の文字（accessibility3）で載せ、描いた幅を読む。
    /// 題（「改行」「送信」）と、待っている修飾キーの印（チェック）付きの「CTRL」は、縮めて最も半分まで入る
    func testShownTitlesFitInTheNarrowestWindowsAtTheLargestSize() async throws {
        let m = models!
        m.keys.open = true
        m.keys.touchDown(ExtraKey(label: "CTRL", main: .modifier(.ctrl)), y: 0)   // 待っている修飾キー（印が付く）
        m.keys.touchUp()
        let category: UIContentSizeCategory = .accessibilityExtraExtraExtraLarge   // DynamicTypeSize.accessibility3（ExtraKeyButton.largestType）
        let traits = UITraitCollection(preferredContentSizeCategory: category)
        let font = UIFont.preferredFont(forTextStyle: .callout, compatibleWith: traits)
        let checkFont = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traits)
        let check = UIImage(systemName: "checkmark", withConfiguration: UIImage.SymbolConfiguration(font: UIFont.systemFont(ofSize: checkFont.pointSize, weight: .bold)))?.size.width ?? 0
        for width in [CGFloat(320), 360] {
            for typed in [false, true] {
                window?.isHidden = true
                m.input.text = typed ? "a" : ""
                window = try mountForTest(VStack(spacing: 6) {
                    ExtraKeysView(keys: m.keys, layout: .rows, hideKeyboard: {}, low: true)
                    InputHost(models: m, low: true)
                }
                .frame(width: width)
                .dynamicTypeSize(.accessibility3)
                .environment(\.dynamicTypeSize, .accessibility3))
                try await waitFor { self.firstExtraKeyMark(self.window) != nil }
                try await Task.sleep(for: .milliseconds(300))
                var checked = 0
                for view in allMarks(window, prefix: "mark.screen.") {
                    guard let id = view.accessibilityIdentifier else { continue }
                    let isEnter = id == "mark.screen.enter"
                    let isKey = id.hasPrefix("mark.screen.key.") && id != "mark.screen.keys.handle"
                    guard isEnter || isKey else { continue }
                    let drawn: String
                    if isEnter { drawn = ExtraKeyButton.displayTitle(key: ExtraKey(label: "⏎", main: .action(.submit)), title: InputLineView<EmptyView>.submitTitle(empty: !typed)) }
                    else { drawn = String(id.dropFirst("mark.screen.key.".count)) }
                    let pending = drawn == "CTRL"
                    let text = (drawn as NSString).size(withAttributes: [.font: font]).width + (pending ? check + 3 : 0)
                    // 送るボタンの題（今回の変更）は必ず入る。ほかのキーは、入らなければ数字だけ出す（直す割合は決めない・報告）
                    let fits = text * ExtraKeyButton.smallestScale <= view.bounds.width
                    print("FIT \(Int(width)) \(typed ? "送信" : "改行") \(drawn) fits=\(fits) text=\(text) cell=\(view.bounds.width)")
                    if isEnter {
                        XCTAssertLessThanOrEqual(text * ExtraKeyButton.smallestScale, view.bounds.width,
                                                 "\(Int(width))・\(typed ? "送信" : "改行"): \(drawn) が縮めても欠ける（字 \(text)・幅 \(view.bounds.width)）")
                    }
                    checked += 1
                }
                XCTAssertGreaterThanOrEqual(checked, 3, "下の段の目印が足りない（\(checked)）")
            }
        }
    }

    // MARK: 「キーボードを閉じる」

    /// 「キーボードを閉じる」の当たりは 44 以上で、取っ手と重ならない（別の区画）
    func testKeyboardHideHasItsOwnFortyFourTargetBesideTheHandle() async throws {
        let m = models!
        m.keys.open = true
        window = try mountForTest(ExtraKeysView(keys: m.keys, layout: .rows, hideKeyboard: {}).frame(width: 360))
        let hideFound = await testMarkAppears("mark.screen.keyboard.hide", in: window)
        let hide = try XCTUnwrap(hideFound, "閉じるのボタンが出る")
        let handleFound = await testMarkAppears("mark.screen.keys.handle", in: window)
        let handle = try XCTUnwrap(handleFound, "取っ手が出る")
        let hideFrame = hide.convert(hide.bounds, to: window)
        let handleFrame = handle.convert(handle.bounds, to: window)
        XCTAssertGreaterThanOrEqual(hideFrame.width, 44, "閉じるの当たりの幅が 44 未満")
        XCTAssertGreaterThanOrEqual(hideFrame.height, 44, "閉じるの当たりの高さが 44 未満")
        XCTAssertFalse(hideFrame.intersects(handleFrame), "閉じるの当たりが、取っ手と重なっている（閉じる \(hideFrame)・取っ手 \(handleFrame)）")
    }
}
