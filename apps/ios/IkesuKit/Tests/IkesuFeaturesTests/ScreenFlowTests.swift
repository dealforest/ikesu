import XCTest
import IkesuProtocol
import IkesuCore
import IkesuLink
@testable import IkesuFeatures

// 画面・ファイル・メディアの流れ（設計 7.6 の E14〜E17・E22〜E24・E27、片付けの表、帯の消し方）の試験。
// 道具は、このファイルの中の private（Fakes.swift・AppModelTests.swift の startedApp・addOperable・addHandshaken・waitFor は共用）。

/// 端末の偽物。送られた画面のバイト・作り直し（reset）の回数を残す
@MainActor private final class ScTerminal: TerminalRendering {
    private(set) var fed: [Data] = []
    private(set) var resets = 0
    func feed(_ data: Data) { fed.append(data) }
    var hasWaitingOutput = false
    var outputOverflowed = false
    var gridSize = (cols: 80, rows: 24)
    func reset() { resets += 1 }
    func snapshot() -> TerminalScreenData { TerminalScreenData.fromText("", cols: 80, rows: 24) }
    var fontSize: Double = 12
    var cellSize: (width: Double, height: Double) { (8, 16) }
    var cursorKeysApplicationMode = false
    var onReply: ((Data) -> Void)?
    var onSize: ((Int, Int) -> Void)?
    var onCellSize: ((Int, Int) -> Void)?
    var onDisplayable: ((Bool) -> Void)?
}

/// 合図（OSC 7767 の ikesu-ui）を、画面のバイトとして作る
private func scSignal(_ json: String) -> Data {
    Data([0x1B]) + Data("]7767;ikesu-ui;".utf8) + Data(Data(json.utf8).base64EncodedString().utf8) + Data([0x07])
}

private func scJSON(_ o: [String: Any]) -> String {
    String(decoding: (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
}

/// 一覧の合図（sel が選んでいる行）
private func scMenu(_ labels: [String], sel: Int) -> String {
    scJSON(["kind": "menu", "title": "pick", "sel": sel, "filterable": false,
            "items": labels.map { ["label": $0, "detail": "", "separator": false, "disabled": false, "status": ""] as [String: Any] }])
}

/// 入力のある・ないダイアログの合図（ここでは、閉じる・決めるボタンだけ）
private func scDialog() -> String {
    scJSON(["kind": "dialog", "title": "t", "detail": "d", "lines": [], "confirm": "ok", "cancel": "no",
            "no_buttons": false, "continue_only": false])
}

/// screen_data（画面の番号 n のバイト）
private func scData(_ n: Int64, _ bytes: Data) -> JSONValue {
    jmsg("screen_data", ["screen": .int(n), "data": .string(bytes.base64EncodedString())])
}

private func scSent(_ link: FakeLink, _ type: String) -> [JSONValue] {
    link.sent.filter { $0["type"]?.stringValue == type }
}

/// 送り直し・つなぎ直しの試験の道具（AnswerFlowTests の同名の物と同じ中身。ファイルの外からは見えないので、ここにも置く）
@MainActor private func scAdvanceUntil(_ w: World, _ condition: () -> Bool) async throws {
    for _ in 0..<50 {
        if condition() { return }
        w.clock.advance(by: .seconds(3600))
        await w.clock.settle()
    }
    if !condition() { throw FakeFailure() }
}

@MainActor private func scDrop(_ link: FakeLink, _ app: AppModel, _ id: String = "A", kind: LinkCloseKind = .timeout) async throws {
    link.finish(LinkClose(kind: kind))
    try await waitFor { app.connections.sources[id]?.auth == .disconnected }
}

@MainActor private func scReconnect(_ app: AppModel, _ w: World, _ id: String = "A") async throws -> FakeLink {
    let before = w.links.made.count
    try await scAdvanceUntil(w) { w.links.made.count > before }
    let link = w.links.made[before]
    link.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
    try await waitFor { app.connections.sources[id]?.auth == .headingsOnly || app.connections.sources[id]?.auth == .awaitingOperateOK }
    return link
}

@MainActor private func scOperateOK(_ app: AppModel, _ link: FakeLink, _ id: String = "A") async throws {
    try await waitFor { scSent(link, "operate").count >= 1 }
    link.emit(.message(jmsg("operate_ok")))
    try await waitFor { app.connections.sources[id]?.auth == .operable }
}

/// A を操作できて、端末の大きさが分かっている状態（画面はまだ開いていない = 開く応答待ち）。screen_open は1通出ている
@MainActor private func scOpening() async throws -> (AppModel, World, FakeLink, ScTerminal) {
    let (app, w) = startedApp()
    let t = ScTerminal()
    app.attachTerminal(t)
    t.onSize?(80, 24)
    let link = try await addOperable(app, w, machineOf("A"))
    try await waitFor { scSent(link, "screen_open").count == 1 }
    return (app, w, link, t)
}

/// 開く応答待ちの後に、画面が開いた（番号 5）
@MainActor private func scOpenedApp() async throws -> (AppModel, World, FakeLink, ScTerminal) {
    let (app, w, link, t) = try await scOpening()
    link.emit(.message(jmsg("screen_opened", ["screen": .int(5)])))
    try await waitFor { app.screen.screenId == 5 }
    return (app, w, link, t)
}

final class ScreenFlowTests: XCTestCase {
    // MARK: S1 E14・E15（開く応答待ちの失敗）

    /// 応答待ちの失敗: 帯（PC の文・画面を開く・全文）、開き直す印、自動では開かない。reopen() で1つ
    @MainActor func testS1_E14_openingErrorBannerManualReopenOnceNotAuto() async throws {
        let (app, w, link, t) = try await scOpening()
        XCTAssertTrue(app.screen.isOpening(source: "A"))
        link.emit(.message(jmsg("error", ["message": .string("boom")])))
        try await waitFor { app.ui.banner != nil }
        XCTAssertEqual(app.ui.banner?.text, "PC 側: boom")
        XCTAssertEqual(app.ui.banner?.kind, .screenOpen)
        XCTAssertEqual(app.ui.banner?.source, "A")
        XCTAssertTrue(app.screen.manualReopenRequired)
        XCTAssertFalse(app.screen.isOpening(source: "A"))
        await w.clock.settle()
        XCTAssertEqual(scSent(link, "screen_open").count, 1, "自動では開かない")
        app.setMachineListShown(true)
        app.setMachineListShown(false)
        app.openSettings()
        app.closeSettings()
        t.onDisplayable?(false)
        t.onDisplayable?(true)
        t.onSize?(100, 30)   // 表示できる大きさへ戻ると、端末は大きさを知らせ直す
        app.dismissBanner()
        await w.clock.settle()
        XCTAssertEqual(scSent(link, "screen_open").count, 1, "シートの開け閉め・大きさの変化・帯を消すこと、では開かない")
        XCTAssertTrue(app.screen.manualReopenRequired)
        app.screen.reopen()
        XCTAssertEqual(scSent(link, "screen_open").count, 2, "開き直すと1つ出る")
        XCTAssertFalse(app.screen.manualReopenRequired)
        withExtendedLifetime(t) {}
    }

    /// 応答待ちでない（画面が開いた後）の permission denied 以外の error は、そのほかの帯。開き直しの印は変わらない
    @MainActor func testS1_E15a_notOpeningErrorIsOtherBannerKeepsManualFlag() async throws {
        let (app, _, link, t) = try await scOpenedApp()
        link.emit(.message(jmsg("error", ["message": .string("boom")])))
        try await waitFor { app.ui.banner != nil }
        XCTAssertEqual(app.ui.banner?.kind, .other)
        XCTAssertEqual(app.ui.banner?.text, "PC 側: boom")
        XCTAssertFalse(app.screen.manualReopenRequired)
        withExtendedLifetime(t) {}
    }

    /// 印つきの応答待ち（PC を替えて、捨てる印が付いた）の失敗は、帯を出さない
    @MainActor func testS1_E14_discardedOpeningErrorShowsNothing() async throws {
        let (app, w, link, t) = try await scOpening()
        try app.addMachine(machineOf("B"))
        app.selectMachine(id: "B")
        link.emit(.message(jmsg("error", ["message": .string("boom")])))
        try await waitFor { app.screen.isOpening(source: "A") == false }
        XCTAssertNil(app.ui.banner)
        XCTAssertFalse(app.screen.manualReopenRequired)
        _ = w
        withExtendedLifetime(t) {}
    }

    /// B の帯が A の入口を消さない。A の開き直しは、B の帯が出ても効く。dismissBanner() で帯が消える
    @MainActor func testS1_E14_otherPCBannerDoesNotHideOpenReentry() async throws {
        let (app, w, linkA, t) = try await scOpening()
        linkA.emit(.message(jmsg("error", ["message": .string("boom")])))
        try await waitFor { app.ui.banner?.kind == .screenOpen }
        let linkB = try await addHandshaken(app, w, machineOf("B"))
        linkB.emit(.message(jmsg("error", ["message": .string("x")])))
        try await waitFor { app.ui.banner?.text == "PC 側: x" }
        XCTAssertEqual(app.ui.banner?.kind, .other)
        XCTAssertEqual(app.ui.banner?.source, "B")
        XCTAssertTrue(app.screen.manualReopenRequired, "A の入口は残る")
        app.screen.reopen()
        XCTAssertEqual(scSent(linkA, "screen_open").count, 2)
        app.dismissBanner()
        XCTAssertNil(app.ui.banner)
        withExtendedLifetime(t) {}
    }

    // MARK: S2 screen_closed

    /// 開いて5秒より後に閉じた → 知らせ、帯は出ず、自動で開き直す（1つ）
    @MainActor func testS2_screenClosedAfterFiveSecondsToastAndReopenOnce() async throws {
        let (app, w, link, t) = try await scOpenedApp()
        w.clock.advance(by: .seconds(6))
        link.emit(.message(jmsg("screen_closed", ["screen": .int(5)])))
        try await waitFor { app.ui.toast == "PC 側で画面が閉じました" }
        XCTAssertNil(app.ui.banner)
        try await waitFor { scSent(link, "screen_open").count == 2 }
        withExtendedLifetime(t) {}
    }

    /// 端末に出し切れない量が溜まった → 帯、画面を閉じ、開き直すまで開かない。開けたら帯が消える
    @MainActor func testS2_outputOverflowShowsBannerUntilReopened() async throws {
        let (app, w, link, t) = try await scOpenedApp()
        t.outputOverflowed = true
        link.emit(.message(jmsg("screen_data", ["screen": .int(5), "data": .string(Data("a".utf8).base64EncodedString())])))
        try await waitFor { app.ui.banner != nil }
        XCTAssertEqual(app.ui.banner?.text, "PC の画面の出力が多すぎるので、画面を閉じました")
        XCTAssertEqual(app.ui.banner?.kind, .screenOpen)
        XCTAssertEqual(scSent(link, "screen_close").count, 1)
        await w.clock.settle()
        XCTAssertEqual(scSent(link, "screen_open").count, 1, "自動では開き直さない")
        XCTAssertEqual(app.ui.banner?.source, "A")
        t.outputOverflowed = false
        app.screen.reopen()
        XCTAssertEqual(scSent(link, "screen_open").count, 2)
        XCTAssertNotNil(app.ui.banner, "開けるまでは残る")
        link.emit(.message(jmsg("screen_opened", ["screen": .int(6)])))
        try await waitFor { app.screen.screenId == 6 }
        XCTAssertNil(app.ui.banner)
    }

    /// 開いて5秒以内に閉じた → 帯（画面を閉じた文）、開く印が立つ。開き直すまで開かない
    @MainActor func testS2_screenClosedWithinFiveSecondsBannerAndNoReopen() async throws {
        let (app, w, link, t) = try await scOpenedApp()
        w.clock.advance(by: .seconds(2))
        link.emit(.message(jmsg("screen_closed", ["screen": .int(5)])))
        try await waitFor { app.ui.banner != nil }
        XCTAssertEqual(app.ui.banner?.text, "PC 側で画面が閉じました")
        XCTAssertEqual(app.ui.banner?.kind, .screenOpen)
        XCTAssertTrue(app.screen.manualReopenRequired)
        await w.clock.settle()
        XCTAssertEqual(scSent(link, "screen_open").count, 1)
        app.screen.reopen()
        XCTAssertEqual(scSent(link, "screen_open").count, 2)
        withExtendedLifetime(t) {}
    }

    /// 上の状態のあと、つなぎ直して認証が通ると、押さなくても1つ開く（E5）
    @MainActor func testS2_closedWithinFiveSecondsThenReauthOpensWithoutPressing() async throws {
        let (app, w, link, t) = try await scOpenedApp()
        w.clock.advance(by: .seconds(2))
        link.emit(.message(jmsg("screen_closed", ["screen": .int(5)])))
        try await waitFor { app.screen.manualReopenRequired }
        try await scDrop(link, app)
        let link2 = try await scReconnect(app, w)
        try await scOperateOK(app, link2)
        try await waitFor { scSent(link2, "screen_open").count == 1 }
        XCTAssertFalse(app.screen.manualReopenRequired)
        withExtendedLifetime(t) {}
    }

    /// 別の PC を選んで戻ると、開く（印は選び替えで下りる）
    @MainActor func testS2_closedWithinFiveSecondsSelectOtherAndBackOpens() async throws {
        let (app, w, link, t) = try await scOpenedApp()
        w.clock.advance(by: .seconds(2))
        link.emit(.message(jmsg("screen_closed", ["screen": .int(5)])))
        try await waitFor { app.screen.manualReopenRequired }
        try app.addMachine(machineOf("B"))
        app.selectMachine(id: "B")
        app.selectMachine(id: "A")
        try await waitFor { scSent(link, "screen_open").count == 2 }
        await w.clock.settle()
        XCTAssertEqual(scSent(link, "screen_open").count, 2, "開き直すのは1回だけ")
        XCTAssertFalse(app.screen.manualReopenRequired)
        withExtendedLifetime(t) {}
    }

    // MARK: S3 「ファイルを送れませんでした」の帯

    /// 開く応答待ちで預かったファイルが、開いた時に送れなかった → 帯の全文・種類 .fileSend・知らせは出ない
    @MainActor func testS3_heldFileFailsOnOpenBannerExact() async throws {
        let (app, _, link, t) = try await scOpening()
        let target = try XCTUnwrap(app.screen.currentTarget())
        XCTAssertTrue(app.screen.sendFile(name: "a.txt", data: Data("x".utf8), target: target))
        link.setAccepts(false)
        link.emit(.message(jmsg("screen_opened", ["screen": .int(5)])))
        try await waitFor { app.ui.banner != nil }
        XCTAssertEqual(app.ui.banner?.text, "ファイルを送れませんでした")
        XCTAssertEqual(app.ui.banner?.kind, .fileSend)
        XCTAssertNil(app.ui.toast)
        withExtendedLifetime(t) {}
    }

    /// ダイアログが前にある時: 預かったファイルは送らず、帯がその文。時間が経っても、合図で閉じても帯は残り、dismissBanner() で消える
    @MainActor func testS3_heldFileWithDialogInFrontBannerStaysUntilDismissed() async throws {
        let (app, w, link, t) = try await scOpening()
        let target = try XCTUnwrap(app.screen.currentTarget())
        XCTAssertTrue(app.screen.sendFile(name: "a.txt", data: Data("x".utf8), target: target))
        link.emit(.message(scData(5, scSignal(scDialog()))))   // 開く前に届いた合図（応答より先）
        link.emit(.message(jmsg("screen_opened", ["screen": .int(5)])))
        try await waitFor { app.ui.banner?.kind == .fileSend }
        XCTAssertEqual(app.ui.banner?.text, "ファイルを送れませんでした")
        XCTAssertEqual(scSent(link, "screen_file").count, 0, "ダイアログが前にある間は、ファイルを送らない")
        w.clock.advance(by: .seconds(4))
        await w.clock.settle()
        XCTAssertEqual(app.ui.banner?.kind, .fileSend, "時間では消えない")
        app.screen.cancelDialog()
        link.emit(.message(scData(5, scSignal(scJSON(["kind": "none"])))))
        await w.clock.settle()
        XCTAssertEqual(app.ui.banner?.kind, .fileSend, "合図が空になっても消えない")
        app.dismissBanner()
        XCTAssertNil(app.ui.banner)
        withExtendedLifetime(t) {}
    }

    /// 「画面を開く」の帯の後でも、預かったファイルが送れなければ、終わった時の帯はファイルの文
    @MainActor func testS3_fileBannerReplacesOpenBannerWhenHeldFileFails() async throws {
        let (app, _, link, t) = try await scOpening()
        link.emit(.message(jmsg("error", ["message": .string("boom")])))
        try await waitFor { app.ui.banner?.kind == .screenOpen }
        app.screen.reopen()
        let target = try XCTUnwrap(app.screen.currentTarget())
        XCTAssertTrue(app.screen.sendFile(name: "a.txt", data: Data("x".utf8), target: target))
        link.setAccepts(false)
        link.emit(.message(jmsg("screen_opened", ["screen": .int(5)])))
        try await waitFor { app.ui.banner?.kind == .fileSend }
        XCTAssertEqual(app.ui.banner?.text, "ファイルを送れませんでした")
        withExtendedLifetime(t) {}
    }

    /// 預かったファイルがある間に PC を替えた → 帯（ファイルを送れませんでした）
    @MainActor func testS3_heldFileDroppedWhenPCChangesBanner() async throws {
        let (app, w, link, t) = try await scOpening()
        let target = try XCTUnwrap(app.screen.currentTarget())
        XCTAssertTrue(app.screen.sendFile(name: "a.txt", data: Data("x".utf8), target: target))
        try app.addMachine(machineOf("B"))
        app.selectMachine(id: "B")
        XCTAssertEqual(app.ui.banner?.text, "ファイルを送れませんでした")
        XCTAssertEqual(app.ui.banner?.kind, .fileSend)
        _ = (w, link)
        withExtendedLifetime(t) {}
    }

    /// E14 が後から来たら、終わった時の帯は「PC 側: <message>」（画面を開く）
    @MainActor func testS3_openErrorAfterHeldFileLeavesOpenBanner() async throws {
        let (app, _, link, t) = try await scOpening()
        let target = try XCTUnwrap(app.screen.currentTarget())
        XCTAssertTrue(app.screen.sendFile(name: "a.txt", data: Data("x".utf8), target: target))
        link.emit(.message(jmsg("error", ["message": .string("boom")])))
        try await waitFor { app.ui.banner?.kind == .screenOpen }
        XCTAssertEqual(app.ui.banner?.text, "PC 側: boom")
        withExtendedLifetime(t) {}
    }

    /// 預かったファイルがある PC を消した → 帯（ファイルを送れませんでした）
    @MainActor func testS3_heldFileDroppedWhenPCRemovedBanner() async throws {
        let (app, w, link, t) = try await scOpening()
        try app.addMachine(machineOf("B"))
        let target = try XCTUnwrap(app.screen.currentTarget())
        XCTAssertTrue(app.screen.sendFile(name: "a.txt", data: Data("x".utf8), target: target))
        try app.removeMachine(id: "A")
        XCTAssertEqual(app.ui.banner?.text, "ファイルを送れませんでした")
        _ = (w, link)
        withExtendedLifetime(t) {}
    }

    /// 送れた時には、ファイルの帯は消えない（開いた時に、列に積めた）
    @MainActor func testS3_fileBannerStaysWhenHeldFileSent() async throws {
        let (app, _, link, t) = try await scOpening()
        app.showBanner("ファイルを送れませんでした", source: nil, kind: .fileSend)
        let target = try XCTUnwrap(app.screen.currentTarget())
        XCTAssertTrue(app.screen.sendFile(name: "a.txt", data: Data("x".utf8), target: target))
        link.emit(.message(jmsg("screen_opened", ["screen": .int(5)])))
        try await waitFor { app.screen.unconfirmedFiles == 1 }
        XCTAssertEqual(app.ui.banner?.text, "ファイルを送れませんでした", "帯は残っている")
        XCTAssertEqual(app.ui.banner?.kind, .fileSend)
        withExtendedLifetime(t) {}
    }

    // MARK: S4 進めている最中の時間切れ（3秒）

    /// 一覧で Enter を送った後、3秒の間は送らず、3秒で閉じる・開くが1通ずつ。知らせの全文
    @MainActor func testS4_menuEnterProgressTimeoutClosesAndOpensOnceEach() async throws {
        let (app, w, link, t) = try await scOpenedApp()
        link.emit(.message(scData(5, scSignal(scMenu(["a", "b", "c"], sel: 0)))))
        try await waitFor { app.screen.menu != nil }
        let menu = try XCTUnwrap(app.screen.menu)
        app.screen.chooseMenu(item: menu.items[1])
        let n1 = link.sent.count
        XCTAssertTrue(app.screen.progressing)
        w.clock.advance(by: .milliseconds(2900))
        await w.clock.settle()
        XCTAssertEqual(link.sent.count, n1, "3秒の間は送らない")
        w.clock.advance(by: .milliseconds(200))
        try await waitFor { app.ui.toast == "PC の返事が無いので、画面を開き直します。映っている所を確かめてください" }
        XCTAssertEqual(link.sent.suffix(2).compactMap { $0["type"]?.stringValue }, ["screen_close", "screen_open"])
        XCTAssertEqual(scSent(link, "screen_close").count, 1)
        XCTAssertEqual(scSent(link, "screen_open").count, 2)
        withExtendedLifetime(t) {}
    }

    /// 進めている最中に PC が `stale beat` を返しても、進めている最中のまま: E15 の帯が出て、3秒の間は入力もファイルも送らず、
    /// 3秒で閉じる・開くが1通ずつ、知らせの全文。返すのは、送った種類
    @MainActor private func scStaleBeatWhileProgressing(_ app: AppModel, _ w: World, _ link: FakeLink) async throws -> [String] {
        XCTAssertTrue(app.screen.progressing)
        let before = link.sent.count
        link.emit(.message(jmsg("error", ["message": .string("stale beat")])))
        try await waitFor { app.ui.banner != nil }
        XCTAssertEqual(app.ui.banner?.text, "PC 側: stale beat")
        XCTAssertEqual(app.ui.banner?.kind, .other)
        XCTAssertTrue(app.screen.progressing, "失敗の知らせでは、進めている最中を終えない")
        XCTAssertFalse(app.screen.manualReopenRequired)
        w.clock.advance(by: .milliseconds(2900))
        await w.clock.settle()
        XCTAssertEqual(app.screen.input(Data("x".utf8)), .held)
        let target = try XCTUnwrap(app.screen.currentTarget())
        XCTAssertFalse(app.screen.sendFile(name: "a.txt", data: Data("x".utf8), target: target))
        XCTAssertEqual(link.sent.count, before, "3秒の間は送らない")
        XCTAssertNil(app.ui.toast)
        w.clock.advance(by: .milliseconds(200))
        try await waitFor { app.ui.toast != nil }
        XCTAssertFalse(app.screen.progressing)
        return link.sent.dropFirst(before).compactMap { $0["type"]?.stringValue }
    }

    @MainActor func testS4_staleBeatAfterMenuEnterKeepsProgressingUntilTimeout() async throws {
        let (app, w, link, t) = try await scOpenedApp()
        link.emit(.message(scData(5, scSignal(scMenu(["a", "b", "c"], sel: 0)))))
        try await waitFor { app.screen.menu != nil }
        app.screen.chooseMenu(item: try XCTUnwrap(app.screen.menu).items[1])
        let sent = try await scStaleBeatWhileProgressing(app, w, link)
        XCTAssertEqual(sent, ["screen_close", "screen_open"])
        XCTAssertEqual(app.ui.toast, "PC の返事が無いので、画面を開き直します。映っている所を確かめてください")
        withExtendedLifetime(t) {}
    }

    @MainActor func testS4_staleBeatAfterMenuEscKeepsProgressingUntilTimeout() async throws {
        let (app, w, link, t) = try await scOpenedApp()
        link.emit(.message(scData(5, scSignal(scMenu(["a", "b"], sel: 0)))))
        try await waitFor { app.screen.menu != nil }
        app.screen.dismissMenu()
        let sent = try await scStaleBeatWhileProgressing(app, w, link)
        XCTAssertEqual(sent, ["screen_close", "screen_open"])
        XCTAssertEqual(app.ui.toast, "PC の返事が無いので、画面を開き直します。映っている所を確かめてください")
        withExtendedLifetime(t) {}
    }

    @MainActor func testS4_staleBeatAfterDialogAnswerKeepsProgressingUntilTimeout() async throws {
        let (app, w, link, t) = try await scOpenedApp()
        link.emit(.message(scData(5, scSignal(scDialog()))))
        try await waitFor { app.screen.dialog != nil }
        app.screen.confirmDialog(text: nil)
        let sent = try await scStaleBeatWhileProgressing(app, w, link)
        XCTAssertEqual(sent, ["screen_close", "screen_open"])
        XCTAssertEqual(app.ui.toast, "PC の返事が無いので、画面を開き直します。映っている所を確かめてください")
        withExtendedLifetime(t) {}
    }

    /// 一覧を Esc で閉じようとした後の時間切れ（同じ決まり）
    @MainActor func testS4_menuEscProgressTimeoutSameRules() async throws {
        let (app, w, link, t) = try await scOpenedApp()
        link.emit(.message(scData(5, scSignal(scMenu(["a", "b"], sel: 0)))))
        try await waitFor { app.screen.menu != nil }
        app.screen.dismissMenu()
        let n1 = link.sent.count
        w.clock.advance(by: .milliseconds(2900))
        await w.clock.settle()
        XCTAssertEqual(link.sent.count, n1)
        w.clock.advance(by: .milliseconds(200))
        try await waitFor { app.ui.toast == "PC の返事が無いので、画面を開き直します。映っている所を確かめてください" }
        XCTAssertEqual(scSent(link, "screen_close").count, 1)
        XCTAssertEqual(scSent(link, "screen_open").count, 2)
        withExtendedLifetime(t) {}
    }

    /// ダイアログの決める・閉じるの後の時間切れ（同じ決まり）
    @MainActor func testS4_dialogConfirmProgressTimeoutSameRules() async throws {
        let (app, w, link, t) = try await scOpenedApp()
        link.emit(.message(scData(5, scSignal(scDialog()))))
        try await waitFor { app.screen.dialog != nil }
        app.screen.confirmDialog(text: nil)
        let n1 = link.sent.count
        w.clock.advance(by: .milliseconds(2900))
        await w.clock.settle()
        XCTAssertEqual(link.sent.count, n1)
        w.clock.advance(by: .milliseconds(200))
        try await waitFor { app.ui.toast == "PC の返事が無いので、画面を開き直します。映っている所を確かめてください" }
        XCTAssertEqual(scSent(link, "screen_open").count, 2)
        withExtendedLifetime(t) {}
    }

    // MARK: S5 保存の知らせが届く前に切れた・前面へ戻った

    /// 保存の知らせを待つファイルがあるまま切れる → 知らせが1回
    @MainActor func testS5_disconnectWithUnconfirmedFileToastOnce() async throws {
        let (app, _, link, t) = try await scOpenedApp()
        let target = try XCTUnwrap(app.screen.currentTarget())
        XCTAssertTrue(app.screen.sendFile(name: "a.txt", data: Data("x".utf8), target: target))
        XCTAssertEqual(app.screen.unconfirmedFiles, 1)
        try await scDrop(link, app)
        try await waitFor { app.ui.toast == "ファイルを PC に保存できたか分かりません。PC で確かめてください" }
        XCTAssertEqual(app.screen.unconfirmedFiles, 0)
        withExtendedLifetime(t) {}
    }

    /// 裏へ回っている間に出た知らせは、前面へ戻るまで出ない。前面へ戻ると1回。もう一度往復しても出ない
    @MainActor func testS5_backgroundInactiveActiveShowsOnceNotAgain() async throws {
        let (app, _, _, t) = try await scOpenedApp()
        let target = try XCTUnwrap(app.screen.currentTarget())
        XCTAssertTrue(app.screen.sendFile(name: "a.txt", data: Data("x".utf8), target: target))
        await app.scenePhaseChanged(.background)
        XCTAssertNil(app.ui.toast, "裏では出さない")
        await app.scenePhaseChanged(.inactive)
        XCTAssertNil(app.ui.toast, "戻る途中でも、まだ出さない")
        await app.scenePhaseChanged(.active)
        XCTAssertEqual(app.ui.toast, "ファイルを PC に保存できたか分かりません。PC で確かめてください")
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.inactive)
        await app.scenePhaseChanged(.active)
        XCTAssertNil(app.ui.toast, "もう一度往復しても出ない")
        withExtendedLifetime(t) {}
    }

    /// 戻る途中（.inactive）の間の新しい知らせは、前面へ戻った時に、先の知らせの後に並ぶ
    @MainActor func testS5_newToastDuringInactiveJoinsOnActive() async throws {
        let (app, _, _, t) = try await scOpenedApp()
        let target = try XCTUnwrap(app.screen.currentTarget())
        XCTAssertTrue(app.screen.sendFile(name: "a.txt", data: Data("x".utf8), target: target))
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.inactive)
        app.showToast("x")
        XCTAssertNil(app.ui.toast)
        await app.scenePhaseChanged(.active)
        XCTAssertEqual(app.ui.toast, "ファイルを PC に保存できたか分かりません。PC で確かめてください\nx")
        withExtendedLifetime(t) {}
    }

    // MARK: S6 保存の知らせを待つファイルがある時（返事の対応が分からない）

    /// stale beat: 知らせは2行（PC の文 → 保存の文）。帯は変わらず、待っている数は 0
    @MainActor func testS6_staleBeatWithPendingFileTwoLinesBannerUntouched() async throws {
        let (app, _, link, t) = try await scOpenedApp()
        app.showBanner("残す帯", source: "A", kind: .other)
        let target = try XCTUnwrap(app.screen.currentTarget())
        XCTAssertTrue(app.screen.sendFile(name: "a.txt", data: Data("x".utf8), target: target))
        link.emit(.message(jmsg("error", ["message": .string("stale beat")])))
        try await waitFor { app.ui.toast != nil }
        XCTAssertEqual(app.ui.toast, "PC 側: stale beat\nファイルを PC に保存できたか分かりません。PC で確かめてください")
        XCTAssertEqual(app.ui.banner?.text, "残す帯")
        XCTAssertEqual(app.screen.unconfirmedFiles, 0)
        XCTAssertNil(app.screen.fileProgress)
        XCTAssertNotNil(app.screen.screenId)
        withExtendedLifetime(t) {}
    }

    /// permission denied: 同じ2行、帯は変わらない
    @MainActor func testS6_permissionDeniedWithPendingFileTwoLines() async throws {
        let (app, _, link, t) = try await scOpenedApp()
        app.showBanner("残す帯", source: "A", kind: .other)
        let target = try XCTUnwrap(app.screen.currentTarget())
        XCTAssertTrue(app.screen.sendFile(name: "a.txt", data: Data("x".utf8), target: target))
        link.emit(.message(jmsg("error", ["message": .string("permission denied")])))
        try await waitFor { app.ui.toast != nil }
        XCTAssertEqual(app.ui.toast, "PC 側: permission denied\nファイルを PC に保存できたか分かりません。PC で確かめてください")
        XCTAssertEqual(app.ui.banner?.text, "残す帯")
        withExtendedLifetime(t) {}
    }

    /// E14b（保存の失敗）で、待っている数が1つ減る（知らせは「PC 側: …」）
    @MainActor func testS6_E14b_saveFailureDecrementsWaitingCount() async throws {
        let (app, _, link, t) = try await scOpenedApp()
        let target = try XCTUnwrap(app.screen.currentTarget())
        XCTAssertTrue(app.screen.sendFile(name: "a.txt", data: Data("x".utf8), target: target))
        XCTAssertEqual(app.screen.unconfirmedFiles, 1)
        link.emit(.message(jmsg("error", ["message": .string("保存できませんでした: disk full")])))
        try await waitFor { app.ui.toast == "PC 側: 保存できませんでした: disk full" }
        XCTAssertEqual(app.screen.unconfirmedFiles, 0)
        XCTAssertNotNil(app.screen.screenId, "画面は閉じない")
        withExtendedLifetime(t) {}
    }

    // MARK: S7 メディア・画面のバイト

    /// 取得: media_meta〜media_end で、取得の状態が終わり（done）。中身の sha256 が合う
    @MainActor func testS7_E16_mediaMetaChunkEndReachesDone() async throws {
        let (app, _, link) = try await scAddOperableAForMedia()
        XCTAssertTrue(app.media.open(source: "A", locator: .path("/tmp/x.png"), kind: .image, name: "x.png", decisionId: nil))
        let rid = try XCTUnwrap(scSent(link, "media_fetch").first?["request_id"]?.stringValue)
        link.emit(.message(jmsg("media_meta", ["request_id": .string(rid), "kind": .string("image"), "size": .int(3), "name": .string("x.png"), "mime": .string("image/png")])))
        try await waitFor { if case .fetching(_, 0, 3) = app.media.state { return true } else { return false } }
        link.emit(.message(jmsg("media_chunk", ["request_id": .string(rid), "index": .int(0), "data": .string("YWJj")])))
        link.emit(.message(jmsg("media_end", ["request_id": .string(rid), "sha256": .string("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")])))
        try await waitFor { if case .done = app.media.state { return true } else { return false } }
        guard case .done(_, _, let name, _, let kind) = app.media.state else { return XCTFail("done ではない") }
        XCTAssertEqual(name, "x.png")
        XCTAssertEqual(kind, .image)
    }

    /// 画面の番号が開いてから届いた screen_data は、端末に中身のバイトそのままで feed される
    @MainActor func testS7_E17_screenDataFedByteForByte() async throws {
        let (app, _, link, t) = try await scOpenedApp()
        let bytes = Data("hello".utf8)
        link.emit(.message(scData(5, bytes)))
        try await waitFor { !t.fed.isEmpty }
        XCTAssertEqual(t.fed, [bytes])
        withExtendedLifetime((app, t)) {}
    }

    // MARK: S8 片付けの表（①②③ の列）

    /// ②（B の operate_expired）: A の下書き・画面（reset 0 回）・取得中のメディアは残り、B の下書きだけが消える。偽の片付けは B で1回
    @MainActor func testS8_sweepMachineBDropsOnlyBDraft() async throws {
        let (app, w, linkA, linkB, t, sweeper) = try await scTwoPCs()
        let resets = t.resets
        linkB.emit(.message(jmsg("operate_expired")))
        try await waitFor { app.connections.sources["B"]?.auth == .headingsOnly }
        XCTAssertEqual(app.answers.draft(for: "A~d1").text, "A の下書き")
        XCTAssertEqual(app.answers.draft(for: "B~d2").text, "")
        XCTAssertEqual(t.resets, resets)
        XCTAssertNotNil(app.screen.screenId)
        XCTAssertEqual(scMediaOriginSource(app), "A")
        XCTAssertEqual(sweeper.scopes, [.machine(source: "B", reason: .operateExpired)])
        _ = (w, linkA)
    }

    /// ②（A の operate_expired）: A の分は全部消え、画面の reset はちょうど1回。B の下書きは残り、送信待ちも残る。偽の片付けは A で1回
    @MainActor func testS8_sweepMachineADropsAllOfAResetOnceBKept() async throws {
        let (app, w, linkA, linkB, t, sweeper) = try await scTwoPCs()
        _ = try XCTUnwrap(scSubmit(app, "B~d2"))
        _ = try XCTUnwrap(scSubmit(app, "A~d1"))
        try await waitFor { scSent(linkB, "answer").count == 1 && scSent(linkA, "answer").count == 1 }
        let resets = t.resets
        linkA.emit(.message(jmsg("operate_expired")))
        try await waitFor { sweeper.scopes.count == 1 }
        XCTAssertEqual(app.answers.draft(for: "A~d1").text, "")
        XCTAssertEqual(t.resets, resets + 1, "reset はちょうど1回")
        XCTAssertEqual(app.answers.draft(for: "B~d2").text, "B の下書き")
        XCTAssertEqual(app.answers.status(for: "A~d1"), .awaitingReconnect, "A の送信待ちは、再接続待ちに変わる")
        XCTAssertEqual(app.answers.status(for: "B~d2"), .sending, "B の送信待ちは残る")
        XCTAssertEqual(app.answers.pendingCount, 2)
        if case .fetching = app.media.state { XCTFail("A の取得は止まる") }
        XCTAssertEqual(sweeper.scopes, [.machine(source: "A", reason: .operateExpired)])
        _ = (w, linkB)
    }

    /// ①（A の通信断）: A の下書きと端末の最後の画面は残り（reset 0 回）、画面の番号・取得中のメディア・合図が消える。偽の片付けは transportLost で1回
    @MainActor func testS8_transportLostKeepsDraftAndLastScreenDropsNumberAndFetch() async throws {
        let (app, w, linkA, linkB, t, sweeper) = try await scTwoPCs()
        let resets = t.resets
        try await scDrop(linkA, app, "A")
        XCTAssertEqual(app.answers.draft(for: "A~d1").text, "A の下書き")
        XCTAssertEqual(t.resets, resets, "端末は作り直さない")
        XCTAssertNil(app.screen.screenId)
        XCTAssertTrue(app.screen.hasLastScreen)
        if case .fetching = app.media.state { XCTFail("取得中のメディアが残っている") }
        XCTAssertEqual(sweeper.scopes, [.transportLost(source: "A")])
        _ = (w, linkB)
    }

    /// ③（裏へ回る）: 全部が消え、reset はちょうど1回、偽の片付けは .all で1回。送信待ちは残る。パネルと設定の表示は変えない
    @MainActor func testS8_backgroundClearsAllResetOnceKeepsPendingAndUI() async throws {
        let (app, _, linkA, linkB, t, sweeper) = try await scTwoPCs()
        app.setDecisionsShown(true)
        app.setMachineListShown(true)
        _ = try XCTUnwrap(scSubmit(app, "B~d2"))
        try await waitFor { scSent(linkB, "answer").count == 1 }
        let resets = t.resets
        await app.scenePhaseChanged(.background)
        XCTAssertEqual(app.answers.draft(for: "A~d1").text, "")
        XCTAssertEqual(app.answers.draft(for: "B~d2").text, "")
        XCTAssertEqual(t.resets, resets + 1)
        XCTAssertEqual(sweeper.scopes, [.all])
        XCTAssertEqual(app.answers.pendingCount, 1, "送信待ちは残る")
        XCTAssertEqual(app.answers.status(for: "B~d2"), .awaitingReconnect, "残るが、再接続待ちに変わる")
        if case .idle = app.media.state {} else { XCTFail("取得は止まる") }
        XCTAssertFalse(app.ui.showMachines, "一覧は閉じる")
        XCTAssertTrue(app.ui.showDecisions, "パネルは開いたまま")
        XCTAssertFalse(app.ui.showSettings)
        _ = (linkA, linkA)
    }

    /// PC を消すと、その PC の送信待ちは 0
    @MainActor func testS8_removingPCClearsItsPending() async throws {
        let (app, _, _, linkB, _, _) = try await scTwoPCs()
        _ = try XCTUnwrap(scSubmit(app, "B~d2"))
        try await waitFor { scSent(linkB, "answer").count == 1 }
        try app.removeMachine(id: "B")
        XCTAssertEqual(app.answers.pendingCount, 0)
    }

    // MARK: S9 取り終える直前に鍵がかかった

    /// 取り終える直前に鍵がかかると、取得の状態は終わり（done）にならない（待ち・作りかけは捨てる）
    @MainActor func testS9_lockBeforeMediaEndNeverDone() async throws {
        let (app, _, link) = try await scAddOperableAForMedia()
        XCTAssertTrue(app.media.open(source: "A", locator: .path("/tmp/x.png"), kind: .image, name: "x.png", decisionId: nil))
        let rid = try XCTUnwrap(scSent(link, "media_fetch").first?["request_id"]?.stringValue)
        link.emit(.message(jmsg("media_meta", ["request_id": .string(rid), "kind": .string("image"), "size": .int(3), "name": .string("x.png"), "mime": .string("image/png")])))
        link.emit(.message(jmsg("media_chunk", ["request_id": .string(rid), "index": .int(0), "data": .string("YWJj")])))
        try await waitFor { if case .fetching(_, 3, 3) = app.media.state { return true } else { return false } }
        link.emit(.message(jmsg("operate_expired")))
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        link.emit(.message(jmsg("media_end", ["request_id": .string(rid), "sha256": .string("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")])))
        await scSettle()
        XCTAssertEqual(app.media.state, .idle, "終わりの状態（done）にならない")
    }

    // MARK: S10 今見ている PC の替わり（媒体の取得の停止）

    /// 端末の長押しから始めた取得 → PC の切り替えで media_cancel が1通
    @MainActor func testS10_terminalFetchCancelledOnceWhenPCSwitched() async throws {
        let (app, w, link) = try await scAddOperableAForMedia()
        try app.addMachine(machineOf("B"))
        XCTAssertTrue(app.media.open(source: "A", locator: .path("/tmp/x.png"), kind: .image, name: "x.png", decisionId: nil))
        app.selectMachine(id: "B")
        XCTAssertEqual(scSent(link, "media_cancel").count, 1)
        XCTAssertEqual(app.media.state, .idle)
        _ = w
    }

    /// 詳細から始めた取得 → PC を替えても止めない（0通で続き、取得元は A のまま）
    @MainActor func testS10_detailFetchContinuesWhenPCSwitched() async throws {
        let (app, _, link) = try await scAddOperableAForMedia()
        try app.addMachine(machineOf("B"))
        XCTAssertTrue(app.media.open(source: "A", locator: .decision(remoteId: "d1", key: "k"), kind: .image, name: "x", decisionId: "A~d1"))
        app.selectMachine(id: "B")
        XCTAssertEqual(scSent(link, "media_cancel").count, 0)
        guard case .fetching(let origin, _, _) = app.media.state else { return XCTFail("取得は続いているはず") }
        XCTAssertEqual(origin.source, "A")
        XCTAssertTrue(app.media.isCurrent(origin))
    }

    /// 同じ PC を選び直す → 何も出ない
    @MainActor func testS10_reselectingSamePCSendsNothing() async throws {
        let (app, _, link) = try await scAddOperableAForMedia()
        XCTAssertTrue(app.media.open(source: "A", locator: .path("/tmp/x.png"), kind: .image, name: "x.png", decisionId: nil))
        app.selectMachine(id: "A")
        XCTAssertEqual(scSent(link, "media_cancel").count, 0)
        if case .fetching = app.media.state {} else { XCTFail("取得は続いているはず") }
    }

    /// 今見ている PC を消して選び直された時も、端末から始めた取得の media_cancel は1通
    @MainActor func testS10_removingCurrentPCCancelsTerminalFetchOnce() async throws {
        let (app, _, link) = try await scAddOperableAForMedia()
        try app.addMachine(machineOf("B"))
        XCTAssertTrue(app.media.open(source: "A", locator: .path("/tmp/x.png"), kind: .image, name: "x.png", decisionId: nil))
        try app.removeMachine(id: "A")
        XCTAssertEqual(scSent(link, "media_cancel").count, 1)
    }

    // MARK: S11 帯の消し方

    /// A の .screenOpen の帯: ①②③・B の screen_opened では消えず、A の screen_opened で消える
    @MainActor func testS11_screenOpenBannerSurvivesOthersAndClearsOnOwnScreenOpened() async throws {
        let (app, w, linkA, t) = try await scOpening()
        let linkB = try await addHandshaken(app, w, machineOf("B"))
        app.showBanner("PC 側: 画面", source: "A", kind: .screenOpen)
        linkB.emit(.message(jmsg("screen_opened", ["screen": .int(9)])))
        await w.clock.settle()
        XCTAssertEqual(app.ui.banner?.text, "PC 側: 画面", "B の screen_opened では消えない")
        linkB.emit(.message(jmsg("operate_expired")))
        await w.clock.settle()
        XCTAssertEqual(app.ui.banner?.text, "PC 側: 画面", "② では消えない")
        await app.scenePhaseChanged(.background)
        XCTAssertEqual(app.ui.banner?.text, "PC 側: 画面", "③ では消えない")
        await app.scenePhaseChanged(.active)
        _ = linkA
        _ = t
    }

    /// 同じ場面で、A の screen_opened だけは、A の .screenOpen の帯を消す
    @MainActor func testS11_ownScreenOpenedClearsScreenOpenBanner() async throws {
        let (app, _, link, t) = try await scOpening()
        app.showBanner("PC 側: 画面", source: "A", kind: .screenOpen)
        link.emit(.message(jmsg("screen_opened", ["screen": .int(5)])))
        try await waitFor { app.ui.banner == nil }
        XCTAssertEqual(app.screen.screenId, 5)
        XCTAssertNil(app.ui.toast)
        withExtendedLifetime(t) {}
    }

    /// A の .auth の帯: A の screen_opened では消えず、A の operate_ok で消える
    @MainActor func testS11_authBannerSurvivesScreenOpenedClearsOnOperateOK() async throws {
        let (app, w) = startedApp()
        let link = try await addHandshaken(app, w, machineOf("A"))
        app.showBanner("PC 側: 認証", source: "A", kind: .auth)
        link.emit(.message(jmsg("screen_opened", ["screen": .int(5)])))
        await w.clock.settle()
        XCTAssertEqual(app.ui.banner?.kind, .auth, "screen_opened では消えない")
        try await scOperateOK(app, link)
        XCTAssertNil(app.ui.banner)
    }

    /// .answer・.other は × と置き換えだけで消える（画面の開閉・認証では消えない）
    @MainActor func testS11_answerAndOtherBannersOnlyDismissOrReplace() async throws {
        let (app, w) = startedApp()
        let link = try await addHandshaken(app, w, machineOf("A"))
        app.showBanner("回答の帯", source: nil, kind: .answer)
        link.emit(.message(jmsg("screen_opened", ["screen": .int(5)])))
        await w.clock.settle()
        try await scOperateOK(app, link)
        XCTAssertEqual(app.ui.banner?.kind, .answer, "操作・画面の開き・認証では消えない")
        app.dismissBanner()
        XCTAssertNil(app.ui.banner)
        app.showBanner("そのほか", source: "A", kind: .other)
        app.showBanner("次の帯", source: "A", kind: .auth)
        XCTAssertEqual(app.ui.banner?.text, "次の帯", "置き換えで消える")
    }

    // MARK: S12 端末の付け直し

    /// 画面が開いている時に別の端末 → screen_close が1つ、新しい端末の大きさで screen_open が1つ。古い端末の閉包は外れている
    @MainActor func testS12_replacingTerminalClosesOnceAndOpensOnceWithNewSize() async throws {
        let (app, _, link, t1) = try await scOpenedApp()
        let t2 = ScTerminal()
        app.attachTerminal(t2)
        try await waitFor { scSent(link, "screen_close").count == 1 }
        XCTAssertNil(t1.onSize, "外された端末は、後から大きさを知らせない")
        XCTAssertNil(t1.onReply, "外された端末の返事の閉包も外す")
        XCTAssertNil(t1.onCellSize)
        XCTAssertNil(t1.onDisplayable)
        t2.onSize?(100, 30)
        try await waitFor { scSent(link, "screen_open").count == 2 }
        XCTAssertEqual(scSent(link, "screen_open").last?["cols"]?.intValue, 100)
        XCTAssertEqual(scSent(link, "screen_open").last?["rows"]?.intValue, 30)
        XCTAssertEqual(scSent(link, "screen_close").count, 1)
    }

    /// 同じ実体を付け直す・nil を付ける → 何も出ない
    @MainActor func testS12_sameTerminalOrNilSendsNothing() async throws {
        let (app, _, link, t1) = try await scOpenedApp()
        let before = link.sent.count
        app.attachTerminal(t1)
        app.attachTerminal(nil)
        await scSettle()
        XCTAssertEqual(link.sent.count, before)
    }

    // MARK: 追加（Coordinator の分岐。表の行の周りの、起きない事・違う入口）

    /// 開く待ちの間の sequence が null の operate required（E11 の別の入口）: 鍵がかかり、開く待ちには触らない、知らせは全文
    @MainActor func testS1_nullSeqOperateRequiredLocksWithoutTouchingOpenWait() async throws {
        let (app, w, link, t) = try await scOpening()
        link.emit(.message(jmsg("error", ["message": .string("operate required"), "sequence": .null])))
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        XCTAssertEqual(app.ui.toast, "顔・指紋で開いた時間が切れました")
        XCTAssertNil(app.ui.banner, "帯は出ない")
        XCTAssertFalse(app.screen.isOpening(source: "A"), "鍵の片付けで、開く応答待ちは無くなる")
        t.onSize?(100, 30)
        await w.clock.settle()
        XCTAssertEqual(scSent(link, "screen_open").count, 1, "鍵がかかっているので、開かない")
        link.emit(.message(jmsg("screen_opened", ["screen": .int(5)])))
        try await waitFor { scSent(link, "screen_close").count == 1 }
        XCTAssertNil(app.screen.screenId)
    }

    /// sequence が null の、operate required 以外の error は、そのほかの帯（開く待ちは残る）
    @MainActor func testS1_nullSeqOtherErrorIsOtherBannerKeepsOpenWait() async throws {
        let (app, _, link, t) = try await scOpening()
        link.emit(.message(jmsg("error", ["message": .string("boom"), "sequence": .null])))
        try await waitFor { app.ui.banner != nil }
        XCTAssertEqual(app.ui.banner?.kind, .other)
        XCTAssertEqual(app.ui.banner?.text, "PC 側: boom")
        XCTAssertTrue(app.screen.isOpening(source: "A"))
        XCTAssertFalse(app.screen.manualReopenRequired)
        withExtendedLifetime(t) {}
    }

    /// 開く待ちの間の permission denied は、画面を開く帯（開く印が立つ）。開いた後に来たら、そのほかの帯（印は変わらない）
    @MainActor func testS1_permissionDeniedOpeningVersusOpenedBranches() async throws {
        let (app, _, link, t) = try await scOpening()
        link.emit(.message(jmsg("error", ["message": .string("permission denied")])))
        try await waitFor { app.ui.banner != nil }
        XCTAssertEqual(app.ui.banner?.kind, .screenOpen, "応答待ちの permission denied は、画面を開く帯")
        XCTAssertTrue(app.screen.manualReopenRequired)
        app.dismissBanner()
        app.screen.reopen()
        link.emit(.message(jmsg("screen_opened", ["screen": .int(5)])))
        try await waitFor { app.screen.screenId == 5 }
        link.emit(.message(jmsg("error", ["message": .string("permission denied")])))
        try await waitFor { app.ui.banner != nil }
        XCTAssertEqual(app.ui.banner?.kind, .other, "開いた後の permission denied は、そのほかの帯")
        XCTAssertFalse(app.screen.manualReopenRequired)
        withExtendedLifetime(t) {}
    }

    /// stale beat で、待っているファイルが無い時: 開く待ちには触らず、そのほかの帯
    @MainActor func testS1_staleBeatWithoutPendingFileIsOtherBannerOnly() async throws {
        let (app, _, link, t) = try await scOpening()
        link.emit(.message(jmsg("error", ["message": .string("stale beat")])))
        try await waitFor { app.ui.banner != nil }
        XCTAssertEqual(app.ui.banner?.kind, .other)
        XCTAssertEqual(app.ui.banner?.text, "PC 側: stale beat")
        XCTAssertTrue(app.screen.isOpening(source: "A"))
        XCTAssertFalse(app.screen.manualReopenRequired)
        withExtendedLifetime(t) {}
    }

    /// 「判断待ちが見つかりません」（later の返事）は一時の知らせ。開く待ちは残り、帯は出ない
    @MainActor func testS1_E14a_laterNotFoundToastKeepsOpenWait() async throws {
        let (app, _, link, t) = try await scOpening()
        link.emit(.message(jmsg("error", ["message": .string("判断待ちが見つかりません")])))
        try await waitFor { app.ui.toast != nil }
        XCTAssertEqual(app.ui.toast, "PC 側: 判断待ちが見つかりません")
        XCTAssertNil(app.ui.banner)
        XCTAssertTrue(app.screen.isOpening(source: "A"))
        withExtendedLifetime(t) {}
    }

    /// E9（operate_expired）: 今見ている PC だけ知らせを出す。見ていない PC（B）では出さず、鍵はかける
    @MainActor func testE9_operateExpiredToastOnlyWhenViewed() async throws {
        let (app, w, linkA, t) = try await scOpening()
        let linkB = try await addOperable(app, w, machineOf("B"))
        linkB.emit(.message(jmsg("operate_expired")))
        try await waitFor { app.connections.sources["B"]?.auth == .headingsOnly }
        XCTAssertNil(app.ui.toast, "見ていない PC（B）では出さない")
        linkA.emit(.message(jmsg("operate_expired")))
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        XCTAssertEqual(app.ui.toast, "顔・指紋で開いた時間が切れました")
        withExtendedLifetime(t) {}
    }

    /// E11（sequence のキーが無い operate required）: 今見ている PC の鍵をかけて知らせを出す。帯は出さない
    @MainActor func testE11_unsequencedOperateRequiredLocksAndToastsWhenViewed() async throws {
        let (app, _, link, t) = try await scOpening()
        link.emit(.message(jmsg("error", ["message": .string("operate required")])))
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        XCTAssertEqual(app.ui.toast, "顔・指紋で開いた時間が切れました")
        XCTAssertNil(app.ui.banner, "E11 は帯を出さない")
        withExtendedLifetime(t) {}
    }

    /// 見ていない PC（B）が握手しても、認証は増えない（B は見ていないので、印は立たない）
    @MainActor func testUnviewedHandshakeDoesNotSign() async throws {
        let (app, w) = startedApp()
        _ = try await addHandshaken(app, w, machineOf("A"))
        await w.clock.settle()
        let before = w.key.signing.calls
        _ = try await addHandshaken(app, w, machineOf("B"))
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, before, "見ていない PC の握手では、認証を出さない")
    }

    /// 今見ている PC の知らせ: 替わった時だけ、登録された順に1回。最後の PC を消すと nil
    @MainActor func testSelectionObserverOnChangeOnlyAndNilWhenLastRemoved() async throws {
        let (app, w) = startedApp()
        let sel = FakeSelection()
        app.register(selection: sel)
        _ = try await addHandshaken(app, w, machineOf("A"))
        _ = try await addHandshaken(app, w, machineOf("B"))
        XCTAssertEqual(sel.seen, ["A"], "最初の PC を登録した時に、見る PC が A になる")
        app.selectMachine(id: "B")
        app.selectMachine(id: "B")
        XCTAssertEqual(sel.seen, ["A", "B"], "替わった時だけ。同じ PC では呼ばない")
        try app.removeMachine(id: "B")
        XCTAssertEqual(app.screen.source, "A", "見ている PC を消すと、残りの PC へ移る")
        XCTAssertEqual(sel.seen, ["A", "B", "A"])
        try app.removeMachine(id: "A")
        XCTAssertNil(app.screen.source)
        XCTAssertEqual(sel.seen.count, 4)
        XCTAssertNil(sel.seen[3], "最後の PC を消すと nil")
    }

    /// 端末の返事（onReply）は画面へ1通。表示できない大きさ（onDisplayable）の切り替えは、表示の状態を変える
    @MainActor func testS12_terminalCallbacksWiredToScreen() async throws {
        let (app, _, link, t) = try await scOpening()
        link.emit(.message(jmsg("screen_opened", ["screen": .int(5), "terminal_reply": .bool(true)])))
        try await waitFor { app.screen.terminalReplyAllowed }
        let n0 = scSent(link, "screen_reply").count
        t.onReply?(Data("\u{1B}[6;16;8t".utf8))
        XCTAssertEqual(scSent(link, "screen_reply").count, n0 + 1, "返事は、画面へ1通")
        t.onCellSize?(8, 16)
        XCTAssertEqual(scSent(link, "screen_reply").count, n0 + 2, "文字の大きさの知らせも、画面へ1通")
        t.onDisplayable?(false)
        XCTAssertFalse(app.screen.displayable)
        t.onDisplayable?(true)
        XCTAssertTrue(app.screen.displayable)
        withExtendedLifetime(t) {}
    }

    /// 帯の消し方: 別の PC の .auth の帯は、A の操作では消えない
    @MainActor func testS11_clearBannerOnlyMatchingSource() async throws {
        let (app, w) = startedApp()
        let link = try await addHandshaken(app, w, machineOf("A"))
        app.showBanner("PC 側: 他の PC", source: "B", kind: .auth)
        try await scOperateOK(app, link)
        XCTAssertEqual(app.ui.banner?.text, "PC 側: 他の PC", "別の PC の帯は、A の操作で消えない")
    }

    /// PC を消した時、その PC の帯（種類によらず）は消える（送信待ちが無い時も）
    @MainActor func testRemoveMachineClearsOwnBannerWithoutPending() async throws {
        let (app, w) = startedApp()
        _ = try await addHandshaken(app, w, machineOf("A"))
        app.showBanner("PC 側: 古い", source: "A", kind: .auth)
        try app.removeMachine(id: "A")
        XCTAssertNil(app.ui.banner)
    }

    /// 裏へ回ると、PC の一覧と知らせは閉じる（③ の ui の扱い）。パネルは開いたまま
    @MainActor func testS8_backgroundClosesListAndToastButNotPanel() async throws {
        let (app, _, _, t) = try await scOpenedApp()
        app.setMachineListShown(true)
        app.setDecisionsShown(true)
        app.showToast("見えている")
        XCTAssertNotNil(app.ui.toast)
        await app.scenePhaseChanged(.background)
        XCTAssertFalse(app.ui.showMachines, "PC の一覧は閉じる")
        XCTAssertNil(app.ui.toast, "知らせは消す")
        XCTAssertTrue(app.ui.showDecisions, "パネルは開いたまま")
        withExtendedLifetime(t) {}
    }

    // MARK: 試験の道具（この中）

    /// A が操作できて、端末の大きさも分かっている。画面はまだ開いていない（メディアの試験の始まり）
    @MainActor private func scAddOperableAForMedia() async throws -> (AppModel, World, FakeLink) {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("A"))
        return (app, w, link)
    }

    /// A と B を操作できる状態にし、A~d1・B~d2 の判断待ちを入れ、A の下書き・B の下書きを置く。A は画面を開き、A で取得を始めている。偽の片付けを1つ登録する
    @MainActor private func scTwoPCs() async throws -> (AppModel, World, FakeLink, FakeLink, ScTerminal, FakeSweeper) {
        let (app, w) = startedApp()
        let t = ScTerminal()
        app.attachTerminal(t)
        t.onSize?(80, 24)
        let sweeper = FakeSweeper()
        app.register(sweeper)
        let linkA = try await addOperable(app, w, machineOf("A"))
        linkA.emit(.message(jmsg("snapshot", ["decisions": .array([.object(["id": .string("d1"), "title": .string("題"), "notify": .bool(true), "allow_text": .bool(true)])])])))
        let linkB = try await addOperable(app, w, machineOf("B"))
        linkB.emit(.message(jmsg("snapshot", ["decisions": .array([.object(["id": .string("d2"), "title": .string("題"), "notify": .bool(true), "allow_text": .bool(true)])])])))
        try await waitFor { app.store.items.count == 2 }
        try await waitFor { scSent(linkA, "screen_open").count == 1 }
        linkA.emit(.message(jmsg("screen_opened", ["screen": .int(5)])))
        try await waitFor { app.screen.screenId == 5 }
        linkA.emit(.message(scData(5, Data("画面".utf8))))   // 最後の画面を端末に残す（hasLastScreen）
        try await waitFor { t.fed.count == 1 }
        app.answers.setDraft(Draft(text: "A の下書き"), for: "A~d1")
        app.answers.setDraft(Draft(text: "B の下書き"), for: "B~d2")
        XCTAssertTrue(app.media.open(source: "A", locator: .path("/tmp/x.png"), kind: .image, name: "x.png", decisionId: nil))
        return (app, w, linkA, linkB, t, sweeper)
    }

    @MainActor private func scItem(_ app: AppModel, _ id: String) throws -> Decision {
        try XCTUnwrap(app.store.items.first { $0.id == id })
    }

    /// 回答を押す（U0 の c）。送る中身が無い下書きは PC へ送る前に止まるので、空の時だけ選択肢 o1 を入れる（中身のある下書きは変えない）
    @MainActor private func scSubmit(_ app: AppModel, _ id: String) throws -> String? {
        if app.answers.draft(for: id).isBlank { app.answers.setDraft(Draft(options: ["o1"]), for: id) }
        return app.answers.submit(decision: try scItem(app, id))
    }

    /// 取得の元の PC（取っている途中・取り終えた物の状態のとき）。ほかの状態は nil
    @MainActor private func scMediaOriginSource(_ app: AppModel) -> String? {
        if case .fetching(let origin, _, _) = app.media.state { return origin.source }
        return nil
    }
}

/// 他の Task に順を譲る（起きないことを見る時。待つ時間は決めない）
@MainActor private func scSettle() async {
    for _ in 0..<1000 { await Task.yield() }
}
