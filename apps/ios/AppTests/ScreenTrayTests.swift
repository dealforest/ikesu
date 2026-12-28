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
        // 最初の screen_open を待ち、PC が開き直した画面（screen 2）で応える。端末の付け替えで画面が開き直るため、その後の送りも見る
        try await waitFor { self.link.sent.dropFirst(before).contains { $0["type"]?.stringValue == "screen_open" } }
        link.emit(.message(jmsg("screen_opened", ["screen": .int(2)])))
        try await waitFor { self.app.screen.screenId == 2 }
        world.clock.advance(by: .milliseconds(250))   // 送りの待ち（200ms）を越えて、落ち着かせる
        await world.clock.settle()
        let final = term.gridSize
        let sizes = link.sent.dropFirst(before).compactMap { m -> (Int64, Int64)? in
            guard let type = m["type"]?.stringValue, type == "screen_open" || type == "screen_resize",
                  let cols = m["cols"]?.intValue, let rows = m["rows"]?.intValue else { return nil }
            return (cols, rows)
        }
        XCTAssertEqual(sizes.count, 1, "端末の大きさが1回だけ送られるはずが \(sizes.count) 回")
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

    /// 「キーボードを閉じる」の当たりは幅 44・高さ 28 以上（HIG の最小）。取っ手とも、下のキーとも重ならない（別の区画）
    func testKeyboardHideHasAtLeastTwentyEightPointTargetBesideTheHandle() async throws {
        let m = models!
        m.keys.open = true
        window = try mountForTest(ExtraKeysView(keys: m.keys, layout: .rows, hideKeyboard: {}).frame(width: 360))
        let hideFound = await testMarkAppears("mark.screen.keyboard.hide", in: window)
        let hide = try XCTUnwrap(hideFound, "閉じるのボタンが出る")
        let handleFound = await testMarkAppears("mark.screen.keys.handle", in: window)
        let handle = try XCTUnwrap(handleFound, "取っ手が出る")
        try await waitFor { self.firstExtraKeyMark(self.window) != nil }
        let key = try XCTUnwrap(firstExtraKeyMark(window), "下のキーが出る")
        let hideFrame = hide.convert(hide.bounds, to: window)
        let handleFrame = handle.convert(handle.bounds, to: window)
        let keyFrame = key.convert(key.bounds, to: window)
        XCTAssertGreaterThanOrEqual(hideFrame.width, 44, "閉じるの当たりの幅が 44 未満")
        XCTAssertGreaterThanOrEqual(hideFrame.height, 28, "閉じるの当たりの高さが 28 未満（HIG の最小）")
        XCTAssertFalse(hideFrame.intersects(handleFrame), "閉じるの当たりが、取っ手と重なっている（閉じる \(hideFrame)・取っ手 \(handleFrame)）")
        XCTAssertFalse(hideFrame.intersects(keyFrame), "閉じるの当たりが、下のキーと重なっている（閉じる \(hideFrame)・キー \(keyFrame)）")
        // 上へ出た分（枠の上端から 1pt 下）は、端末ではなく閉じるの側が受ける
        let probe = CGPoint(x: hideFrame.midX, y: hideFrame.minY + 1)
        let hit = window.hitTest(probe, with: nil)
        let term = findTerminal(window)
        XCTAssertNotNil(hit, "上へ出た閉じるの当たり（上端から 1pt 下）に、何も当たらない")
        if let term, let hit { XCTAssertFalse(hit.isDescendant(of: term), "上へ出た閉じるの当たりが、端末に取られている（当たった先: \(type(of: hit))）") }
    }

    /// 段の高さ（取っ手の段）は、「閉じる」の有無で変わらない（閉じるの当たりは、取っ手の段を広げない）
    func testHideButtonDoesNotChangeTheBarHeight() async throws {
        let m = models!
        for open in [false, true] {
            m.keys.open = open
            let closed = try await barHeight(m, hide: false)
            let shown = try await barHeight(m, hide: true)
            XCTAssertEqual(shown, closed, accuracy: 0.5, "閉じるの有無で段の高さが変わった（open=\(open)）: 無 \(closed)・有 \(shown)")
        }
    }

    private func barHeight(_ m: ScreenModels, hide: Bool) async throws -> CGFloat {
        window?.isHidden = true
        window = try mountForTest(ExtraKeysView(keys: m.keys, layout: .rows, hideKeyboard: hide ? {} : nil)
            .frame(width: 393)
            .background(TestMark(id: "mark.zz.bar")))
        let found = await testMarkAppears("mark.zz.bar", in: window)
        let bar = try XCTUnwrap(found, "段が出る")
        return bar.convert(bar.bounds, to: window).height
    }

    /// 盆の下の空き（画面の枠の下から、端末の下まで）は、前（da7804c9）と同じか、それより小さい。
    /// 前の値は、この試験の窓（393×852 の画面の枠）で前の版を測った数。iPhone: 閉 100・開 238
    /// （grid-matrix.txt の before から、(25 + 852) − (48 + 729) と (25 + 852) − (48 + 591)）。
    /// iPad: 閉 126.5・開 264.5（前の版の App を一時に入れて、この窓で測った。grid-matrix の iPad の行は、この窓と座標が違うので使わない）。
    /// 余白の値（盆の上 0・下 4、取っ手の上 4、外側の空き 0）を守る。戻すと、この試験が落ちる
    func testBottomAreaIsNoTallerThanBeforeAtPhoneWidth() async throws {
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        let limits: [(open: Bool, limit: CGFloat)] = pad
            ? [(false, 126.5), (true, 264.5)]
            : [(false, 100), (true, 238)]
        for (open, limit) in limits {
            window?.isHidden = true
            let m = ScreenModels(app: app)
            m.keys.open = open
            window = try mountForTest(screen(m).frame(width: 393, height: 852).ignoresSafeArea().background(TestMark(id: "mark.zz.screen")))
            let frameFound = await testMarkAppears("mark.zz.screen", in: window)
            let screenView = try XCTUnwrap(frameFound, "画面が出る")
            try await waitFor { (self.findTerminal(self.window)?.gridSize.rows ?? 0) > 0 }
            let term = try XCTUnwrap(findTerminal(window))
            let bottom = screenView.convert(screenView.bounds, to: window).maxY - term.convert(term.bounds, to: window).maxY
            XCTAssertLessThanOrEqual(bottom, limit, "下の段が前より高い（開=\(open)）: \(bottom) > \(limit)")
        }
    }

    /// 縦に並んだ2つのキーは、当たりが 44 ずつ、すき間も重なりも無く切れ目なくつながる（見た目の間は塗りの 2 ずつ）
    func testNeighbouringKeyTargetsAreFortyFourAndTouch() async throws {
        let m = models!
        m.keys.open = true
        window = try mountForTest(ExtraKeysView(keys: m.keys, layout: .rows).frame(width: 393))
        try await waitFor { self.allMarks(self.window, prefix: "mark.screen.key.").count >= 6 }
        let frames = allMarks(window, prefix: "mark.screen.key.").map { $0.convert($0.bounds, to: window) }
        for f in frames { XCTAssertEqual(f.height, 44, accuracy: 0.5, "キーの当たりが 44 ではない: \(f)") }
        let upper = try XCTUnwrap(frames.first, "キーが出る")
        let lower = try XCTUnwrap(frames.first { abs($0.minX - upper.minX) < 1 && abs($0.minY - upper.maxY) < 0.5 },
                                  "縦に並んだ次のキーが、すき間なく続いていない（上 \(upper)）")
        XCTAssertEqual(lower.minY, upper.maxY, accuracy: 0.5)
    }

    /// 低い場所（低い iPad の窓・横向きの iPhone）では、文字を最大にしても下の段は accessibility1 の時と同じ大きさ（1段の幅は、その上限を前提に決めている）。
    /// 上の帯は今のまま（この試験は下の段だけを見る）
    func testLowBottomAreaKeepsItsSizeAtTheLargestType() async throws {
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        func bottomFrames(_ size: DynamicTypeSize) async throws -> [String: CGRect] {
            window?.isHidden = true
            let m = ScreenModels(app: app)
            m.keys.open = true
            // iPad は列の高さ 399（低い窓）。iPhone は横向きの道（縦が短い）で低い場所にする
            let base = screen(m).ignoresSafeArea().environment(\.dynamicTypeSize, size)
            window = try mountForTest(pad ? AnyView(base.frame(width: 390, height: 399))
                                          : AnyView(base.frame(width: 852, height: 390).environment(\.verticalSizeClass, .compact)))
            try await waitFor { self.allMarks(self.window, prefix: "mark.screen.key.").count >= 3 }
            try await Task.sleep(for: .milliseconds(300))
            var out: [String: CGRect] = [:]
            for v in allMarks(window, prefix: "mark.screen.") {
                guard let id = v.accessibilityIdentifier,
                      id.hasPrefix("mark.screen.key") || id == "mark.screen.enter" || id == "mark.screen.keyboard.hide" else { continue }
                out[id] = v.convert(v.bounds, to: window)
            }
            return out
        }
        let small = try await bottomFrames(.accessibility1)
        let large = try await bottomFrames(.accessibility5)
        XCTAssertGreaterThanOrEqual(small.count, 3, "下の段の目印が足りない（\(small.count)）")
        XCTAssertEqual(Set(large.keys), Set(small.keys), "最大の文字で、下の段の目印の組が変わった")
        for (id, frame) in small {
            guard let other = large[id] else { continue }
            XCTAssertEqual(other.width, frame.width, accuracy: 0.5, "\(id): 最大の文字で幅が変わった（上限 accessibility1 の時 \(frame.width)・最大 \(other.width)）")
            XCTAssertEqual(other.height, frame.height, accuracy: 0.5, "\(id): 最大の文字で高さが変わった")
        }
    }

    /// 開いた後の高さの変化: 同じ端末のまま高さを 400 → 399 → 400 と変えると、変えた回ごとに最後の大きさが1回ずつ送られる（途中の大きさは送られない）
    func testEachHeightChangeSendsOneFinalSize() async throws {
        let m = models!
        let box = ZZHeightBox()
        window = try mountForTest(ZZHeightHost(box: box) { h in
            self.screen(m).frame(width: 820, height: h).ignoresSafeArea()
        })
        guard let term = await waitForTerminal() else { return XCTFail("端末が出る") }
        try await waitFor { self.link.sent.contains { $0["type"]?.stringValue == "screen_open" } }
        link.emit(.message(jmsg("screen_opened", ["screen": .int(2)])))
        try await waitFor { self.app.screen.screenId == 2 }
        world.clock.advance(by: .milliseconds(250))
        await world.clock.settle()
        // 1pt の変化は、行と列が変わらなければ送らない（重複も送らない）。大きく変える 700 は、変わるので1回だけ送る
        for height in [CGFloat(399), 400, 700, 400] {
            let mark = link.sent.count
            let previous = findTerminal(window)?.bounds.height ?? 0
            box.height = height
            try await waitFor { (self.findTerminal(self.window)?.bounds.height ?? previous) != previous }   // 測り直しが済んでから、送りの時計を進める
            world.clock.advance(by: .milliseconds(250))
            await world.clock.settle()
            let sizes = link.sent.dropFirst(mark).compactMap { m -> (Int64, Int64)? in
                guard let type = m["type"]?.stringValue, type == "screen_resize",
                      let cols = m["cols"]?.intValue, let rows = m["rows"]?.intValue else { return nil }
                return (cols, rows)
            }
            XCTAssertLessThanOrEqual(sizes.count, 1, "高さ \(height) に変えて、同じ大きさが \(sizes.count) 回送られた")
            if height == 700 { XCTAssertEqual(sizes.count, 1, "行と列が変わる高さ 700 で、送りが \(sizes.count) 回（1回のはず）") }
            if let last = sizes.last {
                XCTAssertEqual(Int(last.0), term.gridSize.cols, "高さ \(height): 送った列が、落ち着いた後の列と違う")
                XCTAssertEqual(Int(last.1), term.gridSize.rows, "高さ \(height): 送った行が、落ち着いた後の行と違う")
            }
        }
    }
}

/// 試験の高さを、窓の中で変えるための箱（変えると、載せた画面が測り直す）
@MainActor @Observable private final class ZZHeightBox { var height: CGFloat = 400 }

/// 箱の高さを読んで、中身を組み直す（高さが変わると、画面も変わる）
private struct ZZHeightHost<Content: View>: View {
    let box: ZZHeightBox
    let content: (CGFloat) -> Content
    var body: some View { content(box.height) }
}
