import XCTest
import SwiftUI
import UIKit
import PhotosUI
@testable import Ikesu
import IkesuCore
import IkesuLink
import IkesuProtocol
import IkesuFeatures

/// 判断待ちのパネル・詳細の画面の試験。偽の接続・偽の音声は IkesuKit の試験と同じ物。
/// SwiftUI の識別子は見えないので、見る物は、目印（mark.decisions.answer の枠）・UITextView の実体・presentedViewController・モデルの値・link.sent。
@MainActor final class DecisionDetailViewTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = try makeTempFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// 判断待ちの1件（一覧の項目）。選択肢は2つ。allowText・locked・readOnly は、項目の値で決める
    private func decisionItem(_ id: String, allowText: Bool = true, locked: Bool = false, readOnly: Bool = false, title: String? = nil) -> JSONValue {
        .object([
            "id": .string(id), "title": .string(title ?? "題 \(id)"), "notify": .bool(true),
            "options": .array([.object(["id": .string("o1"), "label": .string("L1")]),
                               .object(["id": .string("o2"), "label": .string("L2")])]),
            "allow_text": .bool(allowText), "multi_select": .bool(false), "media_items": .array([]),
            "location": .string("場所 \(id)"), "kind": .string("agent_prompt"),
            "locked": .bool(locked), "offline_readonly": .bool(readOnly),
        ])
    }

    /// 起動して、判断待ちを入れ、パネルを作る。items の先頭を開く用の id も返す
    private func fixture(_ items: [JSONValue]) async throws -> (AppModel, World, FakeLink, DecisionsPanelModel, VoiceModel) {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("A"))
        link.emit(.message(jmsg("snapshot", ["decisions": .array(items)])))
        try await waitFor { app.store.items.count == items.count }
        return (app, w, link, DecisionsPanelModel(app: app), VoiceModel(app: app))
    }

    /// 窓の中から UITextView を探す（深さ優先）
    private func findTextView(in window: UIWindow) -> UITextView? {
        var stack: [UIView] = window.subviews
        while let view = stack.popLast() {
            if let text = view as? UITextView { return text }
            stack.append(contentsOf: view.subviews)
        }
        return nil
    }

    /// 出ている写真の選ぶ画面を、提示の鎖（presentedViewController と子）から探す
    private func findPicker(_ window: UIWindow) -> PHPickerViewController? {
        var stack: [UIViewController] = window.rootViewController.map { [$0] } ?? []
        while let vc = stack.popLast() {
            if let picker = vc as? PHPickerViewController { return picker }
            if let presented = vc.presentedViewController { stack.append(presented) }
            stack.append(contentsOf: vc.children)
        }
        return nil
    }

    private func presentedIsNil(_ window: UIWindow) -> Bool {
        window.rootViewController?.presentedViewController == nil
    }

    /// 詳細の回答の目印の、窓の中での上端（y）。無ければ nil
    private func answerMarkMinY(_ window: UIWindow) async -> CGFloat? {
        guard let mark = await testMarkAppears("mark.decisions.answer", in: window) else { return nil }
        return mark.convert(mark.bounds, to: window).minY
    }

    // MARK: 一覧・詳細の出し方と文中の URL

    /// 文中の URL: http・https だけがリンクになる
    func testLinkifiedOnlyWebSchemes() {
        let text = "a https://example.com/x b ftp://example.com/y c javascript:alert(1)"
        let linked = DecisionDetailView.linkified(text)
        let links = linked.runs.compactMap { run -> String? in
            guard let url = run.link else { return nil }
            return "\(url.absoluteString)|\(String(linked[run.range].characters))"
        }
        XCTAssertEqual(links, ["https://example.com/x|https://example.com/x"], "リンクの範囲も、URL の文字と同じ")
    }

    /// 撮った写真は JPEG にできる（撮る画面の load が使う）
    func testCameraJPEGEncodesImage() async {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let data = await CameraJPEG.encode(image)
        XCTAssertEqual(data?.prefix(2), Data([0xFF, 0xD8]))
    }

    /// 添付の残りの枚数だけ、写真を選ぶ画面の上限になる（2枚付いていれば、2枚まで）
    func testPickerLimitIsRemainingSlots() async throws {
        let (app, _, _, panel, voice) = try await fixture([decisionItem("d0")])
        panel.open(id: app.store.items[0].id)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { window.isHidden = true }
        _ = await answerMarkMinY(window)
        let detail = try XCTUnwrap(panel.detail)
        detail.draft = Draft(options: [], text: "", images: [Data([1]), Data([2])])
        detail.onPickPhoto?()
        let presented = await settle { self.findPicker(window) != nil }
        XCTAssertTrue(presented)
        XCTAssertEqual(findPicker(window)?.configuration.selectionLimit, 2)
        XCTAssertEqual(findPicker(window)?.configuration.metadataOptions, [.removeLocation, .removeCaptions], "出ている画面が、撮影場所と説明文を除く設定になっている")
        window.rootViewController?.presentedViewController?.dismiss(animated: false)
    }

    /// 一覧だけでは回答の目印が出ず、詳細を開くと出る
    func testAnswerMarkOnlyWhenDetailOpen() async throws {
        let (app, _, _, panel, voice) = try await fixture([decisionItem("d0")])
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { window.isHidden = true }
        let noMark = await answerMarkMinY(window)
        XCTAssertNil(noMark, "対照: 一覧だけでは出ない")
        panel.open(id: app.store.items[0].id)
        let mark = await answerMarkMinY(window)
        XCTAssertNotNil(mark)
    }

    /// 文字を最大の大きさにしても載る（目印が出る）。iPhone 幅と iPad 幅の両方
    func testDetailFitsAtLargestTextAndBothWidths() async throws {
        let (app, _, _, panel, voice) = try await fixture([decisionItem("d0")])
        panel.open(id: app.store.items[0].id)
        for width in [CGFloat(375), CGFloat(380), CGFloat(1024)] {
            let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice)
                .frame(width: width, height: 800)
                .environment(\.dynamicTypeSize, .accessibility5))
            defer { window.isHidden = true }
            let mark = await answerMarkMinY(window)
            XCTAssertNotNil(mark, "幅 \(width)")
            let later = await testMarkAppears("mark.decisions.later", in: window)
            XCTAssertNotNil(later, "幅 \(width): あとで が出る")
        }
    }

    // MARK: 選ぶ画面を詳細から出す

    /// 「写真を選ぶ」の閉包を呼ぶと、選ぶ画面が出て、pickerShown が true になる
    func testPickPhotoFromDetailShowsPicker() async throws {
        let (app, _, _, panel, voice) = try await fixture([decisionItem("d0")])
        panel.open(id: app.store.items[0].id)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { window.isHidden = true }
        _ = await answerMarkMinY(window)
        panel.detail?.onPickPhoto?()
        let shown = await settle { app.ui.pickerShown }
        XCTAssertTrue(shown)
        let presented = await settle { window.rootViewController?.presentedViewController != nil }
        XCTAssertTrue(presented)
        window.rootViewController?.presentedViewController?.dismiss(animated: false)
    }

    /// 添付が4枚のとき、閉包を呼んでも選ぶ画面は出ない（対照は、上の試験）
    func testFourAttachmentsBlockPicker() async throws {
        let (app, _, _, panel, voice) = try await fixture([decisionItem("d0")])
        panel.open(id: app.store.items[0].id)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { window.isHidden = true }
        _ = await answerMarkMinY(window)
        let detail = try XCTUnwrap(panel.detail)
        detail.draft = Draft(options: [], text: "", images: [Data([1]), Data([2]), Data([3]), Data([4])])
        detail.onPickPhoto?()
        let never = await staysFalse { app.ui.pickerShown }
        XCTAssertTrue(never)
        XCTAssertTrue(presentedIsNil(window))
    }

    /// 選ぶ画面を出したまま別の判断待ちを開くと、選ぶ画面が閉じ、pickerShown が false。同じ判断待ちを開き直しても出ない
    func testOpeningAnotherDecisionClosesPicker() async throws {
        let (app, _, _, panel, voice) = try await fixture([decisionItem("d0"), decisionItem("d1")])
        let (first, second) = (app.store.items[0].id, app.store.items[1].id)
        panel.open(id: first)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { window.isHidden = true }
        _ = await answerMarkMinY(window)
        panel.detail?.onPickPhoto?()
        let presented = await settle { window.rootViewController?.presentedViewController != nil }
        XCTAssertTrue(presented)
        panel.open(id: second)
        let closed = await settle { presentedIsNil(window) && !app.ui.pickerShown }
        XCTAssertTrue(closed)
        panel.open(id: first)
        _ = await answerMarkMinY(window)
        let stays = await staysFalse { !presentedIsNil(window) || app.ui.pickerShown }
        XCTAssertTrue(stays, "開き直しても、また出ない")
    }

    // MARK: コメント（UITextView の実体で見る）

    /// コメントに入れた文字は、判断待ちの下書きに入る。一覧が変わっても、同じ UITextView の実体・同じ文字のまま
    func testCommentTextSurvivesSnapshotChange() async throws {
        let (app, _, link, panel, voice) = try await fixture([decisionItem("d0")])
        panel.open(id: app.store.items[0].id)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { window.isHidden = true }
        _ = await answerMarkMinY(window)
        let view = try XCTUnwrap(findTextView(in: window), "コメントの欄がある（対照）")
        view.insertText("ほげ")
        let typed = await settle { panel.detail?.draft.text == "ほげ" }
        XCTAssertTrue(typed)
        let detail = panel.detail
        link.emit(.message(jmsg("snapshot", ["decisions": .array([decisionItem("d0"), decisionItem("d1")])])))
        try await waitFor { app.store.items.count == 2 }
        let same = findTextView(in: window)
        XCTAssertTrue(same === view, "同じ UITextView の実体のまま")
        XCTAssertEqual(same?.text, "ほげ")
        XCTAssertTrue(panel.detail === detail)
        XCTAssertEqual(panel.detail?.draft.text, "ほげ")
    }

    /// コメントを打っている途中で、閲覧のみの帯が足され・質問のラベルが足されても、同じ UITextView の実体・同じ文字・同じ詳細のまま
    func testCommentEditorSurvivesBannerAndQuestionLabelChanges() async throws {
        let (app, _, link, panel, voice) = try await fixture([decisionItem("d0")])
        panel.open(id: app.store.items[0].id)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { window.isHidden = true }
        _ = await answerMarkMinY(window)
        let view = try XCTUnwrap(findTextView(in: window), "コメントの欄がある（対照）")
        // 本当に編集を始める（第一応答者になり、文字を打つ）。カーソルは文の途中（「途」と「中」の間）に置く
        window.makeKey()
        XCTAssertTrue(view.becomeFirstResponder(), "前提: 編集を始められる")
        let editing = await settle { view.isFirstResponder }
        XCTAssertTrue(editing, "前提: 第一応答者になっている")
        view.insertText("途中の文")
        view.selectedRange = NSRange(location: 1, length: 0)
        let typed = await settle { panel.detail?.draft.text == "途中の文" }
        XCTAssertTrue(typed)
        let detail = panel.detail
        let caret = view.selectedRange
        // 質問のラベルだけを足す（欄は編集できるまま）。ラベルの印が窓に出るまで待つ（欄の位置では待たない）
        guard case .object(var withQuestion) = decisionItem("d0") else { return XCTFail("形") }
        withQuestion["question_label"] = .string("質問です")
        link.emit(.message(jmsg("snapshot", ["decisions": .array([.object(withQuestion)])])))
        let label = await testMarkAppears("mark.decisions.question", in: window)
        XCTAssertNotNil(label, "質問のラベルが窓に出る")
        XCTAssertTrue(findTextView(in: window) === view, "質問のラベルが足されても、同じ UITextView の実体")
        XCTAssertEqual(view.text, "途中の文")
        XCTAssertEqual(view.selectedRange, caret, "カーソルの位置は文の途中のまま")
        XCTAssertTrue(view.isFirstResponder, "編集できるまま、第一応答者")
        // 閲覧のみの帯を足す（欄は無効になる）。帯の印が出るまで待つ。質問のラベルは残る
        var withBanner = withQuestion
        withBanner["offline_readonly"] = .bool(true)
        link.emit(.message(jmsg("snapshot", ["decisions": .array([.object(withBanner)])])))
        let banner = await testMarkAppears("mark.decisions.readonly", in: window)
        XCTAssertNotNil(banner, "閲覧のみの帯が窓に出る")
        let labelStill = await testMarkAppears("mark.decisions.question", in: window)
        XCTAssertNotNil(labelStill, "閲覧のみの帯を足しても、質問のラベルは残る")
        XCTAssertTrue(findTextView(in: window) === view, "閲覧のみの帯が足されても、同じ UITextView の実体")
        XCTAssertEqual(findTextView(in: window)?.text, "途中の文")
        // SwiftUI の .disabled は UITextView の isEditable を変えない（上の読み取りの試験と同じ）。書けないことを、文字で見る
        view.insertText("x")
        let untouched = await staysFalse { panel.detail?.draft.text == "途中の文x" }
        XCTAssertTrue(untouched, "閲覧のみになった欄では、打っても下書きに入らない")
        XCTAssertEqual(findTextView(in: window)?.text, "途中の文", "欄の文字は元のまま")
        XCTAssertTrue(panel.detail === detail, "同じ詳細のまま")
    }

    /// 部品の名前（id）は、並びの番号ではなく部品の中身で決まる。閲覧のみの帯と質問のラベルが足された後も、
    /// 足す前からあった同じ部品は、同じ id のまま。見出しの id は heading で、読み上げを始める部品は1つだけ。
    /// （位置の番号に戻すと、帯が前に入った時に、足す前の部品の id が変わって、この試験が落ちる）
    func testPartIdsStayWhenBannerAndQuestionLabelAreAdded() throws {
        let before = DecisionPresentation.parts(item: decisionItem("d0"), locked: false, readOnly: false, connected: true)
        guard case .object(var withQuestion) = decisionItem("d0", readOnly: true) else { return XCTFail("形") }
        withQuestion["question_label"] = .string("質問です")
        let after = DecisionPresentation.parts(item: .object(withQuestion), locked: false, readOnly: true, connected: true)
        XCTAssertTrue(before.contains { if case .heading = $0 { return true }; return false }, "対照: 足す前に見出しがある")
        XCTAssertTrue(after.contains { if case .readOnlyBanner = $0 { return true }; return false }, "前提: 足した後に帯がある")
        XCTAssertTrue(after.contains { if case .questionLabel = $0 { return true }; return false }, "前提: 足した後に質問のラベルがある")

        let beforeIndexed = DecisionDetailView.indexedParts(before)
        let afterIndexed = DecisionDetailView.indexedParts(after)
        for old in beforeIndexed {
            let same = try XCTUnwrap(afterIndexed.first { $0.part == old.part }, "足した後も同じ部品がある: \(old.part)")
            XCTAssertEqual(same.id, old.id, "足す前からあった部品の id が、足した後も同じ: \(old.part)")
        }
        let headings = afterIndexed.filter { if case .heading = $0.part { return true }; return false }
        XCTAssertEqual(headings.map(\.id), ["heading"], "見出しの id は heading")
        XCTAssertEqual(afterIndexed.filter(\.spokenStart).count, 1, "読み上げを始める部品は1つだけ")
        XCTAssertEqual(afterIndexed.first(where: \.spokenStart)?.id, "heading", "読み上げは見出しから")
    }

    /// 読み上げの焦点の試験の土台: 判断待ちが2つ。幅は狭い（シート）か広い（横に並ぶ）
    private func focusFixture(compact: Bool) async throws -> (AppModel, FakeLink, DecisionsPanelModel, VoiceModel) {
        let (app, _, link, panel, voice) = try await fixture([decisionItem("d0"), decisionItem("d1")])
        app.setDecisionsShown(true)
        ScreenModel(app: app).panelLayoutChanged(shown: true, compactWidth: compact)
        return (app, link, panel, voice)
    }

    /// 少し置く（状態が増えないことを見るため。増えるなら、この間に増える）
    private func quiet() async { try? await Task.sleep(for: .milliseconds(300)) }

    /// 開いた判断待ちは、読み上げの焦点を1回だけ入れる（詳細1つにつき1回）。別の判断待ちを開くと、新しい詳細で、また1回入る
    func testFocusEntersOnceWhenDetailOpens() async throws {
        let (app, _, panel, voice) = try await focusFixture(compact: false)
        panel.open(id: app.store.items[0].id)
        let detail = try XCTUnwrap(panel.detail)
        XCTAssertEqual(detail.headingFocusEntries, 0, "前提: まだ入れていない")
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { window.isHidden = true }
        let entered = await settle { detail.headingFocusEntries == 1 }
        XCTAssertTrue(entered, "開いた時に、読み上げの焦点を1回入れた")
        await quiet()
        XCTAssertEqual(detail.headingFocusEntries, 1, "少し置いても、増えない")
    }

    /// 同じ詳細を、画面として作り直しても増えない（開き直しと同じ。詳細の印は、詳細のモデルが持つ）
    func testFocusNotEnteredAgainWhenSameDetailIsMountedAgain() async throws {
        let (app, _, panel, voice) = try await focusFixture(compact: false)
        panel.open(id: app.store.items[0].id)
        let detail = try XCTUnwrap(panel.detail)
        let first = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { first.isHidden = true }
        let entered = await settle { detail.headingFocusEntries == 1 }
        XCTAssertTrue(entered, "前提: 最初に1回入った")
        let again = try mountDetailView(app, detail, voice, height: 800).0
        defer { again.isHidden = true }
        await quiet()
        XCTAssertEqual(detail.headingFocusEntries, 1, "作り直しても増えない")
    }

    /// 同じパネルの中で別の判断待ちへ替えると、その詳細で1回入る（実際のパネルの中で替える）
    func testFocusEntersOnceForAnotherDetailInTheSamePanel() async throws {
        let (app, _, panel, voice) = try await focusFixture(compact: false)
        panel.open(id: app.store.items[0].id)
        let first = try XCTUnwrap(panel.detail)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { window.isHidden = true }
        let firstEntered = await settle { first.headingFocusEntries == 1 }
        XCTAssertTrue(firstEntered, "前提: 最初の詳細で1回")
        panel.open(id: app.store.items[1].id)
        let second = try XCTUnwrap(panel.detail)
        XCTAssertFalse(second === first)
        let secondEntered = await settle { second.headingFocusEntries == 1 }
        XCTAssertTrue(secondEntered, "別の詳細では、新しく1回入る")
        await quiet()
        XCTAssertEqual(first.headingFocusEntries, 1, "前の詳細の数は変わらない")
        XCTAssertEqual(second.headingFocusEntries, 1)
    }

    /// 一覧の更新では、入れ直さない（詳細は開いたまま。鍵も変わらない）
    func testListUpdateDoesNotEnterFocusAgain() async throws {
        let (app, link, panel, voice) = try await focusFixture(compact: false)
        panel.open(id: app.store.items[0].id)
        let detail = try XCTUnwrap(panel.detail)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { window.isHidden = true }
        let entered = await settle { detail.headingFocusEntries == 1 }
        XCTAssertTrue(entered, "前提: 最初に1回入った")
        link.emit(.message(jmsg("snapshot", ["decisions": .array([decisionItem("d0"), decisionItem("d1"), decisionItem("d2")])])))
        try await waitFor { app.store.items.count == 3 }
        await quiet()
        XCTAssertTrue(panel.detail === detail, "詳細は開いたまま")
        XCTAssertEqual(detail.headingFocusEntries, 1, "一覧が変わっても増えない")
    }

    /// 一覧の途中（先頭）に新しい質問が入っても、後ろの行は同じ部品のまま（行の識別子は並びの位置を含まない）。
    /// 見方: 行の目印（mark.decisions.rowid.<id>）の View の同一性。壊し方: 行の識別子を「位置 + id」に戻すと、後ろの行が別の行になって作り直され、落ちる
    func testRowSurvivesAnInsertionAbove() async throws {
        let (app, world, link, panel, _) = try await fixture([decisionItem("d1"), decisionItem("d2")])
        let window = try mountForTest(DecisionListView(panel: panel).frame(width: 375, height: 800).environment(\.dynamicTypeSize, .large))
        defer { window.isHidden = true; _ = world }   // 窓の寿命の間は、接続（World）を生かしておく
        await settle()
        let rowBeforeFound = await testMarkAppears("mark.decisions.rowid.A~d2", in: window)
        let seen = findViews(in: window) { ($0.accessibilityIdentifier ?? "").hasPrefix("mark.decisions") }.map { $0.accessibilityIdentifier ?? "" }
        let rowBefore = try XCTUnwrap(rowBeforeFound, "前提: d2 の行が窓にある（目印: \(seen)・件数: \(app.store.items.count)）")
        link.emit(.message(jmsg("snapshot", ["decisions": .array([decisionItem("d0"), decisionItem("d1"), decisionItem("d2")])])))
        try await waitFor { app.store.items.count == 3 }
        let inserted = await testMarkAppears("mark.decisions.rowid.A~d0", in: window)
        XCTAssertNotNil(inserted, "対照: 先頭に新しい行が描かれた（描かれる前の古い画面を見ていない）")
        let rowAfterFound = findViews(in: window) { $0.accessibilityIdentifier == "mark.decisions.rowid.A~d2" }.first
        let rowAfter = try XCTUnwrap(rowAfterFound, "d2 の行が、まだ窓にある")
        XCTAssertTrue(rowAfter === rowBefore, "上に1件入っても、d2 の行は作り直されない")
    }

    /// 幅を広い・狭い・広いと替えても（画面が作り直されても）増えない
    func testWidthRoundTripDoesNotEnterFocusAgain() async throws {
        let (rig, panel, voice) = try await overlapFixture()
        let app = rig.app
        app.setDecisionsShown(true)
        let detail = try XCTUnwrap(panel.detail)
        let box = WidthBox()
        let window = try mountForTest(WidthHost(box: box, content: Color.clear
            .modifier(AdaptiveLayout(app: app, screen: ScreenModel(app: app),
                                     panel: DecisionsPanel(app: app, panel: panel, voice: voice)
                                        .modifier(OverlayPresenter(app: app, viewer: rig.viewer, host: .panel))))
            .modifier(OverlayPresenter(app: app, viewer: rig.viewer, host: .root))))
        defer { window.isHidden = true }
        for width in [UserInterfaceSizeClass.regular, .compact, .regular] {
            box.width = width
            let compact = width == .compact
            let switched = await stableFor5Frames { (window.rootViewController?.presentedViewController != nil) == compact }
            XCTAssertTrue(switched, "\(width): 幅の切り替えが移り終わる")
            XCTAssertTrue(panel.detail === detail, "\(width): 詳細は開いたまま")
        }
        XCTAssertEqual(detail.headingFocusEntries, 1, "幅を往復しても、初めの1回だけ")
    }

    /// 狭い幅（シート）で、判断待ちが鍵がかかる・解かれるたびに、見出しへ入れる（1回ずつ）
    func testCompactLockAndUnlockEachEnterFocusOnce() async throws {
        let (app, link, panel, voice) = try await focusFixture(compact: true)
        panel.open(id: app.store.items[0].id)
        let detail = try XCTUnwrap(panel.detail)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { window.isHidden = true }
        let opened = await settle { detail.headingFocusEntries == 1 }
        XCTAssertTrue(opened, "前提: 開いた時に1回")
        link.emit(.message(jmsg("snapshot", ["decisions": .array([decisionItem("d0", locked: true), decisionItem("d1")])])))
        try await waitFor { detail.locked }
        let lockedEntered = await settle { detail.headingFocusEntries == 2 }
        XCTAssertTrue(lockedEntered, "狭い幅で鍵がかかった時に、1回入る")
        link.emit(.message(jmsg("snapshot", ["decisions": .array([decisionItem("d0"), decisionItem("d1")])])))
        try await waitFor { !detail.locked }
        let unlockedEntered = await settle { detail.headingFocusEntries == 3 }
        XCTAssertTrue(unlockedEntered, "解かれた時に、また1回入る")
    }

    /// 広い幅（PC の画面と横に並ぶ）では、鍵が変わっても読み上げの位置を奪わない（PC の画面を読んでいるかもしれないため）
    func testWideLockAndUnlockDoNotMoveFocus() async throws {
        let (app, link, panel, voice) = try await focusFixture(compact: false)
        panel.open(id: app.store.items[0].id)
        let detail = try XCTUnwrap(panel.detail)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { window.isHidden = true }
        let opened = await settle { detail.headingFocusEntries == 1 }
        XCTAssertTrue(opened, "前提: 開いた時に1回")
        link.emit(.message(jmsg("snapshot", ["decisions": .array([decisionItem("d0", locked: true), decisionItem("d1")])])))
        try await waitFor { detail.locked }
        await quiet()
        link.emit(.message(jmsg("snapshot", ["decisions": .array([decisionItem("d0"), decisionItem("d1")])])))
        try await waitFor { !detail.locked }
        await quiet()
        XCTAssertEqual(detail.headingFocusEntries, 1, "広い幅では、鍵の変化で動かさない")
    }


    /// 詳細の画面は、読み上げの焦点を既定の焦点（accessibilityDefaultFocus）で入れない（一覧の更新・幅の切り替えで焦点が動かないように、明示の代入だけで動かす）
    func testNoDefaultFocusModifierInDetailView() throws {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()   // AppTests → apps/ios
            .appendingPathComponent("App/Views/Decisions/DecisionDetailView.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        XCTAssertFalse(text.contains("accessibilityDefaultFocus"), "既定の焦点を使わない")
        XCTAssertTrue(text.contains("accessibilityFocused($spokenHeading)"), "対照: 明示の焦点は付いている")
        // 読み上げの焦点への代入は1か所だけ（enterSpokenHeading の中）。VoiceOver が動かない試験からは見えないので、ソースの文字で見る
        XCTAssertEqual(text.components(separatedBy: "spokenHeading = true").count - 1, 1, "代入は1か所だけ")
        let start = try XCTUnwrap(text.range(of: "private func enterSpokenHeading() {"))
        let rest = text[start.upperBound...]
        let end = try XCTUnwrap(rest.range(of: "\n    }\n"))
        XCTAssertTrue(rest[..<end.lowerBound].contains("spokenHeading = true"), "その1か所は enterSpokenHeading の中")
    }

    /// コメントの欄にフォーカスがあると commentFocused が true。詳細を閉じると false
    func testCommentFocusReportsToApp() async throws {
        let (app, _, _, panel, voice) = try await fixture([decisionItem("d0")])
        panel.open(id: app.store.items[0].id)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { window.isHidden = true }
        _ = await answerMarkMinY(window)
        window.makeKeyAndVisible()
        let view = try XCTUnwrap(findTextView(in: window))
        _ = view.becomeFirstResponder()
        let focused = await settle { app.ui.commentFocused }
        XCTAssertTrue(focused)
        panel.closeDetail()
        let unfocused = await settle { !app.ui.commentFocused }
        XCTAssertTrue(unfocused)
    }

    /// allow_text が false の項目には、コメントの欄が無い（対照: ふつうの項目では在る）
    func testNoCommentAreaWhenTextNotAllowed() async throws {
        let (app, _, _, panel, voice) = try await fixture([decisionItem("d0", allowText: false), decisionItem("d1")])
        panel.open(id: app.store.items[0].id)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { window.isHidden = true }
        _ = await answerMarkMinY(window)
        XCTAssertNil(findTextView(in: window))
        panel.open(id: app.store.items[1].id)
        _ = await settle { findTextView(in: window) != nil }
        XCTAssertNotNil(findTextView(in: window), "対照")
    }

    /// 鍵をかけた後に、前の回答の失敗の文（PC が返した文）は、詳細を開き直しても画面に出ない。解除しても出ない。
    /// 失敗の文の行には目印（mark.decisions.failure）を付けてあり、その目印が出ないことで「出ていない」を見る（文字の中身は SwiftUI の Text から読めない）
    func testFailedTextFromPCIsNotShownAfterLock() async throws {
        let (app, w, link, panel, voice) = try await fixture([decisionItem("d0")])
        panel.open(id: app.store.items[0].id)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { window.isHidden = true }
        let secret = "PC だけが知る失敗の文 d0"
        let detail = try XCTUnwrap(panel.detail)
        var filled = detail.draft   // 送る中身のある回答（空の回答は PC へ送る前に止まる）
        filled.options = ["o1"]
        detail.draft = filled
        detail.answer(voiceBusy: false)
        try await waitFor { link.sent.contains { $0["type"]?.stringValue == "answer" } }
        let sequence = try XCTUnwrap(link.sent.last { $0["type"]?.stringValue == "answer" }?["sequence"]?.stringValue)
        link.emit(.message(jmsg("answer_result", ["sequence": .string(sequence), "status": .string("failed"), "message": .string(secret)])))
        try await waitFor { detail.status == .failed(secret) }
        let shownBefore = await testMarkAppears("mark.decisions.failure", in: window)
        XCTAssertNotNil(shownBefore, "対照: 鍵がかかる前は、失敗の文の行が出ている")

        link.emit(.message(jmsg("operate_expired")))
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        panel.open(id: app.store.items[0].id)
        let reopened = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { reopened.isHidden = true }
        let lockedMark = await testMarkAppears("mark.decisions.locked", in: reopened)
        XCTAssertNotNil(lockedMark, "対照: 開き直した詳細は、鍵の表示が出ている")
        let failureGone = await testMarkDisappears("mark.decisions.failure", in: reopened)
        XCTAssertTrue(failureGone, "鍵の間は、失敗の文の行を出さない")
        XCTAssertEqual(try XCTUnwrap(panel.detail).status, .idle, "モデルにも、失敗の文が残らない")

        let signed = w.key.signing.calls
        app.unlockTapped()
        try await waitFor { w.key.signing.calls == signed + 1 && link.sent.contains { $0["type"]?.stringValue == "operate" } }
        link.emit(.message(jmsg("operate_ok")))
        try await waitFor { app.connections.sources["A"]?.auth == .operable }
        let stillGone = await testMarkDisappears("mark.decisions.failure", in: reopened)
        XCTAssertTrue(stillGone, "解除した後も、失敗の文は戻らない")
    }

    /// 鍵がかかっている（見出しだけ）項目には、コメントの欄が無い
    func testNoCommentAreaWhenLocked() async throws {
        let (app, _, _, panel, voice) = try await fixture([decisionItem("d0", locked: true)])
        panel.open(id: app.store.items[0].id)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { window.isHidden = true }
        let note = await testMarkAppears("mark.decisions.locked", in: window)
        XCTAssertNotNil(note, "鍵の表示が出る")
        XCTAssertTrue(panel.detail?.locked ?? false)
        XCTAssertNil(findTextView(in: window))
    }

    /// 鍵がかかっている間は「回答する」「あとで」を出さない。かかっていなければ出し、鍵の表示は出さない
    func testAnswerControlsAreHiddenWhileLocked() async throws {
        for locked in [true, false] {
            let (app, _, _, panel, voice) = try await fixture([decisionItem("d0", locked: locked)])
            panel.open(id: app.store.items[0].id)
            let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
            defer { window.isHidden = true }
            let expected = await testMarkAppears(locked ? "mark.decisions.locked" : "mark.decisions.answer", in: window)
            XCTAssertNotNil(expected, "locked = \(locked)")
            let other = await testMarkDisappears(locked ? "mark.decisions.answer" : "mark.decisions.locked", in: window)
            XCTAssertTrue(other, "locked = \(locked)")
        }
    }

    /// 閲覧のみの項目では、欄は在るが書けない（下書きは変わらない。UITextView の編集の印は SwiftUI の .disabled では変わらないので見ない）
    func testReadOnlyCommentCannotBeTyped() async throws {
        let (app, _, _, panel, voice) = try await fixture([decisionItem("d0", readOnly: true)])
        panel.open(id: app.store.items[0].id)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { window.isHidden = true }
        _ = await answerMarkMinY(window)
        let view = try XCTUnwrap(findTextView(in: window))
        // SwiftUI の .disabled は UITextView の isEditable・isUserInteractionEnabled を変えない（実物で確かめた）。
        // 書けないのは、モデルの下書きの setter が canEdit で止めることと、タッチを通さないこと（allowsHitTesting）による
        XCTAssertTrue(view.isEditable)
        view.insertText("x")
        let untouched = await staysFalse { panel.detail?.draft.text == "x" }
        XCTAssertTrue(untouched)
    }

    /// 回答を送っている間（.sending）も、欄は書けない
    func testCommentCannotBeTypedWhileSending() async throws {
        let (app, _, link, panel, voice) = try await fixture([decisionItem("d0")])
        panel.open(id: app.store.items[0].id)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { window.isHidden = true }
        _ = await answerMarkMinY(window)
        let detail = try XCTUnwrap(panel.detail)
        var filled = detail.draft   // 送る中身のある回答（空の回答は PC へ送る前に止まる）
        filled.options = ["o1"]
        detail.draft = filled
        detail.answer(voiceBusy: false)
        XCTAssertTrue(link.sent.contains { $0.string("type") == "answer" }, "対照: 送った")
        let view = try XCTUnwrap(findTextView(in: window))
        view.insertText("x")
        let untouched = await staysFalse { detail.draft.text == "x" }
        XCTAssertTrue(untouched)
    }

    /// 途中の文字は、この判断待ちのコメントを録音している間、欄の下に出る。下書き（detail.draft）にも欄の文字にも入らない。取り消すと消える
    func testCommentPartialShowsBesideEditorAndNeverEntersDraft() async throws {
        let (app, w, _, panel, voice) = try await fixture([decisionItem("d0")])
        panel.open(id: app.store.items[0].id)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { window.isHidden = true }
        _ = await answerMarkMinY(window)
        let detail = try XCTUnwrap(panel.detail)
        voice.startForComment(detail)
        let recording = await settle { voice.state == .recording }
        XCTAssertTrue(recording, "前提: 録音が始まった")
        w.speech.partial("途中の文")
        let shown = await testMarkAppears("mark.decisions.voice.partial", in: window)
        XCTAssertNotNil(shown, "途中の文字が、欄の下に出る")
        XCTAssertEqual(detail.draft.text, "", "下書きには入らない")
        XCTAssertEqual(findTextView(in: window)?.text, "", "欄（UITextView）の文字にも入らない")
        voice.cancel()
        let gone = await testMarkDisappears("mark.decisions.voice.partial", in: window)
        XCTAssertTrue(gone, "取り消すと消える")
    }

    /// 途中の文字は、録音の持ち主の判断待ちにだけ出る。持ち主の判断待ちを離れると録音は片付き、その後の文字は、どの判断待ちにも出ない
    func testCommentPartialIsNotShownForAnotherDecision() async throws {
        let (app, w, _, panel, voice) = try await fixture([decisionItem("d0"), decisionItem("d1")])
        panel.open(id: app.store.items[1].id)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { window.isHidden = true }
        _ = await answerMarkMinY(window)
        voice.startForComment(try XCTUnwrap(panel.detail))
        let recording = await settle { voice.state == .recording }
        XCTAssertTrue(recording, "前提: d1 のコメントの録音が始まった")
        w.speech.partial("持ち主の文")
        let shown = await testMarkAppears("mark.decisions.voice.partial", in: window)
        XCTAssertNotNil(shown, "対照: 持ち主の判断待ち（d1）に出ている")
        panel.open(id: app.store.items[0].id)
        _ = await answerMarkMinY(window)
        let stopped = await settle { voice.state == .idle }
        XCTAssertTrue(stopped, "前提: 判断待ちを離れると、録音は片付く")
        w.speech.partial("離れた後の文")
        // 離れた後は、d1 の目印が消える（状態で待つ）。離れた後の文字は、d0 にも出ない（録音は止まっている）
        let gone = await testMarkDisappears("mark.decisions.voice.partial", in: window)
        XCTAssertTrue(gone, "持ち主の判断待ちを離れたら、途中の文字は消え、離れた後の文字は、どの判断待ちにも出ない")
    }

    /// 途中の文字を出すかの判定（持ち主の判定の1つの関数）: 持ち主が今の物の時だけ文字を返し、ほかの判断待ち・画面・持ち主が無い時は nil
    func testPartialOwnerRuleOnlyForCurrentOwner() async throws {
        let (app, w, _, panel, voice) = try await fixture([decisionItem("d0"), decisionItem("d1")])
        panel.open(id: app.store.items[1].id)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { window.isHidden = true }
        _ = await answerMarkMinY(window)
        let d1 = try XCTUnwrap(panel.detail)
        voice.startForComment(d1)
        let recording = await settle { voice.state == .recording }
        XCTAssertTrue(recording, "前提: d1 のコメントの録音が始まった")
        w.speech.partial("持ち主の文")
        let shownText = await settle { voice.partial == "持ち主の文" }
        XCTAssertTrue(shownText, "前提: 途中の文字が届いた")
        XCTAssertEqual(VoiceButton.shownPartial(voice, owner: .comment(decisionId: d1.decisionId)), "持ち主の文", "持ち主の判断待ちには出す")
        XCTAssertNil(VoiceButton.shownPartial(voice, owner: .comment(decisionId: app.store.items[0].id)), "ほかの判断待ちには出さない")
        XCTAssertNil(VoiceButton.shownPartial(voice, owner: .screen(source: "a")), "PC の画面には出さない")
        voice.cancel()
    }

    /// 鍵がかかると、録音は片付き、途中の文字も消える
    func testCommentPartialDisappearsWhenLocked() async throws {
        let (app, w, link, panel, voice) = try await fixture([decisionItem("d0")])
        panel.open(id: app.store.items[0].id)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { window.isHidden = true }
        _ = await answerMarkMinY(window)
        voice.startForComment(try XCTUnwrap(panel.detail))
        let recording = await settle { voice.state == .recording }
        XCTAssertTrue(recording, "前提: 録音が始まった")
        w.speech.partial("鍵の前の文")
        let shown = await testMarkAppears("mark.decisions.voice.partial", in: window)
        XCTAssertNotNil(shown, "対照: 途中の文字が出ている")
        link.emit(.message(jmsg("operate_expired")))
        let gone = await testMarkDisappears("mark.decisions.voice.partial", in: window)
        XCTAssertTrue(gone, "鍵がかかると、途中の文字は消える")
    }

    /// 広い幅: PC の画面（ScreenView）と判断待ちを、本物の AdaptiveLayout に並べる。両方が同じ録音の持ち主（m.voice）を使う
    private func wideScreenAndDecision() async throws -> (World, ScreenModels, UIWindow) {
        let (app, w) = startedApp()
        let link = try await addOperableWithScreen(app, w, "A", terminal: FakeTerminal(w.rec))
        link.emit(.message(jmsg("snapshot", ["decisions": .array([decisionItem("d0")])])))
        try await waitFor { app.store.items.count == 1 }
        let m = ScreenModels(app: app)
        app.setDecisionsShown(true)
        m.panel.open(id: app.store.items[0].id)
        let screen = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        let box = WidthBox()
        // ScreenView は本番の AdaptiveLayout を自分で持つ。ここで足さない（二重の構成にならないように）
        let window = try mountForTest(WidthHost(box: box, content: screen
            .modifier(OverlayPresenter(app: app, viewer: m.viewer, host: .root))))
        // 判断待ちの詳細は、一つだけ出ている（画面の中の判断待ちと、二重に出ない）
        let heading = await testMarkAppears("mark.decisions.heading", in: window)
        XCTAssertNotNil(heading, "前提: 判断待ちの詳細が出ている")
        XCTAssertEqual(findMarks("mark.decisions.heading", in: window).count, 1, "判断待ちの詳細が、二重に出ている")
        return (w, m, window)
    }

    /// PC の画面から録音すると、途中の文字は PC の画面にだけ出る（判断待ちのコメントの欄には出ない）。持ち主の判定を外すと、この試験が落ちる
    func testCommentPartialIsNotShownForScreenRecording() async throws {
        let (w, m, window) = try await wideScreenAndDecision()
        defer { window.isHidden = true }
        m.voice.startForScreen(restoreToInputLine: { _ in })
        let recording = await settle { m.voice.state == .recording }
        XCTAssertTrue(recording, "前提: PC の画面から録音が始まった")
        w.speech.partial("画面の文")
        let shown = await testMarkAppears("mark.screen.voice.partial", in: window)
        XCTAssertNotNil(shown, "前提: 途中の文字が PC の画面に出ている（比べる前に確かめる）")
        XCTAssertTrue(findMarks("mark.decisions.voice.partial", in: window).isEmpty, "判断待ちのコメントの欄には、PC の画面の録音の文字を出さない")
        m.voice.cancel()
    }

    /// 判断待ちのコメントから録音すると、途中の文字は欄の下にだけ出る（PC の画面には出ない）。持ち主の判定を外すと、この試験が落ちる
    func testScreenPartialIsNotShownForCommentRecording() async throws {
        let (w, m, window) = try await wideScreenAndDecision()
        defer { window.isHidden = true }
        let detail = try XCTUnwrap(m.panel.detail)
        m.voice.startForComment(detail)
        let recording = await settle { m.voice.state == .recording }
        XCTAssertTrue(recording, "前提: 判断待ちのコメントから録音が始まった")
        w.speech.partial("コメントの文")
        let shown = await testMarkAppears("mark.decisions.voice.partial", in: window)
        XCTAssertNotNil(shown, "前提: 途中の文字が判断待ちのコメントの欄に出ている（比べる前に確かめる）")
        XCTAssertTrue(findMarks("mark.screen.voice.partial", in: window).isEmpty, "PC の画面には、判断待ちのコメントの録音の文字を出さない")
        m.voice.cancel()
    }

    /// コメントの録音: FakeSpeech で始めて止める → 認識した文字が、下書きと UITextView に出る
    func testCommentVoiceFillsTextView() async throws {
        let (app, w, _, panel, voice) = try await fixture([decisionItem("d0")])
        w.speech.text = "話した"
        panel.open(id: app.store.items[0].id)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice))
        defer { window.isHidden = true }
        _ = await answerMarkMinY(window)
        let detail = try XCTUnwrap(panel.detail)
        voice.startForComment(detail)
        let recording = await settle { voice.state == .recording }
        XCTAssertTrue(recording)
        await voice.stop()
        let filled = await settle { detail.draft.text.contains("話した") }
        XCTAssertTrue(filled)
        let shown = await settle { findTextView(in: window)?.text.contains("話した") ?? false }
        XCTAssertTrue(shown)
    }

    // MARK: 文中の URL（日本語・絵文字・結合文字を挟んでも、リンクの範囲と飛び先が1つずつ合う）

    /// 字を、スカラーの16進の並びで書く（Swift の == は結合文字の並びを同じと見るので、比べるのは必ずこれ）
    private func scalarText(_ text: String) -> String {
        text.unicodeScalars.map { String($0.value, radix: 16, uppercase: true) }.joined(separator: " ")
    }

    /// リンクの1つごとに「範囲の字（スカラー）|飛び先」を、順に並べる
    private func linkDescriptions(_ linked: AttributedString) -> [String] {
        linked.runs.compactMap { run -> String? in
            guard let url = run.link else { return nil }
            return "\(scalarText(String(linked[run.range].characters)))|\(url.absoluteString)"
        }
    }

    /// 日本語・絵文字・結合文字を挟んだ本文で、リンクの範囲と飛び先が、本文の URL と1つずつ合う。文の字は1字も変わらない
    func testLinkRangesAndTargetsMatchAcrossJapaneseEmojiAndCombining() {
        let urls = ["https://a.example/p?q=1", "https://b.example/z", "https://c.example/w"]
        let text = "日本語の前置き \(urls[0]) と 😀e\u{301} \(urls[1]) 終わり 😀\(urls[2])。"
        let linked = DecisionDetailView.linkified(text)
        XCTAssertEqual(scalarText(String(linked.characters)), scalarText(text), "表示の字は元の本文のまま")
        let expected = urls.map { "\(scalarText($0))|\(URL(string: $0)!.absoluteString)" }
        XCTAssertEqual(linkDescriptions(linked), expected)
    }

    /// 短い URL を日本語の間に交互に並べた本文の、リンクを作る時間（CPU の時間で測る。壁時計は、Mac が混んでいると上限を超える）
    func testLinkifyTimeGrowsLinearlyWithManyShortUrls() {
        func body(_ count: Int) -> String {
            (0..<count).map { "日本語 https://example.com/p\($0)" }.joined(separator: " ")
        }
        /// 3回のうち一番短い時間（秒）
        func seconds(_ count: Int) -> Double {
            let text = body(count)
            var best = Double.infinity
            for _ in 0..<3 {
                let start = cpuTime()
                _ = DecisionDetailView.linkified(text)
                best = min(best, cpuTime() - start)
            }
            return best
        }
        let small = seconds(1000)
        let large = seconds(2000)
        XCTAssertLessThan(large, 1.0, "2000 個の URL で1秒を超えない")
        XCTAssertLessThan(large / small, 3.0, "数が2倍で、時間は2倍近く（4倍は2乗の走査）")
    }

    /// このプロセスの CPU の時間（秒。全部のスレッドの合計。待ちを含まない）。IkesuKit の試験の cpuNow() と同じ読み方
    private func cpuTime() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) / 1e9
    }

    // MARK: 同じ見え方の組・選択肢（é と e + 結合アクセント は、別の組・別の選択肢）

    private let precomposed = "\u{E9}"      // é
    private let decomposed = "e\u{301}"    // e + 結合アクセント（見え方は同じ）

    /// 開いている組は、UTF-16 の並びで比べる。見え方が同じ片方を開くと、両方が開いたことにしない
    func testOpenGroupIsExactNotCanonical() {
        XCTAssertTrue(OptionRows.groupIsOpen(precomposed, precomposed))
        XCTAssertTrue(OptionRows.groupIsOpen(decomposed, decomposed))
        XCTAssertFalse(OptionRows.groupIsOpen(precomposed, decomposed), "開いたのが é なら、e + 結合の組は開かない")
        XCTAssertFalse(OptionRows.groupIsOpen(decomposed, precomposed))
        XCTAssertFalse(OptionRows.groupIsOpen(nil, precomposed))
    }

    /// 組の中の、見え方が同じ2つの選択肢は、2つの行になる（識別子が重ならない）
    func testSameLookingGroupChoicesHaveDistinctIdentities() {
        let row = OptionRow(id: precomposed, heading: "h", supplement: "", group: "g",
                            choices: [.init(id: precomposed, text: "A"), .init(id: decomposed, text: "B")],
                            checked: false)
        let ids = OptionRows.indexedChoices(row).map(\.id)
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(Set(ids).count, 2, "見え方が同じでも、識別子は別々")
    }

    /// 行の下に出す選択肢は、その行の組が開いている時だけ。見え方が同じ別の組が開いていれば、出さない
    func testOpenChoicesShowOnlyWhenOwnGroupIsOpen() {
        let row = OptionRow(id: precomposed, heading: "h", supplement: "", group: precomposed,
                            choices: [.init(id: precomposed, text: "A"), .init(id: decomposed, text: "B")],
                            checked: false)
        XCTAssertEqual(OptionRows.openChoices(row, openGroup: precomposed).count, 2)
        XCTAssertEqual(OptionRows.openChoices(row, openGroup: decomposed).count, 0, "別の組が開いている")
        XCTAssertEqual(OptionRows.openChoices(row, openGroup: nil).count, 0, "何も開いていない")
        let plain = OptionRow(id: "p", heading: "h", supplement: "", group: nil, choices: [], checked: false)
        XCTAssertEqual(OptionRows.openChoices(plain, openGroup: "p").count, 0, "組の行でなければ出さない")
    }

    /// 判断待ちで、見え方が同じ2つの組・同じ組の中の2つの選択肢を送る。押した方だけが選ばれる（組の行は、選択肢の数の分だけ出る）
    func testSameLookingGroupsAndChoicesSelectExactlyThePressedOne() async throws {
        let options: JSONValue = .array([
            .object(["id": .string(precomposed), "label": .string("A"), "group": .string(precomposed), "group_label": .string("任せる"), "choice_label": .string("A")]),
            .object(["id": .string(decomposed), "label": .string("B"), "group": .string(precomposed), "group_label": .string("任せる"), "choice_label": .string("B")]),
            .object(["id": .string("x1"), "label": .string("X"), "group": .string(decomposed), "group_label": .string("別"), "choice_label": .string("X")]),
            .object(["id": .string("x2"), "label": .string("Y"), "group": .string(decomposed), "group_label": .string("別"), "choice_label": .string("Y")]),
        ])
        var item = decisionItem("d0")
        if case .object(var fields) = item {
            fields["options"] = options
            item = .object(fields)
        }
        let (app, _, _, panel, _) = try await fixture([item])
        panel.open(id: app.store.items[0].id)
        let detail = try XCTUnwrap(panel.detail)

        let rows = detail.optionRows
        XCTAssertEqual(rows.count, 2, "2つの組は、それぞれ1行")
        let firstChoices = rows[0].choices.map { scalarText($0.id) }
        XCTAssertEqual(firstChoices, [scalarText(precomposed), scalarText(decomposed)], "同じ組の2つの選択肢は、両方とも出る")

        detail.toggleGroup(precomposed)
        XCTAssertTrue(OptionRows.groupIsOpen(detail.openGroup, precomposed))
        XCTAssertFalse(OptionRows.groupIsOpen(detail.openGroup, decomposed), "見え方が同じ組は、開いていない")
        detail.choose(group: precomposed, option: decomposed)
        XCTAssertEqual(detail.draft.options.map(scalarText), [scalarText(decomposed)], "押した e + 結合だけが選ばれる")
        XCTAssertNil(detail.openGroup)

        detail.toggleGroup(precomposed)
        detail.choose(group: precomposed, option: precomposed)
        XCTAssertEqual(detail.draft.options.map(scalarText), [scalarText(precomposed)], "今度は é だけが選ばれる")
    }

    // MARK: 帯（エラーの帯）

    /// 回答でない種類の帯も、詳細のいちばん上に出る。出ると、目印の枠が下がる（帯の入れ物には目印を付けない）
    func testBannerPushesDetailDown() async throws {
        let (app, _, _, panel, voice) = try await fixture([decisionItem("d0")])
        panel.open(id: app.store.items[0].id)
        try XCTUnwrap(panel.detail).toggle(option: "o1")
        // 固定している時: 見出しは帯の分だけ下がり、回答のボタンの下端は動かない（バーは下に固定）
        let pinned = try mountDetail(app, panel, voice, height: 800)
        defer { pinned.isHidden = true }
        _ = await testMarkAppears("mark.decisions.heading", in: pinned)
        _ = await testMarkAppears("mark.decisions.answer", in: pinned)
        let headingBefore = try XCTUnwrap(frameNow("mark.decisions.heading", in: pinned)).minY
        let answerBefore = try XCTUnwrap(frameNow("mark.decisions.answer", in: pinned)).maxY
        app.ui.banner = UIState.Banner(text: "鍵が合いません", source: nil, kind: .other)
        let headingDown = await settle { (frameNow("mark.decisions.heading", in: pinned)?.minY ?? 0) > headingBefore }
        XCTAssertTrue(headingDown, "固定した時も、見出しは帯の分だけ下がる")
        let answerAfter = try XCTUnwrap(frameNow("mark.decisions.answer", in: pinned)).maxY
        XCTAssertEqual(answerAfter, answerBefore, accuracy: 0.5, "固定した時は、回答のボタンの下端が動かない")
        app.ui.banner = nil
        pinned.isHidden = true
        // 固定しない時（文字が最大）: 回答のボタンも、帯の分だけ下がる
        let plain = try mountDetail(app, panel, voice, height: 800, size: .accessibility5)
        defer { plain.isHidden = true }
        _ = await testMarkAppears("mark.decisions.answer", in: plain)
        let answerTop = try XCTUnwrap(frameNow("mark.decisions.answer", in: plain)).minY
        app.ui.banner = UIState.Banner(text: "鍵が合いません", source: nil, kind: .other)
        let answerDown = await settle { (frameNow("mark.decisions.answer", in: plain)?.minY ?? 0) > answerTop }
        XCTAssertTrue(answerDown, "固定しない時は、回答のボタンも帯の分だけ下がる")
        app.ui.banner = nil
    }

    /// 帯の高さは文の高さで決まる: 短い1行の文は、文（または「閉じる」の高い方）＋余白12＋線。長い文は、パネルの3分の1（上限）で止まり、
    /// 中を最後まで送れる。「閉じる」は帯の中に固定され、「回答する」にも届く。低い画面・横・1,000字でも同じ
    /// 壊し方: 帯を containerRelativeFrame（3分の1に固定）へ戻すと、短い文の試験が落ちる
    func testBandHeightFollowsTextAndLongTextScrollsWithinThird() async throws {
        let (app, _, _, panel, voice) = try await fixture([longDecisionItem("d0")])
        panel.open(id: app.store.items[0].id)
        app.setDecisionsShown(true)
        ScreenModel(app: app).panelLayoutChanged(shown: true, compactWidth: true)
        // 短い1行
        let shortWindow = try mountDetail(app, panel, voice, height: 800)
        defer { shortWindow.isHidden = true }
        _ = await testMarkAppears("mark.decisions.answer", in: shortWindow)
        app.ui.banner = UIState.Banner(text: "短い知らせ", source: nil, kind: .other)
        let shortBandRaw = await testMarkAppears("mark.decisions.banner.detail", in: shortWindow)
        let shortBand = try XCTUnwrap(shortBandRaw)
        let shortTextRaw = await testMarkAppears("mark.decisions.banner.text", in: shortWindow)
        let shortText = try XCTUnwrap(shortTextRaw)
        let shortCloseRaw = await testMarkAppears("mark.decisions.banner.close", in: shortWindow)
        let shortClose = try XCTUnwrap(shortCloseRaw)
        let textH = frameIn(shortText, shortWindow).height, closeH = frameIn(shortClose, shortWindow).height
        let expected = max(textH, closeH) + 12 + 1 / shortWindow.screen.scale
        XCTAssertEqual(frameIn(shortBand, shortWindow).height, expected, accuracy: 2, "短い文の帯が、文の高さ＋余白＋線と違う（空いた所がある）")
        XCTAssertLessThanOrEqual(frameIn(shortBand, shortWindow).height, 60, "短い1行の帯が 60 を超えた（狭い幅）")
        // 1行の文と「閉じる」の文字の線がそろう（文の下端と、閉じるの下端の差が小さい。上に寄ると、差が大きい）
        let textNow = frameIn(shortText, shortWindow), closeNow = frameIn(shortClose, shortWindow)
        XCTAssertLessThanOrEqual(abs(textNow.midY - closeNow.midY), 4, "短い文と「閉じる」がそろっていない（文の中心 \(textNow.midY)、閉じるの中心 \(closeNow.midY)）")
        app.ui.banner = nil
        // 短い1行・広い幅（同じ帯を、広い詳細の中で）
        ScreenModel(app: app).panelLayoutChanged(shown: true, compactWidth: false)
        let wideWindow = try mountDetail(app, panel, voice, height: 800)
        defer { wideWindow.isHidden = true }
        _ = await testMarkAppears("mark.decisions.answer", in: wideWindow)
        app.ui.banner = UIState.Banner(text: "短い知らせ", source: nil, kind: .other)
        let wideBandRaw = await testMarkAppears("mark.decisions.banner.detail", in: wideWindow)
        let wideBand = try XCTUnwrap(wideBandRaw)
        XCTAssertLessThanOrEqual(frameIn(wideBand, wideWindow).height, 60, "短い1行の帯が 60 を超えた（広い幅）")
        app.ui.banner = nil
        ScreenModel(app: app).panelLayoutChanged(shown: true, compactWidth: true)
        // 長い文（1,000字）を、普通の画面・低い画面・横で
        let long = String(repeating: "送信中だった回答が届いたか分かりません。", count: 60)
        // 横向きは試験の窓（402×874 の固定）に入らないため、ここでは縦の2つだけ。横は E2E で見る
        // 横向きに近い低い窓（高さ 400）も、帯の下に本文（回答の上まで）が 100 以上残る
        for (w, h) in [(CGFloat(375), CGFloat(800)), (375, 667), (375, 400)] {
            let window = try mountDetail(app, panel, voice, width: w, height: h, size: .accessibility5)
            defer { window.isHidden = true }
            _ = await testMarkAppears("mark.decisions.answer", in: window)
            app.ui.banner = UIState.Banner(text: long, source: nil, kind: .other)
            let bandRaw = await testMarkAppears("mark.decisions.banner.detail", in: window)
            let band = try XCTUnwrap(bandRaw, "幅 \(w)×\(h): 帯が出ない")
            let bandFrame = frameIn(band, window)
            let limit = h / 3
            // 帯全体は、文の上限に余白（上下 6・線 1）を足したもの。文の中の scroll が上限を超えないことを、下で別に見る
            XCTAssertLessThanOrEqual(bandFrame.height, limit + 20, "幅 \(w)×\(h): 帯が上限（3分の1）を超えた")
            let closeRaw = await testMarkAppears("mark.decisions.banner.close", in: window)
            let close = try XCTUnwrap(closeRaw)
            XCTAssertTrue(bandFrame.insetBy(dx: -1, dy: -1).contains(frameIn(close, window)), "幅 \(w)×\(h): 「閉じる」が帯の外にある")
            XCTAssertTrue(window.bounds.contains(frameIn(close, window)), "幅 \(w)×\(h): 「閉じる」が窓の外にある \(frameIn(close, window)) 窓 \(window.bounds) 帯 \(bandFrame)")
            let answer = try XCTUnwrap(frameNow("mark.decisions.answer", in: window))
            XCTAssertLessThanOrEqual(bandFrame.maxY, answer.minY, "幅 \(w)×\(h): 帯が回答と重なる")
            if h == 400 { XCTAssertGreaterThanOrEqual(answer.minY - bandFrame.maxY, 100, "幅 \(w)×\(h): 帯の下に本文が 100 残らない（残り \(answer.minY - bandFrame.maxY)）") }
            // 文の UIScrollView を最後まで送る: 最後の位置に着き、文の終わりが見える
            let scroll = try XCTUnwrap(findViews(in: window) { ($0 as? UIScrollView).map { bandFrame.contains(frameIn($0, window).insetBy(dx: 2, dy: 2)) } ?? false }
                .compactMap { $0 as? UIScrollView }.first, "幅 \(w)×\(h): 文の中を動かす scroll が無い")
            XCTAssertLessThanOrEqual(frameIn(scroll, window).height, CGFloat(limit) + 1, "幅 \(w)×\(h): 文の枠が上限（3分の1）を超えた")
            scroll.setContentOffset(CGPoint(x: 0, y: max(0, scroll.contentSize.height - scroll.bounds.height)), animated: false)
            scroll.layoutIfNeeded()
            XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height, "幅 \(w)×\(h): 長い文が中に収まっている（動かす必要が無い）")
            XCTAssertGreaterThanOrEqual(scroll.contentOffset.y + scroll.bounds.height, scroll.contentSize.height - 1, "幅 \(w)×\(h): 文の最後まで送れない")
            app.ui.banner = nil
        }
    }

    /// 長い文の帯を一番下まで送った後で、文が替わると、新しい文は先頭から見える（前の文の送った位置を残さない）
    /// 壊し方: 文の ScrollView の `.id(text)` を外すと、送った位置が残って落ちる（確認する）
    func testBandScrollStartsAtTopWhenTextChanges() async throws {
        let (app, _, _, panel, voice) = try await fixture([longDecisionItem("d0")])
        panel.open(id: app.store.items[0].id)
        app.setDecisionsShown(true)
        ScreenModel(app: app).panelLayoutChanged(shown: true, compactWidth: true)
        let window = try mountDetail(app, panel, voice, height: 800, size: .accessibility5)
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.decisions.answer", in: window)
        let first = String(repeating: "最初の知らせ。", count: 120)
        app.ui.banner = UIState.Banner(text: first, source: nil, kind: .other)
        let bandRaw = await testMarkAppears("mark.decisions.banner.detail", in: window)
        let band = try XCTUnwrap(bandRaw)
        let scrollRaw = findViews(in: window) { ($0 as? UIScrollView).map { frameIn($0, window).height > 0 && frameIn(band, window).contains(frameIn($0, window).insetBy(dx: 2, dy: 2)) } ?? false }
            .compactMap { $0 as? UIScrollView }.first
        let scroll = try XCTUnwrap(scrollRaw, "帯の中の scroll が無い")
        scroll.setContentOffset(CGPoint(x: 0, y: max(0, scroll.contentSize.height - scroll.bounds.height)), animated: false)
        scroll.layoutIfNeeded()
        XCTAssertGreaterThan(scroll.contentOffset.y, 10, "（前提）最初の文を送っている")
        app.ui.banner = UIState.Banner(text: String(repeating: "次の知らせ。", count: 120), source: nil, kind: .other)
        // 文を替えると、文の枠は作り直される（.id(text)）。前の scroll が外れて、今の帯の中の scroll が1つだけになるまで待つ（決まった時間では待たない）
        let bandNowRaw = await testMarkAppears("mark.decisions.banner.detail", in: window)
        let bandNow = try XCTUnwrap(bandNowRaw)
        func bandScrolls() -> [UIScrollView] {
            findViews(in: window) { ($0 as? UIScrollView).map { frameIn(bandNow, window).contains(frameIn($0, window).insetBy(dx: 2, dy: 2)) } ?? false }
                .compactMap { $0 as? UIScrollView }
        }
        let deadline = ContinuousClock.now + .seconds(5)
        var replaced = false
        while ContinuousClock.now < deadline {
            let now = bandScrolls()
            if now.count == 1, now[0] !== scroll { replaced = true; break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(replaced, "文を替えても、前の文の ScrollView が残っている（.id(text) が効いていない）")
        // 入れ替わった後の位置は、別に見る（位置が 0 になるまで待つ形にはしない。新しい物が途中から始まる不具合を隠さないため）
        let nowScroll = try XCTUnwrap(bandScrolls().first, "文を替えた後、帯の中の scroll が無い")
        XCTAssertLessThanOrEqual(nowScroll.contentOffset.y, 1, "文が替わったのに、前の文の送った位置が残っている（\(nowScroll.contentOffset.y)）")
        app.ui.banner = nil
    }

    /// 横向き（窓 667×375・縦の大きさの区分が compact）: 狭い幅の詳細 + 1,000字の帯。帯は 1/3 + 余白以下、帯の下に本文が 100 以上、「閉じる」は帯の中
    func testBandInLandscapeLeavesBodyAndKeepsClose() async throws {
        let (app, _, _, panel, voice) = try await fixture([longDecisionItem("d0")])
        panel.open(id: app.store.items[0].id)
        app.setDecisionsShown(true)
        ScreenModel(app: app).panelLayoutChanged(shown: true, compactWidth: true)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice)
            .frame(width: 667, height: 375)
            .background(TestMark(id: "test.area"))
            .environment(\.dynamicTypeSize, .large)
            .environment(\.verticalSizeClass, .compact))
        defer { window.isHidden = true }
        window.frame = CGRect(x: 0, y: 0, width: 667, height: 375)
        window.layoutIfNeeded()
        _ = await testMarkAppears("mark.decisions.answer", in: window)
        app.ui.banner = UIState.Banner(text: String(repeating: "送信中だった回答が届いたか分かりません。", count: 60), source: nil, kind: .other)
        let bandRaw = await testMarkAppears("mark.decisions.banner.detail", in: window)
        let band = try XCTUnwrap(bandRaw, "横向き: 帯が出ない")
        await settle()
        let bandFrame = frameIn(band, window)
        XCTAssertLessThanOrEqual(bandFrame.height, 375 / 3 + 20, "横向き: 帯が 1/3 + 余白を超えた（\(bandFrame.height)）")
        let closeRaw = await testMarkAppears("mark.decisions.banner.close", in: window)
        let close = try XCTUnwrap(closeRaw)
        XCTAssertTrue(bandFrame.insetBy(dx: -1, dy: -1).contains(frameIn(close, window)), "横向き: 「閉じる」が帯の外にある")
        let answer = try XCTUnwrap(frameNow("mark.decisions.answer", in: window))
        let gap = answer.minY - bandFrame.maxY
        XCTAssertGreaterThanOrEqual(gap, 100, "横向き: 帯の下に本文が 100 残らない（残り \(gap)）")
    }

    /// 最大の文字（accessibility5）: 本文を一番下まで送ると、回答するの行が窓の中に入り、帯の下にある（回答の行は本文の最後に置かれる）
    func testAnswerReachableAtLargestTextAfterScrollingBody() async throws {
        let (app, _, _, panel, voice) = try await fixture([longDecisionItem("d0")])
        panel.open(id: app.store.items[0].id)
        app.setDecisionsShown(true)
        ScreenModel(app: app).panelLayoutChanged(shown: true, compactWidth: true)
        let window = try mountDetail(app, panel, voice, height: 800, size: .accessibility5)
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.decisions.answer", in: window)
        app.ui.banner = UIState.Banner(text: String(repeating: "送信中だった回答が届いたか分かりません。", count: 60), source: nil, kind: .other)
        let bandRaw = await testMarkAppears("mark.decisions.banner.detail", in: window)
        let band = try XCTUnwrap(bandRaw)
        await settle()
        // 本文を送る: 帯の中の scroll 以外で、一番長い scroll を、一番下まで送る
        let scrolls = findViews(in: window) { $0 is UIScrollView }.compactMap { $0 as? UIScrollView }
            .filter { !frameIn(band, window).contains(frameIn($0, window).insetBy(dx: 2, dy: 2)) }
            .sorted { $0.contentSize.height > $1.contentSize.height }
        let body = try XCTUnwrap(scrolls.first, "本文を送る scroll が無い")
        body.setContentOffset(CGPoint(x: 0, y: max(0, body.contentSize.height - body.bounds.height)), animated: false)
        body.layoutIfNeeded()
        await settle()
        let answer = try XCTUnwrap(frameNow("mark.decisions.answer", in: window), "回答するの行が出ていない")
        XCTAssertTrue(window.bounds.contains(answer), "本文を一番下まで送っても、回答するが窓の外にある \(answer) 窓 \(window.bounds)")
        XCTAssertGreaterThanOrEqual(answer.minY, frameIn(band, window).maxY, "回答するが帯と重なる")
    }

    /// 未接続の PC の注記の行は、押せる箱に見えない（背景を消した目印が出る）。狭い幅と広い幅の両方
    /// 壊し方: 注記の行の listRowBackground（Color.clear）を外すと、目印が無くなって落ちる
    func testDisconnectedNoteRowHasClearBackgroundInBothWidths() async throws {
        for compact in [true, false] {
            let (app, w, _, panel, voice) = try await fixture([decisionItem("d0")])
            try app.addMachine(machineOf("B"))
            app.setDecisionsShown(true)
            ScreenModel(app: app).panelLayoutChanged(shown: true, compactWidth: compact)
            let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice)
                .frame(width: 375, height: 800).environment(\.dynamicTypeSize, .large))
            defer { window.isHidden = true }
            let note = await testMarkAppears("mark.decisions.noteclear", in: window)
            XCTAssertNotNil(note, "（\(compact ? "狭い" : "広い")幅）未接続の注記の行に、背景を消した目印が無い")
            _ = voice; _ = w
        }
    }

    /// 作成時刻が無い行には、経った時間の目印を置かない（TimelineView ごと置かない）
    func testRowWithoutCreatedTimeHasNoAgeMark() async throws {
        let (_, _, _, panel, _) = try await fixture([decisionItem("d0")])
        let window = try mountForTest(DecisionListView(panel: panel).frame(width: 375, height: 800).environment(\.dynamicTypeSize, .large))
        defer { window.isHidden = true }
        await settle()
        XCTAssertNil(findViews(in: window) { $0.accessibilityIdentifier == "mark.decisions.row.age" }.first, "作成時刻の無い行に、経った時間の目印がある")
    }

    /// 作成時刻のある行: 経った時間は、場所とは別の文（目印）で出る
    func testRowShowsAgeFromNoticeCreatedTime() async throws {
        let created = Int64(Date().timeIntervalSince1970 * 1000) - 180_000
        let (_, _, _, panel) = try await noticeFixture([decisionItem("d0")], created: created)
        let window = try mountForTest(DecisionListView(panel: panel).frame(width: 375, height: 800).environment(\.dynamicTypeSize, .large))
        defer { window.isHidden = true }
        let mark = await testMarkAppears("mark.decisions.row.age", in: window)
        XCTAssertEqual(mark?.accessibilityLabel, "3分前", "経った時間の文が、作成時刻から出ていない")
    }

    /// 時計が1分進むと、文が替わる（本物の TimelineView を、短い刻みで動かす。60秒は待たない）
    func testAgeTextChangesWhenClockPassesAMinute() async throws {
        let created: Int64 = 1_700_000_000_000
        let (_, _, _, panel) = try await noticeFixture([decisionItem("d0")], created: created)
        let clock = NowBox(created + 59_000)
        let window = try mountForTest(DecisionListView(panel: panel, nowMs: { clock.now }).frame(width: 375, height: 800)
            .environment(\.dynamicTypeSize, .large).environment(\.decisionAgePeriod, 0.05))
        defer { window.isHidden = true }
        let first = await waitForAgeLabel(window, "たった今")
        XCTAssertTrue(first, "1分未満は「たった今」")
        clock.now = created + 119_000
        let changed = await waitForAgeLabel(window, "1分前")
        XCTAssertTrue(changed, "1分を過ぎたのに、文が「1分前」に変わらない")
    }

    /// 描き直しを何度重ねても、一覧の送った位置が残り、行の目印は同じ物のまま（行を作り直さない）
    func testRedrawingAgeKeepsScrollAndRowParts() async throws {
        let items = (0..<30).map { decisionItem("d\($0)") }
        let created: Int64 = 1_700_000_000_000
        let (_, _, _, panel) = try await noticeFixture(items, created: created)
        let clock = NowBox(created + 59_000)
        let window = try mountForTest(DecisionListView(panel: panel, nowMs: { clock.now }).frame(width: 375, height: 800)
            .environment(\.dynamicTypeSize, .large).environment(\.decisionAgePeriod, 0.05))
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.decisions.row.age", in: window)
        let scroll = try XCTUnwrap(findViews(in: window) { $0 is UIScrollView }.first as? UIScrollView, "一覧の scroll が無い")
        XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height, "（前提）一覧が送れる長さ")
        // 一覧は、出した後に組み立て直して、送った位置が動くことがある。動かなくなってから、送った位置を決める
        _ = await waitForStableOffset(scroll)
        let target = min(200, max(0, scroll.contentSize.height - scroll.bounds.height))
        XCTAssertGreaterThan(target, 100, "（前提）一覧が送れる長さ（送った位置を決められる）")
        scroll.setContentOffset(CGPoint(x: 0, y: target), animated: false)
        let offset = await waitForStableOffset(scroll)
        XCTAssertEqual(offset, target, accuracy: 1, "（前提）送った位置が、組み立ての後も残っている")
        let markBefore = try XCTUnwrap(findViews(in: window) { $0.accessibilityIdentifier == "mark.decisions.row.age" }.first)
        for step in 1...3 {
            clock.now = created + Int64(60_000 * step) + 59_000
            let shown = await waitForAgeLabel(window, "\(step)分前")
            XCTAssertTrue(shown, "時計が \(step) 分進んだのに、文が「\(step)分前」に変わらない")
        }
        XCTAssertEqual(scroll.contentOffset.y, offset, accuracy: 1, "描き直した後、一覧の送った位置が変わった")
        let markAfter = findViews(in: window) { $0.accessibilityIdentifier == "mark.decisions.row.age" }.first
        XCTAssertTrue(markAfter === markBefore, "描き直しで、行の時刻の目印が作り直された")
    }

    /// 刻みは作成時刻から60秒ごと（境目が作成時刻からちょうど N 分に乗る）
    func testAgeScheduleIsAlignedToCreatedTimeEveryMinute() {
        let created: Int64 = 1_700_000_000_000
        let schedule = DecisionAgeSchedule.schedule(createdMs: created, by: DecisionAgeSchedule.livePeriod)
        let dates = Array(schedule.entries(from: Date(timeIntervalSince1970: TimeInterval(created) / 1000 + 150), mode: .normal).prefix(3))
        XCTAssertEqual(dates.count, 3)
        for pair in zip(dates, dates.dropFirst()) {
            XCTAssertEqual(pair.1.timeIntervalSince(pair.0), 60, accuracy: 0.001, "刻みが1分ごとでない")
        }
        for date in dates {
            let fromCreated = (date.timeIntervalSince1970 * 1000 - Double(created)) / 60_000
            XCTAssertEqual(fromCreated, fromCreated.rounded(), accuracy: 0.000_001, "刻みが作成時刻からちょうど N 分の境目に乗っていない")
        }
    }

    /// 窓の中から、条件に合う view を全部集める（深さ優先）
    private func findViews(in window: UIWindow, where match: (UIView) -> Bool) -> [UIView] {
        var result: [UIView] = []
        var stack: [UIView] = window.subviews
        while let view = stack.popLast() {
            if match(view) { result.append(view) }
            stack.append(contentsOf: view.subviews)
        }
        return result
    }

    /// 広い幅: 上の丸いボタン（戻る・閉じる）は、一覧でも詳細でも 44×44 の当たり（±1）。見た目の余白で大きくならない
    /// 壊し方: 枠を 44 から外す（frame を minWidth に戻す）と、横長になって落ちる
    func testWideTopButtonIsFortyFourPointsInListAndDetail() async throws {
        let (app, _, _, panel, voice) = try await fixture([decisionItem("d0")])
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice)
            .frame(width: 1024, height: 800))
        defer { window.isHidden = true }
        let listMark = await testMarkAppears("mark.decisions.topbutton", in: window)
        let list = try XCTUnwrap(listMark, "一覧で上のボタンが出ない")
        let listFrame = frameIn(list, window)
        XCTAssertEqual(listFrame.width, 44, accuracy: 1, "一覧の上のボタンの幅")
        XCTAssertEqual(listFrame.height, 44, accuracy: 1, "一覧の上のボタンの高さ")
        panel.open(id: app.store.items[0].id)
        let opened = await settle { panel.detail != nil }
        XCTAssertTrue(opened, "詳細を出せない")
        let detailMark = await testMarkAppears("mark.decisions.topbutton", in: window)
        let detail = try XCTUnwrap(detailMark, "詳細で上のボタンが出ない")
        let detailFrame = frameIn(detail, window)
        XCTAssertEqual(detailFrame.width, 44, accuracy: 1, "詳細の上のボタンの幅")
        XCTAssertEqual(detailFrame.height, 44, accuracy: 1, "詳細の上のボタンの高さ")
    }

    /// 広い幅の一覧: 一覧は自分の地を持たず、パネルの地の上に乗る（境目の段が出ない）
    /// 壊し方: scrollContentBackground(.hidden) を外すと、一覧の地が付いて落ちる
    func testWideListHasNoOwnBackground() async throws {
        let (app, _, _, panel, voice) = try await fixture([decisionItem("d0")])
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice)
            .frame(width: 1024, height: 800))
        defer { window.isHidden = true }
        let rowMark = await testMarkAppears("mark.decisions.topbutton", in: window)
        XCTAssertNotNil(rowMark, "一覧が出ていない")
        let lists = findViews(in: window) { $0 is UIScrollView }.compactMap { $0 as? UIScrollView }
        let list = try XCTUnwrap(lists.max { $0.contentSize.height < $1.contentSize.height }, "一覧の scroll が無い")
        XCTAssertEqual(list.backgroundColor?.cgColor.alpha ?? 0, 0, accuracy: 0.01, "一覧が自分の地を持っている")
    }

    /// 広い幅の0件: 「判断待ちはありません」は、押せる行の箱（1段明るい地）の中に入らない。1件の時は、その箱が出る（対照）
    /// 壊し方: 0件の行の透明な地（listRowBackground(Color.clear)）を外すと、目印が出ず落ちる
    func testWideEmptyStateHasNoRowBox() async throws {
        let (app, _, _, panel, voice) = try await fixture([])
        let emptyWindow = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice).frame(width: 1024, height: 800))
        defer { emptyWindow.isHidden = true }
        let absent = await testMarkStaysAbsent("mark.decisions.rowbox", for: .seconds(1), in: emptyWindow)
        XCTAssertTrue(absent, "0件の文が、押せる行の箱の中に入っている")
        let cleared = await testMarkAppears("mark.decisions.emptyclear", in: emptyWindow)
        XCTAssertNotNil(cleared, "0件の行の地が透明に変えられていない")
        let (app2, _, _, panel2, voice2) = try await fixture([decisionItem("d0")])
        let oneWindow = try mountForTest(DecisionsPanel(app: app2, panel: panel2, voice: voice2).frame(width: 1024, height: 800))
        defer { oneWindow.isHidden = true }
        let box = await testMarkAppears("mark.decisions.rowbox", in: oneWindow)
        XCTAssertNotNil(box, "対照: 1件の行には、1段明るい箱が出る")
    }

    /// 狭い幅: 詳細を出したままでも、一覧に戻っても、エラーの帯は窓の中に見え、回答のボタンより上にある。「閉じる」で消える
    /// 壊し方: 詳細の側の帯を外すと、詳細の時に帯が出ず落ちる
    func testNarrowBannerShowsOnDetailAndListAboveAnswerAndCloses() async throws {
        let (app, _, _, panel, voice) = try await fixture([decisionItem("d0")])
        panel.open(id: app.store.items[0].id)
        app.setDecisionsShown(true)
        ScreenModel(app: app).panelLayoutChanged(shown: true, compactWidth: true)
        let window = try mountDetail(app, panel, voice, height: 800)
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.decisions.answer", in: window)
        app.ui.banner = UIState.Banner(text: "送信中だった回答が届いたか分かりません", source: nil, kind: .other)
        let band = await testMarkAppears("mark.decisions.banner.detail", in: window)
        let onDetail = try XCTUnwrap(band, "詳細を出したまま、エラーの帯が窓に出ない")
        let bandFrame = frameIn(onDetail, window)
        let answer = try XCTUnwrap(frameNow("mark.decisions.answer", in: window))
        XCTAssertTrue(window.bounds.contains(bandFrame), "帯が窓の外にある: \(bandFrame)")
        XCTAssertLessThanOrEqual(bandFrame.maxY, answer.minY, "詳細の帯が回答のボタンと重なる")
        // 一覧に戻った時も、帯は見える（一覧の側に付けている）。詳細の側が消えたのを待ってから、一覧の側を見る（同じ窓の中の残りを拾わない）
        panel.closeDetail()
        let detailGone = await testMarkDisappears("mark.decisions.banner.detail", in: window)
        XCTAssertTrue(detailGone, "一覧に戻っても、詳細の側の帯が残る")
        let onList = await testMarkAppears("mark.decisions.banner.list", in: window)
        XCTAssertNotNil(onList, "一覧に戻った後、エラーの帯が出ない")
        // 「閉じる」で消える
        app.dismissBanner()
        let gone = await testMarkDisappears("mark.decisions.banner.list", in: window)
        XCTAssertTrue(gone, "閉じても、エラーの帯が残る")
    }

    // MARK: 回答のバー（D2a）

    /// 長い本文の判断待ち（本文は200行。ボタンを本文の末尾に置くと、下まで動かさないと届かない）
    private func longDecisionItem(_ id: String = "d0", locked: Bool = false) -> JSONValue {
        let item = decisionItem(id, locked: locked)
        guard case .object(var fields) = item else { return item }
        fields["body"] = .string((1...200).map { "本文の行 \($0)" }.joined(separator: "\n"))
        return .object(fields)
    }

    /// 目印の枠（窓の座標）。今の見た目を、読んだ時点で返す（同期。無ければ nil）
    private func frameNow(_ id: String, in window: UIWindow) -> CGRect? {
        var stack: [UIView] = window.subviews
        while let view = stack.popLast() {
            if view.accessibilityIdentifier == id { return view.convert(view.bounds, to: window) }
            stack.append(contentsOf: view.subviews)
        }
        return nil
    }

    /// 目印の上にある UIScrollView を、末尾まで動かす（無ければ何もしない。固定したバーは、スクロールの中に無い）
    private func scrollDetailToEnd(_ id: String, in window: UIWindow) async {
        guard let mark = await testMarkAppears(id, in: window) else { return }
        var view: UIView? = mark.superview
        while let v = view, !(v is UIScrollView) { view = v.superview }
        guard let scroll = view as? UIScrollView else { return }
        scroll.layoutIfNeeded()
        let bottom = max(0, scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height)
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: bottom), animated: false)
        scroll.layoutIfNeeded()
    }

    /// 目印の上にある UIScrollView を、先頭まで動かす（無ければ何もしない）
    private func scrollDetailToTop(_ id: String, in window: UIWindow) async {
        guard let mark = await testMarkAppears(id, in: window) else { return }
        var view: UIView? = mark.superview
        while let v = view, !(v is UIScrollView) { view = v.superview }
        guard let scroll = view as? UIScrollView else { return }
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top), animated: false)
        scroll.layoutIfNeeded()
    }

    /// 判断待ちの詳細を、枠の高さと文字の大きさを決めて載せる（test.area の枠の中で、置いた場所を見る）
    private func mountDetail(_ app: AppModel, _ panel: DecisionsPanelModel, _ voice: VoiceModel,
                             width: CGFloat = 375, height: CGFloat, size: DynamicTypeSize = .large,
                             thumbnails: (any ThumbnailMaking)? = nil) throws -> UIWindow {
        let view = DecisionsPanel(app: app, panel: panel, voice: voice)
            .frame(width: width, height: height)
            .background(TestMark(id: "test.area"))
            .environment(\.dynamicTypeSize, size)
        guard let thumbnails else { return try mountForTest(view) }
        return try mountForTest(view.environment(\.thumbnailMaker, thumbnails))
    }

    /// 長い本文でも、固定した時は2つのボタンが、スクロールせずに test.area の中に出る。選んだ後は要約も出る
    func testButtonsArePinnedWithLongBody() async throws {
        let (app, _, _, panel, voice) = try await fixture([longDecisionItem()])
        panel.open(id: app.store.items[0].id)
        try XCTUnwrap(panel.detail).toggle(option: "o1")
        let window = try mountDetail(app, panel, voice, height: 800)
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.decisions.answer", in: window)
        let placed = await settle {
            frameNow("mark.decisions.later", in: window) != nil && frameNow("mark.decisions.summary", in: window) != nil
        }
        XCTAssertTrue(placed)
        let area = try XCTUnwrap(frameNow("test.area", in: window))
        let answer = try XCTUnwrap(frameNow("mark.decisions.answer", in: window))
        let later = try XCTUnwrap(frameNow("mark.decisions.later", in: window))
        let summary = try XCTUnwrap(frameNow("mark.decisions.summary", in: window))
        XCTAssertTrue(area.contains(answer), "回答のボタンが、スクロールせずに見える")
        XCTAssertTrue(area.contains(later), "あとで が、スクロールせずに見える")
        XCTAssertFalse(answer.intersects(later), "2つのボタンは重ならない")
        XCTAssertGreaterThan(summary.height, 0, "選んだ内容の1行が出ている")
    }

    /// 文字が最大の大きさ、または縦が固定の高さより短い時は、固定しない。要約は出ず、2つのボタンは本文の末尾にあり、末尾まで動かせば両方見える
    func testAccessibilitySizeAndShortHeightKeepButtonsInContent() async throws {
        let cases: [(height: CGFloat, size: DynamicTypeSize)] = [(800, .accessibility5), (CGFloat(AnswerBar.pinHeight) - 100, .large)]
        for (height, size) in cases {
            let (app, _, _, panel, voice) = try await fixture([longDecisionItem()])
            panel.open(id: app.store.items[0].id)
            try XCTUnwrap(panel.detail).toggle(option: "o1")
            let window = try mountDetail(app, panel, voice, height: height, size: size)
            defer { window.isHidden = true }
            _ = await testMarkAppears("mark.decisions.answer", in: window)
            let noSummary = await testMarkDisappears("mark.decisions.summary", in: window)
            XCTAssertTrue(noSummary, "高さ \(height)・\(size): 要約は出ない")
            await scrollDetailToEnd("mark.decisions.answer", in: window)
            let inside = await settle {
                guard let area = frameNow("test.area", in: window),
                      let answer = frameNow("mark.decisions.answer", in: window),
                      let later = frameNow("mark.decisions.later", in: window) else { return false }
                return area.contains(answer) && area.contains(later)
            }
            XCTAssertTrue(inside, "高さ \(height)・\(size): 末尾まで動かすと、両方のボタンが見える")
        }
    }

    /// 窓を描いて、点（窓の座標）の色を読む
    private func colors(at points: [CGPoint], in window: UIWindow) -> [[UInt8]] {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        guard let cg = image.cgImage else { return [] }
        let w = cg.width, h = cg.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        bytes.withUnsafeMutableBytes { raw in
            CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return points.map { p in
            let i = (min(h - 1, max(0, Int(p.y))) * w + min(w - 1, max(0, Int(p.x)))) * 4
            return Array(bytes[i..<(i + 3)])
        }
    }

    /// 固定したバーは不透明（1色）で、パネルの地とほぼ同じ色（下を通る本文の文字が透けない）。広い幅の列と、狭い幅の本物のシートの両方で見る
    func testPinnedBarIsOpaqueAndMatchesThePanel() async throws {
        for width in [UserInterfaceSizeClass.regular, .compact] {
            let (rig, panel, voice) = try await overlapFixture()
            rig.app.setDecisionsShown(true)
            let box = WidthBox()
            box.width = width
            let window = try mountForTest(WidthHost(box: box, content: Color.clear
                .modifier(AdaptiveLayout(app: rig.app, screen: ScreenModel(app: rig.app), panel: DecisionsPanel(app: rig.app, panel: panel, voice: voice)))))
            defer { window.isHidden = true }
            _ = await testMarkAppears("mark.decisions.summary", in: window)
            // 要約のすぐ上（バーの上の余白 8pt の中。線の下）の横一列と、見出しの左の余白（パネルの地）
            // 枠の値は、シートが出てくる途中でも最後の場所を返し、絵とずれる。出終わりの合図を待ってから絵を読む
            let shown = await settle {
                guard width == .compact else { return true }
                guard let sheet = window.rootViewController?.presentedViewController else { return false }
                return !sheet.isBeingPresented && sheet.transitionCoordinator == nil
            }
            XCTAssertTrue(shown, "\(width): 前提: シートが出終わる")
            var panelColor: [UInt8] = [], bar: Set<[UInt8]> = []
            let opaque = await settle {
                guard let summary = frameNow("mark.decisions.summary", in: window), let heading = frameNow("mark.decisions.heading", in: window) else { return false }
                let row = stride(from: summary.minX, to: summary.minX + 180, by: 1).map { CGPoint(x: $0, y: summary.minY - 4) }
                let found = colors(at: [CGPoint(x: heading.minX - 8, y: heading.midY)] + row, in: window)
                panelColor = found.first ?? []
                bar = Set(found.dropFirst())
                guard bar.count == 1, let one = bar.first, panelColor != [0, 0, 0] else { return false }   // 黒は、パネルの外（端末の側）
                return zip(one, panelColor).allSatisfy { abs(Int($0) - Int($1)) <= 16 }   // iPad のシートの地は、OS の材質で少し色づく（測って各 11 以内）
            }
            XCTAssertTrue(opaque, "\(width): バーに本文が透けている、または地の色がパネルと違う（地 \(panelColor)、バー \(bar.count)色 \(bar.prefix(4))）")
        }
    }

    /// 固定した状態で鍵がかかると、バーも本文のボタンも要約も出ない（見出しと鍵の知らせだけ）
    func testLockRemovesBarAndButtons() async throws {
        let (app, _, link, panel, voice) = try await fixture([longDecisionItem()])
        panel.open(id: app.store.items[0].id)
        try XCTUnwrap(panel.detail).toggle(option: "o1")
        let window = try mountDetail(app, panel, voice, height: 800)
        defer { window.isHidden = true }
        let answerShown = await testMarkAppears("mark.decisions.answer", in: window)
        let summaryShown = await testMarkAppears("mark.decisions.summary", in: window)
        XCTAssertNotNil(answerShown, "対照: 鍵の前は回答のボタンが出ている")
        XCTAssertNotNil(summaryShown, "対照: 鍵の前は要約が出ている")
        link.emit(.message(jmsg("snapshot", ["decisions": .array([longDecisionItem(locked: true)])])))
        let locked = await testMarkAppears("mark.decisions.locked", in: window)
        XCTAssertNotNil(locked, "鍵の知らせが出ている")
        for id in ["mark.decisions.answer", "mark.decisions.later", "mark.decisions.remind", "mark.decisions.summary"] {
            let gone = await testMarkDisappears(id, in: window)
            XCTAssertTrue(gone, "鍵の後は \(id) が出ない")
        }
    }

    /// 回答が失敗すると、失敗の文は本文の中にある。長い本文でも、そこまで動かして見える所に出す
    func testFailureTextScrollsIntoViewWhenAnswerFails() async throws {
        let (app, _, link, panel, voice) = try await fixture([longDecisionItem()])
        panel.open(id: app.store.items[0].id)
        let detail = try XCTUnwrap(panel.detail)
        detail.toggle(option: "o1")
        let window = try mountDetail(app, panel, voice, height: 800)
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.decisions.answer", in: window)
        detail.answer(voiceBusy: false)
        try await waitFor { link.sent.contains { $0.string("type") == "answer" } }
        let seq = try XCTUnwrap(link.sent.first { $0.string("type") == "answer" }?.string("sequence"))
        link.emit(.message(jmsg("error", ["message": .string("回答できませんでした"), "sequence": .string(seq)])))
        _ = await testMarkAppears("mark.decisions.failure", in: window)
        let visible = await settle {
            guard let area = frameNow("test.area", in: window), let failure = frameNow("mark.decisions.failure", in: window) else { return false }
            return area.contains(failure)
        }
        XCTAssertTrue(visible, "失敗の文が、スクロールした先で test.area の中に入る")
    }

    /// 選んだ内容の1行は、選ぶ前は「まだ選んでいません」、選ぶと押した時に送る内容の文に変わる
    func testSummaryShowsWhatWillBeSent() async throws {
        let (app, _, _, panel, voice) = try await fixture([decisionItem("d0")])
        panel.open(id: app.store.items[0].id)
        let window = try mountDetail(app, panel, voice, height: 800)
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.decisions.summary", in: window)
        XCTAssertEqual(panel.detail?.answerSummary, "まだ選んでいません", "対照: 選ぶ前")
        try XCTUnwrap(panel.detail).toggle(option: "o1")
        let height = await settle { (frameNow("mark.decisions.summary", in: window)?.height ?? 0) > 0 }
        XCTAssertTrue(height, "要約の目印の高さが0でない")
        XCTAssertEqual(panel.detail?.answerSummary, "選択: L1")
    }

    // MARK: 🎤 の理由の文（VoiceButton を単体で載せる）

    /// 始められなかった理由の文が出ると、🎤 の部品の幅が広がる。出ていない時は広がらない
    func testVoiceMessageWidensButton() async throws {
        let (app, w, _, panel, voice) = try await fixture([decisionItem("d0")])
        w.speech.readiness = .denied
        panel.open(id: app.store.items[0].id)
        let detail = try XCTUnwrap(panel.detail)
        let host = UIHostingController(rootView: VoiceButton(voice: voice, owner: .comment(decisionId: detail.decisionId),
                                                             canStart: true, start: { voice.startForComment(detail) }))
        let before = host.sizeThatFits(in: CGSize(width: 2000, height: 2000)).width
        XCTAssertGreaterThan(before, 0)
        voice.startForComment(detail)
        let failed = await settle { voice.message != nil }
        XCTAssertTrue(failed)
        let after = await settle { host.sizeThatFits(in: CGSize(width: 2000, height: 2000)).width > before }
        XCTAssertTrue(after, "理由の文が出て、幅が広がる")
    }

    // MARK: 回答のバーの境界・重なり・鍵・幅（D2b。アプリのコードは変えない。見える所を、枠で測る）

    /// 選択肢のラベルを長くした判断待ち（選んだ内容の1行が2行になる）
    private func longOptionItem(_ id: String = "d0") -> JSONValue {
        guard case .object(var fields) = decisionItem(id) else { return decisionItem(id) }
        let long = "ラベルが長い選択肢で、要約が二行になるように並べた文字列"
        fields["options"] = .array([.object(["id": .string("o1"), "label": .string(long)]),
                                    .object(["id": .string("o2"), "label": .string(long + "の二つ目")])])
        return .object(fields)
    }

    /// 窓の中の目印の枠（窓の座標）を、全部返す（数と場所を見る）
    private func framesOf(_ id: String, in window: UIWindow) -> [CGRect] {
        findMarks(id, in: window).map { $0.convert($0.bounds, to: window) }
    }

    /// 失敗の文に添える、目印の枠の値（窓の座標。何が重なったか・外れたかを、そのまま読めるように）
    private func debugFrames(_ window: UIWindow) -> String {
        ["test.area", "mark.decisions.answer", "mark.decisions.later", "mark.decisions.summary"].map { id in
            "\(id)=" + framesOf(id, in: window).map { "(\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width)),\(Int($0.height)))" }.joined(separator: ",")
        }.joined(separator: " ")
    }

    /// 本文の枠・2つのボタン・要約（あれば）の枠を、読んだ時点で返す。本文・ボタンが無ければ nil
    private func barFrames(in window: UIWindow) -> (area: CGRect, answer: CGRect, later: CGRect, summary: CGRect?)? {
        guard let area = framesOf("test.area", in: window).first,
              let answer = framesOf("mark.decisions.answer", in: window).first,
              let later = framesOf("mark.decisions.later", in: window).first else { return nil }
        return (area, answer, later, framesOf("mark.decisions.summary", in: window).first)
    }

    /// 詳細をじかに載せる（パネルの上の部分は入れない）。窓の上から 100pt 下げ、安全域に掛からない所で、枠の高さ = 見えている高さにする（固定の判断は、見えている高さで決まる）
    private func mountDetailView(_ app: AppModel, _ detail: DecisionDetailModel, _ voice: VoiceModel,
                                 width: CGFloat = 375, height: CGFloat, size: DynamicTypeSize = .large) throws -> (UIWindow, HeightBox) {
        let box = HeightBox(height: height)
        let window = try mountForTest(DetailHost(box: box, width: width, content: DecisionDetailView(app: app, detail: detail, voice: voice))
            .environment(\.dynamicTypeSize, size))
        return (window, box)
    }

    /// 境界（pinHeight ちょうど）・文字が大きい・2行の要約で、両方のボタンが各1つ・全部が見える・要約がボタンと重ならない。本文の見えている高さ（詳細の枠の上端 〜 バーの上端 = 要約の上端 − 8）が 160pt 以上
    func testBarFitsAtTheThresholdWithLongSummary() async throws {
        let pin = CGFloat(AnswerBar.pinHeight)
        for width in [CGFloat(375), CGFloat(380)] {
            let (app, _, _, panel, voice) = try await fixture([longOptionItem()])
            panel.open(id: app.store.items[0].id)
            let detail = try XCTUnwrap(panel.detail)
            detail.toggle(option: "o1")
            let (window, _) = try mountDetailView(app, detail, voice, width: width, height: pin, size: .xxxLarge)
            defer { window.isHidden = true }
            let placed = await settle { barFrames(in: window)?.summary != nil }
            XCTAssertTrue(placed, "幅 \(width): 要約が出ている [\(debugFrames(window))]")
            XCTAssertEqual(framesOf("mark.decisions.answer", in: window).count, 1, "幅 \(width): 回答のボタンは1つ")
            XCTAssertEqual(framesOf("mark.decisions.later", in: window).count, 1, "幅 \(width): あとで は1つ")
            XCTAssertEqual(framesOf("mark.decisions.remind", in: window).count, 1, "幅 \(width): 10分後は1つ")
            guard let f = barFrames(in: window), let summary = f.summary else { return XCTFail("幅 \(width): 目印が無い") }
            XCTAssertTrue(f.area.contains(f.answer), "幅 \(width): 回答が見える [\(debugFrames(window))]")
            XCTAssertTrue(f.area.contains(f.later), "幅 \(width): あとで が見える [\(debugFrames(window))]")
            XCTAssertFalse(f.answer.intersects(f.later), "幅 \(width): 2つは重ならない")
            XCTAssertFalse(summary.intersects(f.answer) || summary.intersects(f.later), "幅 \(width): 要約はボタンと重ならない")
            let body = summary.minY - 8 - f.area.minY
            XCTAssertGreaterThanOrEqual(body, 160, "幅 \(width): 本文の見えている高さが160pt以上（今 \(body)） [\(debugFrames(window))]")
        }
    }

    /// 上のエラーの帯・文字が大きい・長い要約・パネルごと高さ 800 で、両方のボタンが各1つ・全部が見える（帯は、パネルの中にあり、詳細の外）
    func testBarFitsInPanelWithBannerAtLargeSize() async throws {
        for width in [CGFloat(375), CGFloat(380)] {
            let (app, _, _, panel, voice) = try await fixture([longOptionItem()])
            panel.open(id: app.store.items[0].id)
            try XCTUnwrap(panel.detail).toggle(option: "o1")
            app.ui.banner = UIState.Banner(text: "鍵が合いません", source: nil, kind: .other)
            let window = try mountDetail(app, panel, voice, width: width, height: 800, size: .xxxLarge)
            defer { window.isHidden = true }
            let placed = await settle { barFrames(in: window)?.summary != nil }
            XCTAssertTrue(placed, "幅 \(width): 要約が出ている [\(debugFrames(window))]")
            XCTAssertEqual(framesOf("mark.decisions.answer", in: window).count, 1, "幅 \(width): 回答のボタンは1つ")
            XCTAssertEqual(framesOf("mark.decisions.later", in: window).count, 1, "幅 \(width): あとで は1つ")
            XCTAssertEqual(framesOf("mark.decisions.remind", in: window).count, 1, "幅 \(width): 10分後は1つ")
            guard let f = barFrames(in: window) else { return XCTFail("幅 \(width): 目印が無い") }
            XCTAssertTrue(f.area.contains(f.answer), "幅 \(width): 回答が見える [\(debugFrames(window))]")
            XCTAssertTrue(f.area.contains(f.later), "幅 \(width): あとで が見える [\(debugFrames(window))]")
            app.ui.banner = nil
        }
    }

    /// 確認待ち（ボタンが「保存状態を確認」）でも、同じ境界・幅・文字で、両方が各1つ・全部が見える。要約は出ない
    func testBarFitsAtTheThresholdWithLongButtonLabel() async throws {
        let pin = CGFloat(AnswerBar.pinHeight)
        for width in [CGFloat(375), CGFloat(380)] {
            let (app, _, link, panel, voice) = try await fixture([longOptionItem()])
            panel.open(id: app.store.items[0].id)
            let detail = try XCTUnwrap(panel.detail)
            detail.toggle(option: "o1")
            detail.answer(voiceBusy: false)
            try await waitFor { link.sent.contains { $0.string("type") == "answer" } }
            let seq = try XCTUnwrap(link.sent.first { $0.string("type") == "answer" }?.string("sequence"))
            link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("unknown"), "message": .string("保存結果を確認できません")])))
            try await waitFor { detail.answerLabel == "保存状態を確認" }
            let (window, _) = try mountDetailView(app, detail, voice, width: width, height: pin, size: .xxxLarge)
            defer { window.isHidden = true }
            _ = await testMarkAppears("mark.decisions.answer", in: window)
            let placed = await settle { barFrames(in: window) != nil }
            XCTAssertTrue(placed, "幅 \(width): 目印が出ている")
            XCTAssertEqual(framesOf("mark.decisions.answer", in: window).count, 1, "幅 \(width): 回答のボタンは1つ")
            XCTAssertEqual(framesOf("mark.decisions.later", in: window).count, 1, "幅 \(width): あとで は1つ")
            XCTAssertEqual(framesOf("mark.decisions.remind", in: window).count, 1, "幅 \(width): 10分後は1つ")
            XCTAssertTrue(framesOf("mark.decisions.summary", in: window).isEmpty, "幅 \(width): 要約は出ない")
            guard let f = barFrames(in: window) else { return XCTFail("幅 \(width): 目印が無い") }
            XCTAssertTrue(f.area.contains(f.answer), "幅 \(width): 保存状態を確認が見える [\(debugFrames(window))]")
            XCTAssertTrue(f.area.contains(f.later), "幅 \(width): あとで が見える [\(debugFrames(window))]")
            XCTAssertFalse(f.answer.intersects(f.later), "幅 \(width): 2つは重ならない")
        }
    }

    /// 固定の境界より1pt低い時は、固定しない。要約は出ず、2つのボタンは本文の末尾に各1つ・末尾まで動かせば両方見える
    func testBelowTheThresholdButtonsAreInContentWithoutSummary() async throws {
        let (app, _, _, panel, voice) = try await fixture([longOptionItem()])
        panel.open(id: app.store.items[0].id)
        let detail = try XCTUnwrap(panel.detail)
        detail.toggle(option: "o1")
        let (window, _) = try mountDetailView(app, detail, voice, height: CGFloat(AnswerBar.pinHeight) - 1)
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.decisions.answer", in: window)
        let noSummary = await testMarkDisappears("mark.decisions.summary", in: window)
        XCTAssertTrue(noSummary, "要約は出ない")
        XCTAssertEqual(framesOf("mark.decisions.answer", in: window).count, 1, "回答のボタンは本文の側に1つ")
        XCTAssertEqual(framesOf("mark.decisions.later", in: window).count, 1, "あとで は本文の側に1つ")
        XCTAssertEqual(framesOf("mark.decisions.remind", in: window).count, 1, "10分後 は本文の側に1つは1つ")
        await scrollDetailToEnd("mark.decisions.answer", in: window)
        let inside = await settle {
            guard let f = barFrames(in: window) else { return false }
            return f.area.contains(f.answer) && f.area.contains(f.later)
        }
        XCTAssertTrue(inside, "末尾まで動かすと、両方のボタンが見える [\(debugFrames(window))]")
    }

    /// 送信中は「回答する」が押せず（「送信中」）、「あとで」は押せる。どちらの目印も1つずつ
    func testCanAnswerAndCanLaterAreCheckedSeparately() async throws {
        let (app, _, link, panel, voice) = try await fixture([decisionItem("d0")])
        panel.open(id: app.store.items[0].id)
        let detail = try XCTUnwrap(panel.detail)
        detail.toggle(option: "o1")
        detail.answer(voiceBusy: false)
        try await waitFor { link.sent.contains { $0.string("type") == "answer" } }
        XCTAssertEqual(detail.answerLabel, "送信中")
        XCTAssertFalse(detail.canAnswer, "送信中は、回答できない")
        XCTAssertTrue(detail.canLater, "送信中も、あとで は押せる")
        let window = try mountDetail(app, panel, voice, height: 800)
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.decisions.later", in: window)
        XCTAssertEqual(framesOf("mark.decisions.answer", in: window).count, 1, "回答のボタンは1つ")
        XCTAssertEqual(framesOf("mark.decisions.later", in: window).count, 1, "あとで は1つ")
        XCTAssertEqual(framesOf("mark.decisions.remind", in: window).count, 1, "10分後は1つ")
    }

    /// 重なりの試験の共通の組み立て: 判断待ち1件（本文は長い）・詳細を開いて o1 を選んだ・偽の通信つきの窓の材料
    private func overlapFixture() async throws -> (ViewerRig, DecisionsPanelModel, VoiceModel) {
        let rig = try await makeRig()
        rig.link.emit(.message(jmsg("snapshot", ["decisions": .array([longDecisionItem()])])))
        try await waitFor { rig.app.store.items.count == 1 }
        let panel = DecisionsPanelModel(app: rig.app)
        panel.open(id: rig.app.store.items[0].id)
        try XCTUnwrap(panel.detail).toggle(option: "o1")
        return (rig, panel, VoiceModel(app: rig.app))
    }

    /// 一時の知らせと、取得の表示（取得の途中・キャンセルのボタン）を出す
    private func showToastAndFetch(_ rig: ViewerRig) throws {
        rig.app.showToast("一時の知らせ")
        _ = try begin(rig, kind: "image", mime: "image/png", name: "s.png", bytes: Data([1, 2, 3]))
    }

    /// 知らせ・取得の表示の目印が出ている事を先に見て、2つのボタンの枠が、それらと重ならない事を見る（枠の値は失敗の文に添える）
    /// `pinnedToBar`: 狭い幅（シート）は、知らせの下端がバーの上端の 16pt 上に固定する。広い幅は固定しない（知らせは端末の下の端）
    private func assertBarClearOfOverlay(_ window: UIWindow, _ label: String, pinnedToBar: Bool = true, file: StaticString = #filePath, line: UInt = #line) async {
        _ = await testMarkAppears("mark.decisions.answer", in: window)
        let toast = await testMarkAppears("mark.screen.toast", in: window)
        let media = await testMarkAppears("mark.media.progress", in: window)
        XCTAssertNotNil(toast, "\(label): 対照: 知らせの目印が出ている", file: file, line: line)
        XCTAssertNotNil(media, "\(label): 対照: 取得の表示の目印が出ている", file: file, line: line)
        // 重ねる物は、窓の中に1つずつだけ（外側と内側の両方の場所で描いていないこと）
        XCTAssertEqual(framesOf("mark.screen.toast", in: window).count, 1, "\(label): 知らせは1つだけ出る [\(debugFrames(window))]", file: file, line: line)
        XCTAssertEqual(framesOf("mark.media.progress", in: window).count, 1, "\(label): 取得の表示は1つだけ出る [\(debugFrames(window))]", file: file, line: line)
        guard let answer = framesOf("mark.decisions.answer", in: window).first,
              let later = framesOf("mark.decisions.later", in: window).first,
              let toastRect = framesOf("mark.screen.toast", in: window).first,
              let mediaRect = framesOf("mark.media.progress", in: window).first else {
            return XCTFail("\(label): 目印が無い [\(debugFrames(window))]", file: file, line: line)
        }
        for button in [answer, later] {
            XCTAssertFalse(button.intersects(toastRect), "\(label): ボタン \(button) は知らせ \(toastRect) と重ならない [\(debugFrames(window))]", file: file, line: line)
            XCTAssertFalse(button.intersects(mediaRect), "\(label): ボタン \(button) は取得の表示 \(mediaRect) と重ならない [\(debugFrames(window))]", file: file, line: line)
        }
        // 両方のボタンは見える枠の中にある
        let visible = window.bounds.inset(by: window.safeAreaInsets)
        for button in [answer, later] {
            XCTAssertTrue(visible.contains(button), "\(label): ボタン \(button) は見える枠 \(visible) の中にある", file: file, line: line)
        }
        if pinnedToBar {
            // 固定している（要約の目印が1つ）。知らせの下端は、バーの上端（要約の上端 − 8）の 16pt 上（前後1pt）
            let summary = framesOf("mark.decisions.summary", in: window)
            XCTAssertEqual(summary.count, 1, "\(label): 固定している（要約の目印が1つ） [\(debugFrames(window))]", file: file, line: line)
            if let top = summary.first {
                XCTAssertEqual(toastRect.maxY, top.minY - 8 - 16, accuracy: 1, "\(label): 知らせの下端がバーの上端の 16pt 上（今 \(toastRect.maxY)、要約の上端 \(top.minY)）", file: file, line: line)
            }
        } else {
            XCTAssertTrue(noticeStaysInTerminalClearOfAnswer(window), "\(label): 知らせと取得の表示が、端末の枠の中で、右の列の回答と交わらない [\(debugFrames(window))]", file: file, line: line)
        }
    }

    /// 狭い幅（パネルがシートで出ている = OverlayPresenter(.panel) を DecisionsPanel に付けて枠に入れる）: 知らせと取得の表示が、回答のバーと重ならない
    func testBarIsNotCoveredByToastOrMediaProgress() async throws {
        let (rig, panel, voice) = try await overlapFixture()
        rig.app.setDecisionsShown(true)
        ScreenModel(app: rig.app).panelLayoutChanged(shown: true, compactWidth: true)
        try showToastAndFetch(rig)
        let window = try mountForTest(HeightHost(box: HeightBox(height: 800), width: 375,
            content: DecisionsPanel(app: rig.app, panel: panel, voice: voice)
                .modifier(OverlayPresenter(app: rig.app, viewer: rig.viewer, host: .panel))))
        defer { window.isHidden = true }
        await assertBarClearOfOverlay(window, "狭い幅（.panel）")
    }

    /// 広い幅（パネルは右の列。知らせと取得の表示は端末の下の端）: 同じ確かめを、本物の ScreenView の上で
    func testBarIsNotCoveredByToastOrMediaProgressWide() async throws {
        let rig = try await makeRig()
        rig.link.emit(.message(jmsg("snapshot", ["decisions": .array([longDecisionItem()])])))
        try await waitFor { rig.app.store.items.count == 1 }
        rig.app.setDecisionsShown(true)
        let models = ScreenModels(app: rig.app)
        models.panel.open(id: rig.app.store.items[0].id)
        try XCTUnwrap(models.panel.detail).toggle(option: "o1")
        try showToastAndFetch(rig)
        let window = try mountForTest(ScreenView(app: rig.app, screen: models.screen, keys: models.keys, input: models.input,
                                                 native: models.native, files: models.files, panel: models.panel,
                                                 viewer: models.viewer, voice: models.voice, touch: models.touch,
                                                 settings: models.settings, pairing: models.pairing, models: models))
        window.frame = CGRect(x: 0, y: 0, width: 1180, height: 820)   // 広い幅（右の列に詳細）
        window.layoutIfNeeded()
        defer { window.isHidden = true }
        await assertBarClearOfOverlay(window, "広い幅（ScreenView・右の列）", pinnedToBar: false)
    }

    /// 固定しない（高さ 300・文字が最大の 800）で、取得の表示と知らせを出したまま本文の末尾まで動かすと、2つのボタンは知らせ・取得の表示と重ならず、枠の中に見える。
    /// 重ねる物の高さの分だけ、本文の末尾を上へ上げている事の確かめ（末尾まで動かし直しながら、空く所を待つ）
    func testUnpinnedButtonsClearOverlayAtEnd() async throws {
        for (height, size) in [(CGFloat(300), DynamicTypeSize.large), (CGFloat(800), DynamicTypeSize.accessibility5)] {
            let (rig, panel, voice) = try await overlapFixture()
            rig.app.setDecisionsShown(true)
            ScreenModel(app: rig.app).panelLayoutChanged(shown: true, compactWidth: true)
            try showToastAndFetch(rig)
            let window = try mountForTest(DetailHost(box: HeightBox(height: height), width: 375,
                content: DecisionDetailView(app: rig.app, detail: try XCTUnwrap(panel.detail), voice: voice)
                    .modifier(OverlayPresenter(app: rig.app, viewer: rig.viewer, host: .panel)))
                .environment(\.dynamicTypeSize, size))
            defer { window.isHidden = true }
            _ = await testMarkAppears("mark.media.progress", in: window)
            _ = await testMarkAppears("mark.screen.toast", in: window)
            var clear = false
            let deadline = ContinuousClock.now + .seconds(4)
            while ContinuousClock.now < deadline {
                await scrollDetailToEnd("mark.decisions.answer", in: window)
                if let area = framesOf("test.area", in: window).first,
                   let answer = framesOf("mark.decisions.answer", in: window).first,
                   let later = framesOf("mark.decisions.later", in: window).first,
                   let toast = framesOf("mark.screen.toast", in: window).first,
                   let media = framesOf("mark.media.progress", in: window).first,
                   [answer, later].allSatisfy({ !$0.intersects(toast) && !$0.intersects(media) && area.contains($0) }) {
                    clear = true
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertTrue(clear, "高さ \(height)・\(size): 末尾まで動かすと、ボタンが知らせ・取得の表示と重ならず、枠の中に見える [\(debugFrames(window))]")
        }
    }

    /// 固定しない（高さ 300・文字が最大の 800）で、知らせと取得の表示を出したまま末尾まで動かし、それらを消す。
    /// 再スクロールせずに、［回答する］［あとで］の枠は消す前と同じ（前後1pt）。一度付いた余白は、その詳細を閉じるまで減らさない
    func testButtonsDoNotMoveWhenNoticeClears() async throws {
        for (height, size) in [(CGFloat(300), DynamicTypeSize.large), (CGFloat(800), DynamicTypeSize.accessibility5)] {
            let (rig, panel, voice) = try await overlapFixture()
            rig.app.setDecisionsShown(true)
            ScreenModel(app: rig.app).panelLayoutChanged(shown: true, compactWidth: true)
            try showToastAndFetch(rig)
            let window = try mountForTest(DetailHost(box: HeightBox(height: height), width: 375,
                content: DecisionDetailView(app: rig.app, detail: try XCTUnwrap(panel.detail), voice: voice)
                    .modifier(OverlayPresenter(app: rig.app, viewer: rig.viewer, host: .panel)))
                .environment(\.dynamicTypeSize, size))
            defer { window.isHidden = true }
            _ = await testMarkAppears("mark.media.progress", in: window)
            _ = await testMarkAppears("mark.screen.toast", in: window)
            // 末尾まで動かし、ボタンが知らせの上に出るまで待つ。ここから先は、再スクロールしない
            var before: (answer: CGRect, later: CGRect)?
            let deadline = ContinuousClock.now + .seconds(4)
            while ContinuousClock.now < deadline {
                await scrollDetailToEnd("mark.decisions.answer", in: window)
                if let a = framesOf("mark.decisions.answer", in: window).first,
                   let l = framesOf("mark.decisions.later", in: window).first,
                   let t = framesOf("mark.screen.toast", in: window).first,
                   let m = framesOf("mark.media.progress", in: window).first,
                   [a, l].allSatisfy({ !$0.intersects(t) && !$0.intersects(m) }) {
                    before = (a, l)
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard let before else { return XCTFail("高さ \(height)・\(size): 末尾まで動かしても、ボタンが知らせの上に出ない [\(debugFrames(window))]") }
            // 知らせと取得の表示を消す（取得を取り消し、時計を進めて知らせを消す）
            rig.app.media.cancelCurrent()
            rig.w.clock.advance(by: .seconds(4))
            let gone = await testMarkDisappears("mark.screen.toast", in: window)
            XCTAssertTrue(gone, "対照: 知らせが消えた")
            await layoutSettled(in: window, prefix: "mark.")   // 固定の時間ではなく、行の位置が落ち着くまで待つ
            let answerDY = (framesOf("mark.decisions.answer", in: window).first?.minY ?? .nan) - before.answer.minY
            let laterDY = (framesOf("mark.decisions.later", in: window).first?.minY ?? .nan) - before.later.minY
            XCTAssertLessThanOrEqual(abs(answerDY), 1, "高さ \(height)・\(size): 知らせが消えた後も［回答する］は動かない（\(answerDY) pt 動いた）")
            XCTAssertLessThanOrEqual(abs(laterDY), 1, "高さ \(height)・\(size): 知らせが消えた後も［あとで］は動かない（\(laterDY) pt 動いた）")
        }
    }

    /// 別の詳細へ替えると、余白は 0 から始まる（前の詳細の余白を持ち越さない）。替えた詳細は、末尾まで動かすと、あとでの下端が窓の下端の 16pt の所
    func testMarginStartsAtZeroForAnotherDetail() async throws {
        let rig = try await makeRig()
        rig.link.emit(.message(jmsg("snapshot", ["decisions": .array([longDecisionItem("d0"), longDecisionItem("d1")])])))
        try await waitFor { rig.app.store.items.count == 2 }
        let panel = DecisionsPanelModel(app: rig.app)
        let voice = VoiceModel(app: rig.app)
        rig.app.setDecisionsShown(true)
        ScreenModel(app: rig.app).panelLayoutChanged(shown: true, compactWidth: true)
        let first = try XCTUnwrap(rig.app.store.items.first { $0.remoteId == "d0" }).id
        let second = try XCTUnwrap(rig.app.store.items.first { $0.remoteId == "d1" }).id
        panel.open(id: first)
        try showToastAndFetch(rig)
        let window = try mountForTest(HeightHost(box: HeightBox(height: 300), width: 375,
            content: DecisionsPanel(app: rig.app, panel: panel, voice: voice)
                .modifier(OverlayPresenter(app: rig.app, viewer: rig.viewer, host: .panel))))
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.media.progress", in: window)
        _ = await testMarkAppears("mark.screen.toast", in: window)
        await scrollDetailToEnd("mark.decisions.answer", in: window)   // 前の詳細で、余白を付ける
        rig.app.media.cancelCurrent()
        rig.w.clock.advance(by: .seconds(4))
        _ = await testMarkDisappears("mark.screen.toast", in: window)
        panel.open(id: second)
        _ = await testMarkAppears("mark.decisions.later", in: window)
        var rested = false
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            await scrollDetailToEnd("mark.decisions.later", in: window)
            if let area = framesOf("test.area", in: window).first, let later = framesOf("mark.decisions.later", in: window).first,
               abs(later.maxY - (area.maxY - 16)) < 1 {
                rested = true
                break
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(rested, "別の詳細では、余白が 0 から始まり、あとでの下端が窓の下端の 16pt の所 [\(debugFrames(window))]")
    }

    /// 要約が2行の詳細から、要約の出ない詳細（選ぶ物が無い判断）へ直接替えると、知らせは新しいバーの上端の 16pt 上へ動く（バーの高さに合わせる）
    func testToastFollowsBarWhenDetailChangesToNoSummary() async throws {
        let rig = try await makeRig()
        // 選ぶ物が無い判断（選択肢が無く、コメントも無い）は、要約が出ない。選択肢のある「まだ選んでいません」とは違う
        guard case .object(var noOptions) = decisionItem("d1") else { return XCTFail("形") }
        noOptions["options"] = .array([])
        rig.link.emit(.message(jmsg("snapshot", ["decisions": .array([longOptionItem("d0"), .object(noOptions)])])))
        try await waitFor { rig.app.store.items.count == 2 }
        let panel = DecisionsPanelModel(app: rig.app)
        let voice = VoiceModel(app: rig.app)
        rig.app.setDecisionsShown(true)
        ScreenModel(app: rig.app).panelLayoutChanged(shown: true, compactWidth: true)
        let first = try XCTUnwrap(rig.app.store.items.first { $0.remoteId == "d0" }).id
        let second = try XCTUnwrap(rig.app.store.items.first { $0.remoteId == "d1" }).id
        panel.open(id: first)
        try XCTUnwrap(panel.detail).toggle(option: "o1")
        rig.app.showToast("一時の知らせ")
        let window = try mountForTest(HeightHost(box: HeightBox(height: 800), width: 375,
            content: DecisionsPanel(app: rig.app, panel: panel, voice: voice)
                .modifier(OverlayPresenter(app: rig.app, viewer: rig.viewer, host: .panel))))
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.screen.toast", in: window)
        let pinned = await settle { framesOf("mark.decisions.summary", in: window).count == 1 }
        XCTAssertTrue(pinned, "対照: 要約が出ている（2行の詳細）")
        let summaryHeight = framesOf("mark.decisions.summary", in: window).first?.height ?? 0
        XCTAssertGreaterThan(summaryHeight, 30, "対照: 替える前の要約は2行（1行より高い）[高さ \(summaryHeight)]")
        // 替える前: 知らせの下端 = バーの上端（要約の上端 − 8）− 16 の前後1pt（5回続けて）
        let placedBefore = await stableFor5Frames { pinnedToastIsPlaced(window) }
        XCTAssertTrue(placedBefore, "替える前: 知らせの下端がバーの上端の 16pt 上 [\(debugFrames(window))]")
        let beforeBottom = framesOf("mark.screen.toast", in: window).first?.maxY ?? .nan
        // 要約の出ない詳細へ直接替える。バーは要約の分だけ低くなり、知らせもそれに合わせて下がる（差は 1pt より大きい）
        panel.open(id: second)
        let moved = await settle {
            guard framesOf("mark.decisions.summary", in: window).isEmpty,
                  let answer = framesOf("mark.decisions.answer", in: window).first,
                  let toast = framesOf("mark.screen.toast", in: window).first else { return false }
            return abs(toast.maxY - (answer.minY - 8 - 16)) < 1
        }
        XCTAssertTrue(moved, "要約の出ない詳細では、知らせが新しいバーの上端の 16pt 上 [\(debugFrames(window))]")
        let afterBottom = framesOf("mark.screen.toast", in: window).first?.maxY ?? .nan
        XCTAssertGreaterThan(afterBottom - beforeBottom, 1, "替えた後に、知らせが下がった（前 \(beforeBottom)、後 \(afterBottom)）")
    }

    /// 余白は、バーを出している時だけ付く。知らせの下端は、窓の下端から 16pt（パディング）の所にあり、固定している間だけ、バーの上へ上がる。固定しない・鍵・閉じた時は、その 16pt の所へ戻る
    func testOverlayMarginIsZeroWhenBarIsNotShown() async throws {
        let (rig, panel, voice) = try await overlapFixture()
        let app = rig.app
        app.setDecisionsShown(true)
        ScreenModel(app: app).panelLayoutChanged(shown: true, compactWidth: true)
        try showToastAndFetch(rig)
        let box = HeightBox(height: 800)
        let window = try mountForTest(HeightHost(box: box, width: 375,
            content: DecisionsPanel(app: app, panel: panel, voice: voice)
                .modifier(OverlayPresenter(app: app, viewer: rig.viewer, host: .panel))))
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.screen.toast", in: window)
        /// 知らせの下端（窓の座標）。出ていなければ nil
        func toastBottom() -> CGFloat? { framesOf("mark.screen.toast", in: window).first.map { $0.maxY } }
        /// 窓の下端から 16pt（パディング）の所か
        func atRest(_ height: CGFloat) -> Bool { abs((toastBottom() ?? -1) - (height - 16)) < 1 }
        // 1. 詳細を閉じた（一覧）: バーは無く、知らせは下端の 16pt の所
        panel.closeDetail()
        let listed = await testMarkDisappears("mark.decisions.answer", in: window)
        XCTAssertTrue(listed, "対照: 一覧では、回答のバーが出ていない")
        let restedInList = await settle { atRest(800) }
        XCTAssertTrue(restedInList, "一覧では、知らせが下端の 16pt の所（今 \(String(describing: toastBottom())) [\(debugFrames(window))]）")
        // 2. 詳細を固定して開いた: 知らせは、バーの上へ上がる（回答のボタンより上で終わる）
        panel.open(id: app.store.items[0].id)
        _ = await testMarkAppears("mark.decisions.answer", in: window)
        let raised = await settle {
            guard let bottom = toastBottom(), let answer = framesOf("mark.decisions.answer", in: window).first else { return false }
            return bottom <= answer.minY && framesOf("mark.decisions.summary", in: window).count == 1
        }
        XCTAssertTrue(raised, "固定した時は、知らせがバーの上へ上がる（今 \(String(describing: toastBottom())) [\(debugFrames(window))]）")
        // 3. 固定しない（高さを下げる）: 知らせは、また下端の 16pt の所へ戻る
        box.height = 300
        let unpinned = await settle { framesOf("mark.decisions.summary", in: window).isEmpty && atRest(300) }
        XCTAssertTrue(unpinned, "固定しない時は、知らせが下端の 16pt の所（今 \(String(describing: toastBottom())) 窓の下端 300 [\(debugFrames(window))]）")
        // 4. 鍵がかかった（固定していた状態に戻して）: 知らせは下端の 16pt の所
        box.height = 800
        _ = await settle { framesOf("mark.decisions.summary", in: window).count == 1 }
        rig.link.emit(.message(jmsg("snapshot", ["decisions": .array([longDecisionItem(locked: true)])])))
        let lockedRest = await settle { framesOf("mark.decisions.answer", in: window).isEmpty && atRest(800) }
        XCTAssertTrue(lockedRest, "鍵の時は、知らせが下端の 16pt の所（今 \(String(describing: toastBottom())) [\(debugFrames(window))]）")
    }

    /// 期待する状態（ボタン各1つ・要約が固定なら1つ・固定しなければ0）になり、ボタンの場所が5回続けて同じになるまで待つ（最大5秒）。落ち着けば、その場所を返す
    private func steadyBar(in window: UIWindow, pinned: Bool) async -> (answer: CGRect, later: CGRect)? {
        var last: (answer: CGRect, later: CGRect)?
        var same = 0
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            let ok = framesOf("mark.decisions.answer", in: window).count == 1
                && framesOf("mark.decisions.later", in: window).count == 1
                && framesOf("mark.decisions.summary", in: window).count == (pinned ? 1 : 0)
            if ok, let f = barFrames(in: window) {
                if let l = last, l.answer == f.answer, l.later == f.later { same += 1 } else { same = 1 }
                last = (f.answer, f.later)
                if same >= 5, let l = last { return l }
            } else {
                same = 0
                last = nil
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    /// 固定の境界の上と下を行ったり来たり（pin → pin+20 → pin-20 → pin+20）しても、期待する状態（固定なら要約が1つ、固定しなければ0）になるまで待ってから、10回見て、同じ数・同じ場所のまま
    func testPinningDoesNotOscillate() async throws {
        let pin = CGFloat(AnswerBar.pinHeight)
        let (app, _, _, panel, voice) = try await fixture([longOptionItem()])
        panel.open(id: app.store.items[0].id)
        let detail = try XCTUnwrap(panel.detail)
        detail.toggle(option: "o1")
        let (window, box) = try mountDetailView(app, detail, voice, height: pin)
        defer { window.isHidden = true }
        for (height, pinned) in [(pin, true), (pin + 20, true), (pin - 20, false), (pin + 20, true)] {
            box.height = height
            guard let steady = await steadyBar(in: window, pinned: pinned) else {
                return XCTFail("高さ \(height): 固定 \(pinned) の状態に落ち着かない [\(debugFrames(window))]")
            }
            for _ in 0..<10 {   // 落ち着いた後も、少し間をおいて10回見る（同じ数・同じ場所のまま）
                try? await Task.sleep(for: .milliseconds(20))
                XCTAssertEqual(framesOf("mark.decisions.answer", in: window).count, 1, "高さ \(height): 回答のボタンは1つのまま")
                XCTAssertEqual(framesOf("mark.decisions.later", in: window).count, 1, "高さ \(height): あとで は1つのまま")
                XCTAssertEqual(framesOf("mark.decisions.remind", in: window).count, 1, "高さ \(height): 10分後 は1つのままは1つ")
                let now = barFrames(in: window)
                XCTAssertEqual(now?.answer, steady.answer, "高さ \(height): 回答の場所が動かない [\(debugFrames(window))]")
                XCTAssertEqual(now?.later, steady.later, "高さ \(height): あとで の場所が動かない [\(debugFrames(window))]")
            }
        }
    }

    /// 鍵がかかると、固定した時も本文の側の時も、回答・あとで・要約・失敗の文が全部出ない（見出しと鍵の知らせだけ）
    func testLockRemovesEverythingFromBarAndContent() async throws {
        for (height, size) in [(CGFloat(AnswerBar.pinHeight), DynamicTypeSize.large), (CGFloat(800), DynamicTypeSize.accessibility5)] {
            let (app, _, link, panel, voice) = try await fixture([longOptionItem()])
            panel.open(id: app.store.items[0].id)
            let detail = try XCTUnwrap(panel.detail)
            detail.toggle(option: "o1")
            let (window, _) = try mountDetailView(app, detail, voice, height: height, size: size)
            defer { window.isHidden = true }
            _ = await testMarkAppears("mark.decisions.answer", in: window)
            detail.answer(voiceBusy: false)
            try await waitFor { link.sent.contains { $0.string("type") == "answer" } }
            let seq = try XCTUnwrap(link.sent.first { $0.string("type") == "answer" }?.string("sequence"))
            link.emit(.message(jmsg("error", ["message": .string("回答できませんでした"), "sequence": .string(seq)])))
            let failed = await testMarkAppears("mark.decisions.failure", in: window)
            XCTAssertNotNil(failed, "高さ \(height)・\(size): 対照: 失敗の文が出ている")
            link.emit(.message(jmsg("snapshot", ["decisions": .array([longDecisionItem(locked: true)])])))
            let locked = await testMarkAppears("mark.decisions.locked", in: window)
            XCTAssertNotNil(locked, "高さ \(height)・\(size): 鍵の知らせが出ている")
            for id in ["mark.decisions.answer", "mark.decisions.later", "mark.decisions.remind", "mark.decisions.summary", "mark.decisions.failure"] {
                let gone = await testMarkDisappears(id, in: window)
                XCTAssertTrue(gone, "高さ \(height)・\(size): 鍵の後は \(id) が出ない")
            }
        }
    }

    /// 本物の ScreenView の詳細（広い = 右の列、狭い = シート）。詳細は ScreenModels の詳細パネルで開き、選ぶ 1 つを o1 にする
    private func screenFixture(_ rig: ViewerRig) async throws -> ScreenModels {
        rig.link.emit(.message(jmsg("snapshot", ["decisions": .array([longDecisionItem()])])))
        try await waitFor { rig.app.store.items.count == 1 }
        rig.app.setDecisionsShown(true)
        let models = ScreenModels(app: rig.app)
        models.panel.open(id: rig.app.store.items[0].id)
        try XCTUnwrap(models.panel.detail).toggle(option: "o1")
        return models
    }

    /// 本物の ScreenView を、幅の箱（WidthHost）の中に載せる
    /// `withRoot`: 本物の `.root` の OverlayPresenter を載せる（RootView と同じ組み合わせ。知らせと取得中は、ここで出る）
    private func mountScreenWidth(_ rig: ViewerRig, _ m: ScreenModels, _ box: WidthBox, category: UIContentSizeCategory, withRoot: Bool = false) throws -> UIWindow {
        let screen = ScreenView(app: rig.app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        let content: AnyView = withRoot
            ? AnyView(screen.modifier(OverlayPresenter(app: rig.app, viewer: m.viewer, host: .root)))
            : AnyView(screen)
        return try mountForTest(WidthHost(box: box, content: content), category: category)
    }

    /// 窓の中の端末（TerminalHostView）
    @MainActor private func terminalHostView(_ view: UIView) -> UIView? {
        if view is TerminalHostView { return view }
        for child in view.subviews {
            if let found = terminalHostView(child) { return found }
        }
        return nil
    }

    /// 広い幅: 知らせと取得の表示が端末の枠の中にあり、右の列の回答のボタンと交わらない
    @MainActor private func noticeStaysInTerminalClearOfAnswer(_ window: UIWindow) -> Bool {
        guard let term = terminalHostView(window), let answer = framesOf("mark.decisions.answer", in: window).first else { return false }
        let area = term.convert(term.bounds, to: window)
        let notices = framesOf("mark.screen.toast", in: window) + framesOf("mark.media.progress", in: window)
        guard notices.count == 2 else { return false }
        return notices.allSatisfy { area.contains($0) && !$0.intersects(answer) }
    }

    /// 幅の区分を、広い → 狭い → 広いと、本物の ScreenView（広い = 右の列、狭い = シート）で実際に切り替える。
    /// 各幅へ移り終わった事を先に待つ（狭い = シートが出ている、広い = 出ていない。5回続けて同じ）。窓の全体で、両方のボタンが各1つ・詳細・下書き・選択が同じ・知らせと取得の表示が各1つ
    /// 狭い幅は、知らせの下端がバーの 16pt 上。広い幅は、知らせと取得の表示が端末の枠の中で、右の列の回答のボタンと交わらない
    func testWidthClassSwitchKeepsDetailDraftAndSingleButtons() async throws {
        let rig = try await makeRig()
        let m = try await screenFixture(rig)
        let detail = try XCTUnwrap(m.panel.detail)
        detail.draft.text = "下書き"
        try showToastAndFetch(rig)
        let box = WidthBox()
        let window = try mountScreenWidth(rig, m, box, category: .large)
        defer { window.isHidden = true }
        for width in [UserInterfaceSizeClass.regular, .compact, .regular] {
            box.width = width
            let compact = width == .compact
            let moved = await stableFor5Frames { (window.rootViewController?.presentedViewController != nil) == compact }
            XCTAssertTrue(moved, "\(width): 移り終わらない（狭い = シートが出ている、広い = 出ていない [\(debugFrames(window))]）")
            let steady = await settle {
                framesOf("mark.decisions.answer", in: window).count == 1 && framesOf("mark.decisions.later", in: window).count == 1
            }
            XCTAssertTrue(steady, "\(width): 両方のボタンが窓の全体で各1つ [\(debugFrames(window))]")
            XCTAssertTrue(m.panel.detail === detail, "\(width): 詳細は開いたまま")
            XCTAssertEqual(detail.draft.text, "下書き", "\(width): 下書きの文字は同じ")
            XCTAssertEqual(detail.draft.options, ["o1"], "\(width): 選択は同じ")
            XCTAssertEqual(framesOf("mark.screen.toast", in: window).count, 1, "\(width): 知らせは1つだけ出る [\(debugFrames(window))]")
            XCTAssertEqual(framesOf("mark.media.progress", in: window).count, 1, "\(width): 取得の表示は1つだけ出る [\(debugFrames(window))]")
            if compact {
                // 固定している: 知らせの下端 = バーの上端（要約の上端 − 8）− 16 の、前後1pt。上がり過ぎていないことも見る（5回続けて）
                let placed = await stableFor5Frames { pinnedToastIsPlaced(window) }
                XCTAssertTrue(placed, "\(width): 固定した時、知らせの下端がバーの上端の 16pt 上 [\(debugFrames(window))]")
            } else {
                let inTerminal = await stableFor5Frames { noticeStaysInTerminalClearOfAnswer(window) }
                XCTAssertTrue(inTerminal, "\(width): 知らせと取得の表示が、端末の枠の中で、右の列の回答と交わらない [\(debugFrames(window))]")
            }
        }
    }

    /// 固定している時、知らせの下端がバーの上端（要約の上端 − 8）の 16pt 上（前後1pt）にある。目印が揃っていなければ false
    @MainActor private func pinnedToastIsPlaced(_ window: UIWindow) -> Bool {
        guard let summary = framesOf("mark.decisions.summary", in: window).first,
              let toast = framesOf("mark.screen.toast", in: window).first else { return false }
        return abs(toast.maxY - (summary.minY - 8 - 16)) < 1
    }

    /// 文字が最大（固定しない）で、狭い幅で知らせを出して余白を付け、知らせを消してから、幅を 狭い → 広い → 狭い と替えても、余白の値は減らない（詳細を閉じるまで）。末尾のボタンの位置も同じ
    func testMarginKeepsLargestNoticeAcrossWidthRoundTrip() async throws {
        let rig = try await makeRig()
        let m = try await screenFixture(rig)
        let detail = try XCTUnwrap(m.panel.detail)
        try showToastAndFetch(rig)
        let box = WidthBox()
        box.width = .compact
        let window = try mountScreenWidth(rig, m, box, category: .accessibilityExtraExtraExtraLarge)
        defer { window.isHidden = true }
        let grew = await settle { detail.reservedMargin > 0 }
        XCTAssertTrue(grew, "前提: 狭い幅で知らせを出している間に、余白が付いた")
        let largest = detail.reservedMargin
        rig.app.media.cancelCurrent()
        rig.w.clock.advance(by: .seconds(4))
        let gone = await testMarkDisappears("mark.screen.toast", in: window)
        XCTAssertTrue(gone, "前提: 知らせが消えた")
        // 末尾まで動かした時の回答のボタンの位置を基準にする（余白が減ると、ボタンが上へ動く）
        await scrollDetailToEnd("mark.decisions.answer", in: window)
        let endY = framesOf("mark.decisions.answer", in: window).first?.minY
        XCTAssertNotNil(endY, "前提: 末尾の回答のボタンが見える")
        for width in [UserInterfaceSizeClass.regular, .compact] {
            box.width = width
            let compact = width == .compact
            let switched = await stableFor5Frames { (window.rootViewController?.presentedViewController != nil) == compact }
            XCTAssertTrue(switched, "\(width): 幅の切り替えが移り終わる")
            XCTAssertNotNil(visibleBodyRect("mark.decisions.answer", in: window), "\(width): 前提: 固定していない（回答のボタンの上に UIScrollView がある）")
            XCTAssertEqual(detail.reservedMargin, largest, "\(width): 余白は減らない（前の最大 \(largest)）")
            XCTAssertTrue(m.panel.detail === detail, "\(width): 詳細は開いたまま")
        }
        // 狭い → 広い → 狭いで戻った後、同じ狭い幅で末尾まで動かした時のボタンの位置は、替える前と同じ（画面に出る余白も減らない）
        await scrollDetailToEnd("mark.decisions.answer", in: window)
        let backY = framesOf("mark.decisions.answer", in: window).first?.minY ?? .nan
        XCTAssertEqual(backY, endY ?? .nan, accuracy: 1, "狭い → 広い → 狭いの後、末尾のボタンの位置が替える前と同じ")
    }

    /// 広い幅で知らせを出しても、詳細の余白（reservedMargin）は付かない（知らせは端末の下の端に出る）。文字が最大で、本物の .root の OverlayPresenter を載せて見る
    func testWideToastDoesNotReserveMargin() async throws {
        let rig = try await makeRig()
        let m = try await screenFixture(rig)
        let detail = try XCTUnwrap(m.panel.detail)
        let box = WidthBox()
        box.width = .regular
        let window = try mountScreenWidth(rig, m, box, category: .accessibilityExtraExtraExtraLarge, withRoot: true)
        defer { window.isHidden = true }
        // 前提: 回答のバーは固定されていない（末尾まで動かすと位置が変わる）。固定なら、余白の経路を通らないので、ここで落とす
        let answerShown = await testMarkAppears("mark.decisions.answer", in: window)
        XCTAssertNotNil(answerShown, "前提: 回答のバーが出ている")
        let topY = framesOf("mark.decisions.answer", in: window).first?.minY ?? .nan
        await scrollDetailToEnd("mark.decisions.answer", in: window)
        let endY = framesOf("mark.decisions.answer", in: window).first?.minY ?? .nan
        XCTAssertGreaterThan(abs(topY - endY), 1, "前提: 回答のバーが、末尾まで動く（固定されていない）")
        try showToastAndFetch(rig)
        let shown = await testMarkAppears("mark.screen.toast", in: window)
        XCTAssertNotNil(shown, "前提: 広い幅で知らせが出ている")
        let zero = await stableFor5Frames { detail.reservedMargin == 0 }
        XCTAssertTrue(zero, "広い幅で知らせを出しても、余白は付かない（\(detail.reservedMargin)）")
    }

    /// 長い質問で、空のまま押すと失敗の文の所まで動く。上へ戻してから同じ文のまま押し直すと、もう一度その所まで動く（文が変わらなくても、押したことで動く）
    func testEmptyPressAgainScrollsFailureBackIntoView() async throws {
        let long = String(repeating: "長い質問の文です。", count: 80)
        let (app, _, _, panel, voice) = try await fixture([decisionItem("d0", title: long)])
        panel.open(id: app.store.items[0].id)
        let detail = try XCTUnwrap(panel.detail)
        let window = try mountDetail(app, panel, voice, height: 480)
        defer { window.isHidden = true }
        // 失敗の文が、本文（固定していない部分）の見えている範囲に丸ごと入っているか
        func failureVisible() -> Bool {
            guard let body = visibleBodyRect("mark.decisions.failure", in: window),
                  let failure = frameNow("mark.decisions.failure", in: window) else { return false }
            return body.insetBy(dx: 0, dy: -0.01).contains(failure)   // 0.01pt は、枠を足し引きした時の端数の分（617.0 と 617.0000000000001 を同じと見る）。0.4pt はみ出せば落ちる
        }
        let pinned = await testMarkAppears("mark.decisions.summary", in: window)
        XCTAssertNotNil(pinned, "前提: 回答のバーは固定されている（回答のボタンはスクロールの外）")
        detail.answer(voiceBusy: false)
        let first = await stableFor5Frames { failureVisible() }
        XCTAssertTrue(first, "空で押すと、失敗の文が丸ごと見える所まで動く")
        await scrollDetailToTop("mark.decisions.failure", in: window)
        let hiddenNow = await stableFor5Frames { !failureVisible() }
        XCTAssertTrue(hiddenNow, "前提: 上へ戻すと、失敗の文は見えない")
        detail.answer(voiceBusy: false)   // 同じ文のまま押し直す
        let backInView = await stableFor5Frames { failureVisible() }
        XCTAssertTrue(backInView, "押し直すと、失敗の文が丸ごと見える所まで戻る")
        XCTAssertEqual(detail.failureNotice, 2)
    }

    /// 固定している間に出て消えた知らせの高さは、余白に数えない。固定が外れた時に、もう知らせが無ければ余白は付かない
    func testMarginIsNotRecordedFromNoticeShownWhilePinned() async throws {
        let (rig, panel, voice) = try await overlapFixture()
        let app = rig.app
        app.setDecisionsShown(true)
        ScreenModel(app: app).panelLayoutChanged(shown: true, compactWidth: true)
        app.showToast("一時の知らせ")
        let box = HeightBox(height: 800)
        let window = try mountForTest(HeightHost(box: box, width: 375,
            content: DecisionsPanel(app: app, panel: panel, voice: voice)
                .modifier(OverlayPresenter(app: app, viewer: rig.viewer, host: .panel))))
        defer { window.isHidden = true }
        let shown = await testMarkAppears("mark.screen.toast", in: window)
        XCTAssertNotNil(shown, "前提: 知らせが出ている")
        let detail = try XCTUnwrap(panel.detail)
        let pinned = await settle { framesOf("mark.decisions.answer", in: window).count == 1 && framesOf("mark.decisions.summary", in: window).count == 1 }
        XCTAssertTrue(pinned, "前提: 見えている高さ 800pt で、固定している")
        let zeroWhilePinned = await stableFor5Frames { detail.reservedMargin == 0 }
        XCTAssertTrue(zeroWhilePinned, "固定している間は、知らせの高さを余白に数えない")
        box.height = 300
        let counted = await settle { detail.reservedMargin > 0 }
        XCTAssertTrue(counted, "固定が外れた時に、まだ出ている知らせの高さを数える")
    }

    /// 固定している間に知らせが出て消え、その後に固定が外れた時は、もう知らせが無いので余白は付かない（ボタンが末尾へ動くまで、状態で待つ）
    func testMarginStaysZeroWhenNoticeCameAndWentWhilePinned() async throws {
        let (rig, panel, voice) = try await overlapFixture()
        let app = rig.app
        app.setDecisionsShown(true)
        ScreenModel(app: app).panelLayoutChanged(shown: true, compactWidth: true)
        let detail = try XCTUnwrap(panel.detail)
        let box = HeightBox(height: 800)
        let window = try mountForTest(HeightHost(box: box, width: 375,
            content: DecisionsPanel(app: app, panel: panel, voice: voice)
                .modifier(OverlayPresenter(app: app, viewer: rig.viewer, host: .panel))))
        defer { window.isHidden = true }
        let pinned = await settle { framesOf("mark.decisions.answer", in: window).count == 1 && framesOf("mark.decisions.summary", in: window).count == 1 }
        XCTAssertTrue(pinned, "前提: 見えている高さ 800pt で、固定している")
        let pinnedY = framesOf("mark.decisions.answer", in: window).first?.minY ?? .nan
        app.showToast("一時の知らせ")
        let shown = await testMarkAppears("mark.screen.toast", in: window)
        XCTAssertNotNil(shown, "前提: 固定している間に知らせが出た")
        rig.w.clock.advance(by: .seconds(4))
        let gone = await testMarkDisappears("mark.screen.toast", in: window)
        XCTAssertTrue(gone, "前提: 固定している間に知らせが消えた")
        box.height = 300
        let moved = await settle { abs((framesOf("mark.decisions.answer", in: window).first?.minY ?? .nan) - pinnedY) >= 1 }
        XCTAssertTrue(moved, "固定が外れて、回答のボタンが本文の末尾へ動いた")
        let zero = await stableFor5Frames { detail.reservedMargin == 0 }
        XCTAssertTrue(zero, "固定中に出て消えた知らせは数えず、固定が外れた後も余白は付かない")
    }

    /// 一覧を見ている間に知らせが出ていて、その後に詳細を開く（使う人の実際の順）。最初の描画で知らせの高さは分かっているが、固定しているので余白は0のまま
    func testMarginStaysZeroWhenDetailOpensWhileNoticeIsShown() async throws {
        let (rig, panel, voice) = try await overlapFixture()
        let app = rig.app
        app.setDecisionsShown(true)
        ScreenModel(app: app).panelLayoutChanged(shown: true, compactWidth: true)
        panel.closeDetail()
        let box = HeightBox(height: 800)
        let window = try mountForTest(HeightHost(box: box, width: 375,
            content: DecisionsPanel(app: app, panel: panel, voice: voice)
                .modifier(OverlayPresenter(app: app, viewer: rig.viewer, host: .panel))))
        defer { window.isHidden = true }
        app.showToast("一時の知らせ")
        let shown = await testMarkAppears("mark.screen.toast", in: window)
        XCTAssertNotNil(shown, "前提: 一覧を見ている間に、知らせが出ている")
        panel.open(id: app.store.items[0].id)
        let detail = try XCTUnwrap(panel.detail)
        let pinned = await settle { framesOf("mark.decisions.answer", in: window).count == 1 && framesOf("mark.decisions.summary", in: window).count == 1 }
        XCTAssertTrue(pinned, "前提: 詳細を開いて、見えている高さ 800pt で固定している")
        let zero = await stableFor5Frames { detail.reservedMargin == 0 }
        XCTAssertTrue(zero, "最初の描画で知らせの高さが分かっていても、固定している間は余白に数えない")
    }

    /// 権限の行の名前は、見出しの文字（コマンド・理由）で決まる。理由が後から足されても、コマンドの名前は変わらない
    func testCommandKeyStaysWhenReasonIsAdded() throws {
        guard case .object(var before) = decisionItem("d0") else { return XCTFail("形") }
        before["approval_command"] = .string("ls -la")
        guard case .object(var after) = decisionItem("d0") else { return XCTFail("形") }
        after["approval_command"] = .string("ls -la")
        after["permission_explanation"] = .string("理由の文")
        let beforeParts = DecisionDetailView.indexedParts(DecisionPresentation.parts(item: .object(before), locked: false, readOnly: false, connected: true))
        let afterParts = DecisionDetailView.indexedParts(DecisionPresentation.parts(item: .object(after), locked: false, readOnly: false, connected: true))
        func commandKey(_ parts: [IndexedPart]) -> String? {
            parts.first { if case .permission(let label, _) = $0.part { return label == "コマンド" }; return false }?.key
        }
        XCTAssertEqual(commandKey(beforeParts), "permission:コマンド#0", "前提: 理由の前はコマンドが #0")
        XCTAssertEqual(commandKey(afterParts), "permission:コマンド#0", "理由が足されても、コマンドの名前は変わらない")
        XCTAssertNotNil(afterParts.first { if case .permission(let label, _) = $0.part { return label == "理由" }; return false }, "対照: 理由の行が増えた")
    }

    /// 警告の名前は、その文で決まる。再承認の警告がある詳細に「マシンに接続できない」が後から足され、また消えても、再承認の警告の名前は同じ
    func testWarningKeyStaysWhenAnotherWarningComesAndGoes() throws {
        func keys(machineDown: Bool) -> [String] {
            guard case .object(var item) = decisionItem("d0") else { return [] }
            item["reauth_url"] = .string("https://example.test/reauth")
            if machineDown { item["machine_down"] = .bool(true) }
            return DecisionDetailView.indexedParts(DecisionPresentation.parts(item: .object(item), locked: false, readOnly: false, connected: true)).map(\.key)
        }
        func reauthKey(_ ks: [String]) -> String? { ks.first { $0.hasPrefix("warning:SSH の再承認") } }
        let before = keys(machineDown: false)
        let with = keys(machineDown: true)
        XCTAssertNotNil(with.first { $0.hasPrefix("warning:出どころ") }, "対照: 接続できない警告が足された")
        XCTAssertNotNil(reauthKey(before), "前提: 再承認の警告の名前がある")
        XCTAssertEqual(reauthKey(before), reauthKey(with), "足されても、再承認の警告の名前は同じ")
        XCTAssertEqual(reauthKey(before), reauthKey(keys(machineDown: false)), "消えても、同じ名前")
    }

    /// 幅の区分を、広い → 狭い → 広いと切り替える（固定しない = 文字が最大）。各幅で、末尾まで動かすと両方のボタンが、知らせ・取得の表示と重ならず、窓の中に見える
    func testWidthRoundTripUnpinnedKeepsButtonsClear() async throws {
        let rig = try await makeRig()
        let m = try await screenFixture(rig)
        try showToastAndFetch(rig)
        let box = WidthBox()
        let window = try mountScreenWidth(rig, m, box, category: .accessibilityExtraExtraExtraLarge)
        defer { window.isHidden = true }
        for width in [UserInterfaceSizeClass.regular, .compact, .regular] {
            box.width = width
            let compact = width == .compact
            let moved = await stableFor5Frames { (window.rootViewController?.presentedViewController != nil) == compact }
            XCTAssertTrue(moved, "\(width): 移り終わらない [\(debugFrames(window))]")
            // 前提: 固定していない（回答のボタンの上に UIScrollView がある）。固定していると、ボタンは下のバーにあって本文は動かない
            let body = visibleBodyRect("mark.decisions.answer", in: window)
            XCTAssertNotNil(body, "\(width): 前提: 回答のボタンの上に UIScrollView がある（固定していない）")
            await scrollDetailToEnd("mark.decisions.answer", in: window)
            let clear = await stableFor5Frames { bothButtonsClear(window, body: body) }
            XCTAssertTrue(clear, "\(width): 末尾まで動かすと、両方のボタンが知らせ・取得の表示と重ならない [\(debugFrames(window))]")
            XCTAssertEqual(framesOf("mark.decisions.answer", in: window).count, 1, "\(width): 回答するは窓の全体で1つ")
            XCTAssertEqual(framesOf("mark.decisions.later", in: window).count, 1, "\(width): あとでは窓の全体で1つ")
            XCTAssertEqual(framesOf("mark.decisions.remind", in: window).count, 1, "\(width): 10分後は窓の全体で1つは1つ")
            // 両方のボタンが、見えている範囲（スクロールの枠から adjustedContentInset を除いた範囲）に入っている
            if let a = framesOf("mark.decisions.answer", in: window).first, let l = framesOf("mark.decisions.later", in: window).first, let body {
                XCTAssertTrue(body.contains(a) && body.contains(l), "\(width): 両方のボタンが見えている範囲に入る [\(debugFrames(window))]")
            } else {
                XCTFail("\(width): 両方のボタンと、その上の UIScrollView が見つかる")
            }
        }
    }

    /// 回答のボタンの上の UIScrollView の、窓での見えている範囲（adjustedContentInset を除いた範囲）。無ければ nil
    private func visibleBodyRect(_ id: String, in window: UIWindow) -> CGRect? {
        guard let mark = findMarks(id, in: window).first else { return nil }
        var view: UIView? = mark.superview
        while let v = view, !(v is UIScrollView) { view = v.superview }
        guard let scroll = view as? UIScrollView else { return nil }
        let frame = scroll.convert(scroll.bounds, to: window)
        let inset = scroll.adjustedContentInset
        return CGRect(x: frame.minX + inset.left, y: frame.minY + inset.top,
                      width: frame.width - inset.left - inset.right, height: frame.height - inset.top - inset.bottom)
    }

    /// 両方のボタンが、見えている範囲に入り、知らせと取得の表示（両方が出ている時）と重ならない
    private func bothButtonsClear(_ window: UIWindow, body: CGRect?) -> Bool {
        guard let body,
              let a = framesOf("mark.decisions.answer", in: window).first,
              let l = framesOf("mark.decisions.later", in: window).first,
              let t = framesOf("mark.screen.toast", in: window).first,
              let m = framesOf("mark.media.progress", in: window).first else { return false }
        return body.contains(a) && body.contains(l) && ![a, l].contains { $0.intersects(t) || $0.intersects(m) }
    }

    /// 条件が5回続けて成り立つまで待つ（最大5秒）。一度だけ成り立った所で返さない（移り終わりの途中を見ないため）
    private func stableFor5Frames(_ shape: () -> Bool) async -> Bool {
        var stable = 0
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if shape() { stable += 1; if stable >= 5 { return true } } else { stable = 0 }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
    // MARK: 選択肢と添付（P9a）: 押せる大きさ・横と縦の並び・印は1つ・組の開閉の題

    /// 組を持つ選択肢の判断待ち。行0は普通の選択肢、行1は組 g の選択肢2つ（行1の組は「選択肢を開く」）
    private func groupedItem() -> JSONValue {
        let options: JSONValue = .array([
            .object(["id": .string("o1"), "label": .string("普通")]),
            .object(["id": .string("g1"), "label": .string("任せる A"), "group": .string("g"), "group_label": .string("任せる"), "choice_label": .string("A")]),
            .object(["id": .string("g2"), "label": .string("任せる B"), "group": .string("g"), "group_label": .string("任せる"), "choice_label": .string("B")]),
        ])
        guard case .object(var fields) = decisionItem("d0") else { return decisionItem("d0") }
        fields["options"] = options
        return .object(fields)
    }

    /// 長い題（60字）の組と、長い題（60字）・長い補足（80字）の普通の行。組の補足は空（モデルの決まり）
    private func longTitleItem() -> JSONValue {
        let title = String(repeating: "長い題", count: 20)
        let note = String(repeating: "補足", count: 40)
        let options: JSONValue = .array([
            .object(["id": .string("g1"), "label": .string("任せる A"), "group": .string("g"), "group_label": .string(title), "choice_label": .string("A")]),
            .object(["id": .string("g2"), "label": .string("任せる B"), "group": .string("g"), "group_label": .string(title), "choice_label": .string("B")]),
            .object(["id": .string("o3"), "label": .string(title), "description": .string(note)]),
        ])
        guard case .object(var fields) = decisionItem("d0") else { return decisionItem("d0") }
        fields["options"] = options
        return .object(fields)
    }

    /// 目印の枠（窓の座標）。出るまで待つ。無ければ nil
    private func markRect(_ id: String, in window: UIWindow) async -> CGRect? {
        _ = await testMarkAppears(id, in: window)
        return findMarks(id, in: window).first.map { $0.convert($0.bounds, to: window) }
    }

    /// 写真（中身は見ない。添付の枚数と並びだけを見る）
    private var png: Data { Data([1, 2, 3]) }
    /// 縮小画像が作れる本物の PNG（色で区別する）
    private func realPNG(_ seed: CGFloat) -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { ctx in
            UIColor(red: seed / 10, green: 0.5, blue: 0.5, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
    }

    /// 縮小画像: 作られて入り、先頭を外すと残りが行 1 に移り、同じ枚数の別の画像に替えると新しい分が入る（替えた後も、行の数は変わらない）
    func testAttachmentThumbnailsFollowTheirImages() async throws {
        let (app, _, _, panel, voice) = try await fixture([decisionItem("d0")])
        let id = app.store.items[0].id
        app.answers.setDraft(Draft(images: [realPNG(1), realPNG(2)]), for: id)
        panel.open(id: id)
        let window = try mountDetail(app, panel, voice, width: 375, height: 900)
        defer { window.isHidden = true }
        func label(_ index: Int) -> String? { findMarks("mark.attach.thumb.\(index)", in: window).first?.accessibilityLabel }
        let bothShown = await settle { label(0)?.hasPrefix("shown:") == true && label(1)?.hasPrefix("shown:") == true }
        XCTAssertTrue(bothShown, "縮小画像が2枚とも入る")

        let detail = try XCTUnwrap(panel.detail)
        XCTAssertTrue(detail.canEdit, "前提: 外せる（編集できる）詳細")
        detail.removeAttachment(id: try XCTUnwrap(detail.attachments.first).id)
        let remaining = try XCTUnwrap(detail.attachments.first).id
        let movedUp = await settle { label(0)?.hasPrefix("shown:\(remaining):") == true && findMarks("mark.attach.thumb.1", in: window).isEmpty }
        XCTAssertTrue(movedUp, "先頭を外すと、残った1枚の縮小が行 0 に出て、行 1 は無い")

        detail.draft = Draft(images: [realPNG(3)])
        let fresh = try XCTUnwrap(detail.attachments.first).id
        XCTAssertNotEqual(fresh, remaining)
        let replaced = await settle { label(0)?.hasPrefix("shown:\(fresh):") == true }
        XCTAssertTrue(replaced, "同じ枚数の別の画像に替えると、行には新しい id の縮小が入る（古い id の縮小は残らない）")
    }

    /// 同じ枚数の別の画像に替えると、行には新しい画像（作り物が作った物）の縮小が入り、古い分は残らない（件数も見る）
    func testThumbnailFollowsAReplacedImageWithTheSameCount() async throws {
        let gate = ThumbnailGate()
        let a = realPNG(1), b = realPNG(2)
        let (app, _, _, panel, voice) = try await fixture([decisionItem("d0")])
        let id = app.store.items[0].id
        app.answers.setDraft(Draft(images: [a]), for: id)
        panel.open(id: id)
        let detail = try XCTUnwrap(panel.detail)
        let window = try mountDetail(app, panel, voice, height: 900, thumbnails: gate)
        defer { window.isHidden = true }
        func label(_ i: Int) -> String? { findMarks("mark.attach.thumb.\(i)", in: window).first?.accessibilityLabel }
        let idA = try XCTUnwrap(detail.attachments.first).id
        let tagAFound = await gate.waitForTag(of: a)
        let tagA = try XCTUnwrap(tagAFound)
        let shownA = await settle { label(0) == "shown:\(idA):\(tagA)" }
        XCTAssertTrue(shownA, "先頭の縮小は、A から作った物")

        detail.draft = Draft(images: [b])
        let idB = try XCTUnwrap(detail.attachments.first).id
        let tagBFound = await gate.waitForTag(of: b)
        let tagB = try XCTUnwrap(tagBFound)
        XCTAssertNotEqual(tagA, tagB, "作り物は、作るたびに別の画像を返す")
        let shownB = await settle { label(0) == "shown:\(idB):\(tagB)" }
        XCTAssertTrue(shownB, "同じ枚数の別の画像に替えると、B から作った縮小が入る（A の縮小は残らない）")
        let count = await settle { findMarks("mark.attach.thumbs", in: window).first?.accessibilityLabel == "1" }
        XCTAssertTrue(count, "縮小は、今の画像の数だけ残る（件数は 1）")
    }

    /// 縮小を作っている間に画像を替えても、後から届いた古い縮小は入らない（件数で見る）。
    /// 前提の確かめ: 先の画像の作りが、本当に待ちに入ってから替える（作られないまま通らない）。放した後は、作りが終わって画面が受け取るまで待ってから見る
    func testLateThumbnailOfAReplacedImageIsDropped() async throws {
        let gate = ThumbnailGate()
        let a = realPNG(1), b = realPNG(2)
        await gate.hold(a)
        let (app, _, _, panel, voice) = try await fixture([decisionItem("d0")])
        let id = app.store.items[0].id
        app.answers.setDraft(Draft(images: [a]), for: id)
        panel.open(id: id)
        let detail = try XCTUnwrap(panel.detail)
        let window = try mountDetail(app, panel, voice, height: 900, thumbnails: gate)
        defer { window.isHidden = true }
        func label(_ i: Int) -> String? { findMarks("mark.attach.thumb.\(i)", in: window).first?.accessibilityLabel }
        let parked = await gate.waitUntilParked(a)
        XCTAssertTrue(parked, "前提: A の縮小の作りが待ちに入った（空い枠のまま止まっている）")
        XCTAssertEqual(label(0), "empty")

        detail.draft = Draft(images: [b])   // A を替える（A の作りは、まだ止まっている）
        let idB = try XCTUnwrap(detail.attachments.first).id
        let tagBFound = await gate.waitForTag(of: b)
        let tagB = try XCTUnwrap(tagBFound)
        let shownB = await settle { label(0) == "shown:\(idB):\(tagB)" }
        XCTAssertTrue(shownB, "B の縮小が入る")

        await gate.release(a)   // 替えた後に、A の縮小が届く
        let tagAFound = await gate.waitForTag(of: a)
        XCTAssertNotNil(tagAFound, "前提: A の作りが終わった")
        await pumpMainActor()   // A の結果を画面が受け取るまで進める
        XCTAssertEqual(findMarks("mark.attach.thumbs", in: window).first?.accessibilityLabel, "1", "替えた後に届いた A の縮小は入らない（件数は 1 のまま）")
        XCTAssertEqual(label(0), "shown:\(idB):\(tagB)", "行には、ずっと B の縮小")
    }

    /// 縮小を作れない写真（壊れた画像など）は、場所に記号を出し、「外す」は今までどおり押せる
    func testUnreadablePhotoShowsPlaceholderAndRemoveStillWorks() async throws {
        let (app, _, _, panel, voice) = try await fixture([decisionItem("d0")])
        let id = app.store.items[0].id
        app.answers.setDraft(Draft(images: [Data([9, 9, 9])]), for: id)
        panel.open(id: id)
        let detail = try XCTUnwrap(panel.detail)
        let window = try mountDetail(app, panel, voice, height: 900, thumbnails: UnreadableThumbnails())
        defer { window.isHidden = true }
        let placeholder = await settle { findMarks("mark.attach.thumb.0", in: window).first?.accessibilityLabel == "failed" }
        XCTAssertTrue(placeholder, "縮小を作れない写真は、場所に記号（failed）を出す")
        let removeShown = await settle { !findMarks("mark.attach.remove.0", in: window).isEmpty }
        XCTAssertTrue(removeShown, "記号の行にも「外す」が出ている")
        detail.removeAttachment(id: try XCTUnwrap(detail.attachments.first).id)   // 「外す」が呼ぶ道（画面の押下は、このテストでは押せない作りのため見ない）
        XCTAssertTrue(detail.attachments.isEmpty, "記号の写真も、外せる")
    }

    /// 受け取った結果が描き直されるまで、main の走行を回す。「入らない」を見る試験は、出てこない物を待てないので、描き直しの機会を作ってから見る（約 0.2 秒。main を空けるための待ちで、結果の判定には使わない）
    private func pumpMainActor() async {
        for _ in 0..<10 { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// 大きい文字では、写真の行どうしの間が、行の中の間（8）より 12 以上広い（どの「外す」の物かを見分けられる）。普通の文字は、今のまま
    func testPhotoRowsAreSeparatedMoreAtLargestText() async throws {
        func gap(_ size: DynamicTypeSize) async throws -> CGFloat {
            let (app, _, _, panel, voice) = try await fixture([decisionItem("d0")])
            let id = app.store.items[0].id
            app.answers.setDraft(Draft(images: [realPNG(1), realPNG(2)]), for: id)
            panel.open(id: id)
            let window = try mountDetail(app, panel, voice, width: 320, height: 900, size: size)
            defer { window.isHidden = true }
            let remove0 = await markRect("mark.attach.remove.0", in: window)
            let thumb1 = await markRect("mark.attach.thumb.1", in: window)
            let r0 = try XCTUnwrap(remove0)
            let t1 = try XCTUnwrap(thumb1)
            return t1.minY - r0.maxY
        }
        let normal = try await gap(.large)
        let largest = try await gap(.accessibility5)
        XCTAssertLessThan(normal, 20, "普通の文字: 写真の行どうしの間は、今のまま（行の中の間 8 に近い）")
        XCTAssertGreaterThanOrEqual(largest, 20, "大きい文字: 写真の行どうしの間は、行の中の間（8）より 12 以上広い（実際 \(largest)）")
    }

    /// 縮小を載せてよいかの規則（読み終えた時点）: 取り消し・詳細が今のものでない・鍵・写真が無い、のどれでも載せない
    func testAThumbnailIsAcceptedOnlyWhileItsPhotoIsCurrentAndUnlocked() async throws {
        let (app, _, _, panel, _) = try await fixture([decisionItem("d0"), decisionItem("d1")])
        let id = app.store.items[0].id
        app.answers.setDraft(Draft(images: [realPNG(1)]), for: id)
        panel.open(id: id)
        let detail = try XCTUnwrap(panel.detail)
        let first = try XCTUnwrap(detail.attachments.first)
        let photo = first.id, photoData = first.data
        XCTAssertTrue(AttachmentSection.acceptsThumbnail(photo, data: photoData, detail: detail, cancelled: false), "前提: 今の詳細で、鍵が無く、写真がある")
        XCTAssertFalse(AttachmentSection.acceptsThumbnail(photo, data: photoData, detail: detail, cancelled: true), "取り消されたら載せない")
        XCTAssertFalse(AttachmentSection.acceptsThumbnail(UUID(), data: photoData, detail: detail, cancelled: false), "写真が無い（別の id）なら載せない")
        XCTAssertFalse(AttachmentSection.acceptsThumbnail(photo, data: Data([0, 1, 2]), detail: detail, cancelled: false), "同じ id でも中身が違えば載せない")
        detail.removeAttachment(id: photo)
        XCTAssertFalse(AttachmentSection.acceptsThumbnail(photo, data: photoData, detail: detail, cancelled: false), "外した写真は載せない")
        app.answers.setDraft(Draft(images: [realPNG(2)]), for: id)
        let keptFirst = try XCTUnwrap(detail.attachments.first)
        let kept = keptFirst.id
        panel.open(id: app.store.items[1].id)
        XCTAssertFalse(detail.isCurrent, "前提: 別の判断待ちを開いた")
        XCTAssertFalse(AttachmentSection.acceptsThumbnail(kept, data: keptFirst.data, detail: detail, cancelled: false), "今の詳細でなければ載せない")
    }

    func testAThumbnailIsNotAcceptedWhileTheQuestionIsLocked() async throws {
        let (app, _, link, panel, _) = try await fixture([decisionItem("d0")])
        let id = app.store.items[0].id
        app.answers.setDraft(Draft(images: [realPNG(1)]), for: id)
        panel.open(id: id)
        let detail = try XCTUnwrap(panel.detail)
        let first = try XCTUnwrap(detail.attachments.first)
        let photo = first.id
        XCTAssertTrue(AttachmentSection.acceptsThumbnail(photo, data: first.data, detail: detail, cancelled: false), "前提: 鍵が無い時は載せる")
        link.emit(.message(jmsg("snapshot", ["decisions": .array([decisionItem("d0", locked: true)])])))
        let lockedNow = await settle { detail.locked }
        XCTAssertTrue(lockedNow, "前提: 鍵が掛かった")
        XCTAssertFalse(AttachmentSection.acceptsThumbnail(photo, data: first.data, detail: detail, cancelled: false), "鍵が掛かったら載せない")
    }

    /// 6秒ほど: 幅2つ × 大きさ3つの組ごとに、変えた後で行の位置が落ち着くまで待つ（待つ処理は状態を見て抜ける。決まった時間は待たない）
    /// 続けて外して、戻しても、場所は動かず、押した所に別の写真の「外す」が来ない（幅 320・380、普通・アクセシビリティ 1・5）。
    /// 外すでは、後ろの「外す」は上へ動かない（普通の文字では動かない）。戻すでは、押した「元に戻す」の所に、戻した写真の「外す」だけが来る
    func testTwoRemovalsThenRestoreNeverMisdirectAPress() async throws {
        func center(_ r: CGRect) -> CGPoint { CGPoint(x: r.midX, y: r.midY) }
        for width: CGFloat in [320, 380] {
            for size: DynamicTypeSize in [.large, .accessibility1, .accessibility5] {
                let label = "\(width) 点・\(size)"
                let (app, _, _, panel, voice) = try await fixture([decisionItem("d0")])
                let id = app.store.items[0].id
                app.answers.setDraft(Draft(images: [realPNG(1), realPNG(2), realPNG(3)]), for: id)
                panel.open(id: id)
                let detail = try XCTUnwrap(panel.detail)
                let window = try mountDetail(app, panel, voice, width: width, height: 900, size: size)
                defer { window.isHidden = true }
                let a = detail.attachments[0].id, b = detail.attachments[1].id, c = detail.attachments[2].id
                await layoutSettled(in: window, prefix: "mark.attach")

                // 1. A を外す（A の「外す」を押す）
                let pressARaw = await removeButtonRect(for: a, in: window)
                let pressA = try XCTUnwrap(pressARaw, "前提: A の「外す」（\(label)）")
                let cBefore1Raw = await removeButtonRect(for: c, in: window)
                let cBefore1 = try XCTUnwrap(cBefore1Raw, "前提: C の「外す」（\(label)）")
                detail.removeAttachment(id: a)
                await layoutSettled(in: window, prefix: "mark.attach")
                let shown12 = await markRect("mark.attach.restore", in: window)
                XCTAssertNotNil(shown12, "外した行（元に戻す）が出た（\(label)）")
                let cAfter1Raw = await removeButtonRect(for: c, in: window)
                let cAfter1 = try XCTUnwrap(cAfter1Raw, "\(label): C の「外す」が測れる")
                XCTAssertGreaterThanOrEqual(cAfter1.minY - cBefore1.minY, -1, "\(label): A を外して、C は上へ動かない")
                if size == .large { XCTAssertEqual(cAfter1.minY, cBefore1.minY, accuracy: 1, "\(label): 普通の文字では、C は動かない") }
                for other in [b, c] {
                    if let rect = await removeButtonRect(for: other, in: window) {
                        XCTAssertFalse(rect.contains(center(pressA)), "\(label): A を押した所に、別の写真の「外す」が来た")
                    }
                }

                // 2. B を外す（B の「外す」を押す）
                let pressBRaw = await removeButtonRect(for: b, in: window)
                let pressB = try XCTUnwrap(pressBRaw, "前提: B の「外す」（\(label)）")
                let cBefore2Raw = await removeButtonRect(for: c, in: window)
                let cBefore2 = try XCTUnwrap(cBefore2Raw, "前提: C の「外す」（\(label)）")
                detail.removeAttachment(id: b)
                await layoutSettled(in: window, prefix: "mark.attach")
                let shown13 = await markRect("mark.attach.restore", in: window)
                XCTAssertNotNil(shown13, "B の「元に戻す」が出た（\(label)）")
                let cAfter2Raw = await removeButtonRect(for: c, in: window)
                let cAfter2 = try XCTUnwrap(cAfter2Raw, "\(label): C の「外す」が測れる")
                XCTAssertGreaterThanOrEqual(cAfter2.minY - cBefore2.minY, -1, "\(label): B を外して、C は上へ動かない")
                if let rect = await removeButtonRect(for: c, in: window) {
                    XCTAssertFalse(rect.contains(center(pressB)), "\(label): B を押した所に、C の「外す」が来た")
                }

                // 3. 「元に戻す」（B を戻す）を押す: 押した所に、戻した B の「外す」以外は来ない
                let restoreRectRaw = await markRect("mark.attach.restore", in: window)
                let restoreRect = try XCTUnwrap(restoreRectRaw, "前提: 元に戻す（\(label)）")
                detail.restoreAttachment()
                await layoutSettled(in: window, prefix: "mark.attach")
                XCTAssertNil(detail.removed, "\(label): 戻した")
                let cAfter3Raw = await removeButtonRect(for: c, in: window)
                let cAfter3 = try XCTUnwrap(cAfter3Raw, "\(label): C の「外す」が測れる")
                if size == .large { XCTAssertEqual(cAfter3.minY, cBefore2.minY, accuracy: 1, "\(label): 普通の文字では、戻しても C は動かない") }
                if let rect = await removeButtonRect(for: c, in: window) {
                    XCTAssertFalse(rect.contains(center(restoreRect)), "\(label): 「元に戻す」を押した所に、C の「外す」が来た")
                }
                XCTAssertEqual(detail.attachments.map(\.id), [b, c], "\(label): 戻したのは B（場所は B の所）")
            }
        }
    }

    /// 真ん中を外して「元に戻す」の行が出ても、押した「外す」の所に、別の写真の「外す」が来ない（続けて押して、別の写真を外さない）。
    /// 普通の文字では、3枚目の行は1点も動かない。アクセシビリティの大きさでは、後ろの行は上へ動かない（動く量は行の高さの差）
    func testRestoreRowNeverPutsAnotherRemoveUnderThePressedOne() async throws {
        for width: CGFloat in [320, 380] {
            for size: DynamicTypeSize in [.large, .accessibility1, .accessibility5] {
                let label = "\(width) 点・\(size)"
                let (app, _, _, panel, voice) = try await fixture([decisionItem("d0")])
                let id = app.store.items[0].id
                app.answers.setDraft(Draft(images: [realPNG(1), realPNG(2), realPNG(3)]), for: id)
                panel.open(id: id)
                let detail = try XCTUnwrap(panel.detail)
                let window = try mountDetail(app, panel, voice, width: width, height: 900, size: size)
                defer { window.isHidden = true }
                let middle = detail.attachments[1].id
                let third = detail.attachments[2].id
                let pressed = await removeButtonRect(for: middle, in: window)   // 押す所（外す前の、真ん中の「外す」）
                let thirdBefore = await removeButtonRect(for: third, in: window)
                detail.removeAttachment(id: middle)
                XCTAssertNotNil(detail.removed, "前提: 真ん中を外した（\(label)）")
                let restoreShown = await markRect("mark.attach.restore", in: window)   // 外した行が出てから測る（前の位置のまま測らない）
                XCTAssertNotNil(restoreShown, "外した行（元に戻す）が出た（\(label)）")
                await layoutSettled(in: window, prefix: "mark.attach")   // 行の位置が落ち着いてから測る（印が残っていて settle がすぐ通るため）
                let thirdAfter = await removeButtonRect(for: third, in: window)
                guard let pressed, let thirdBefore, let thirdAfter else {
                    XCTFail("\(label): 押す所と3枚目の「外す」の位置が測れる")
                    continue
                }
                let moved = thirdAfter.minY - thirdBefore.minY
                if size == .large {
                    XCTAssertEqual(moved, 0, accuracy: 1, "\(label): 3枚目の行は動かない")
                } else {
                    XCTAssertGreaterThanOrEqual(moved, -1, "\(label): 後ろの行は上へ動かない（動いた量 \(moved)）")
                }
                let point = CGPoint(x: pressed.midX, y: pressed.midY)
                for attachment in detail.attachments {
                    guard let rect = await removeButtonRect(for: attachment.id, in: window) else { continue }
                    XCTAssertFalse(rect.contains(point), "\(label): 押した所に、別の写真の「外す」が来た")
                }
            }
        }
    }

    /// 外す（画像ごとの押すボタン）の位置を、その画像の id で見る（目印の文が id）
    /// 目印（接頭辞で選ぶ）の位置が動かなくなるまで待つ。変えた直後は、前の位置の印がまだ残っていて、settle はすぐ通ってしまうため
    private func layoutSettled(in window: UIWindow, prefix: String) async {
        var last: [String] = []
        var stable = 0
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            let now = allMarks(in: window)
                .filter { $0.accessibilityIdentifier?.hasPrefix(prefix) == true }
                .map { "\($0.accessibilityIdentifier ?? "")@\($0.convert($0.bounds, to: window).minY)" }
            if now == last, !now.isEmpty { stable += 1; if stable >= 10 { return } } else { stable = 0; last = now }
            try? await Task.sleep(for: .milliseconds(20))
        }
        // 時間切れは成功にしない（落ち着かない位置のまま試験へ進むと、古い位置を測ってしまう）
        XCTFail("目印の位置が落ち着かなかった: \(prefix)（最後の位置: \(last)）")
    }

    private func removeButtonRect(for id: UUID, in window: UIWindow) async -> CGRect? {
        let text = id.uuidString
        _ = await settle { allMarks(in: window).contains { $0.accessibilityIdentifier?.hasPrefix("mark.attach.remove.") == true && $0.accessibilityLabel == text } }
        return allMarks(in: window).first { $0.accessibilityIdentifier?.hasPrefix("mark.attach.remove.") == true && $0.accessibilityLabel == text }
            .map { $0.convert($0.bounds, to: window) }
    }

    private func allMarks(in view: UIView) -> [UIView] {
        var found: [UIView] = view.accessibilityIdentifier == nil ? [] : [view]
        for sub in view.subviews { found += allMarks(in: sub) }
        return found
    }

    /// 選択肢と組の目印が、どれも 44 以上の高さ（普通の文字と、最大の文字の両方）
    func testOptionAndGroupTargetsAreAtLeast44High() async throws {
        let (app, _, _, panel, voice) = try await fixture([groupedItem()])
        panel.open(id: app.store.items[0].id)
        try XCTUnwrap(panel.detail).toggleGroup("g")
        for size in [DynamicTypeSize.large, .accessibility5] {
            let window = try mountDetail(app, panel, voice, width: 375, height: 900, size: size)
            defer { window.isHidden = true }
            for id in ["mark.option.0", "mark.option.1", "mark.group.1", "mark.groupchoice.1.0", "mark.groupchoice.1.1"] {
                let rect = await markRect(id, in: window)
                XCTAssertNotNil(rect, "\(size): \(id) が出る")
                XCTAssertGreaterThanOrEqual(rect?.height ?? 0, leastTouch, "\(size): \(id) の高さ")
                if size == .large {   // 普通の文字では、枠を含めて 44 ちょうど（大きすぎない）
                    XCTAssertLessThanOrEqual(rect?.height ?? 1000, 46, "\(size): \(id) の高さが大きすぎる（44 から 46 まで）")
                }
                XCTAssertGreaterThanOrEqual(rect?.width ?? 0, leastTouch, "\(size): \(id) の幅（1文字の題でも）")
            }
        }
    }

    /// 長い題・長い補足: 普通の文字では、組の開閉は行の右のまま、題は折り返して全部出る（高さで見る）。アクセシビリティの大きさの時は、開閉は行の下
    func testLongTitlesWrapBesideTheToggleAtNormalTextAndStackAtAccessibilitySizes() async throws {
        let (app, _, _, panel, voice) = try await fixture([longTitleItem()])
        panel.open(id: app.store.items[0].id)
        let normal = try mountDetail(app, panel, voice, width: 375, height: 900)
        defer { normal.isHidden = true }
        let rowRect = await markRect("mark.option.0", in: normal)
        let row = try XCTUnwrap(rowRect)
        let toggleRect = await markRect("mark.group.0", in: normal)
        let toggle = try XCTUnwrap(toggleRect)
        XCTAssertGreaterThanOrEqual(row.height, 60, "普通の文字: 長い題は2行以上に折り返す（1行に切らない）")
        XCTAssertLessThanOrEqual(row.maxX, toggle.minX + 1, "普通の文字: 開閉は行の右にあり、重ならない")
        XCTAssertLessThan(toggle.minY, row.maxY, "普通の文字: 開閉は行と同じ段")
        let plainRect = await markRect("mark.option.1", in: normal)
        let plain = try XCTUnwrap(plainRect)
        XCTAssertGreaterThanOrEqual(plain.height, 100, "普通の文字: 長い題と長い補足が、両方とも全部出る")

        let largest = try mountDetail(app, panel, voice, width: 375, height: 900, size: .accessibility5)
        defer { largest.isHidden = true }
        let row2Rect = await markRect("mark.option.0", in: largest)
        let row2 = try XCTUnwrap(row2Rect)
        let toggle2Rect = await markRect("mark.group.0", in: largest)
        let toggle2 = try XCTUnwrap(toggle2Rect)
        XCTAssertGreaterThanOrEqual(toggle2.minY, row2.maxY - 1, "アクセシビリティの大きさ: 開閉は行の下に並ぶ")
    }

    /// 組の開閉の題: 閉じている時は「選択肢を開く」、開いている時は「選択肢を閉じる」（識別子は変えない）
    func testGroupToggleTitleFollowsOpenState() async throws {
        let (app, _, _, panel, voice) = try await fixture([groupedItem()])
        panel.open(id: app.store.items[0].id)
        let detail = try XCTUnwrap(panel.detail)
        let window = try mountDetail(app, panel, voice, height: 900)
        defer { window.isHidden = true }
        _ = await markRect("mark.group.1", in: window)
        XCTAssertEqual(findMarks("mark.group.1", in: window).first?.accessibilityLabel, "選択肢を開く")
        detail.toggleGroup("g")
        let shown = await settle { findMarks("mark.group.1", in: window).first?.accessibilityLabel == "選択肢を閉じる" }
        XCTAssertTrue(shown, "開いたら「選択肢を閉じる」")
        detail.toggleGroup("g")
        let back = await settle { findMarks("mark.group.1", in: window).first?.accessibilityLabel == "選択肢を開く" }
        XCTAssertTrue(back, "閉じたら「選択肢を開く」に戻る")
    }

    /// 選んだ選択肢の印は、見出しの1つだけ（画面は記号を足さない。見出しが印を持つ）
    func testOneSelectionMarkInTheHeading() async throws {
        let (app, _, _, panel, voice) = try await fixture([decisionItem("d0")])
        panel.open(id: app.store.items[0].id)
        let detail = try XCTUnwrap(panel.detail)
        detail.toggle(option: "o1")
        let window = try mountDetail(app, panel, voice, height: 900)
        defer { window.isHidden = true }
        _ = await markRect("mark.option.0", in: window)
        let shown = try XCTUnwrap(findMarks("mark.option.0", in: window).first?.accessibilityLabel)
        XCTAssertEqual(shown, detail.optionRows[0].heading, "見出しの文が、そのまま出る")
        XCTAssertEqual(shown.filter { "✓☑☐".contains($0) }.count, 1, "印は1つだけ: \(shown)")
    }

    /// 普通の文字・幅 375: 選択肢の行と組の開閉は横に並ぶ。目印は、どちらも1つだけ（ViewThatFits の両方が出ない）
    func testRowAndGroupToggleSideBySideAtNormalSize() async throws {
        let (app, _, _, panel, voice) = try await fixture([groupedItem()])
        panel.open(id: app.store.items[0].id)
        try XCTUnwrap(panel.detail).toggleGroup("g")
        let window = try mountDetail(app, panel, voice, width: 375, height: 900)
        defer { window.isHidden = true }
        let choice = await markRect("mark.option.1", in: window)
        let toggle = await markRect("mark.group.1", in: window)
        XCTAssertEqual(findMarks("mark.option.1", in: window).count, 1, "選択肢の行は1つだけ")
        XCTAssertEqual(findMarks("mark.group.1", in: window).count, 1, "組の開閉は1つだけ")
        let c = try XCTUnwrap(choice), t = try XCTUnwrap(toggle)
        XCTAssertEqual(c.minY, t.minY, accuracy: 1, "横に並ぶ（上がそろう）")
        XCTAssertGreaterThanOrEqual(t.minX, c.maxX - 1, "開閉は行の右")
    }

    /// アクセシビリティの大きさ・幅 320: 選択肢の行と組の開閉は縦に並ぶ。画面からはみ出さない。目印は1つだけ
    func testRowAndGroupToggleStackAtAccessibilitySizesAndNarrowWidth() async throws {
        let (app, _, _, panel, voice) = try await fixture([groupedItem()])
        panel.open(id: app.store.items[0].id)
        try XCTUnwrap(panel.detail).toggleGroup("g")
        let window = try mountDetail(app, panel, voice, width: 320, height: 900, size: .accessibility5)
        defer { window.isHidden = true }
        let choice = await markRect("mark.option.1", in: window)
        let toggle = await markRect("mark.group.1", in: window)
        XCTAssertEqual(findMarks("mark.option.1", in: window).count, 1)
        XCTAssertEqual(findMarks("mark.group.1", in: window).count, 1)
        let c = try XCTUnwrap(choice), t = try XCTUnwrap(toggle)
        XCTAssertGreaterThanOrEqual(t.minY, c.maxY - 1, "縦に並ぶ（開閉は行の下）")
        XCTAssertEqual(t.minX, c.minX, accuracy: 1, "左をそろえる")
        XCTAssertLessThanOrEqual(c.maxX, window.bounds.maxX, "選択肢の行は画面からはみ出さない")
        XCTAssertLessThanOrEqual(t.maxX, window.bounds.maxX, "開閉は画面からはみ出さない")
        XCTAssertGreaterThanOrEqual(c.height, leastTouch, "縦に並んでも、押せる高さは 44 以上")
    }

    /// 添付の「写真を選ぶ」「カメラで撮る」と、画像ごとの「外す」: 普通の文字は横、アクセシビリティの大きさで幅 320 は縦。外すは 44 以上
    func testAttachmentButtonsSideBySideNormalAndStackedAtAccessibilitySizes() async throws {
        let (app, _, _, panel, voice) = try await fixture([decisionItem("d0")])
        let id = app.store.items[0].id
        app.answers.setDraft(Draft(images: [png, png]), for: id)
        panel.open(id: id)
        let normal = try mountDetail(app, panel, voice, width: 375, height: 900)
        defer { normal.isHidden = true }
        let photo = await markRect("mark.attach.photo", in: normal)
        let camera = await markRect("mark.attach.camera", in: normal)
        let p = try XCTUnwrap(photo), k = try XCTUnwrap(camera)
        XCTAssertEqual(p.minY, k.minY, accuracy: 1, "普通の文字・幅 375: 2つは横に並ぶ")
        XCTAssertGreaterThanOrEqual(k.minX, p.maxX - 1)
        let remove = await markRect("mark.attach.remove.1", in: normal)
        XCTAssertGreaterThanOrEqual(remove?.height ?? 0, leastTouch, "外すは押せる高さ 44 以上（枠を含めた大きさ）")
        XCTAssertLessThanOrEqual(remove?.height ?? 1000, 46, "外すの高さは 44 から 46 まで（大きすぎない）")
        XCTAssertGreaterThanOrEqual(remove?.width ?? 0, leastTouch, "外すは押せる幅 44 以上")
        XCTAssertEqual(findMarks("mark.attach.remove.1", in: normal).count, 1)

        let narrow = try mountDetail(app, panel, voice, width: 320, height: 900, size: .accessibility5)
        defer { narrow.isHidden = true }
        let photo2 = await markRect("mark.attach.photo", in: narrow)
        let camera2 = await markRect("mark.attach.camera", in: narrow)
        let p2 = try XCTUnwrap(photo2), k2 = try XCTUnwrap(camera2)
        XCTAssertGreaterThanOrEqual(k2.minY, p2.maxY - 1, "アクセシビリティの大きさ・幅 320: 縦に並ぶ")
        XCTAssertLessThanOrEqual(k2.maxX, narrow.bounds.maxX, "はみ出さない")
        XCTAssertEqual(findMarks("mark.attach.photo", in: narrow).count, 1)
        XCTAssertEqual(findMarks("mark.attach.camera", in: narrow).count, 1)
    }


    // MARK: 長い質問の目次（U11）

    /// 長い質問: 注意（危険な行 1・権限の警告 1 → 数は 2）・コマンド（2）・選択肢・コメントがそろい、部品は8つ以上。資料は0件。詳細は下へ長く続く
    private func longItem(_ id: String, media: Bool = false) -> JSONValue {
        .object([
            "id": .string(id), "title": .string("長い質問 \(id)"), "notify": .bool(true),
            "options": .array([.object(["id": .string("o1"), "label": .string("L1")]),
                               .object(["id": .string("o2"), "label": .string("L2")])]),
            "allow_text": .bool(true), "multi_select": .bool(false),
            "media_items": .array(media ? [.object(["key": .string("m1"), "name": .string("図.png")])] : []),
            "location": .string("場所 \(id)"), "kind": .string("agent_prompt"),
            "locked": .bool(false), "offline_readonly": .bool(false),
            "approval_units_heading": .string("実行するコマンド"),
            "approval_units": .array([
                .object(["text": .string("rm -rf build"), "verdict": .string("ask"), "label": .string("1"), "op": .string(""),
                         "target": .string("build"), "reason": .string("削除")]),
                .object(["text": .string("ls"), "verdict": .string("allow"), "label": .string("2"), "op": .string("")]),
            ]),
            "permission_warning": .string("この操作は元に戻せません"),
            "details": .array((1...3).map { .object(["label": .string("項目 \($0)"), "value": .string(String(repeating: "長い説明 ", count: 20))]) }),
        ])
    }

    /// 見ている部品が、その外側の UIScrollView の見えている範囲に入っているか
    private func isInsideScrollView(_ view: UIView) -> Bool {
        var ancestor = view.superview
        while let current = ancestor, !(current is UIScrollView) { ancestor = current.superview }
        guard let scroll = ancestor as? UIScrollView else { return false }
        return scroll.bounds.intersects(view.convert(view.bounds, to: scroll))
    }

    /// 目次の数と並び: 長い質問に、注意 2・コマンド 2・選択肢・コメントが出る。資料は0件なので出ない
    func testLongQuestionShowsOutlineWithCountsAndNoMediaEntry() async throws {
        let (app, _, _, panel, voice) = try await fixture([longItem("d0")])
        panel.open(id: app.store.items[0].id)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice).frame(width: 380, height: 800))
        defer { window.isHidden = true }
        let warning = await testTextAppears("mark.decisions.outline.warning", equal: "注意 2", in: window)
        XCTAssertTrue(warning, "注意の行は、危険な行と権限の警告を数える")
        let command = await testTextAppears("mark.decisions.outline.command", equal: "コマンド 2", in: window)
        XCTAssertTrue(command, "コマンドの行は、承認の単位の数")
        let options = await testTextAppears("mark.decisions.outline.options", equal: "選択肢", in: window)
        XCTAssertTrue(options, "選択肢は数を出さない")
        let comment = await testTextAppears("mark.decisions.outline.comment", equal: "コメント", in: window)
        XCTAssertTrue(comment, "コメントは数を出さない")
        let media = await testMarkStaysAbsent("mark.decisions.outline.media", for: .milliseconds(300), in: window)
        XCTAssertTrue(media, "資料が0件なら、資料の行は出さない")
    }

    /// 種類が2つだけ（選択肢・コメント）の短い質問には、目次を出さない
    func testShortQuestionHasNoOutline() async throws {
        let (app, _, _, panel, voice) = try await fixture([decisionItem("d0")])
        panel.open(id: app.store.items[0].id)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice).frame(width: 380, height: 800))
        defer { window.isHidden = true }
        let answerMark = await answerMarkMinY(window)
        XCTAssertNotNil(answerMark, "詳細が出た")
        let none = await testMarkStaysAbsent("mark.decisions.outline.options", for: .milliseconds(300), in: window)
        XCTAssertTrue(none, "2種類・部品8つ未満は、目次を出さない")
    }

    /// 押すと、そこへ飛ぶ: コメントの見出しは最初は下にあって見えず、「コメント」を押すと、上下の余白（調整されたインセット。下の回答のバーの高さを含む）を除いた見えている範囲に丸ごと入る
    func testOutlineCommentButtonScrollsTheCommentHeadingFullyIntoView() async throws {
        let (app, _, _, panel, voice) = try await fixture([longItem("d0")])
        panel.open(id: app.store.items[0].id)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice).frame(width: 380, height: 800))
        defer { window.isHidden = true }
        let shown = await testTextAppears("mark.decisions.outline.comment", equal: "コメント", in: window)
        XCTAssertTrue(shown, "前提: 目次の「コメント」が出ている")
        let button = await testElementAppears("decisions.outline.comment", in: window)
        XCTAssertEqual(button?.accessibilityLabel, "コメント。その場所へ移動", "読み上げの名前は、飛ぶ先を言う")
        func headingInside() -> Bool {
            guard let body = visibleBodyRect("mark.decisions.comment.heading", in: window),
                  let heading = frameNow("mark.decisions.comment.heading", in: window) else { return false }
            return body.insetBy(dx: 0, dy: -0.01).contains(heading)   // 0.01pt は、枠の端数の分
        }
        let hiddenBefore = await stableFor5Frames { !headingInside() }
        XCTAssertTrue(hiddenBefore, "押す前は、コメントの見出しが見えている範囲の外")
        let pressed = await testPress("decisions.outline.comment", in: window)
        XCTAssertTrue(pressed, "読み上げと同じ道で、目次の「コメント」を押せる")
        let inside = await stableFor5Frames { headingInside() }
        XCTAssertTrue(inside, "押した後は、コメントの見出しが丸ごと見えている範囲に入る")
    }

    /// 本物の鍵（operate_expired → 認証し直す → operate_ok → 新しい一覧）で、目次は消えて戻る。PC B の下書きは残る（計画 0.4 の 5）
    func testOutlineFollowsRealLockAndReauthAndKeepsPCBDraft() async throws {
        let (app, w, linkA, panel, voice) = try await fixture([longItem("d0", media: true)])
        let linkB = try await addOperable(app, w, machineOf("B"))
        linkB.emit(.message(jmsg("snapshot", ["decisions": .array([longItem("d1")])])))
        try await waitFor { app.store.items.count == 2 }
        app.answers.setDraft(Draft(options: ["o1"], images: [Data([1, 2, 3])]), for: "B~d1")
        XCTAssertTrue(app.answers.hasUnsentDraft(for: "B~d1"), "前提: B に下書きがある")
        let bIds = app.answers.draft(for: "B~d1").imageIds
        panel.open(id: "A~d0")
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice).frame(width: 380, height: 800))
        defer { window.isHidden = true }
        let shownFirst = await testMarkAppears("mark.decisions.outline.comment", in: window)
        XCTAssertNotNil(shownFirst, "前提: 目次が出ている")

        linkA.emit(.message(jmsg("operate_expired")))
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        XCTAssertNil(panel.detail, "鍵で詳細が閉じた（operate_expired の直後にモデルが閉じている）")
        XCTAssertEqual(panel.rows.first { $0.id == "A~d0" }?.locked, true, "鍵の後、A の行は鍵")
        let gone = await testMarkDisappears("mark.decisions.outline.comment", in: window)
        XCTAssertTrue(gone, "鍵の後、目次は消える")
        let goneAndStays = await testMarkStaysAbsent("mark.decisions.outline.comment", for: .milliseconds(300), in: window)
        XCTAssertTrue(goneAndStays, "消えた後も、目次は出ない（300ms の間）")
        XCTAssertEqual(app.answers.draft(for: "B~d1").imageIds, bIds, "対照: A の鍵で、B の下書きの写真は変わらない")

        app.unlockTapped()
        try await waitFor { app.connections.sources["A"]?.auth == .awaitingOperateOK }
        linkA.emit(.message(jmsg("operate_ok")))
        try await waitFor { app.connections.sources["A"]?.auth == .operable }
        linkA.emit(.message(jmsg("snapshot", ["decisions": .array([longItem("d0", media: true)])])))
        try await waitFor { panel.rows.first { $0.id == "A~d0" }?.locked == false }
        if panel.detail == nil { panel.open(id: "A~d0") }   // 鍵で詳細が閉じていたら、開き直す
        let back = await testMarkAppears("mark.decisions.outline.comment", in: window)
        XCTAssertNotNil(back, "認証し直して新しい一覧（鍵なし）を受けたら、目次がまた出る")
        XCTAssertTrue(app.answers.hasUnsentDraft(for: "B~d1"), "対照: B の下書きは残る")
        XCTAssertEqual(app.answers.draft(for: "B~d1").imageIds, bIds)
    }

    /// 並べて入る時は横に並び、最大の文字では1つずつ縦に並ぶ（OutlineFlowLayout。入らなければ次の行へ折り返す）。目印の上端で比べる
    func testOutlineButtonsRowAtStandardAndStackAtLargestText() async throws {
        let (app, _, _, panel, voice) = try await fixture([longItem("d0")])
        panel.open(id: app.store.items[0].id)
        func tops(_ category: UIContentSizeCategory) async throws -> (warning: CGFloat, command: CGFloat) {
            let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice).frame(width: 380, height: 800), category: category)
            defer { window.isHidden = true }
            let warningMark = await testMarkAppears("mark.decisions.outline.warning", in: window)
            let commandMark = await testMarkAppears("mark.decisions.outline.command", in: window)
            let warning = try XCTUnwrap(warningMark, "注意の行")
            let command = try XCTUnwrap(commandMark, "コマンドの行")
            // 置いた後の位置が、一定のあいだ変わらなくなるまで待つ（描いている途中の位置で比べない）
            var last: (warning: CGFloat, command: CGFloat) = (-1, -1)
            var stable = 0
            for _ in 0..<250 where stable < 5 {
                let now = (warning: warning.convert(.zero, to: window).y, command: command.convert(.zero, to: window).y)
                stable = now == last ? stable + 1 : 0
                last = now
                try await Task.sleep(for: .milliseconds(20))
            }
            return last
        }
        let standard = try await tops(.large)
        XCTAssertEqual(standard.warning, standard.command, accuracy: 1, "標準の文字では、2つは横に並ぶ")
        let largest = try await tops(.accessibilityExtraExtraExtraLarge)
        XCTAssertGreaterThan(largest.command - largest.warning, 10, "最大の文字では、2つ目は下に折り返す")
    }


    /// 3つ出る質問（注意・選択肢・コメント。資料は無い）。部品は8つ以上
    private func threeItem(_ id: String) -> JSONValue {
        .object([
            "id": .string(id), "title": .string("3つの質問 \(id)"), "notify": .bool(true),
            "options": .array([.object(["id": .string("o1"), "label": .string("L1")]),
                               .object(["id": .string("o2"), "label": .string("L2")])]),
            "allow_text": .bool(true), "multi_select": .bool(false), "media_items": .array([]),
            "location": .string("場所 \(id)"), "kind": .string("agent_prompt"),
            "locked": .bool(false), "offline_readonly": .bool(false),
            "permission_warning": .string("この操作は元に戻せません"),
            "details": .array((1...6).map { .object(["label": .string("項目 \($0)"), "value": .string("短い説明")]) }),
        ])
    }

    /// 目次の目印の枠（窓の中の座標）。一定のあいだ動かなくなるまで待つ（描いている途中の位置で比べない）
    private func outlineFrames(_ window: UIWindow, kinds: [String]) async -> [String: CGRect] {
        var last: [String: CGRect] = [:]
        var stable = 0
        for _ in 0..<250 where stable < 5 {
            var now: [String: CGRect] = [:]
            for kind in kinds {
                if let view = findMarks("mark.decisions.outline.\(kind)", in: window).first {
                    now[kind] = view.convert(view.bounds, to: window)
                }
            }
            stable = (now == last && !now.isEmpty) ? stable + 1 : 0
            last = now
            try? await Task.sleep(for: .milliseconds(20))
        }
        return last
    }

    /// 目次の枠が、窓の幅の中にあり、押せる大きさ（高さ44以上）であること
    private func assertOutlineFramesUsable(_ frames: [String: CGRect], _ window: UIWindow, _ label: String) {
        for (kind, frame) in frames {
            XCTAssertGreaterThanOrEqual(frame.minX, 0, "\(label) \(kind): 左の端から外へ出ない")
            XCTAssertLessThanOrEqual(frame.maxX, window.bounds.maxX, "\(label) \(kind): 右の端から外へ出ない")
            XCTAssertGreaterThanOrEqual(frame.height, 44, "\(label) \(kind): 押せる高さ（44以上）")
        }
    }

    /// 「視差効果を減らす」の時は、動きを付けない（nil）。そうでなければ、動かして移る（nil でない）
    func testJumpAnimationIsNilOnlyWhenReduceMotionIsOn() {
        XCTAssertNil(DecisionDetailView.jumpAnimation(reduceMotion: true), "視差効果を減らす: 動かさない")
        XCTAssertNotNil(DecisionDetailView.jumpAnimation(reduceMotion: false), "通常: 動かして移る")
    }

    /// 5つ出る質問（注意・コマンド・資料・選択肢・コメント）: 標準の文字では2段以内に折り返し、どれも幅の中にある
    func testFiveOutlineButtonsWrapIntoAtMostTwoRowsAtStandardSize() async throws {
        let (app, _, _, panel, voice) = try await fixture([longItem("d0", media: true)])
        panel.open(id: app.store.items[0].id)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice).frame(width: 375, height: 812))
        defer { window.isHidden = true }
        let kinds = ["warning", "command", "media", "options", "comment"]
        let frames = await outlineFrames(window, kinds: kinds)
        XCTAssertEqual(frames.count, 5, "5つとも出る")
        let rows = Set(frames.values.map { Int($0.minY.rounded()) }).count
        XCTAssertLessThanOrEqual(rows, 2, "標準の文字では、2段以内に折り返す")
        assertOutlineFramesUsable(frames, window, "標準")
    }

    /// 5つ出る質問を、最大の文字で: 幅からはみ出さず、押せる大きさのまま
    func testFiveOutlineButtonsStayInsideAtLargestText() async throws {
        let (app, _, _, panel, voice) = try await fixture([longItem("d0", media: true)])
        panel.open(id: app.store.items[0].id)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice).frame(width: 375, height: 812),
                                      category: .accessibilityExtraExtraExtraLarge)
        defer { window.isHidden = true }
        let kinds = ["warning", "command", "media", "options", "comment"]
        let frames = await outlineFrames(window, kinds: kinds)
        XCTAssertEqual(frames.count, 5, "5つとも出る")
        assertOutlineFramesUsable(frames, window, "最大")
    }

    /// 3つ出る質問（注意・選択肢・コメント）: 2段以内に入り、幅の中にある
    func testThreeOutlineButtonsFitInsideAtStandardSize() async throws {
        let (app, _, _, panel, voice) = try await fixture([threeItem("d0")])
        panel.open(id: app.store.items[0].id)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice).frame(width: 375, height: 812))
        defer { window.isHidden = true }
        let kinds = ["warning", "options", "comment"]
        let frames = await outlineFrames(window, kinds: kinds)
        XCTAssertEqual(frames.count, 3, "3つとも出る")
        let rows = Set(frames.values.map { Int($0.minY.rounded()) }).count
        XCTAssertLessThanOrEqual(rows, 2, "2段以内")
        assertOutlineFramesUsable(frames, window, "3つ・標準")
    }

    /// 目次の「コマンド」を押すと、「実行するコマンド」の見出しが見えている範囲の上端へ来る（最後まで送れる長い質問で）
    private func assertCommandJumpPutsHeadingAtTop(_ category: UIContentSizeCategory, _ name: String) async throws {
        let (app, _, _, panel, voice) = try await fixture([longItem("d0", media: true)])
        panel.open(id: app.store.items[0].id)
        let window = try mountForTest(DecisionsPanel(app: app, panel: panel, voice: voice).frame(width: 380, height: 812), category: category)
        defer { window.isHidden = true }
        _ = await outlineFrames(window, kinds: ["warning", "command", "media", "options", "comment"])
        let pressed = await testPress("decisions.outline.command", in: window)
        XCTAssertTrue(pressed, "\(name): 目次の「コマンド」を押せる")
        let headingFound = await testMarkAppears("mark.decisions.units.heading", in: window)
        let heading = try XCTUnwrap(headingFound, "\(name): 「実行するコマンド」の見出し")
        let scroll = try XCTUnwrap(enclosingScrollView(heading), "\(name): 外側の UIScrollView")
        // 動きが終わり位置が落ち着くまで待つ（決まった時間の sleep ではなく、状態を見て待つ）
        var last: CGFloat = -1
        var stable = 0
        for _ in 0..<250 where stable < 5 {
            let now = heading.convert(heading.bounds, to: scroll).minY - scroll.bounds.minY - scroll.adjustedContentInset.top
            stable = now == last ? stable + 1 : 0
            last = now
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThanOrEqual(last, -0.5, "\(name): 見出しは見えている範囲の上端より上へ行っていない（小数の誤差の 0.5pt は許す）")
        XCTAssertLessThanOrEqual(last, 40, "\(name): 押した後、見出しは見えている範囲の上端に来ている（上からの距離 \(Int(last))）")
    }

    private func enclosingScrollView(_ view: UIView) -> UIScrollView? {
        var ancestor = view.superview
        while let current = ancestor, !(current is UIScrollView) { ancestor = current.superview }
        return ancestor as? UIScrollView
    }

    func testCommandJumpPutsHeadingAtTopAtStandardSize() async throws {
        try await assertCommandJumpPutsHeadingAtTop(.large, "標準")
    }

    func testCommandJumpPutsHeadingAtTopAtLargestSize() async throws {
        try await assertCommandJumpPutsHeadingAtTop(.accessibilityExtraExtraExtraLarge, "最大")
    }

    /// 折り返しの幅（OutlineFlowLayout を直に測る）。部品は 100・60・80 pt、間は 8 pt（横に全部並べた幅は 256 pt）
    func testOutlineFlowLayoutReportsFiniteFullWidthWhenUnboundedAndNeverNarrowerThanWidestPart() {
        func measured(_ width: CGFloat) -> CGSize {
            let host = UIHostingController(rootView: OutlineFlowLayout {
                Color.clear.frame(width: 100, height: 40)
                Color.clear.frame(width: 60, height: 40)
                Color.clear.frame(width: 80, height: 40)
            })
            return host.sizeThatFits(in: CGSize(width: width, height: .infinity))
        }
        let unbounded = measured(.infinity)
        XCTAssertTrue(unbounded.width.isFinite, "幅が無限の提案には、無限の幅を返さない（返った幅 \(unbounded.width)）")
        XCTAssertEqual(unbounded.width, 256, accuracy: 0.5, "幅が決まらない時は、横に全部並べた幅（100+60+80+8+8）")
        let narrow = measured(50)
        XCTAssertGreaterThanOrEqual(narrow.width, 100, "一番広い部品（100）より狭い幅を、親へ報告しない（返った幅 \(narrow.width)）")
    }

    // MARK: 10分後（番号 7）。長い知らせは、3つのボタンと重ならない（V5）

    /// V5: 予約できた・断られた、の長い知らせを、狭い幅と広い幅で出しても、3つのボタンと重ならない（固定している時も、末尾まで送った時も）
    func testV5LongReminderToastDoesNotCoverTheThreeButtons() async throws {
        let texts = ["10分後（14:32）に、この端末で知らせます。時刻を押すと取り消せます\n通知の要約がオンなので、遅れる事があります",
                     "通知が許可されていません。設定アプリの「通知」→「ikesu」で許可してください"]
        for (width, compact) in [(CGFloat(375), true)] {   // 狭い幅（広い幅は、本物の画面で見る: testV5WideLayoutKeepsTheLongToastInTheTerminalColumn）
            // 広い幅は、画面がその幅のある端末（iPad）でだけ作れる。iPhone では狭い幅だけを見る（E16 と同じ決まり）
            try XCTSkipUnless(width <= UIScreen.main.bounds.width, "この端末は、広い幅（\(Int(width))）を作れない")
            for text in texts {
                let (rig, panel, voice) = try await overlapFixture()
                let app = rig.app
                app.setDecisionsShown(true)
                ScreenModel(app: app).panelLayoutChanged(shown: true, compactWidth: compact)
                app.showToast(text)
                let box = HeightBox(height: 800)
                let window = try mountForTest(HeightHost(box: box, width: width,
                    content: DecisionsPanel(app: app, panel: panel, voice: voice)
                        .modifier(OverlayPresenter(app: app, viewer: rig.viewer, host: compact ? .panel : .root))))
                defer { window.isHidden = true }
                _ = await testMarkAppears("mark.screen.toast", in: window)
                /// 3つのボタンの枠と、知らせの枠（窓の座標）
                func buttons() -> [CGRect] {
                    ["mark.decisions.answer", "mark.decisions.later", "mark.decisions.remind"].compactMap { id in
                        findMarks(id, in: window).first.map { $0.convert($0.bounds, to: window) }
                    }
                }
                func toast() -> CGRect? { findMarks("mark.screen.toast", in: window).first.map { $0.convert($0.bounds, to: window) } }
                func overlaps() -> Bool {
                    guard let t = toast() else { return true }
                    return buttons().contains { t.intersects($0) }
                }
                let label = "幅\(Int(width))・\(text.prefix(6))"
                let pinnedReady = await settle { buttons().count == 3 && toast() != nil }
                XCTAssertTrue(pinnedReady, "\(label): 固定している時: ボタン3つと知らせが出ている")
                XCTAssertFalse(overlaps(), "\(label): 固定: 知らせがボタンと重ならない（知らせ \(String(describing: toast()))・ボタン \(buttons())）")
                // 固定しない（高さを下げ、末尾まで送る）: ボタンは本文の中にあり、知らせと重ならない
                box.height = 300
                let unpinnedReady = await settle { buttons().count == 3 && toast() != nil && framesOf("mark.decisions.summary", in: window).isEmpty }
                XCTAssertTrue(unpinnedReady, "\(label): 固定しない時: ボタン3つと知らせが出ている")
                await scrollDetailToEnd("mark.decisions.remind", in: window)
                let clear = await settle { !overlaps() }
                XCTAssertTrue(clear, "\(label): 固定しない・末尾: 知らせがボタンと重ならない（知らせ \(String(describing: toast()))・ボタン \(buttons())）")
            }
        }
    }

    /// V5（広い幅）: 本物の画面（ScreenView）を広い幅で載せ、詳細を開いて、長い知らせを出す。パネルは横に出て、知らせは端末の列の中に出る。3つのボタンとは重ならない（固定している時も、末尾まで送った時も）
    func testV5WideLayoutKeepsTheLongToastInTheTerminalColumn() async throws {
        let texts = ["10分後（14:32）に、この端末で知らせます。時刻を押すと取り消せます\n通知の要約がオンなので、遅れる事があります",
                     "通知が許可されていません。設定アプリの「通知」→「ikesu」で許可してください"]
        let width = UIScreen.main.bounds.width
        // 広い幅を作れない端末（iPhone の縦など）は飛ばす。iPad では必ず流れる
        try XCTSkipUnless(width >= 700, "この端末は、広い幅（700）を作れない")
        for text in texts {
            let rig = try await makeRig()
            rig.link.emit(.message(jmsg("snapshot", ["decisions": .array([longDecisionItem()])])))
            try await waitFor { rig.app.store.items.count == 1 }
            let app = rig.app
            let m = ScreenModels(app: app)
            app.setDecisionsShown(true)
            ScreenModel(app: app).panelLayoutChanged(shown: true, compactWidth: false)
            m.panel.open(id: app.store.items[0].id)
            try XCTUnwrap(m.panel.detail).toggle(option: "o1")
            app.showToast(text)
            let box = HeightBox(height: 800)
            let screen = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                    files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                    touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
            let window = try mountForTest(HeightHost(box: box, width: width, content: screen))
            defer { window.isHidden = true }
            _ = await testMarkAppears("mark.screen.terminal", in: window)
            _ = await testMarkAppears("mark.decisions.panel", in: window)
            /// 3つのボタンの枠・知らせの枠・端末の枠・パネルの枠（窓の座標）
            func buttons() -> [CGRect] {
                ["mark.decisions.answer", "mark.decisions.later", "mark.decisions.remind"].compactMap { id in
                    findMarks(id, in: window).first.map { $0.convert($0.bounds, to: window) }
                }
            }
            func rectOf(_ id: String) -> CGRect? { findMarks(id, in: window).first.map { $0.convert($0.bounds, to: window) } }
            func toast() -> CGRect? { rectOf("mark.screen.toast") }
            func overlaps() -> Bool {
                guard let t = toast() else { return true }
                return buttons().contains { t.intersects($0) }
            }
            let label = "広い幅・\(text.prefix(6))"
            let pinnedReady = await settle { buttons().count == 3 && toast() != nil && rectOf("mark.screen.terminal") != nil && rectOf("mark.decisions.panel") != nil }
            XCTAssertTrue(pinnedReady, "\(label): 前提: 3つのボタン・知らせ・端末・パネルが全部出ている")
            if let t = toast(), let term = rectOf("mark.screen.terminal"), let panel = rectOf("mark.decisions.panel") {
                XCTAssertGreaterThanOrEqual(t.minX, term.minX - 1, "\(label): 知らせは端末の列の中（左）")
                XCTAssertLessThanOrEqual(t.maxX, term.maxX + 1, "\(label): 知らせは端末の列の中（右）")
                XCTAssertLessThanOrEqual(t.maxX, panel.minX + 1, "\(label): 知らせの右の端が、パネルの左の端より左（端末の列の中）")
            }
            XCTAssertFalse(overlaps(), "\(label): 固定: 知らせがボタンと重ならない（知らせ \(String(describing: toast()))・ボタン \(buttons())）")
            // 高さを下げ、末尾まで送る: ボタンは本文の中にあり、知らせと重ならない
            box.height = 300
            let unpinnedReady = await settle { buttons().count == 3 && toast() != nil }
            XCTAssertTrue(unpinnedReady, "\(label): 高さを下げた時: ボタン3つと知らせが出ている")
            await scrollDetailToEnd("mark.decisions.remind", in: window)
            let clear = await settle { !overlaps() }
            XCTAssertTrue(clear, "\(label): 末尾: 知らせがボタンと重ならない（知らせ \(String(describing: toast()))・ボタン \(buttons())）")
        }
    }
}

/// 縮小の作り物: 試験が、終わる時を決める（hold で止め、release で進める）。作った画像の印を、データごとに覚える。作った画像は試験の間ずっと持つ（印の番号が、解放の後に再利用されないように）
/// 縮小を作れない（壊れた画像と同じ）作り物
struct UnreadableThumbnails: ThumbnailMaking {
    func make(_ data: Data) async -> CGImage? { nil }
}

actor ThumbnailGate: ThumbnailMaking {
    private var held: Set<Data> = []
    private var waiting: [Data: [CheckedContinuation<Void, Never>]] = [:]
    private var tags: [Data: String] = [:]
    private var made: [CGImage] = []

    func hold(_ data: Data) { held.insert(data) }

    func release(_ data: Data) {
        held.remove(data)
        for resume in waiting.removeValue(forKey: data) ?? [] { resume.resume() }
    }

    private func wait(_ data: Data) async {
        guard held.contains(data) else { return }
        await withCheckedContinuation { waiting[data, default: []].append($0) }
    }

    /// 縮小を返す（ThumbnailMaking）。待つ物なら、解放されるまで止まる。返す画像は、呼ぶたびに新しい物
    func make(_ data: Data) async -> CGImage? {
        await wait(data)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }.cgImage!
        made.append(image)
        tags[data] = "\(ObjectIdentifier(image))"
        return image
    }

    /// 作り物が、このデータの縮小を作って止まっている（待ちに入った）のを待つ。最大 3 秒。入ったら true
    func waitUntilParked(_ data: Data) async -> Bool {
        for _ in 0..<150 {
            if !(waiting[data]?.isEmpty ?? true) { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    /// データから作った画像の印（作り終えた後にだけ、値が出る）
    func tag(of data: Data) -> String? { tags[data] }

    /// 作り終えるまで待つ（作り物が作り終えた時の印。最大 3 秒）
    func waitForTag(of data: Data) async -> String? {
        for _ in 0..<150 {
            if let tag = tags[data] { return tag }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

}

/// 高さを試験の側から変えられる箱（固定の境界の試験で、高さを替える）
@MainActor @Observable final class HeightBox {
    var height: CGFloat
    init(height: CGFloat) { self.height = height }
}

/// 箱の高さで、中身の枠を決める（枠の中に、test.area の目印を置く）。安全域は外す（見えている高さ = 枠の高さ）
struct HeightHost<Content: View>: View {
    let box: HeightBox
    var width: CGFloat = 375
    let content: Content
    var body: some View {
        ZStack(alignment: .top) {
            content.frame(width: width, height: box.height).background(TestMark(id: "test.area"))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea()
    }
}

/// 詳細を、窓の上から 100pt 下げ（安全域に掛からない所）、枠の幅と高さ（box.height）で置く。枠 = 見えている高さ
struct DetailHost<Content: View>: View {
    let box: HeightBox
    let width: CGFloat
    let content: Content

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 100)
            content
                .frame(width: width, height: box.height)
                .background(TestMark(id: "test.area"))
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea()
    }
}

/// 一覧の送った位置が、一定のあいだ動かなくなるまで待つ（最大5秒。決まった時間の sleep ではない）。動かなくなった位置を返す
@MainActor private func waitForStableOffset(_ scroll: UIScrollView) async -> CGFloat {
    var last = scroll.contentOffset.y
    var same = 0
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline, same < 10 {
        try? await Task.sleep(for: .milliseconds(20))
        let now = scroll.contentOffset.y
        if now == last { same += 1 } else { same = 0; last = now }
    }
    return last
}

/// 試験の時計（ms）。進めると、一覧と経った時間の文が、描き直される
@MainActor private final class NowBox {
    var now: Int64
    init(_ now: Int64) { self.now = now }
}

/// 作成時刻つきの判断待ちを、PC の notice で入れる（notice は操作を許す前だけ受ける）。そのあと操作を許して、操作できる状態にする
@MainActor private func noticeFixture(_ items: [JSONValue], created: Int64) async throws -> (AppModel, World, FakeLink, DecisionsPanelModel) {
    let (app, w) = startedApp()
    let m = machineOf("A")
    let link = try await addHandshaken(app, w, m)
    link.emit(.message(jmsg("notice", ["decisions": .array(items.map { withCreated($0, created) })])))
    try await waitFor { app.store.items.count == items.count && app.store.items.allSatisfy { app.store.createdMs(for: $0) == created } }
    app.unlockTapped()
    try await waitFor { link.sent.contains { $0["type"]?.stringValue == "operate" } }
    link.emit(.message(jmsg("operate_ok")))
    try await waitFor { app.connections.sources[m.id]?.auth == .operable }
    return (app, w, link, DecisionsPanelModel(app: app))
}

/// 作成時刻（ms）を項目に足す（PC が notice で送る形）
private func withCreated(_ item: JSONValue, _ createdMs: Int64) -> JSONValue {
    guard case .object(var fields) = item else { return item }
    fields["created_unix_ms"] = .int(createdMs)
    return .object(fields)
}

/// 経った時間の目印の文が、望む文になるまで待つ（最大5秒。決まった時間の sleep ではない）
@MainActor private func waitForAgeLabel(_ window: UIWindow, _ text: String) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        let label = findAgeLabel(window)
        if label == text { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return false
}

@MainActor private func findAgeLabel(_ window: UIWindow) -> String? {
    var stack: [UIView] = [window]
    while let v = stack.popLast() {
        if v.accessibilityIdentifier == "mark.decisions.row.age" { return v.accessibilityLabel }
        stack.append(contentsOf: v.subviews)
    }
    return nil
}
