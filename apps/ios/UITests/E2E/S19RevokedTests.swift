import XCTest
import UIKit

/// S19（登録を取り消された端末）。PC 側で取り消すと、開いていた本文と回答が消え、入力も送信もできなくなる。
/// 期待値と手順は設計 9.3 の表が正。取り消しは見張りの revoke だけで行う。
@MainActor
final class S19RevokedTests: E2ECase {
    private var fixtures: Fixtures {
        Fixtures(bridge: bridge, directory: e2eDirectory)
    }

    // 30秒を超える理由: 本物の PC で端末を取り消し、画面が変わるのを待つ。上限は slow-tests/T29.txt
    func testS19RevokedDeviceLosesTheBody() throws {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()
        try fixtures.registerA(app: app)
        try fixtures.ask("s19")
        let ask = Fixtures.asks["s19"]!
        XCTAssertTrue(try fixtures.waitForPending(title: ask.title, pc: "A", within: 30), "判断待ち（s19）が list A に出ない")

        // 1. 本文を開く（画面が次の入力を受けられるのを待ってから、ベル → 行 → 本文）
        XCTAssertTrue(element(app, "mark.screen.accepts").waitForExistence(timeout: 30), "画面が次の入力を受けられる状態にならない")
        let bell = element(app, "screen.bell")
        XCTAssertTrue(element(app, "screen.bell.count").waitForExistence(timeout: 20), "件数（screen.bell.count）が出ない")
        bell.tap()
        XCTAssertTrue(element(app, "decisions.count").waitForExistence(timeout: 20), "ベルを押しても判断待ちの一覧が開かない")
        let row = decisionRow(app, title: ask.title)
        XCTAssertTrue(scrollIntoView(row, in: app), "判断待ちの行（decisions.row）が押せない")
        row.tap()
        XCTAssertTrue(bodyMarker(ask.marker, in: app).waitForExistence(timeout: 30),
                      "行を開いた後に、本文の決まった文字（\(ask.marker)）が出ない")
        XCTAssertTrue(element(app, "decisions.answer").exists, "取り消す前に回答するが出ていない")
        // 取り消す前に、画面が開いて次の入力を受けられる状態になっているのを見る（開く前に取り消すと、取り消しの後の文を取り違える）
        waitForScreenReady(app)

        // 2. PC 側で、この端末を取り消す。resetHost の後の登録は、この端末の1つだけ（一覧の1列目が端末の ID）
        let listed = try fixtures.bridge.run(["devices", "A"])
        XCTAssertEqual(listed.rc, 0, "devices A が失敗: \(listed.err)")
        let lines = listed.out.split(whereSeparator: \.isNewline).map(String.init)
        XCTAssertEqual(lines.count, 1, "PC A の端末が1つでない: \(listed.out)")
        let device = try XCTUnwrap(lines.first?.split(separator: "\t").first.map(String.init), "端末の ID が読めない: \(listed.out)")
        let revoked = try fixtures.bridge.run(["revoke", "A", device])
        XCTAssertEqual(revoked.rc, 0, "revoke が失敗: \(revoked.err)")

        // 3. パネルの中で、本文・回答が消える（詳細はまだ前に出ている。状態を見て待つ）
        XCTAssertTrue(waitGone(bodyMarker(ask.marker, in: app)), "取り消した後も本文の決まった文字が画面にある")
        XCTAssertTrue(waitGone(element(app, "decisions.answer")), "取り消した後も回答するが残っている")
        // 一覧へ戻り、件数が 0 になり、判断待ちの行が無いことを見る（取り消しで消えたことは、一覧の件数で確かめる）
        XCTAssertTrue(waitHittable(element(app, "decisions.back")), "詳細の戻る（decisions.back）が押せない")
        element(app, "decisions.back").tap()
        let countAfter = element(app, "decisions.count")
        XCTAssertTrue(countAfter.exists && waitLabel(countAfter, equals: "判断待ち 0 件"),
                      "取り消した後の件数が 0 件でない（一覧の件数が出ている: \(countAfter.exists)）: \(countAfter.exists ? countAfter.label : app.debugDescription.prefix(300).description)")
        XCTAssertTrue(waitGone(decisionRow(app, title: ask.title)), "取り消した後も判断待ちの行が残っている")

        // 4. iPhone はパネルを閉じる（パネルのシートが PC の画面を覆う）。iPad はパネルを開いたまま
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        if !isPad {
            XCTAssertTrue(swipeSheetDown(in: app, until: element(app, "decisions.count")), "パネルが閉じない")
        }

        // 5. PC の画面: 取り消しの文が出て、入力と送信は画面にあるが無効。iPhone は設定を開くボタンも出る
        let status = element(app, "screen.status")
        XCTAssertTrue(waitLabel(status, contains: "この端末は PC の登録から外されています"),
                      "取り消しの文が出ない: \(status.label)")
        let input = element(app, "screen.input")
        XCTAssertTrue(input.exists, "入力欄（screen.input）が画面に無い")
        XCTAssertFalse(input.isEnabled, "取り消した後も入力欄が使える")
        let enter = element(app, "screen.enter")
        XCTAssertTrue(enter.exists, "送信（screen.enter）が画面に無い")
        XCTAssertFalse(enter.isEnabled, "取り消した後も送信が使える")
        if !isPad {
            XCTAssertTrue(waitHittable(element(app, "screen.statusAction")), "設定を開く（screen.statusAction）が押せない")
        }
    }
}
