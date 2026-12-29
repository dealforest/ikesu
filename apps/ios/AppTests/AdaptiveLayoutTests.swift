import XCTest
import SwiftUI
import UIKit
import PhotosUI
import IkesuCore
import IkesuFeatures
import IkesuLink
import IkesuProtocol
@testable import Ikesu

/// 判断待ちのパネルの置き方（AdaptiveLayout）と、重ねて出すもの（ビューア）の置き場所を、画面の側から見る試験。
/// モデルの試験だけでは、SwiftUI の側の呼び出し漏れが分からないので、ここで本物の画面を載せる。
/// 幅の区分は、@Observable の箱を読む WidthHost で環境値（horizontalSizeClass）を切り替える。

/// 幅の区分を切り替える箱（試験の間ずっと生かしておく）
@MainActor @Observable final class WidthBox {
    var width: UserInterfaceSizeClass? = .regular
}

/// 箱の幅を、環境値として中身へ渡す（箱が変わると、中身の見える環境値も変わる）
struct WidthHost<Content: View>: View {
    let box: WidthBox
    let content: Content
    var body: some View {
        content.environment(\.horizontalSizeClass, box.width)
    }
}

/// 大きさを、試験の側から変えられる端末（TerminalRendering の偽物。onSize を呼んで大きさを知らせる）
@MainActor final class WidthTerminal: TerminalRendering {
    func feed(_ data: Data) {}
    var hasWaitingOutput = false
    var outputOverflowed = false
    func reset() {}
    func snapshot() -> TerminalScreenData { TerminalScreenData.fromText("", cols: 80, rows: 24) }
    var fontSize: Double = 12
    var gridSize = (cols: 80, rows: 24)
    var cellSize: (width: Double, height: Double) { (8, 16) }
    var cursorKeysApplicationMode = false
    var onReply: ((Data) -> Void)?
    var onSize: ((Int, Int) -> Void)?
    var onCellSize: ((Int, Int) -> Void)?
    var onDisplayable: ((Bool) -> Void)?
}

/// 窓の中で、今出ている物の並び（根から、出した順）
@MainActor private func presentedChain(_ window: UIWindow) -> [UIViewController] {
    var chain: [UIViewController] = []
    var current = window.rootViewController
    while let vc = current {
        chain.append(vc)
        current = vc.presentedViewController
    }
    return chain
}

/// view の中（子の深さ優先）に、識別子の部品があるか
@MainActor private func subtree(_ view: UIView, has id: String) -> Bool {
    var stack: [UIView] = [view]
    while let v = stack.popLast() {
        if v.accessibilityIdentifier == id { return true }
        stack.append(contentsOf: v.subviews)
    }
    return false
}

/// 今出ている物（根以外）の数。パネルのシートが出ていれば、その1つを除く（シートの中身は、SwiftUI の部品の識別子を UIKit の部品として探せないため、数で分ける）
@MainActor private func viewerCount(_ window: UIWindow, panelSheet: Bool) -> Int {
    presentedChain(window).count - 1 - (panelSheet ? 1 : 0)
}

/// ビューアを出している場所。出している物（いちばん上）の、出した元が根（RootView）なら .root、パネルのシートなら .panel
private enum ViewerPlace: Equatable { case root, panel }
@MainActor private func viewerPlace(_ window: UIWindow) -> ViewerPlace? {
    guard let top = presentedChain(window).last, top !== window.rootViewController,
          let presenter = top.presentingViewController else { return nil }
    if presenter === window.rootViewController { return .root }
    return presenter.presentingViewController === window.rootViewController ? .panel : nil
}

/// 条件が成り立つまで待ち（最大5秒）、成り立たなければ失敗にする
@MainActor private func assertUntil(_ message: String, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
    let ok = await until(condition)
    XCTAssertTrue(ok, message, file: file, line: line)
}

/// 条件が成り立つまで、最大 within（既定は5秒）待つ（状態を見て待つ。決まった時間だけの sleep ではない）。成り立てば true
@MainActor private func until(within: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + within
    while true {
        if condition() { return true }
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(20))
    }
}

/// 出し終わった後の形（ビューアの置き場所と、個数）が、一定のあいだ変わらなくなるまで待つ（5秒が上限）。成り立てば true
@MainActor private func settled(_ window: UIWindow, _ shape: @escaping () -> Bool) async -> Bool {
    var stable = 0
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        if shape() { stable += 1; if stable >= 5 { return true } } else { stable = 0 }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return false
}

@MainActor final class AdaptiveLayoutTests: XCTestCase {
    /// モデルは AppModel を弱く持つ。試験の間ずっと生かしておく（試験の持ち物）
    private var held: [AnyObject] = []
    private var windows: [UIWindow] = []
    /// RootView が付ける覆い（試験のあいだ持ち、終わりに外す）
    private var cover: PrivacyCoverWindow?

    override func tearDown() async throws {
        cover?.hide()
        cover = nil
        for w in windows { w.isHidden = true }
        windows = []
        held = []
    }

    /// AdaptiveLayout を、幅の箱の中に載せる。panel の中身は Text（パネルの中身の試験は、別のファイルの仕事）
    private func mountLayout(_ box: WidthBox, app: AppModel, screen: ScreenModel) throws -> UIWindow {
        let window = try mountForTest(WidthHost(box: box, content: Color.clear.modifier(
            AdaptiveLayout(app: app, screen: screen,
                           panel: Text("panel").accessibilityIdentifier("decisions.back").background(TestMark(id: "mark.test.panel"))))))
        windows.append(window)
        return window
    }

    /// 画面を1つ開いた PC（操作できる）と、大きさを知らせる端末
    private func openedScreen() async throws -> (AppModel, World, FakeLink, WidthTerminal) {
        let (app, w) = startedApp()
        let term = WidthTerminal()
        held.append(term)
        let link = try await addOperableWithScreen(app, w, "A", terminal: term)
        held.append(app)
        return (app, w, link, term)
    }

    private func resizeCount(_ link: FakeLink, cols: Int) -> Int {
        link.sent.filter { $0["type"]?.stringValue == "screen_resize" && $0["cols"]?.intValue == Int64(cols) }.count
    }

    /// 画面の側の呼び出し: 広い → 狭い（パネルがシートで端末を隠す）→ 広い、と変えると、端末は隠れて戻る。
    /// 隠れている間に大きさを変えていた時だけ、戻った時に、その大きさが1回送られる。変えていなければ、何も送らない（対照）。
    func testLayoutHidesTerminalWhileSheetAndSendsSizeOnceOnReturn() async throws {
        let (app, w, link, term) = try await openedScreen()
        let screen = ScreenModel(app: app)
        held.append(screen)
        let box = WidthBox()
        let window = try mountLayout(box, app: app, screen: screen)
        app.setDecisionsShown(true)
        await assertUntil("前提: 広い幅で、パネルは端末の右に並ぶ") { !app.ui.compactWidth }
        let noSheet = await settled(window) { presentedChain(window).count == 1 && markTotal(window, "mark.test.panel") == 1 }
        XCTAssertTrue(noSheet, "広い幅のパネルは、シートにならず、画面の中に1つ出ている")

        // 対照: 大きさを変えずに狭く・広く戻しても、何も送らない
        let before = link.sent.count
        box.width = .compact
        await assertUntil("狭い幅に変わると、画面が幅の区分を読んで知らせる") { app.ui.compactWidth }
        box.width = .regular
        await assertUntil("条件が成り立つ（5秒以内）") { !app.ui.compactWidth }
        await settle()
        XCTAssertEqual(link.sent.count, before, "対照: 大きさを変えていなければ、往復しても送らない")

        // 本体: 隠れている間に大きさを変え、戻った時に1回だけ送る
        box.width = .compact
        await assertUntil("条件が成り立つ（5秒以内）") { app.ui.compactWidth }
        term.onSize?(100, 30)
        await settle()
        w.clock.advance(by: .seconds(1))
        await settle()
        XCTAssertEqual(resizeCount(link, cols: 100), 0, "パネルが端末を隠している間は、変えた大きさを送らない")
        box.width = .regular
        await assertUntil("条件が成り立つ（5秒以内）") { !app.ui.compactWidth }
        await assertUntil("戻った時に、大きさの待ち（200ms）が始まる") { w.clock.waiting >= 1 }
        w.clock.advance(by: .seconds(1))
        await assertUntil("戻った時の大きさが1回送られる") { self.resizeCount(link, cols: 100) == 1 }
        await settle()
        w.clock.advance(by: .seconds(1))
        await settle()
        XCTAssertEqual(resizeCount(link, cols: 100), 1, "2回は送らない")
    }

    /// AdaptiveLayout に、本物の DecisionsPanel を載せて、幅の箱の中に置く（一覧と詳細の目印を、画面で見る試験の用）
    private func mountLayoutWithRealPanel(_ box: WidthBox, app: AppModel, screen: ScreenModel, panel: DecisionsPanelModel, voice: VoiceModel) throws -> UIWindow {
        let window = try mountForTest(WidthHost(box: box, content: Color.clear.modifier(
            AdaptiveLayout(app: app, screen: screen, panel: DecisionsPanel(app: app, panel: panel, voice: voice)))))
        windows.append(window)
        return window
    }

    /// 狭い幅: ベルで、判断待ちが1件なら、パネル（シート）の中で詳細が直に開く。「戻る」で一覧、閉じてもう一度ベルで、また直に詳細
    func testNarrowBellOnOneDecisionOpensItsDetailInTheSheet() async throws {
        let (app, w, link, _) = try await openedScreen()
        let screen = ScreenModel(app: app)
        held.append(screen)
        let panel = DecisionsPanelModel(app: app)
        held.append(panel)
        link.emit(.message(jmsg("snapshot", ["decisions": .array([pickerItem("d0")])])))
        await assertUntil("前提: 判断待ちが1件ある") { app.store.items.count == 1 }
        let box = WidthBox()
        box.width = .compact
        let voice = VoiceModel(app: app)
        held.append(voice)
        let window = try mountLayoutWithRealPanel(box, app: app, screen: screen, panel: panel, voice: voice)
        let id = try XCTUnwrap(app.store.items.first?.id)

        panel.bellTapped()
        await assertUntil("狭い幅で、パネルがシートで出る") { app.ui.compactWidth && app.ui.showDecisions && presentedChain(window).count == 2 }
        XCTAssertEqual(panel.detail?.decisionId, id, "1件のベルで、その詳細が直に開く")
        let detailMark = await testMarkAppears("mark.decisions.answer", in: window)
        XCTAssertNotNil(detailMark, "直に開いた詳細が、画面に出ている（回答の目印）")

        panel.closeDetail()   // 「戻る」と同じ（詳細を閉じて、一覧へ）
        XCTAssertNil(panel.detail, "戻ると詳細が無くなる")
        XCTAssertTrue(app.ui.showDecisions, "戻っても、パネルは出たまま（一覧）")
        let listFound = await testElementAppears("decisions.count", in: window)
        XCTAssertNotNil(listFound, "戻った後、一覧が画面に出ている")

        app.setDecisionsShown(false)
        await assertUntil("閉じると、パネルのシートが消える") { presentedChain(window).count == 1 }
        panel.bellTapped()
        XCTAssertEqual(panel.detail?.decisionId, id, "閉じた後のベルでも、また直に詳細が開く")
        let again = await testMarkAppears("mark.decisions.answer", in: window)
        XCTAssertNotNil(again, "閉じた後のベルの詳細も、画面に出ている")
    }

    /// パネルを閉じた・開いたときも、端末が隠れていたかどうかで送る・送らないが決まる（showDecisions だけを変えた場合）
    func testClosingPanelWhileCompactSendsSizeOnce() async throws {
        let (app, w, link, term) = try await openedScreen()
        let screen = ScreenModel(app: app)
        held.append(screen)
        let box = WidthBox()
        box.width = .compact
        let window = try mountLayout(box, app: app, screen: screen)
        app.setDecisionsShown(true)
        await assertUntil("前提: 狭い幅で、パネルがシートで出ている") { app.ui.compactWidth && app.ui.showDecisions && presentedChain(window).count == 2 }
        term.onSize?(110, 40)
        await settle()
        w.clock.advance(by: .seconds(1))
        await settle()
        XCTAssertEqual(resizeCount(link, cols: 110), 0, "前提: シートが出ている間は送らない")

        app.setDecisionsShown(false)
        // シートが消えた（画面が今の値を読み直した）後で、大きさの待ちを数える。その前の待ち（ほかの時計の物）を数えない
        await assertUntil("パネルのシートが消える") { presentedChain(window).count == 1 }
        await assertUntil("シートを閉じた後、大きさの待ちが始まる") { w.clock.waiting >= 1 }
        w.clock.advance(by: .seconds(1))
        await assertUntil("シートを閉じたら、そのときの大きさが1回送られる") { self.resizeCount(link, cols: 110) == 1 }
        await settle()
        w.clock.advance(by: .seconds(1))
        await settle()
        XCTAssertEqual(resizeCount(link, cols: 110), 1)
    }

    /// パネルとビューアを出したまま、置き場所（広い: RootView・狭い: パネルのシートの上）が替わる。
    /// 替わるたびに、ビューアはちょうど1つ出ていて、閉じていない（viewer.presented は変わらない）。overlayHost は .root と .panel を行き来する。
    func testViewerMovesWithPanelWidthWithoutClosing() async throws {
        let rig = try await makeRig()
        held.append(rig.app)
        let models = ScreenModels(app: rig.app)
        held.append(models)
        let box = WidthBox()
        let cover = PrivacyCoverWindow()
        self.cover = cover
        let window = try mountForTest(WidthHost(box: box, content: RootView(app: rig.app, cover: cover, models: models)))
        windows.append(window)
        let sheetUp = { rig.app.ui.showDecisions && rig.app.ui.compactWidth }
        rig.app.setDecisionsShown(true)
        // 広い幅（パネルは端末の右）で、画像を開く。ビューアは RootView から出る
        _ = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes)
        let openedAsImage = await until { if case .image? = models.viewer.presented { return true }; return false }
        XCTAssertTrue(openedAsImage, "前提: 取り終えた画像が、ビューアとして開く")
        let atRoot = await settled(window) { viewerCount(window, panelSheet: sheetUp()) == 1 && viewerPlace(window) == .root }
        XCTAssertTrue(atRoot, "前提: 広い幅では、ビューアが RootView から出て、ちょうど1つ")

        // 狭くする: パネルがシートになり、ビューアはシートの上へ出し直される
        box.width = .compact
        let atPanel = await settled(window) { viewerCount(window, panelSheet: sheetUp()) == 1 && viewerPlace(window) == .panel }
        XCTAssertTrue(atPanel, "狭い幅では、ビューアがパネルのシートの上に、ちょうど1つ出る")
        XCTAssertEqual(rig.app.overlayHost, .panel)
        if case .image? = models.viewer.presented {} else { XCTFail("狭くなっても、ビューアは閉じていない") }

        // 広げる: 戻ると、RootView から出し直される
        box.width = .regular
        let backToRoot = await settled(window) { viewerCount(window, panelSheet: sheetUp()) == 1 && viewerPlace(window) == .root }
        XCTAssertTrue(backToRoot, "広い幅では、ビューアが RootView から出て、ちょうど1つ")
        XCTAssertEqual(rig.app.overlayHost, .root)
        if case .image? = models.viewer.presented {} else { XCTFail("広くなっても、ビューアは閉じていない") }

        box.width = .compact
        let again = await settled(window) { viewerCount(window, panelSheet: sheetUp()) == 1 && viewerPlace(window) == .panel }
        XCTAssertTrue(again, "また狭くなると、パネルのシートの上に戻る")
        XCTAssertEqual(rig.app.overlayHost, .panel)
        if case .image? = models.viewer.presented {} else { XCTFail("狭くなっても、ビューアは閉じていない") }
    }
}

// MARK: 選ぶ画面を出したまま幅が変わる（パネルは詳細の中の写真の選ぶ画面を持つ）

/// 写真の欄がある判断待ち1件（一覧の項目）。allow_text を true にして、選ぶ画面を出せるようにする
private func pickerItem(_ id: String) -> JSONValue {
    .object([
        "id": .string(id), "title": .string("題 \(id)"), "notify": .bool(true),
        "options": .array([.object(["id": .string("o1"), "label": .string("L1")]),
                           .object(["id": .string("o2"), "label": .string("L2")])]),
        "allow_text": .bool(true), "multi_select": .bool(false), "media_items": .array([]),
        "location": .string("場所 \(id)"), "kind": .string("agent_prompt"),
        "locked": .bool(false), "offline_readonly": .bool(false),
    ])
}

/// 窓と、その下のすべての提示（シートを含む）の中で、目印の数
@MainActor private func markTotal(_ window: UIWindow, _ id: String) -> Int {
    presentedChain(window).reduce(0) { total, vc in
        var count = 0
        var stack: [UIView] = [vc.view]
        while let v = stack.popLast() {
            if v.accessibilityIdentifier == id { count += 1 }
            stack.append(contentsOf: v.subviews)
        }
        return total + count
    }
}

/// 提示の鎖の中に、写真を選ぶ画面（PHPicker）があるか。選ぶ画面は、SwiftUI の提示（PresentationHostingController）の子として出る
@MainActor private func pickerPresented(_ window: UIWindow) -> Bool { presentedPicker(window) != nil }

/// 提示の鎖の中の、写真を選ぶ画面
@MainActor private func presentedPicker(_ window: UIWindow) -> PHPickerViewController? {
    var stack = presentedChain(window)
    while let vc = stack.popLast() {
        if let picker = vc as? PHPickerViewController { return picker }
        stack.append(contentsOf: vc.children)
    }
    return nil
}

@MainActor extension AdaptiveLayoutTests {
    /// 写真を選ぶ画面を出したまま、幅を from → to に変える。選ぶ画面は閉じず、置き場所は、選ぶ画面を閉じた後に1つだけになる。
    /// 選んだ写真（選ぶ画面が結果を渡す所から入れる）は、同じ詳細に付く
    func runPickerAcrossWidthChange(from: UserInterfaceSizeClass, to: UserInterfaceSizeClass) async throws {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("A"))
        held.append(app)
        link.emit(.message(jmsg("snapshot", ["decisions": .array([pickerItem("d0")])])))
        try await waitFor { app.store.items.count == 1 }
        let panel = DecisionsPanelModel(app: app)
        let voice = VoiceModel(app: app)
        held.append(panel)
        held.append(voice)
        let screen = ScreenModel(app: app)
        held.append(screen)
        let box = WidthBox()
        box.width = from
        let window = try mountForTest(WidthHost(box: box, content: Color.clear.modifier(
            AdaptiveLayout(app: app, screen: screen, panel: DecisionsPanel(app: app, panel: panel, voice: voice)))))
        windows.append(window)
        app.setDecisionsShown(true)
        await assertUntil("前提: 幅の区分が、最初の幅で知らされる") { app.ui.compactWidth == (from == .compact) }
        panel.open(id: app.store.items[0].id)
        let detail = try XCTUnwrap(panel.detail)
        await assertUntil("前提: 写真の欄が付いている") { detail.onPickPhoto != nil }
        detail.onPickPhoto?()
        let pickerUp = await until { pickerPresented(window) }
        XCTAssertTrue(pickerUp, "前提: 写真を選ぶ画面が出ている。提示の数 \(presentedChain(window).count)、種類 \(presentedChain(window).map { String(describing: type(of: $0)) })")
        await assertUntil("前提: 選ぶ画面が出ていることを、モデルも知っている") { app.ui.pickerShown }

        box.width = to
        _ = await settled(window) { pickerPresented(window) }
        XCTAssertTrue(pickerPresented(window), "幅を変えても、選ぶ画面は閉じない")
        XCTAssertTrue(app.ui.pickerShown)
        XCTAssertEqual(app.ui.compactWidth, from == .compact, "選ぶ画面の間は、幅の区分を知らせない（今の置き場所のまま）")
        XCTAssertTrue(panel.detail === detail, "詳細は、そのまま")

        // 写真を1枚選び終える。画面が選ぶ部品へ渡した閉包を通る（選ぶ画面は、それで閉じる。以後の知らせは、閉じた時の幅）
        let png = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let coordinator = try XCTUnwrap(presentedPicker(window)?.delegate as? PhotoPickerCoordinator)
        coordinator.deliver([PickedItem(name: nil, fileExtension: "png", load: { png })])
        // 選ぶ画面は別のプロセスの部品。Mac が混むと閉じる動きに5秒を超えることがある（実測 5.3秒）ので、閉じ切るまでは長く待つ。置き場所は今までの上限で見る
        let gone = await until(within: .seconds(15)) { !pickerPresented(window) }
        XCTAssertTrue(gone, "選んだ後も、選ぶ画面が残っている")
        await assertUntil("選ぶ画面が閉じると、今の幅が知らされる") { app.ui.compactWidth == (to == .compact) && !app.ui.pickerShown }
        let placed = await settled(window) { markTotal(window, "mark.decisions.answer") == 1 && pickerPresented(window) == false }
        XCTAssertTrue(placed, "閉じた後、パネルは新しい置き場所に1つだけ出ている")
        // 一番上が選ぶ画面のままなら、数えても合格してしまうので、先に一番上を見る
        XCTAssertFalse(presentedChain(window).last is PHPickerViewController, "一番上に、選ぶ画面が残っている")
        XCTAssertEqual(presentedChain(window).count, to == .compact ? 2 : 1, "狭い幅ではシートが1つ、広い幅では出ていない")

        await assertUntil("選んだ写真は同じ詳細に付く") { detail.draft.images.count == 1 }
        XCTAssertTrue(panel.detail === detail)

        // 対照: 判断待ちが一覧から消えると、詳細は閉じる（幅を変えた後も、今までどおり）
        link.emit(.message(jmsg("snapshot", ["decisions": .array([])])))
        await assertUntil("判断待ちが消えると、詳細が閉じる") { panel.detail == nil }
    }
}

@MainActor extension AdaptiveLayoutTests {
    /// 広い → 狭い: 選ぶ画面を出したまま狭くなっても、選ぶ画面は閉じず、閉じた後にシートが1つだけ出る
    func testPickerSurvivesNarrowingAndPanelMovesOnce() async throws {
        try await runPickerAcrossWidthChange(from: .regular, to: .compact)
    }

    /// 狭い → 広い: 選ぶ画面を出したまま広くなっても、選ぶ画面は閉じず、閉じた後に横へ1つだけ並ぶ
    func testPickerSurvivesWideningAndPanelMovesOnce() async throws {
        try await runPickerAcrossWidthChange(from: .compact, to: .regular)
    }
}

/// 数えるだけの、詳細を離れた知らせの受け手（register(detail:) へ渡す）
@MainActor final class DetailLeftCounter: DetailObserving {
    private(set) var left = 0
    private(set) var commentClosed = 0
    func detailLeft(decisionId: String) { left += 1 }
    func commentClosed(decisionId: String) { commentClosed += 1 }
}

@MainActor extension AdaptiveLayoutTests {
    /// 狭い → 広い → 狭い を、間隔 delayMs で替える（nil = 待たない。0 = 1回の描画だけ待つ）。
    /// 詳細（A）は同じ物のまま、選択・コメント・添付1枚が残り、詳細を離れた知らせと取得の停止（media_cancel）が 0 回。
    /// 壊し方: 閉じる入口を「幅が替わったら閉じる」に変えると、詳細が同じ物で残らず、離れた知らせが届く
    func runRapidFlip(delayMs: Int?, renders: Int? = nil) async throws {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("A"))
        held.append(app)
        link.emit(.message(jmsg("snapshot", ["decisions": .array([pickerItem("d0"), pickerItem("d1")])])))
        try await waitFor { app.store.items.count == 2 }
        let panel = DecisionsPanelModel(app: app)
        let voice = VoiceModel(app: app)
        held.append(panel)
        held.append(voice)
        let screen = ScreenModel(app: app)
        held.append(screen)
        let counter = DetailLeftCounter()
        held.append(counter)
        app.register(detail: counter)
        let box = WidthBox()
        box.width = .compact
        let window = try mountForTest(WidthHost(box: box, content: Color.clear.modifier(
            AdaptiveLayout(app: app, screen: screen, panel: DecisionsPanel(app: app, panel: panel, voice: voice)))))
        windows.append(window)
        app.setDecisionsShown(true)
        await assertUntil("前提: 狭い幅で知らされる") { app.ui.compactWidth }
        panel.open(id: app.store.items[0].id)
        let detail = try XCTUnwrap(panel.detail)
        // 選択・コメント・添付1枚を入れる（添付は、画面が渡す閉包と同じ道で入れる）
        detail.toggle(option: "o1")
        detail.draft.text = "途中のコメント"
        let png = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        await detail.addAttachment(load: { png })
        XCTAssertEqual(detail.draft.images.count, 1, "（前提）添付が1枚入っている")
        // 取得を始めておく（閉じると取り消される取得）。media_fetch が PC へ出るのを待つ
        let fetchOpened = app.media.open(source: "A", locator: .path("/p0"), kind: .image, name: "p0.png", decisionId: detail.decisionId)
        XCTAssertTrue(fetchOpened, "（前提）取得が始まる")
        try await waitFor { link.sent.contains { $0["type"]?.stringValue == "media_fetch" } }
        let beforeMediaCancel = link.sent.filter { $0["type"]?.stringValue == "media_cancel" }.count

        // 狭い → 広い → 狭い（間隔の分だけ待って、戻す）
        box.width = .regular
        if let n = renders {
            // 描画の回数で間を取る。1回の描画は、広い幅になったのを待ってから戻す（時間では待たない）
            if n == 1 { try await waitFor { !app.ui.compactWidth } } else { for _ in 0..<n { await settle() } }
        } else if let ms = delayMs { try await Task.sleep(for: .milliseconds(ms)) } else { await Task.yield() }
        box.width = .compact
        try await Task.sleep(for: .milliseconds(800))   // 遅れて届く「閉じた」の知らせを待つ（0.5 秒ほどで届く）
        await settle()

        XCTAssertTrue(panel.detail === detail, "幅を往復した後、詳細が同じ物で残っていない（今の詳細: \(String(describing: panel.detail?.decisionId)))")
        XCTAssertEqual(detail.draft.options, ["o1"], "選択が残っていない")
        XCTAssertEqual(detail.draft.text, "途中のコメント", "コメントが残っていない")
        XCTAssertEqual(detail.draft.images.count, 1, "添付が残っていない")
        XCTAssertEqual(counter.left, 0, "詳細を離れた知らせが届いた（\(counter.left) 回）")
        let mediaCancels = link.sent.filter { $0["type"]?.stringValue == "media_cancel" }.count - beforeMediaCancel
        XCTAssertEqual(mediaCancels, 0, "取得の停止（media_cancel）が送られた（\(mediaCancels) 通）")
        // 替わった後の、A の閉じる（今の詳細を閉じない）: B へ替えてから、A の閉じるを呼んでも B が残る
        let otherId = try XCTUnwrap(app.store.ids.first { $0 != detail.decisionId })
        panel.open(id: otherId)
        let bDetail = try XCTUnwrap(panel.detail)
        XCTAssertFalse(bDetail === detail, "（前提）B に替わった")
        panel.closeDetail(detail)
        XCTAssertTrue(panel.detail === bDetail, "B に替わった後、A の閉じるで B が閉じた")
    }

    func testRapidFlipWithNoWaitKeepsDetail() async throws { try await runRapidFlip(delayMs: nil) }
    func testRapidFlipWithOneRenderKeepsDetail() async throws { try await runRapidFlip(delayMs: 0) }
    func testRapidFlipAt50msKeepsDetail() async throws { try await runRapidFlip(delayMs: 50) }
    func testRapidFlipAt150msKeepsDetail() async throws { try await runRapidFlip(delayMs: 150) }
    func testRapidFlipAt300msKeepsDetail() async throws { try await runRapidFlip(delayMs: 300) }
    func testRapidFlipAt600msKeepsDetail() async throws { try await runRapidFlip(delayMs: 600) }
    /// 幅を替える前の「閉じた」の Binding（A の時に作った物）を、B に替わった後に書いても、B は残る（今の詳細は閉じない）
    /// 壊し方: narrowDetailClosed の閉じる処理を「今の詳細を閉じる」に変えると、B が閉じて落ちる
    func testOldDetailBindingAfterSwitchKeepsNewDetail() async throws {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("A"))
        held.append(app)
        link.emit(.message(jmsg("snapshot", ["decisions": .array([pickerItem("d0"), pickerItem("d1")])])))
        try await waitFor { app.store.items.count == 2 }
        let panel = DecisionsPanelModel(app: app)
        held.append(panel)
        let screen = ScreenModel(app: app)
        held.append(screen)
        app.setDecisionsShown(true)
        screen.panelLayoutChanged(shown: true, compactWidth: true)
        panel.open(id: app.store.items[0].id)
        let a = try XCTUnwrap(panel.detail)
        let bindingA = Binding<Bool>.presented({ narrowDetailShown(app: app, panel: panel) },
                                               closed: { narrowDetailClosed(panel: panel, shown: a) })
        panel.open(id: app.store.items[1].id)
        let b = try XCTUnwrap(panel.detail)
        XCTAssertFalse(a === b, "（前提）B に替わった")
        bindingA.wrappedValue = false   // A の「閉じた」が、遅れて届いた
        XCTAssertTrue(panel.detail === b, "A の「閉じた」で、B が閉じた")
    }

    func testRapidFlipAfter0RendersKeepsDetail() async throws { try await runRapidFlip(delayMs: nil, renders: 0) }
    func testRapidFlipAfter1RenderKeepsDetail() async throws { try await runRapidFlip(delayMs: nil, renders: 1) }
    func testRapidFlipAfter2RendersKeepsDetail() async throws { try await runRapidFlip(delayMs: nil, renders: 2) }
    func testRapidFlipAfter5RendersKeepsDetail() async throws { try await runRapidFlip(delayMs: nil, renders: 5) }
    func testRapidFlipAfter10RendersKeepsDetail() async throws { try await runRapidFlip(delayMs: nil, renders: 10) }
    func testRapidFlipAfter20RendersKeepsDetail() async throws { try await runRapidFlip(delayMs: nil, renders: 20) }

    /// 巡回中: A から B に直に替わった後で、A の「閉じた」（狭い幅の描いた時の A）が遅れて届いても、B は閉じず、巡回も中断しない
    func testTourOldNarrowCloseAfterDirectSwitchKeepsTourRunning() async throws {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("A"))
        held.append(app)
        link.emit(.message(jmsg("snapshot", ["decisions": .array([pickerItem("d0"), pickerItem("d1")])])))
        try await waitFor { app.store.items.count == 2 }
        let panel = DecisionsPanelModel(app: app)
        held.append(panel)
        let screen = ScreenModel(app: app)
        held.append(screen)
        app.setDecisionsShown(true)
        screen.panelLayoutChanged(shown: true, compactWidth: true)
        panel.startTour()
        let a = try XCTUnwrap(panel.detail)
        let bindingA = Binding<Bool>.presented({ narrowDetailShown(app: app, panel: panel) },
                                               closed: { narrowDetailClosed(panel: panel, shown: a) })
        panel.open(id: app.store.items[1].id)   // 巡回の外から、B に直に替える
        let b = try XCTUnwrap(panel.detail)
        bindingA.wrappedValue = false   // A の「閉じた」が遅れて届いた
        XCTAssertTrue(panel.detail === b, "A の「閉じた」で、B が閉じない")
        XCTAssertEqual(panel.tour?.running, true, "巡回は中断しない")
        XCTAssertEqual(panel.tour?.index, 0, "今の位置は動かない（A のまま）")
    }

    /// 狭い幅で、1件目の詳細を出した時の Binding を持っておき、「あとで」で2件目へ替わった後に、その最初の Binding に false を書く → 今の詳細（2件目）が閉じ、巡回は中断になり「続きを見る（残り 2件）」が出る
    /// 壊し方: 閉じる処理の詳細を、Binding を作った時の値（panel.detail を値で捕まえる）に戻すと、2件目が残って落ちる
    func testTourOldNarrowBindingClosesTheCurrentDetailAfterAdvance() async throws {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("A"))
        held.append(app)
        link.emit(.message(jmsg("snapshot", ["decisions": .array([pickerItem("d0"), pickerItem("d1"), pickerItem("d2")])])))
        try await waitFor { app.store.items.count == 3 }
        let panel = DecisionsPanelModel(app: app)
        let screen = ScreenModel(app: app)
        held.append(panel); held.append(screen)
        app.setDecisionsShown(true)
        screen.panelLayoutChanged(shown: true, compactWidth: true)
        panel.startTour()
        let tracker = NarrowDetailTracker()
        let entry = tracker.entry(for: panel.detail)
        let firstBinding = Binding<Bool>.presented({ narrowDetailShown(app: app, panel: panel) },
                                                   closed: { narrowDetailClosed(panel: panel, shown: entry?.detail) })
        panel.detail?.later()   // 「あとで」で次の質問へ替わる（詳細の中身が替わる）
        let second = app.store.items[1].id
        await assertUntil("前提: 2件目の詳細が出ている") { panel.detail?.decisionId == second }
        _ = tracker.entry(for: panel.detail)   // body が描き直す時と同じ
        firstBinding.wrappedValue = false   // 最初の Binding で閉じる
        XCTAssertNil(panel.detail, "最初の Binding で閉じると、今の詳細（2件目）が閉じる")
        XCTAssertEqual(panel.tour?.running, false, "巡回は中断になる")
        guard case .resume(let remaining)? = panel.tourButton else { return XCTFail("続きのボタンが出ない") }
        XCTAssertEqual(remaining, 2, "残りは2件")
    }

    /// 狭い幅で詳細を出している間は、同じ箱の中身が替わる。出した箱を捨てた（出していない）後に、もう一度出すと、新しい箱になり、前の箱は前の詳細のまま
    func testNarrowDetailTrackerKeepsOneBoxWhileShown() async throws {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("A"))
        held.append(app)
        link.emit(.message(jmsg("snapshot", ["decisions": .array([pickerItem("d0"), pickerItem("d1")])])))
        try await waitFor { app.store.items.count == 2 }
        let panel = DecisionsPanelModel(app: app)
        held.append(panel)
        panel.open(id: app.store.items[0].id)
        let a = try XCTUnwrap(panel.detail)
        panel.open(id: app.store.items[1].id)
        let b = try XCTUnwrap(panel.detail)
        let tracker = NarrowDetailTracker()
        let first = try XCTUnwrap(tracker.entry(for: a))
        let same = try XCTUnwrap(tracker.entry(for: b))
        XCTAssertTrue(first === same, "出したまま替わった時は、同じ箱")
        XCTAssertTrue(first.detail === b, "同じ箱の中身は、今の詳細（b）")
        XCTAssertNil(tracker.entry(for: nil), "出していない（詳細が無い）と、箱は無い")
        let again = try XCTUnwrap(tracker.entry(for: a))
        XCTAssertFalse(again === first, "出し直すと、新しい箱")
        XCTAssertTrue(first.detail === b, "前の箱の中身は、前の詳細のまま")
    }

    /// 狭い → 広い → 狭いで別の詳細になった後に、最初の Binding に false を書く → 今の詳細は残る（古い「閉じた」が、今の詳細を閉じない）
    func testOldNarrowBindingAfterWideAndBackKeepsTheNewDetail() async throws {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("A"))
        held.append(app)
        link.emit(.message(jmsg("snapshot", ["decisions": .array([pickerItem("d0"), pickerItem("d1")])])))
        try await waitFor { app.store.items.count == 2 }
        let panel = DecisionsPanelModel(app: app)
        let screen = ScreenModel(app: app)
        held.append(panel); held.append(screen)
        app.setDecisionsShown(true)
        screen.panelLayoutChanged(shown: true, compactWidth: true)
        panel.open(id: app.store.items[0].id)
        let oldTracker = NarrowDetailTracker()
        let oldEntry = oldTracker.entry(for: panel.detail)
        let oldBinding = Binding<Bool>.presented({ narrowDetailShown(app: app, panel: panel) },
                                                 closed: { narrowDetailClosed(panel: panel, shown: oldEntry?.detail) })
        _ = oldTracker.entry(for: nil)   // 広い幅へ替わって、描き直しで箱を捨てる
        panel.open(id: app.store.items[1].id)   // 狭い幅へ戻った後、別の詳細を出す（新しい箱）
        let now = try XCTUnwrap(panel.detail)
        let newTracker = NarrowDetailTracker()
        _ = newTracker.entry(for: now)
        oldBinding.wrappedValue = false   // 古い Binding の「閉じた」
        XCTAssertTrue(panel.detail === now, "古い「閉じた」で、今の詳細は残る")
    }

    /// 巡回中の詳細の「1 / 2」（目印は、広い幅と狭い幅で同じ値）。次へ進むと「2 / 2」。一覧に戻ると出ない
    func testTourPositionLabelInBothWidths() async throws {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("A"))
        held.append(app)
        link.emit(.message(jmsg("snapshot", ["decisions": .array([pickerItem("d0"), pickerItem("d1")])])))
        try await waitFor { app.store.items.count == 2 }
        let panel = DecisionsPanelModel(app: app)
        let voice = VoiceModel(app: app)
        let screen = ScreenModel(app: app)
        held.append(panel); held.append(voice); held.append(screen)
        let box = WidthBox()
        box.width = .regular
        let window = try mountLayoutWithRealPanel(box, app: app, screen: screen, panel: panel, voice: voice)
        app.setDecisionsShown(true)
        panel.startTour()
        await assertUntil("前提: 巡回の詳細が開いている") { panel.detail != nil }
        await assertUntil("広い幅で、1 / 2 が出る") { findMarks("mark.decisions.tour.position", in: window).first?.accessibilityLabel == "1 / 2" }
        box.width = .compact
        await assertUntil("狭い幅で、1 / 2 が出る") { app.ui.compactWidth && findMarks("mark.decisions.tour.position", in: window).first?.accessibilityLabel == "1 / 2" }
        try XCTUnwrap(panel.detail).later()
        await assertUntil("次へ進んで、2 / 2 が出る") { findMarks("mark.decisions.tour.position", in: window).first?.accessibilityLabel == "2 / 2" }
        box.width = .regular   // 広い幅に戻して、画面の「戻る」（decisions.back）を押す
        await assertUntil("広い幅に戻る") { !app.ui.compactWidth }
        let backPressed = await testPress("decisions.back", in: window)
        XCTAssertTrue(backPressed, "（前提）画面の「戻る」が押せる")
        await assertUntil("一覧に戻ると、位置は出ない") { findMarks("mark.decisions.tour.position", in: window).isEmpty }
    }

    /// 一覧の上のボタン: 「2件を順に見る」→ 押して巡回中は出ない → 戻ると「続きを見る（残り 2件）」
    func testTourListButtonLabelsFollowTheTour() async throws {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("A"))
        held.append(app)
        link.emit(.message(jmsg("snapshot", ["decisions": .array([pickerItem("d0"), pickerItem("d1")])])))
        try await waitFor { app.store.items.count == 2 }
        let panel = DecisionsPanelModel(app: app)
        let voice = VoiceModel(app: app)
        let screen = ScreenModel(app: app)
        held.append(panel); held.append(voice); held.append(screen)
        let box = WidthBox()
        box.width = .regular
        let window = try mountLayoutWithRealPanel(box, app: app, screen: screen, panel: panel, voice: voice)
        app.setDecisionsShown(true)
        await assertUntil("前提: 一覧に、始めるボタンが出ている") { findMarks("mark.decisions.tour.start", in: window).first?.accessibilityLabel == "2件を順に見る" }
        panel.startTour()
        await assertUntil("巡回中は、ボタンが出ない") { findMarks("mark.decisions.tour.start", in: window).isEmpty }
        let backPressed = await testPress("decisions.back", in: window)   // 画面の「戻る」（decisions.back）
        XCTAssertTrue(backPressed, "（前提）画面の「戻る」が押せる")
        await assertUntil("戻ると、続きのボタンが出る") { findMarks("mark.decisions.tour.start", in: window).first?.accessibilityLabel == "続きを見る（残り 2件）" }
    }
}
