import XCTest
import IkesuCore
import IkesuFeatures
import UIKit
@testable import Ikesu

// 端末の上の指・ポインタの認識器（TerminalTouchView）の試験。認識器の座標・量・状態は、試験の偽物が返す。
// 送られた通は、偽の接続（World.links の FakeLink）の screen_input で見る。

/// 座標と状態を試験が決める認識器（UIKit の認識器を継ぐ。ハンドラを直接呼ぶための道具）
private final class FakeTap: UITapGestureRecognizer {
    var at = CGPoint.zero
    var faked: UIGestureRecognizer.State = .possible
    override func location(in view: UIView?) -> CGPoint { at }
    override var state: UIGestureRecognizer.State {
        get { faked }
        set { faked = newValue }
    }
}

private final class FakePan: UIPanGestureRecognizer {
    var at = CGPoint.zero
    var moved = CGPoint.zero
    var speed = CGPoint.zero
    var faked: UIGestureRecognizer.State = .possible
    override func location(in view: UIView?) -> CGPoint { at }
    override func translation(in view: UIView?) -> CGPoint { moved }
    override func setTranslation(_ translation: CGPoint, in view: UIView?) { moved = translation }
    override func velocity(in view: UIView?) -> CGPoint { speed }
    override var state: UIGestureRecognizer.State {
        get { faked }
        set { faked = newValue }
    }
}

private final class FakePinch: UIPinchGestureRecognizer {
    var zoom: CGFloat = 1
    var faked: UIGestureRecognizer.State = .possible
    override var scale: CGFloat {
        get { zoom }
        set { zoom = newValue }
    }
    override var state: UIGestureRecognizer.State {
        get { faked }
        set { faked = newValue }
    }
}

private final class FakePress: UILongPressGestureRecognizer {
    var at = CGPoint.zero
    var faked: UIGestureRecognizer.State = .possible
    override func location(in view: UIView?) -> CGPoint { at }
    override var state: UIGestureRecognizer.State {
        get { faked }
        set { faked = newValue }
    }
}

@MainActor final class TerminalTouchViewTests: XCTestCase {
    private var window: UIWindow?

    override func setUp() async throws {
        let scene = try testWindowScene()
        window = UIWindow(windowScene: scene)
        window?.isHidden = false
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
    }

    /// 窓に載せた端末の包み（配置の後）。大きさは 400 × 300 点
    private func host() -> TerminalHostView {
        let view = TerminalHostView()
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        window?.addSubview(view)
        view.layoutIfNeeded()
        return view
    }

    /// マス（1 から数える）の、真ん中の点（包みの左上からの点）
    private func point(col: Int, row: Int, in view: TerminalHostView) -> CGPoint {
        let size = view.cellSize
        return CGPoint(x: (Double(col) - 0.5) * size.width, y: (Double(row) - 0.5) * size.height)
    }

    /// 画面が開いた PC A と、その端末の包み。認識器を配線したモデルを返す
    private func wired() async throws -> (World, FakeLink, TerminalHostView, TerminalInteractionModel) {
        let (app, w) = startedApp()
        let view = host()
        let link = try await addOperableWithScreen(app, w, "A", terminal: view)
        let m = TerminalInteractionModel(app: app)
        view.touch.model = m
        view.touch.host = view
        view.touch.installRecognizers()
        return (w, link, view, m)
    }

    /// キーボードが画面に出ている時の配線。閉じた回数を数える
    private func keyboardWired() async throws -> (FakeLink, TerminalHostView, TerminalInteractionModel, CloseCount) {
        let (_, link, view, m) = try await wired()
        let count = CloseCount()
        m.keyboardShown = { true }
        m.onCloseKeyboard = { count.closes += 1 }
        return (link, view, m, count)
    }

    /// パンが始まった時だけ閉じる（動いている間・取り消しでは、もう閉じない）
    func testPanBeganClosesTheKeyboardOnce() async throws {
        let (_, view, _, count) = try await keyboardWired()
        let pan = FakePan()
        pan.at = point(col: 2, row: 2, in: view)
        pan.faked = .began
        view.touch.panned(pan)
        XCTAssertEqual(count.closes, 1, "なぞりの始まりで閉じる")
        pan.faked = .changed
        view.touch.panned(pan)
        pan.faked = .cancelled
        view.touch.panned(pan)
        XCTAssertEqual(count.closes, 1, "動いている間・取り消しでは、もう閉じない")
    }

    /// パンの途中で2本目の指が付いても、操作は始め直さない（送り先のマスは、始めた所のまま）
    func testSecondFingerDuringAPanDoesNotRestartTheDrag() async throws {
        let (link, view, _, count) = try await keyboardWired()
        let pan = FakePan()
        pan.at = point(col: 2, row: 2, in: view)
        pan.faked = .began
        view.touch.panned(pan)
        pan.faked = .changed
        pan.moved = CGPoint(x: 0, y: view.cellSize.height * 2)   // 3行に届かない分が残る
        view.touch.panned(pan)
        XCTAssertEqual(inputs(link), [])
        view.touch.beganFingers(newCount: 1, allCount: 2)   // 2本目の指（いま1本増えた）
        pan.moved = CGPoint(x: 0, y: view.cellSize.height * 1.5)
        view.touch.panned(pan)
        XCTAssertEqual(inputs(link), [KeyBytes.wheel(up: true, col: 2, row: 2)], "残りと合わせて1つ（始め直していれば、残りは消えて送らない）")
        XCTAssertEqual(count.closes, 1, "閉じ直さない")
    }

    /// 押した所が無い（余白の外）で始めたパンは、終わっても何も送らない
    func testPanOutsideTheGridSendsNothing() async throws {
        let (link, view, _, count) = try await keyboardWired()
        let pan = FakePan()
        pan.at = CGPoint(x: -50, y: -50)   // 端末の外
        pan.faked = .began
        view.touch.panned(pan)
        XCTAssertEqual(count.closes, 1, "閉じるのは、どこから始めても同じ")
        pan.faked = .changed
        pan.moved = CGPoint(x: 0, y: 200)
        view.touch.panned(pan)
        pan.faked = .ended
        pan.speed = CGPoint(x: 0, y: 3000)
        view.touch.panned(pan)
        XCTAssertEqual(inputs(link), [])
    }

    /// 押しただけ・2回押し・長押しでは、キーボードを閉じない（パンとピンチの始まりだけ）
    func testShortPressesDoNotCloseTheKeyboard() async throws {
        let (_, view, _, count) = try await keyboardWired()
        let tap = FakeTap()
        tap.at = point(col: 3, row: 3, in: view)
        tap.faked = .ended
        view.touch.tapped(tap)
        view.touch.doubleTapped(tap)
        let press = FakePress()
        press.at = point(col: 3, row: 3, in: view)
        press.faked = .began
        view.touch.longPressed(press)
        XCTAssertEqual(count.closes, 0)
    }

    /// ピンチの始まりで閉じる（離した時は、もう閉じない）
    func testPinchBeganClosesTheKeyboardOnce() async throws {
        let (_, view, _, count) = try await keyboardWired()
        let pinch = FakePinch()
        pinch.zoom = 1.2
        pinch.faked = .began
        view.touch.pinched(pinch)
        XCTAssertEqual(count.closes, 1)
        pinch.faked = .ended
        view.touch.pinched(pinch)
        XCTAssertEqual(count.closes, 1)
    }

    /// キーボードが出ていなければ、なぞりでも閉じない
    func testPanWithoutTheKeyboardDoesNotClose() async throws {
        let (_, view, m, count) = try await keyboardWired()
        m.keyboardShown = { false }
        let pan = FakePan()
        pan.at = point(col: 2, row: 2, in: view)
        pan.faked = .began
        view.touch.panned(pan)
        XCTAssertEqual(count.closes, 0)
    }

    /// 指を置いたまま端末が広がったら、その場で行を増やして知らせる（指を離すのも、余韻が終わるのも待たない）
    func testTheGridGrowsWhileTheFingerIsDown() async throws {
        let (_, view, _, _) = try await keyboardWired()
        var sizes: [(Int, Int)] = []
        view.onSize = { sizes.append(($0, $1)) }
        let before = view.gridSize
        let pan = FakePan()
        pan.at = point(col: 2, row: 2, in: view)
        pan.faked = .began
        view.touch.panned(pan)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 600)   // キーボードが閉じて、高さが広がった
        view.layoutIfNeeded()
        XCTAssertGreaterThan(view.gridSize.rows, before.rows, "指を置いたままでも、広がった高さで行数を決める")
        XCTAssertEqual(sizes.count, 1, "1度だけ知らせる")
        XCTAssertEqual(sizes.first?.1, view.gridSize.rows)
        pan.faked = .ended
        view.touch.panned(pan)
        view.layoutIfNeeded()
        XCTAssertEqual(sizes.count, 1, "離しても、大きさは変わらない")
    }

    /// 指を置いたまま文字の大きさが変わっても、その場で列・行を決め直して知らせる
    func testTheFontChangesWhileTheFingerIsDown() async throws {
        let (_, view, _, _) = try await keyboardWired()
        var sizes: [(Int, Int)] = []
        view.onSize = { sizes.append(($0, $1)) }
        let before = view.gridSize
        let pan = FakePan()
        pan.at = point(col: 2, row: 2, in: view)
        pan.faked = .began
        view.touch.panned(pan)
        view.fontSize = 24
        view.layoutIfNeeded()
        XCTAssertLessThan(view.gridSize.rows, before.rows)
        XCTAssertEqual(sizes.last?.0, view.gridSize.cols)
        XCTAssertEqual(sizes.last?.1, view.gridSize.rows)
    }

    /// 閉じた回数（キーボードを閉じる入口の呼び出し）
    private final class CloseCount { var closes = 0 }

    /// 窓に載せず、読み込みもしない包み（解放の試験用）。端末の大きさは決まらないが、解放は見られる
    private func wiredWithoutWindow() async throws -> TerminalHostView {
        let (app, w) = startedApp()
        _ = w
        let view = TerminalHostView()
        _ = try await addOperableWithScreen(app, w, "A", terminal: view)
        view.touch.model = TerminalInteractionModel(app: app)
        view.touch.host = view
        view.touch.installRecognizers()
        return view
    }

    private func inputs(_ link: FakeLink) -> [Data] {
        link.sent.filter { $0["type"]?.stringValue == "screen_input" }
            .map { Data(base64Encoded: $0["data"]?.stringValue ?? "") ?? Data() }
    }

    /// 配線した端末が解放される（detachWiring の後）: 包みへの弱い参照が nil になる（窓に載せない材料で試す）
    func testWiredHostIsReleasedAfterDetachWiring() async throws {
        weak var weakHost: TerminalHostView?
        do {
            let view = try await wiredWithoutWindow()
            weakHost = view
            XCTAssertNotNil(weakHost, "まだ生きている")
            view.detachWiring()
        }
        XCTAssertNil(weakHost, "外した後は、包みも touch も解放される（輪が無い）")
    }

    /// detachWiring を呼ばずに放しても解放される（host が弱いので輪が無い）
    func testWiredHostIsReleasedWithoutDetach() async throws {
        weak var weakHost: TerminalHostView?
        do {
            let view = try await wiredWithoutWindow()
            weakHost = view
        }
        XCTAssertNil(weakHost, "touch が host を強く持たないので、放せば解放される")
    }

    /// detach の後は、model が nil で、認識器のハンドラを呼んでもモデルに何も届かない
    func testDetachClearsModelAndStopsHandlers() async throws {
        let (_, link, view, _) = try await wired()
        view.touch.detach()
        XCTAssertNil(view.touch.model)
        XCTAssertEqual(view.touch.gestureRecognizers?.count ?? -1, 0, "付けた認識器を外す")
        let tap = FakeTap()
        tap.at = point(col: 3, row: 2, in: view)
        view.touch.tapped(tap)
        XCTAssertEqual(inputs(link), [], "model が無ければ、何も送らない")
    }

    /// 認識器の数と種類（タップは3つ、副ボタンは間接のポインタだけ、パンは全部のスクロール）
    func testRecognizersAreInstalledWithTheRightKinds() async throws {
        let (_, _, view, _) = try await wired()
        let all = view.touch.gestureRecognizers ?? []
        XCTAssertEqual(all.count, 6, "タップ3・パン・ピンチ・長押し")
        let taps = all.compactMap { $0 as? UITapGestureRecognizer }
        XCTAssertEqual(taps.count, 3)
        XCTAssertEqual(taps.filter { $0.buttonMaskRequired == .primary && $0.numberOfTapsRequired == 1 }.count, 1, "1回の指・主ボタン")
        XCTAssertEqual(taps.filter { $0.buttonMaskRequired == .primary && $0.numberOfTapsRequired == 2 }.count, 1, "2回の指・主ボタン")
        let secondary = taps.filter { $0.buttonMaskRequired == .secondary }
        XCTAssertEqual(secondary.count, 1, "副ボタンは1つ")
        XCTAssertEqual(secondary.first?.allowedTouchTypes, [UITouch.TouchType.indirectPointer.rawValue] as [NSNumber], "副ボタンは間接のポインタだけ")
        XCTAssertTrue(taps.allSatisfy { $0.delegate == nil }, "delegate は付けない")
        let pan = all.compactMap { $0 as? UIPanGestureRecognizer }.first
        XCTAssertEqual(pan?.allowedScrollTypesMask, .all, "トラックパッドのスクロールも受ける")
    }

    /// 1回のタップ: マスのクリックが1通。余白は nil のまま送らない（知らせは届く）
    func testTappedSendsOneClickAtTheCell() async throws {
        let (_, link, view, _) = try await wired()
        let tap = FakeTap()
        tap.at = point(col: 3, row: 2, in: view)
        view.touch.tapped(tap)
        XCTAssertEqual(inputs(link), [KeyBytes.click(col: 3, row: 2)], "マス（3,2）のクリックが1通")
    }

    func testTappedOnBlankSendsNothing() async throws {
        let (_, link, view, _) = try await wired()
        let tap = FakeTap()
        tap.at = CGPoint(x: -50, y: -50)
        view.touch.tapped(tap)
        XCTAssertEqual(inputs(link), [], "余白では何も送らない")
    }

    /// 2回の押し: 座標を渡さないので、2回目は1回目のマス（認識器の座標が別のマスでも）
    func testDoubleTappedUsesTheFirstCell() async throws {
        let (_, link, view, _) = try await wired()
        let first = FakeTap()
        first.at = point(col: 3, row: 2, in: view)
        view.touch.tapped(first)
        let second = FakeTap()
        second.at = point(col: 9, row: 9, in: view)
        view.touch.doubleTapped(second)
        XCTAssertEqual(inputs(link), [KeyBytes.click(col: 3, row: 2), KeyBytes.click(col: 3, row: 2)], "2回目も1回目のマス")
    }

    /// 副ボタン: メニューだけ。クリックは送らない
    func testSecondaryTapOpensTheMenuOnly() async throws {
        let (_, link, view, m) = try await wired()
        let tap = FakeTap()
        tap.at = point(col: 4, row: 3, in: view)
        tap.faked = .ended
        view.touch.secondaryTapped(tap)
        XCTAssertNotNil(m.menu, "メニューが出る")
        XCTAssertEqual(inputs(link), [], "クリックは送らない")
    }

    /// 副ボタン: 終わった時（.ended）だけ。途中の状態では出さない
    func testSecondaryTapActsOnlyWhenEnded() async throws {
        let (_, _, view, m) = try await wired()
        let tap = FakeTap()
        tap.at = point(col: 4, row: 3, in: view)
        tap.faked = .possible
        view.touch.secondaryTapped(tap)
        XCTAssertNil(m.menu, "終わっていない認識器では、メニューを出さない")
    }

    /// ピンチが取り消された時も、離したのと同じく確定する
    func testCancelledPinchCommitsLikeAnEnd() async throws {
        let (_, _, view, _) = try await wired()
        let pinch = FakePinch()
        pinch.zoom = 0.01
        pinch.faked = .changed
        view.touch.pinched(pinch)
        pinch.faked = .cancelled
        view.touch.pinched(pinch)
        XCTAssertEqual(view.fontSize, 7, "取り消されたら、確定の処理を通す")
    }

    /// 長押し: 始まった時だけ。メニューを出す
    func testLongPressOpensTheMenuWhenBegan() async throws {
        let (_, _, view, m) = try await wired()
        let press = FakePress()
        press.at = point(col: 2, row: 2, in: view)
        press.faked = .changed
        view.touch.longPressed(press)
        XCTAssertNil(m.menu, "始まり以外では出さない")
        press.faked = .began
        view.touch.longPressed(press)
        XCTAssertNotNil(m.menu, "始まりでメニューが出る")
        XCTAssertEqual(m.menu?.col, 2)
        XCTAssertEqual(m.menu?.row, 2)
    }

    /// ピンチ: 変わっている間は倍率を渡し、離したら確定する（7〜28）
    func testPinchPassesScaleAndCommitsOnEnd() async throws {
        let (_, _, view, _) = try await wired()
        let pinch = FakePinch()
        pinch.zoom = 100
        pinch.faked = .changed
        view.touch.pinched(pinch)
        XCTAssertEqual(view.fontSize, 13, "変わっている間は、まだ確定しない")
        pinch.faked = .ended
        view.touch.pinched(pinch)
        XCTAssertEqual(view.fontSize, 28, "離したら 28 で確定")
    }

    /// パン: 始まりで慣性を止め、動いた分をホイールで送る。離したら速さで慣性
    func testPanSendsWheelsAndInertiaStopsAtBegan() async throws {
        let (w, link, view, _) = try await wired()
        let pan = FakePan()
        pan.at = point(col: 2, row: 2, in: view)
        pan.faked = .began
        view.touch.panned(pan)
        pan.moved = CGPoint(x: 0, y: 3 * view.cellSize.height)   // 3 行ぶん下へ
        pan.faked = .changed
        view.touch.panned(pan)
        let oneWheel = KeyBytes.wheel(up: true, col: 2, row: 2)
        XCTAssertEqual(inputs(link), [oneWheel], "3 行ぶん（行の高さで割った量）で、上へのホイールが1つだけ")
        pan.speed = CGPoint(x: 0, y: 3000)
        pan.faked = .ended
        view.touch.panned(pan)
        try await waitFor { w.clock.waiting >= 2 }   // 慣性の待ち（AppModel の1時間ごとの掃除と、慣性の1こま）
        pan.faked = .began
        view.touch.panned(pan)
        let before = inputs(link).count
        w.clock.advance(by: .seconds(10))
        await settle()
        XCTAssertEqual(inputs(link).count, before, "指を置いた（始まり）で、慣性は止まっている")
    }

    /// タッチの始まり: 慣性を止める（dragBegan を呼ぶ）
    func testTouchesBeganStopsInertia() async throws {
        let (w, link, view, _) = try await wired()
        let pan = FakePan()
        pan.at = point(col: 2, row: 2, in: view)
        pan.faked = .began
        view.touch.panned(pan)
        pan.moved = CGPoint(x: 0, y: 0.5 * view.cellSize.height)   // 少し動いてから離す（動いていない引きずりは、慣性を始めない）
        pan.faked = .changed
        view.touch.panned(pan)
        pan.speed = CGPoint(x: 0, y: 3000)
        pan.faked = .ended
        view.touch.panned(pan)
        try await waitFor { w.clock.waiting >= 2 }
        view.touch.touchesBegan([], with: nil)
        let before = inputs(link).count
        w.clock.advance(by: .seconds(10))
        await settle()
        XCTAssertEqual(inputs(link).count, before, "指を置いたら慣性を止める")
    }

    /// 引きずりの量は行で数える。7 行ぶんは、ホイールがちょうど2つ（余り1行）。行の高さで割り忘れると、数十個になる
    func testDragDistanceIsCountedInRows() async throws {
        let (_, link, view, _) = try await wired()
        let pan = FakePan()
        pan.at = point(col: 2, row: 2, in: view)
        pan.faked = .began
        view.touch.panned(pan)
        pan.moved = CGPoint(x: 0, y: 7 * view.cellSize.height)
        pan.faked = .changed
        view.touch.panned(pan)
        let oneWheel = KeyBytes.wheel(up: true, col: 2, row: 2)
        XCTAssertEqual(inputs(link), [oneWheel + oneWheel], "7 行は、3行ごとのホイールが2つ（余り1行）")
    }

    /// 離した速さは「行／秒」で慣性に入る。送ったホイールの数（3行で1つ）は、速さの式から出る行数とそろう
    func testReleaseSpeedIsInRows() async throws {
        let (w, link, view, _) = try await wired()
        let rowHeight = view.cellSize.height
        let pan = FakePan()
        pan.at = point(col: 2, row: 2, in: view)
        pan.faked = .began
        view.touch.panned(pan)
        pan.faked = .changed
        view.touch.panned(pan)            // 動かさない（ホイールは出ない）
        let speedPoints = 3000.0
        pan.speed = CGPoint(x: 0, y: speedPoints)
        pan.faked = .ended
        view.touch.panned(pan)
        let base = w.clock.waiting
        let expectedRows = TerminalGestures.inertia(velocity: speedPoints / rowHeight, elapsed: 60)   // 慣性の総量（十分長い時間）
        var ticks = 0
        while w.clock.waiting > base || ticks == 0 {
            try await waitFor { w.clock.waiting >= base + 1 }
            w.clock.advance(by: .milliseconds(16))
            await settle()
            ticks += 1
            if ticks > 5000 { break }
        }
        let wheelBytes = KeyBytes.wheel(up: true, col: 2, row: 2).count
        let wheels = inputs(link).reduce(0) { $0 + $1.count / wheelBytes }
        XCTAssertEqual(wheels, Int(expectedRows / 3), "送ったホイール（3行ずつ、切り捨て）の数が、速さの式の総量と合う")
        XCTAssertLessThan(ticks, 5000, "慣性は、いつかは止まる")
    }

    /// 引きずりの始まりの場所で、マスの外から始めたら、中へ動かしても送らない（対照: マスの中から始めれば送る）
    func testPanStartedOutsideTheGridSendsNothingEvenWhenMovedInside() async throws {
        let (_, link, view, _) = try await wired()
        let cols = try XCTUnwrap(view.lastLayout?.cols)
        let outside = point(col: cols + 1, row: 2, in: view)
        let pan = FakePan()
        pan.at = outside
        pan.faked = .began
        view.touch.panned(pan)
        pan.at = point(col: 2, row: 2, in: view)
        pan.moved = CGPoint(x: 0, y: 6 * view.cellSize.height)
        pan.faked = .changed
        view.touch.panned(pan)
        XCTAssertEqual(inputs(link), [], "マスの外から始めた引きずりは、中へ動かしても送らない")
        let inside = FakePan()
        inside.at = point(col: 2, row: 2, in: view)
        inside.faked = .began
        view.touch.panned(inside)
        inside.moved = CGPoint(x: 0, y: 6 * view.cellSize.height)
        inside.faked = .changed
        view.touch.panned(inside)
        let oneWheel = KeyBytes.wheel(up: true, col: 2, row: 2)
        XCTAssertEqual(inputs(link), [oneWheel + oneWheel], "対照: マスの中から始めれば、6 行で2つ送る")
    }

    /// 大きさが決まる前（レイアウトが無い）の包みでは、タップで何も送らず、落ちない。
    /// 対照: 窓に載せて大きさが決まった包み（同じ配線）では、同じ場所のタップがマスのクリックを1通送る
    func testTapBeforeLayoutSendsNothingAndDoesNotCrash() async throws {
        let (app, w) = startedApp()
        let view = TerminalHostView()   // 窓に載せない: レイアウトが走らない
        let link = try await addOperableWithScreen(app, w, "A", terminal: view)
        view.touch.model = TerminalInteractionModel(app: app)
        view.touch.host = view
        view.touch.installRecognizers()
        XCTAssertNil(view.lastLayout, "まだ大きさが決まっていない")
        let tap = FakeTap()
        tap.at = CGPoint(x: 10, y: 10)
        view.touch.tapped(tap)
        XCTAssertEqual(inputs(link), [], "大きさが無い間は、タップで何も送らない")

        let (_, controlLink, shown, _) = try await wired()
        XCTAssertNotNil(shown.lastLayout, "対照: 窓に載せた包みは大きさが決まっている")
        let control = FakeTap()
        control.at = point(col: 3, row: 2, in: shown)
        shown.touch.tapped(control)
        XCTAssertEqual(inputs(controlLink), [KeyBytes.click(col: 3, row: 2)], "対照: 大きさが決まった包みは、マスのクリックを1通送る")
        XCTAssertEqual(inputs(link), [], "最初の包み（大きさ無し）は、ずっと何も送っていない")
    }

    /// 余白で始めた引きずりは、何も送らない（ホイールの相手のマスが無い）
    func testPanStartedOnBlankSendsNothing() async throws {
        let (_, link, view, _) = try await wired()
        let pan = FakePan()
        pan.at = CGPoint(x: -50, y: -50)
        pan.faked = .began
        view.touch.panned(pan)
        pan.moved = CGPoint(x: 0, y: 9 * view.cellSize.height)   // 3 つぶんのホイールになる距離
        pan.faked = .changed
        view.touch.panned(pan)
        XCTAssertEqual(inputs(link), [], "余白で始めた引きずりは、送らない")
    }
}
