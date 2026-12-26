import XCTest
import IkesuCore
import IkesuFeatures
import IkesuProtocol

/// PC 側のメニュー・ダイアログ（閉じる・決める・取り消す）。今見えている問いの番号と合わない押しは、何も送らない
@MainActor final class NativeUiModelTests: XCTestCase {
    /// モデルは AppModel を弱く持つ。試験の中で、AppModel を生かしておく（試験の間ずっと）
    private var kept: AppModel?
    private func scSignal(_ json: String) -> JSONValue { uiSignal(json) }

    private func menuJSON(title: String = "pick") -> String {
        let o: [String: Any] = ["kind": "menu", "title": title, "sel": 0, "filterable": false,
                                "items": [["label": "a", "detail": "", "separator": false, "disabled": false, "status": ""] as [String: Any],
                                          ["label": "b", "detail": "", "separator": false, "disabled": false, "status": ""] as [String: Any]]]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
    }

    private func dialogJSON() -> String {
        let o: [String: Any] = ["kind": "dialog", "title": "t", "detail": "d", "lines": [], "confirm": "ok", "cancel": "no",
                                "no_buttons": false, "continue_only": false]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
    }

    private func operableScreen() async throws -> (AppModel, World, FakeLink, NativeUiModel) {
        let (app, w, link) = try await openedScreen()
        kept = app
        return (app, w, link, NativeUiModel(app: app))
    }

    private func sentTypes(_ link: FakeLink) -> [String] {
        link.sent.compactMap { $0["type"]?.stringValue }.filter { $0 == "screen_reply" || $0 == "screen_input" }
    }

    func testNoMenuNoDialogMeansNoShownID() async throws {
        let (_, _, _, n) = try await operableScreen()
        XCTAssertNil(n.menu)
        XCTAssertNil(n.dialog)
        XCTAssertNil(n.shownID)
        XCTAssertFalse(n.dismissDisabled)
    }

    func testMenuShowsAndTakesShownID() async throws {
        let (_, _, link, n) = try await operableScreen()
        link.emit(.message(scSignal(menuJSON())))
        try await waitFor { n.menu != nil }
        XCTAssertEqual(n.menu?.items.count, 2)
        XCTAssertEqual(n.menu?.title, "pick")
        XCTAssertNotNil(n.shownID)
    }

    func testEmptyMenuTitleBecomesDefault() async throws {
        let (_, _, link, n) = try await operableScreen()
        link.emit(.message(scSignal(menuJSON(title: ""))))
        try await waitFor { n.menu != nil }
        XCTAssertEqual(n.menu?.title, "メニュー", "題が空なら「メニュー」")
    }

    func testChooseWithCurrentShownIDSendsChoice() async throws {
        let (_, _, link, n) = try await operableScreen()
        link.emit(.message(scSignal(menuJSON())))
        try await waitFor { n.menu != nil }
        let shown = try XCTUnwrap(n.shownID)
        let item = try XCTUnwrap(n.menu?.items.last)
        n.choose(item, shown: shown)
        XCTAssertFalse(sentTypes(link).isEmpty, "今の問いへの答えは送る")
    }

    func testChooseWithStaleShownIDSendsNothing() async throws {
        let (_, _, link, n) = try await operableScreen()
        link.emit(.message(scSignal(menuJSON())))
        try await waitFor { n.menu != nil }
        let item = try XCTUnwrap(n.menu?.items.last)
        let before = sentTypes(link).count
        n.choose(item, shown: (n.shownID ?? 0) &+ 1000)
        XCTAssertEqual(sentTypes(link).count, before, "前の問いへの押しは、新しい問いへ送らない")
    }

    func testConfirmAndCancelWithStaleIDSendNothing() async throws {
        let (_, _, link, n) = try await operableScreen()
        link.emit(.message(scSignal(dialogJSON())))
        try await waitFor { n.dialog != nil }
        let before = sentTypes(link).count
        n.confirm(text: nil, shown: (n.shownID ?? 0) &+ 1000)
        n.cancel(shown: (n.shownID ?? 0) &+ 1000)
        XCTAssertEqual(sentTypes(link).count, before)
    }

    func testCancelOnDialogSendsCancel() async throws {
        let (_, _, link, n) = try await operableScreen()
        link.emit(.message(scSignal(dialogJSON())))
        try await waitFor { n.dialog != nil }
        let shown = try XCTUnwrap(n.shownID)
        let before = sentTypes(link).count
        n.cancel(shown: shown)
        XCTAssertGreaterThan(sentTypes(link).count, before, "今の問いの取り消しは送る")
    }

    func testDismissDisabledForDialogWithNoButtons() async throws {
        let (_, _, link, n) = try await operableScreen()
        let json = dialogJSON().replacingOccurrences(of: "\"no_buttons\":false", with: "\"no_buttons\":true")
        link.emit(.message(scSignal(json)))
        try await waitFor { n.dialog != nil }
        XCTAssertTrue(n.dismissDisabled, "ボタンが無いダイアログは払って閉じられない")
    }

    func testSheetClosedWithoutShownIDSendsNothing() async throws {
        let (_, _, link, n) = try await operableScreen()
        let before = sentTypes(link).count
        n.sheetClosed()
        XCTAssertEqual(sentTypes(link).count, before, "問いが無い時に閉じても、何も送らない")
    }

    func testSourceLabelNamesThePC() async throws {
        let (_, _, _, n) = try await operableScreen()
        XCTAssertEqual(n.sourceLabel, "PC a の ikesu からの表示", "PC の名前を使う")
    }

    func testSheetClosedWithDialogSendsCancel() async throws {
        let (_, _, link, n) = try await operableScreen()
        link.emit(.message(scSignal(dialogJSON())))
        try await waitFor { n.dialog != nil }
        let before = sentTypes(link).count
        n.sheetClosed()
        XCTAssertGreaterThan(sentTypes(link).count, before, "問いが出ている時にシートを閉じたら、取り消す")
    }

    func testDismissDisabledForContinueOnlyDialog() async throws {
        let (_, _, link, n) = try await operableScreen()
        let json = dialogJSON().replacingOccurrences(of: "\"continue_only\":false", with: "\"continue_only\":true")
        link.emit(.message(scSignal(json)))
        try await waitFor { n.dialog != nil }
        XCTAssertTrue(n.dismissDisabled, "続けるだけのダイアログは払って閉じられない")
    }

}

/// 画面の出る状態（ScreenFlowTests と同じ手順）。開いた画面の番号は 5
@MainActor final class ScreenTerminalStub: TerminalRendering {
    private(set) var fed: [Data] = []
    func feed(_ data: Data) { fed.append(data) }
    var hasWaitingOutput = false
    var outputOverflowed = false
    var cellPixels = (width: 24, height: 48)
    func reset() {}
    func snapshot() -> TerminalScreenData { TerminalScreenData.fromText("", cols: 80, rows: 24) }
    var fontSize: Double = 12
    var cellSize: (width: Double, height: Double) { (8, 16) }
    var cursorKeysApplicationMode = false
    var onReply: ((Data) -> Void)?
    var onSize: ((Int, Int) -> Void)?
    var onCellSize: ((Int, Int) -> Void)?
    var onDisplayable: ((Bool) -> Void)?
}

@MainActor func openedScreen() async throws -> (AppModel, World, FakeLink) {
    let (app, w) = startedApp()
    let t = ScreenTerminalStub()
    app.attachTerminal(t)
    t.onSize?(80, 24)
    let link = try await addOperable(app, w, machineOf("a"))
    try await waitFor { link.sent.contains { $0["type"]?.stringValue == "screen_open" } }
    link.emit(.message(jmsg("screen_opened", ["screen": .int(5)])))
    try await waitFor { app.screen.screenId == 5 }
    return (app, w, link)
}

private func uiSignal(_ json: String) -> JSONValue {
    let b = Data([0x1B]) + Data("]7767;ikesu-ui;".utf8) + Data(Data(json.utf8).base64EncodedString().utf8) + Data([0x07])
    return jmsg("screen_data", ["screen": .int(5), "data": .string(b.base64EncodedString())])
}
