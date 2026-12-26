import XCTest
import IkesuCore
import IkesuFeatures
import IkesuProtocol
import IkesuLink

// 幅の区分（horizontalSizeClass）が変わった時の試験。判断待ちの状態が残ること、端末の大きさが正しく送られること。
// 偽の接続と偽の端末を使い、AppModel・ScreenModel・ScreenSession・DecisionsPanelModel は本物を通す。

@MainActor final class WidthClassTests: XCTestCase {
    /// モデルは AppModel を弱く持つ。試験の間ずっと生かしておく
    private var kept: AppModel?
    /// 端末は弱く持たれるので、試験の間ずっと生かしておく
    private var stub: ScreenTerminalStub?

    /// PC を1台（操作できる）と、画面を1つ開いた状態。端末の大きさは 80×24
    private func openedScreen() async throws -> (AppModel, World, FakeLink, ScreenModel) {
        let (app, w) = startedApp()
        let t = ScreenTerminalStub()
        stub = t
        app.attachTerminal(t)
        t.onSize?(80, 24)
        let link = try await addOperable(app, w, machineOf("a"))
        try await waitFor { link.sent.contains { $0["type"]?.stringValue == "screen_open" } }
        link.emit(.message(jmsg("screen_opened", ["screen": .int(5)])))
        try await waitFor { app.screen.screenId == 5 }
        kept = app
        return (app, w, link, ScreenModel(app: app))
    }

    /// 送られた screen_resize のうち、指定の列数のものの数
    private func resizeCount(_ link: FakeLink, cols: Int) -> Int {
        link.sent.filter { $0["type"]?.stringValue == "screen_resize" && $0["cols"]?.intValue == Int64(cols) }.count
    }

    /// 判断待ちを1件入れ、パネルを開いた状態で、選んだ選択肢と書きかけのコメントを作る
    private func decisionWithDraft() async throws -> (AppModel, World, FakeLink, ScreenModel, DecisionsPanelModel, DecisionDetailModel) {
        let (app, w, link, s) = try await openedScreen()
        let item: JSONValue = .object([
            "id": .string("d1"), "title": .string("題"), "notify": .bool(true),
            "options": .array([.object(["id": .string("o1"), "label": .string("L1")]),
                               .object(["id": .string("o2"), "label": .string("L2")])]),
            "allow_text": .bool(true), "multi_select": .bool(true), "media_items": .array([]),
            "location": .string("場所"), "kind": .string("agent_prompt"),
        ])
        link.emit(.message(jmsg("snapshot", ["decisions": .array([item])])))
        try await waitFor { app.store.items.count == 1 }
        let panel = DecisionsPanelModel(app: app)
        app.setDecisionsShown(true)
        let id = try XCTUnwrap(app.store.ids.first)
        panel.open(id: id)
        let detail = try XCTUnwrap(panel.detail)
        detail.toggle(option: "o2")
        var draft = detail.draft
        draft.text = "書きかけ"
        detail.draft = draft
        return (app, w, link, s, panel, detail)
    }

    func testPanelStateSurvivesWidthClassChanges() async throws {
        let (app, _, _, s, panel, detail) = try await decisionWithDraft()
        XCTAssertEqual(detail.draft.options, ["o2"], "前提: 選んだ選択肢が入っている")
        XCTAssertEqual(detail.draft.text, "書きかけ", "前提: 書きかけのコメントが入っている")

        s.panelLayoutChanged(shown: true, compactWidth: false)
        s.panelLayoutChanged(shown: true, compactWidth: true)
        s.panelLayoutChanged(shown: true, compactWidth: false)

        XCTAssertTrue(app.ui.showDecisions, "パネルは開いたまま")
        XCTAssertEqual(panel.detail?.decisionId, detail.decisionId, "開いている判断待ちは残る")
        XCTAssertEqual(panel.detail?.draft.options, ["o2"], "選んだ選択肢は残る")
        XCTAssertEqual(panel.detail?.draft.text, "書きかけ", "書きかけのコメントは残る")
        XCTAssertFalse(app.ui.compactWidth, "最後の区分は広い")
        XCTAssertEqual(s.decisionCount, 1, "判断待ちの数も残る")
    }

    func testLatestSizeIsSentOnceWhenPanelLeavesCompactWidth() async throws {
        let (_, w, link, s) = try await openedScreen()
        s.panelLayoutChanged(shown: true, compactWidth: false)
        stub?.onSize?(100, 30)
        try await waitFor { w.clock.waiting >= 1 }
        w.clock.advance(by: .seconds(1))
        try await waitFor { self.resizeCount(link, cols: 100) == 1 }
        XCTAssertEqual(resizeCount(link, cols: 100), 1, "前提: 広い幅では、大きさが送られる")

        s.panelLayoutChanged(shown: true, compactWidth: true)
        stub?.onSize?(110, 40)
        await settle()
        w.clock.advance(by: .seconds(1))
        await settle()
        XCTAssertEqual(resizeCount(link, cols: 110), 0, "パネルが端末を隠している間は、変えた大きさを送らない")

        s.panelLayoutChanged(shown: true, compactWidth: false)
        try await waitFor { w.clock.waiting >= 1 }
        w.clock.advance(by: .seconds(1))
        try await waitFor { self.resizeCount(link, cols: 110) == 1 }
        await settle()
        w.clock.advance(by: .seconds(1))
        await settle()
        XCTAssertEqual(resizeCount(link, cols: 110), 1, "戻った時に、その時点の大きさが1回だけ送られる（2回は送らない）")
    }

    func testSheetClosedInCompactWidthSendsCurrentSize() async throws {
        let (_, w, link, s) = try await openedScreen()
        s.panelLayoutChanged(shown: true, compactWidth: true)
        stub?.onSize?(120, 40)
        await settle()
        w.clock.advance(by: .seconds(1))
        await settle()
        XCTAssertEqual(resizeCount(link, cols: 120), 0, "前提: シートが端末を隠している間は送らない")

        s.panelLayoutChanged(shown: false, compactWidth: true)
        try await waitFor { w.clock.waiting >= 1 }
        w.clock.advance(by: .seconds(1))
        try await waitFor { self.resizeCount(link, cols: 120) == 1 }
        await settle()
        XCTAssertEqual(resizeCount(link, cols: 120), 1, "狭い幅でシートを閉じたら、そのときの大きさを1回送る")
    }
}
