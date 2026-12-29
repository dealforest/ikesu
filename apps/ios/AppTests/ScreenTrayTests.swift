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
        let stacked: Bool
        @FocusState private var focus: Bool
        var body: some View {
            InputLineView(input: models.input, keys: models.keys, placeholder: "入力", enabled: true, stacked: stacked, low: low, focus: $focus) {
                VoiceButton(voice: models.voice, owner: .screen(source: ""), canStart: true, start: {}, showsMessage: false)
                    .accessibilityIdentifier("screen.voice")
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
                InputHost(models: m, low: low, stacked: false)
            })
            try await waitFor { self.firstExtraKeyMark(self.window) != nil }
            let key = try XCTUnwrap(firstExtraKeyMark(window))
            for view in [key, await testMarkAppears("mark.screen.key.ESC", in: window), await testMarkAppears("mark.screen.enter", in: window)] {
                let target = try XCTUnwrap(view, "\(low): 目印が出る")
                XCTAssertEqual(target.bounds.height, height, accuracy: 0.5, "\(low): \(target.accessibilityIdentifier ?? "") の高さが \(height) でない")
            }
        }
    }

    /// 本物の下の段を、実際に出る組（KeyLayout.resolve が、本物の幅と文字の大きさで選ぶ並び）で載せ、描いた幅を読む。
    /// 低い場所は文字が accessibility1 まで、段は accessibility3 まで（ScreenView の上限）。送るボタン（⏎）と CTRL は、最も縮めて（0.5）入る
    func testShownTitlesFitInTheLayoutsThatShowAtTheSizesTheyCanShow() async throws {
        let m = models!
        m.keys.open = true
        m.keys.touchDown(ExtraKey(label: "CTRL", main: .modifier(.ctrl)), y: 0)   // 待っている修飾キー（印が付く）
        m.keys.touchUp()
        // 低い場所（文字は accessibility1 まで）と、段の表示（文字は accessibility3 まで）
        let cases: [(low: Bool, category: UIContentSizeCategory, dynamic: DynamicTypeSize, width: CGFloat)] = [
            (true, .accessibilityMedium, .accessibility1, 320), (true, .accessibilityMedium, .accessibility1, 360),
            (false, .accessibilityExtraLarge, .accessibility3, 320), (false, .accessibilityExtraLarge, .accessibility3, 360),
            (false, .accessibilityExtraLarge, .accessibility3, 393),
        ]
        func mark(_ id: String) -> UIView? { allMarks(window, prefix: id).first { $0.accessibilityIdentifier == id } }
        var checkedCtrl = false
        for c in cases {
            for typed in [false, true] {
                window?.isHidden = true
                m.input.text = typed ? "a" : ""
                let traits = UITraitCollection(preferredContentSizeCategory: c.category)
                let labelWidth = UIFontMetrics(forTextStyle: .callout).scaledValue(for: 44, compatibleWith: traits)
                let layout = KeyLayout.resolve(compactHeight: c.low, width: c.width, labelWidth: labelWidth)
                // 組は1つずつ出る。どの組も見る（CTRL のある組では、CTRL も見る）
                for page in layout.pages.indices {
                    window?.isHidden = true
                    window = try mountForTest(VStack(spacing: 6) {
                        ExtraKeysView(keys: m.keys, layout: layout, hideKeyboard: {}, low: c.low, initialPage: page)
                        InputHost(models: m, low: c.low, stacked: layout == .grid)
                    }
                    .frame(width: c.width)
                    .dynamicTypeSize(c.dynamic)
                    .environment(\.dynamicTypeSize, c.dynamic))
                    try await waitFor { mark("mark.screen.enter") != nil }
                    let enterView = try XCTUnwrap(mark("mark.screen.enter"), "\(layout)・\(Int(c.width)): 送るボタンが出ない")
                    let font = UIFont.preferredFont(forTextStyle: .callout, compatibleWith: traits)
                    let enterTitle = ExtraKeyButton.displayTitle(key: ExtraKey(label: "⏎", main: .action(.submit)), title: InputLineView<EmptyView>.submitTitle(empty: !typed))
                    let enterText = (enterTitle as NSString).size(withAttributes: [.font: font]).width
                    // この組で縮めてよい割合（細い組だけ 0.35。ほかは 0.5）。送るボタンは、細い組でも本番の 0.5 で見る（厳しい方）
                    let scale = layout == .narrowStrip ? ExtraKeyButton.smallestNarrowScale : ExtraKeyButton.smallestScale
                    let tag = "\(layout)・組\(page)・\(Int(c.width))・\(c.low ? "低い" : "段")・\(typed ? "送信" : "改行")"
                    // キーの名前が、本番と同じ割合で縮む（渡し忘れを見る）
                    let labelMark = try XCTUnwrap(allMarks(window, prefix: "mark.keylabel.").first, "\(tag): キーの名前の目印が無い")
                    XCTAssertEqual(labelMark.accessibilityLabel, "\(scale)", "\(tag): キーの名前を縮める割合が本番と違う（本番は \(scale)）")
                    XCTAssertLessThanOrEqual(enterText * ExtraKeyButton.smallestScale, enterView.bounds.width,
                                             "\(tag): \(enterTitle) が縮めても欠ける（字 \(enterText)・幅 \(enterView.bounds.width)）")
                    // 縮めた文字が読める大きさ（9pt 以上）。割合だけ下げて読めない大きさにすることを防ぐ
                    let drawnPoints = font.pointSize * scale
                    XCTAssertGreaterThanOrEqual(drawnPoints, 9, "\(tag): 縮めた文字が \(drawnPoints)pt で、読めない")
                    // CTRL を載せる組では、必ず CTRL の目印があり、入ること
                    if layout.pages[page].modifiers.contains(.ctrl) {
                        let ctrlView = try XCTUnwrap(mark("mark.screen.key.CTRL"), "\(tag): CTRL を載せる組なのに、CTRL の目印が無い")
                        let ctrlText = ("CTRL" as NSString).size(withAttributes: [.font: font]).width
                        XCTAssertLessThanOrEqual(ctrlText * scale, ctrlView.bounds.width,
                                                 "\(tag): CTRL が縮めても欠ける（字 \(ctrlText)・幅 \(ctrlView.bounds.width)）")
                        XCTAssertGreaterThanOrEqual(font.pointSize * scale, 9, "\(tag): CTRL の文字が読めない大きさ")
                        checkedCtrl = true
                    }
                }
            }
        }
        XCTAssertTrue(checkedCtrl, "CTRL のある組を1つも見なかった")
    }

    /// 待っている CTRL は、文字の幅を変えない（印は文字の下の線で、文字と並ばない）。印は待っている時だけ出て、キーの中に収まる
    func testPendingCtrlKeepsItsTextWidthAndItsMarkStaysOnTheKey() async throws {
        let m = models!
        m.keys.open = true
        window = try mountForTest(ExtraKeysView(keys: m.keys, layout: .rows).frame(width: 393))
        func mark(_ id: String) -> UIView? { allMarks(window, prefix: id).first { $0.accessibilityIdentifier == id } }
        try await waitFor { mark("mark.keylabel.CTRL") != nil }
        let idleText = try XCTUnwrap(mark("mark.keylabel.CTRL")).bounds.width
        XCTAssertNil(mark("mark.screen.key.pending.CTRL"), "待っていないのに、印が出ている")
        m.keys.touchDown(ExtraKey(label: "CTRL", main: .modifier(.ctrl)), y: 0)
        m.keys.touchUp()
        try await waitFor { mark("mark.screen.key.pending.CTRL") != nil }
        let pendingText = try XCTUnwrap(mark("mark.keylabel.CTRL")).bounds.width
        XCTAssertEqual(pendingText, idleText, accuracy: 0.5, "待っている時に、CTRL の文字の幅が変わった（印が文字と並んでいる）")
        let key = try XCTUnwrap(mark("mark.screen.key.CTRL")).convert(mark("mark.screen.key.CTRL")!.bounds, to: window)
        let bar = try XCTUnwrap(mark("mark.screen.key.pending.CTRL")).convert(mark("mark.screen.key.pending.CTRL")!.bounds, to: window)
        XCTAssertTrue(key.contains(bar), "印が、キーの外へ出ている（キー \(key)・印 \(bar)）")
        XCTAssertLessThanOrEqual(bar.height, 4, "印が太すぎる（高さ \(bar.height)）")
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
        XCTAssertGreaterThanOrEqual(hideFrame.width, leastTouch, "閉じるの当たりの幅が 44 未満")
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

    /// 上の試験（393 の幅）は狭い幅なので、送り先の1行は出ない。広い幅の iPad の本当の大きさで、1行を出した時の下の段の高さと端末の行の数を見る。
    /// 値は、同じ窓で1行を出さない版を一時に測った数（閉 126.5・開 260.5。行は 縦 62・54、横 40・31）。1行は重ねるだけなので、同じになる。
    /// 壊し方: 1行を足す形に戻すと、下の段が高くなり、この試験が落ちる
    func testKeyTargetLineKeepsTheBottomAreaAndRowsOnIPadSizes() async throws {
        // iPhone で、同じ窓の大きさを試すと、下の段の高さは 74（iPad の値は 126.5）。下の段の作りが機種で違うため、iPad の値だけを見る
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "値は iPad の画面で測ったもの（iPhone は値が違う）")
        let cases: [(w: CGFloat, h: CGFloat, open: Bool, gap: CGFloat, rows: Int)] = [
            (820, 1180, false, 126.5, 62), (820, 1180, true, 260.5, 54),
            (1180, 820, false, 126.5, 40), (1180, 820, true, 260.5, 31)]
        for c in cases {
            window?.isHidden = true
            let m = ScreenModels(app: app)
            m.keys.open = c.open
            let box = WidthBox()
            box.width = .regular
            window = try mountForTest(WidthHost(box: box, content: screen(m).frame(width: c.w, height: c.h).ignoresSafeArea()
                .background(TestMark(id: "mark.zz.screen"))))
            let screenFound = await testMarkAppears("mark.zz.screen", in: window)
            let screenView = try XCTUnwrap(screenFound, "画面が出る")
            try await waitFor { (self.findTerminal(self.window)?.gridSize.rows ?? 0) > 0 }
            let term = try XCTUnwrap(findTerminal(window))
            let targetFound = await testMarkAppears("mark.screen.keyTarget", in: window)
            _ = try XCTUnwrap(targetFound, "送り先の1行が出る（この試験は1行を出した形を見る）")
            let gap = screenView.convert(screenView.bounds, to: window).maxY - term.convert(term.bounds, to: window).maxY
            XCTAssertEqual(gap, c.gap, accuracy: 0.5, "下の段の高さ（\(c.w)×\(c.h)・開=\(c.open)）")
            XCTAssertEqual(term.gridSize.rows, c.rows, "端末の行の数（\(c.w)×\(c.h)・開=\(c.open)）")
        }
    }

    // MARK: 送り先の1行（U13 の b）

    /// 最大の文字（accessibility5）で、PC 名が 40 字でも、送り先の1行は窓の中に収まり、1行に収まる（高さが 70 より低い）
    func testKeyTargetStaysInsideTheWindowAtTheLargestTypeWithALongName() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        link = try await addOperableWithScreen(app, w, "a", terminal: FakeTerminal(w.rec), name: String(repeating: "あ", count: 40))
        let m = ScreenModels(app: app)
        models = m
        let box = WidthBox()
        box.width = .regular
        window?.isHidden = true
        window = try mountForTest(WidthHost(box: box, content: screen(m).frame(width: 393, height: 852).ignoresSafeArea()
            .background(TestMark(id: "mark.zz.screen"))), category: .accessibilityExtraExtraExtraLarge)
        let screenMark = await testMarkAppears("mark.zz.screen", in: window)
        _ = try XCTUnwrap(screenMark, "画面が出る")
        // 画面が出ると、端末は開き直す（PC の応答待ち）。応答（screen_opened・画面 2）を返して、送り先が決まってから測る
        try await waitFor { self.app.screen.isOpening(source: "a") }
        link.emit(.message(jmsg("screen_opened", ["screen": .int(2)])))
        let name = String(repeating: "あ", count: 40)
        let said = await keyTargetText { $0 == "外付けキーの送り先は " + name }
        XCTAssertNotNil(said, "（前提）送り先の文が、40 字の PC 名の全部で出る（「オフ」のままでは測らない）")
        let seenVisible = await testTextAppears("mark.screen.keyTarget", equal: "外付けキー → " + name, in: window)
        XCTAssertTrue(seenVisible, "見えている文（目印）が「外付けキー → 40 字の PC 名」")
        let targetFound = await testMarkAppears("mark.screen.keyTarget", in: window)
        let target = try XCTUnwrap(targetFound, "送り先の1行が出る")
        let frame = target.convert(target.bounds, to: window)
        XCTAssertGreaterThanOrEqual(frame.minX, 0, "左の端から出ない")
        XCTAssertLessThanOrEqual(frame.maxX, window.bounds.width, "右の端から出ない")
        XCTAssertLessThanOrEqual(frame.maxY, window.bounds.height, "下の端から出ない")
        XCTAssertLessThan(frame.height, 70, "1行に収まる（折れると高さが2行ぶんになる）: \(frame.height)")
        // 取っ手の行の中に収まり、中央の「キー」の文字（幅 40 ほど）に重ならない
        let handleFound = await testMarkAppears("mark.screen.keys.handle", in: window)
        let handle = try XCTUnwrap(handleFound, "取っ手（キー）が出る")
        let handleFrame = handle.convert(handle.bounds, to: window)
        XCTAssertLessThan(frame.maxX, handleFrame.midX - 20, "中央の「キー」の文字に重ならない")
        XCTAssertLessThanOrEqual(frame.maxY, handleFrame.maxY, "取っ手の行の中に収まる")
    }

    /// 段を閉じて、修飾キーを4つ待たせた時も、送り先の1行（送る文・PC 名は 40 字）は取っ手の文字（「CTRL ALT ⌘ ⇧」）と重ならない。
    /// 標準・最大の文字 × 「キーボードを閉じる」あり・なし。文が送る文になってから、枠が落ち着いてから測る（Astra 2）
    /// 壊し方: 1行の幅の上限（取っ手の文字の手前）を外す、または 40% だけに戻すと、長い文字の時に重なり、この試験が落ちる
    func testKeyTargetStaysBeforeTheHandleLabelWhenFourModifiersWait() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        link = try await addOperableWithScreen(app, w, "a", terminal: FakeTerminal(w.rec), name: String(repeating: "あ", count: 40))
        let m = ScreenModels(app: app)
        models = m
        m.keys.open = false
        for key in [ExtraKey(label: "CTRL", main: .modifier(.ctrl)), ExtraKey(label: "ALT", main: .modifier(.alt)),
                    ExtraKey(label: "⌘", main: .modifier(.meta)), ExtraKey(label: "⇧", main: .modifier(.shift))] {
            m.keys.touchDown(key, y: 0)
            m.keys.touchUp()
        }
        let sending = "外付けキーの送り先は " + String(repeating: "あ", count: 40)
        for large in [false, true] {
            for showHide in [false, true] {
                let box = WidthBox()
                box.width = .regular
                window?.isHidden = true
                window = try mountForTest(WidthHost(box: box, content: screen(m).frame(width: 820, height: 1180).ignoresSafeArea()
                    .background(TestMark(id: "mark.zz.screen"))), category: large ? .accessibilityExtraExtraExtraLarge : nil)
                window.makeKey()
                let screenMark = await testMarkAppears("mark.zz.screen", in: window)
                _ = try XCTUnwrap(screenMark, "画面が出る")
                // 出し直す（最初・文字の大きさを変えた時）は、端末が開き直すので、応答（screen_opened・画面 2）を返す。出し直さない時は何もしない
                for _ in 0..<20 where !app.screen.isOpening(source: "a") { await settle() }
                if app.screen.isOpening(source: "a") {
                    link.emit(.message(jmsg("screen_opened", ["screen": .int(2)])))
                }
                // 「キーボードを閉じる」が出るのは、入力欄にカーソルがある時だけ。その時は、端末を選んでいない（文は「オフ」）。
                // 閉じるボタンが無い時は、端末を選んで送る文にする。2つの場合を、それぞれの文で測る
                if showHide {
                    try await waitFor { self.findTextField(self.window) != nil }
                    let field = try XCTUnwrap(findTextField(window), "入力欄がある")
                    XCTAssertTrue(field.becomeFirstResponder(), "（前提）入力欄にカーソルが入る")
                    try await waitFor { field.isFirstResponder }
                    let hideShown = await testMarkAppears("mark.screen.keyboard.hide", in: window)
                    XCTAssertNotNil(hideShown, "（前提）「キーボードを閉じる」が出ている")
                } else {
                    try await waitFor { self.hardwareController() != nil }
                    hardwareController()?.takeKeys()
                }
                let where_ = "（大きな文字 \(large)・閉じるボタン \(showHide)）"
                let expected = showHide ? "端末への直接入力はオフ" : sending
                let said = await keyTargetText { $0 == expected }
                let shownElement = await testElementAppears("screen.keyTarget", in: window, seconds: 1)
                let shownText = shownElement?.accessibilityLabel ?? "（出ていない）"
                let gate = "操作=\(m.screen.screenOperable) 表示=\(app.screen.displayable) 対象=\(app.screen.currentTarget() != nil) 受付=\(app.screen.acceptsUserInput) 端末を選んだ=\(m.input.terminalChosen) 重ね=\(app.overlayHost) 欄=\(hardwareController()?.isFirstResponder == true)"
                let state = "今の文は「" + shownText + "」・窓の幅 \(Int(window.bounds.width))・高さ \(Int(window.bounds.height))・" + gate
                XCTAssertNotNil(said, "送り先の文が「\(expected)」" + where_ + "：" + state)
                let targetFound = await testMarkAppears("mark.screen.keyTarget", in: window)
                let target = try XCTUnwrap(targetFound, "送り先の1行が出る" + where_)
                let labelFound = await testMarkAppears("mark.screen.keys.handleLabel", in: window)
                let label = try XCTUnwrap(labelFound, "取っ手の文字が出る" + where_)
                // 枠が落ち着くまで（同じ枠が2回続くまで。上限 50 回）
                var previous: [CGRect] = []
                var stableCount = 0
                for _ in 0..<50 {
                    let now = [target.convert(target.bounds, to: window), label.convert(label.bounds, to: window)]
                    stableCount = now == previous ? stableCount + 1 : 0
                    previous = now
                    if stableCount >= 2 { break }
                    await settle()
                }
                let targetFrame = previous[0]
                let labelFrame = previous[1]
                XCTAssertGreaterThanOrEqual(stableCount, 2, "枠が落ち着かない（2回続けて同じにならない）" + where_)
                XCTAssertGreaterThan(labelFrame.width, 0, "取っ手の文字の枠が空" + where_)
                XCTAssertEqual(m.keys.pendingMods, [.ctrl, .alt, .meta, .shift], "4つの修飾キーが待っている" + where_)
                let visible = showHide ? "端末への直接入力はオフ" : "外付けキー → " + String(repeating: "あ", count: 40)
                let seenVisible = await testTextAppears("mark.screen.keyTarget", equal: visible, in: window)
                XCTAssertTrue(seenVisible, "見えている文（目印）が「\(visible)」" + where_)
                XCTAssertGreaterThan(targetFrame.width, 0, "送り先の1行の幅が 0（出ていない）" + where_)
                XCTAssertFalse(targetFrame.intersects(labelFrame), "送り先の1行が、取っ手の文字と重なった" + where_ + "：送り先 \(targetFrame)・文字 \(labelFrame)")
            }
        }
    }

    /// 送り先の1行は、低い場所（横向きの iPhone。低い iPad の窓＝列が 400 より低い）では出ない（出すと、低い場所の段の高さが増える）
    func testKeyTargetIsNotShownInALowArea() async throws {
        let m = models!
        // iPhone は横向き（縦が compact）。iPad は、列が 400 より低くなる窓（縦が 360 の列）
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        window?.isHidden = true
        window = try mountForTest(screen(m).frame(width: pad ? 1000 : 874, height: pad ? 360 : 402).ignoresSafeArea().background(TestMark(id: "mark.zz.screen")))
        let shown = await testMarkAppears("mark.zz.screen", in: window)
        _ = try XCTUnwrap(shown, "画面が出る")
        let found = await testElementAppears("screen.keyTarget", in: window, seconds: 2)
        XCTAssertNil(found, "低い場所では出ない")
    }

    /// 送り先の1行の文が替わっても（送る → 設定を出す → 戻す）、本物の端末の行と列は同じで、PC へ大きさの知らせも増えない。
    /// 壊し方: 1行を足す形に戻すと、行の数が変わって、この試験が落ちる
    func testKeyTargetTextChangesKeepTheTerminalSize() async throws {
        let m = models!
        m.input.terminalChosenByUser()
        let box = WidthBox()
        box.width = .regular
        window = try mountForTest(WidthHost(box: box, content: screen(m).frame(width: 820, height: 1180).ignoresSafeArea()))
        guard let term = await waitForTerminal() else { return XCTFail("端末が出る") }
        try await waitFor { self.link.sent.contains { $0["type"]?.stringValue == "screen_open" } }
        link.emit(.message(jmsg("screen_opened", ["screen": .int(2)])))
        try await waitFor { self.app.screen.screenId == 2 }
        world.clock.advance(by: .seconds(1))
        await world.clock.settle()
        let size = term.gridSize
        let resizes = resizeCount()
        let sending = await keyTargetText { $0.hasPrefix("外付けキーの送り先は ") }
        XCTAssertNotNil(sending, "（前提）送る文が出ている")

        app.openSettings()
        let stopped = await keyTargetText { $0 == "端末への直接入力はオフ" }
        XCTAssertNotNil(stopped, "（前提）設定を出している間は、送らない文")
        world.clock.advance(by: .seconds(1))
        await world.clock.settle()
        XCTAssertEqual(term.gridSize.rows, size.rows, "送らない文に替わって、端末の行の数が変わった")
        XCTAssertEqual(term.gridSize.cols, size.cols, "送らない文に替わって、端末の列の数が変わった")
        XCTAssertEqual(resizeCount(), resizes, "送らない文に替わって、PC へ screen_resize が増えた")

        app.closeSettings()
        let back = await keyTargetText { $0.hasPrefix("外付けキーの送り先は ") }
        XCTAssertNotNil(back, "（前提）設定を閉じたら、送る文に戻る")
        world.clock.advance(by: .seconds(1))
        await world.clock.settle()
        XCTAssertEqual(term.gridSize.rows, size.rows, "送る文に戻って、端末の行の数が変わった")
        XCTAssertEqual(term.gridSize.cols, size.cols, "送る文に戻って、端末の列の数が変わった")
        XCTAssertEqual(resizeCount(), resizes, "送る文に戻って、PC へ screen_resize が増えた")
    }

    /// 送り先の1行の読み上げの文（条件が成り立つまで、5秒まで待つ）
    /// 端末へのキーの入り口（HardwareKeyController）。窓の中から探す
    private func hardwareController() -> HardwareKeyController? {
        func find(_ vc: UIViewController?) -> HardwareKeyController? {
            guard let vc else { return nil }
            if let found = vc as? HardwareKeyController { return found }
            for child in vc.children {
                if let found = find(child) { return found }
            }
            return find(vc.presentedViewController)
        }
        return find(window.rootViewController)
    }

    private func findTextField(_ view: UIView) -> UITextField? {
        if let field = view as? UITextField { return field }
        for sub in view.subviews {
            if let found = findTextField(sub) { return found }
        }
        return nil
    }

    private func keyTargetText(_ ok: (String) -> Bool) async -> String? {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let text = await testElementAppears("screen.keyTarget", in: window, seconds: 1)?.accessibilityLabel, ok(text) { return text }
            await settle()
        }
        return nil
    }

    /// PC へ送られた screen_resize の数
    private func resizeCount() -> Int {
        link.sent.filter { $0["type"]?.stringValue == "screen_resize" }.count
    }

    /// 修飾キー（CTRL・ALT）を待っている時も、送り先の1行は中央の「キー」に重ならない（待つ印の幅が変わっても）
    func testKeyTargetStaysClearWhileCtrlAndAltArePending() async throws {
        let m = models!
        m.keys.open = true
        let box = WidthBox()
        box.width = .regular
        window = try mountForTest(WidthHost(box: box, content: screen(m).frame(width: 820, height: 1180).ignoresSafeArea()))
        m.keys.touchDown(ExtraKey(label: "CTRL", main: .modifier(.ctrl)), y: 0)
        m.keys.touchUp()
        m.keys.touchDown(ExtraKey(label: "ALT", main: .modifier(.alt)), y: 0)
        m.keys.touchUp()
        let targetFound = await testMarkAppears("mark.screen.keyTarget", in: window)
        let target = try XCTUnwrap(targetFound, "送り先の1行が出る")
        let handleFound = await testMarkAppears("mark.screen.keys.handle", in: window)
        let handle = try XCTUnwrap(handleFound, "取っ手が出る")
        let frame = target.convert(target.bounds, to: window)
        let handleFrame = handle.convert(handle.bounds, to: window)
        XCTAssertLessThan(frame.maxX, handleFrame.midX - 20, "待っている時に、中央の「キー」に重なった（送り先 \(frame.maxX)・取っ手の中央 \(handleFrame.midX)）")
        XCTAssertLessThanOrEqual(frame.maxY, handleFrame.maxY, "取っ手の行から出ている")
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
        let opens = link.sent.filter { $0["type"]?.stringValue == "screen_open" }.count
        for height in [CGFloat(399), 400, 700, 400] {
            let mark = link.sent.count
            let previous = findTerminal(window)?.bounds.height ?? 0
            let gridBefore = term.gridSize
            let startedBefore = world.clock.started
            box.height = height
            try await waitFor { (self.findTerminal(self.window)?.bounds.height ?? previous) != previous }   // 測り直しが済んでから、送りの時計を進める
            let changed = term.gridSize.cols != gridBefore.cols || term.gridSize.rows != gridBefore.rows
            if changed {
                // 送りの待ち（200ms）が時計に登録されるのを見てから進める。混んでいると、登録の前に進んで、送りが次の回へずれるため
                try await waitFor { self.world.clock.started > startedBefore }
                world.clock.advance(by: .milliseconds(250))
                // 送りが出るまで待ってから数える（出ない時は、ここで時間切れ）
                try await waitFor { self.link.sent.dropFirst(mark).contains { $0["type"]?.stringValue == "screen_resize" } }
            } else {
                world.clock.advance(by: .milliseconds(250))
            }
            await world.clock.settle()
            let sizes = link.sent.dropFirst(mark).compactMap { m -> (Int64, Int64)? in
                guard let type = m["type"]?.stringValue, type == "screen_resize",
                      let cols = m["cols"]?.intValue, let rows = m["rows"]?.intValue else { return nil }
                return (cols, rows)
            }
            XCTAssertEqual(sizes.count, changed ? 1 : 0, "高さ \(height): 行・列が\(changed ? "変わったのに" : "変わらないのに")、送りが \(sizes.count) 回")
            XCTAssertTrue(findTerminal(window) === term, "高さ \(height): 端末を作り直した")
            XCTAssertEqual(link.sent.filter { $0["type"]?.stringValue == "screen_open" }.count, opens, "高さ \(height): screen_open を送り直した")
            if let last = sizes.last {
                XCTAssertEqual(Int(last.0), term.gridSize.cols, "高さ \(height): 送った列が、落ち着いた後の列と違う")
                XCTAssertEqual(Int(last.1), term.gridSize.rows, "高さ \(height): 送った行が、落ち着いた後の行と違う")
            }
        }
    }

    /// 入力欄にフォーカスがある時の「キーボードを閉じる」（本物の ScreenView）: 端末と重なるのは少しだけ（縦は 2pt 以下・低い場所は 4pt 以下）。
    /// 取っ手を開いた時も、閉じた時も同じ。全部のキー（📎 を含む）とは重ならない
    func testHideButtonOverlapsTheTerminalOnlySlightly() async throws {
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        let cases: [(name: String, limit: CGFloat, make: (ScreenModels) -> AnyView)] = [
            ("縦", 2, { m in AnyView(self.screen(m).frame(width: 393, height: 852).ignoresSafeArea()) }),
            ("低い", 4, { m in
                pad ? AnyView(self.screen(m).frame(width: 820, height: 399).ignoresSafeArea())
                    : AnyView(self.screen(m).frame(width: 852, height: 390).ignoresSafeArea().environment(\.verticalSizeClass, .compact))
            }),
        ]
        for c in cases {
        for keysOpen in [true, false] {
            let name = "\(c.name)・取っ手を\(keysOpen ? "開いた" : "閉じた")"
            window?.isHidden = true
            let m = ScreenModels(app: app)
            m.keys.open = keysOpen
            window = try mountForTest(c.make(m))
            try await waitFor { self.findTerminal(self.window)?.gridSize.rows ?? 0 > 0 }
            let field = try XCTUnwrap(findField(window), "入力欄が出る")
            field.becomeFirstResponder()
            let hideFound = await testMarkAppears("mark.screen.keyboard.hide", in: window)
            let hideMark = try XCTUnwrap(hideFound, "\(name): フォーカスの後に「キーボードを閉じる」が出る")
            let term = try XCTUnwrap(findTerminal(window), "端末が出る")
            let hide = hideMark.convert(hideMark.bounds, to: window)
            let termFrame = term.convert(term.bounds, to: window)
            let overlap = termFrame.maxY - hide.minY
            XCTAssertLessThanOrEqual(overlap, c.limit, "\(name): 「閉じる」が端末に \(overlap) 重なる（上限 \(c.limit)）")
            // 全部のキー（📎 を含む）と重ならない（当たりの重なりは端末だけ）
            for key in allMarks(window, prefix: "mark.screen.key.") + allMarks(window, prefix: "mark.screen.enter") {
                let f = key.convert(key.bounds, to: window)
                XCTAssertFalse(hide.intersects(f), "\(name): 「閉じる」が \(key.accessibilityIdentifier ?? "") と重なる（閉じる \(hide)・キー \(f)）")
            }
        }
        }
    }

    private func findField(_ view: UIView) -> UIView? {
        if view is UITextField || view is UITextView { return view }
        for s in view.subviews { if let f = findField(s) { return f } }
        return nil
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
