import XCTest

/// S10 切断と復帰（設計 9.3 の S10、手順の表）。初めの状態: A に登録済み。本文と画面が出ている。認証は approve。
/// 閲覧のみの間の、コメントの欄（キーボードが出ない）も見る（手順の表の後の追加）。
@MainActor
final class S10ReconnectTests: E2ECase {
    private var fixtures: Fixtures {
        Fixtures(bridge: bridge, directory: e2eDirectory)
    }

    // 標準の上限（30秒）を超える理由（slow-tests.d/T29c.txt と同じ）: bridge を止めて起こし、中継を止めて起こす。つなぎ直しと自動の認証の記録が増えるのを待つ
    func testS10ReconnectAndReturn() throws {
        let isPhone = { (app: XCUIApplication) in app.frame.width < 600 }
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()
        try fixtures.registerA(app: app)
        waitForScreenReady(app)
        let phone = isPhone(app)
        let spec = try XCTUnwrap(Fixtures.asks["s10"])

        // 行 1: 画面が開くのを待ってから、ベル → 行 → 本文を見る → 回答が押せる
        try fixtures.ask("s10")
        XCTAssertTrue(try fixtures.waitForPending(title: spec.title, pc: "A", within: 30), "判断待ち（s10）が一覧に出ない")
        element(app, "screen.bell").tap()
        let row = decisionRow(app, title: spec.title)
        XCTAssertTrue(row.waitForExistence(timeout: 20), "判断待ちの行が出ない")
        row.tap()
        XCTAssertTrue(bodyMarker(spec.marker, in: app).waitForExistence(timeout: 20), "本文の決まった文字が出ない")
        let answer = element(app, "decisions.answer")
        XCTAssertTrue(answer.waitForExistence(timeout: 10) && answer.isEnabled, "回答のボタンが有効でない（認証の後）")

        // 行 2: bridge A を止め、パネルの中で見る（閲覧のみ。本文は残り、回答は押せない）
        XCTAssertEqual(try bridge.run(["stop-bridge", "A"]).rc, 0, "bridge A を止められない")
        XCTAssertTrue(element(app, "decisions.readonly").waitForExistence(timeout: 30), "閲覧のみの文（decisions.readonly）が出ない")
        XCTAssertTrue(bodyMarker(spec.marker, in: app).exists, "切れた時に本文が消えた")
        XCTAssertTrue(answer.exists, "回答のボタンが無い（閲覧のみ）")
        XCTAssertFalse(answer.isEnabled, "閲覧のみの間、回答のボタンが押せる")

        // 追加: 閲覧のみの間、コメントの欄を押してもキーボードが出ない
        let comment = element(app, "decisions.comment")
        XCTAssertTrue(comment.waitForExistence(timeout: 10), "コメントの欄（decisions.comment）が無い（土台の s10 に欄が要る）")
        comment.tap()
        XCTAssertFalse(app.keyboards.firstMatch.waitForExistence(timeout: 2), "閲覧のみの間に、コメントの欄でキーボードが出た")

        // 行 3: （iPhone は、先にパネルを閉じる）切れた帯を見て、入力欄に打って Enter を2回
        if phone { closeDecisionPanel(app) }
        let status = element(app, "screen.status")
        XCTAssertTrue(status.waitForExistence(timeout: 20), "切れた帯（screen.status）が出ない")
        XCTAssertTrue(status.label.contains("回線が切れました · 再接続中（閲覧のみ）"), "切れた帯の文が違う: \(status.label)")
        let input = element(app, "screen.input")
        XCTAssertTrue(waitUntil(within: 10) { input.placeholderValue == Self.disconnectedHint }, "切れている間の入力欄の案内が違う: \(input.placeholderValue ?? "nil")")
        input.tap()
        input.typeText("echo x >> ~/s10.txt")
        let enter = element(app, "screen.enter")
        enter.tap()  // 1回目の Enter: 送れなかった知らせが出て、文字は残る
        let toast = element(app, "screen.toast")
        XCTAssertTrue(toast.waitForExistence(timeout: 10), "送れなかった知らせ（screen.toast）が出ない")
        XCTAssertTrue(toast.label.contains("回線が切れています。再接続後に送り直してください"), "知らせの文が違う: \(toast.label)")
        XCTAssertEqual((input.value as? String) ?? "", "echo x >> ~/s10.txt", "切れている間の入力が、入力欄に残っていない")
        enter.tap()  // 2回目の Enter: 文字がまだ残る
        XCTAssertEqual((input.value as? String) ?? "", "echo x >> ~/s10.txt", "2回目の Enter の後、切れている間の入力が残っていない")

        // 行 4: bridge を起こし、送れるようになってから、打った文字が残っているのを見る（自動の認証を押さない）
        let before = biometryCount()
        XCTAssertEqual(try bridge.run(["start-bridge", "A"]).rc, 0, "bridge A を起こせない")
        XCTAssertTrue(waitUntil(within: 60) { self.biometryCount() == before + 1 }, "自動の認証の記録が、ちょうど1行増えない（\(before) → \(biometryCount())）")
        let action = element(app, "screen.statusAction")
        XCTAssertTrue(waitUntil(within: 10) { !action.exists }, "つなぎ直した後も、鍵がかかった印（screen.statusAction）が残っている")
        XCTAssertTrue(waitUntil(within: 20) { input.placeholderValue == sendablePlaceholder }, "つながった後、入力欄の案内が送れるときの文にならない")
        XCTAssertEqual((input.value as? String) ?? "", "echo x >> ~/s10.txt", "つなぎ直した後に、打った文字が入力欄に残っていない")
        clearInput(app)
        enter.tap()  // 空の Enter

        // 行 5: echo done > ~/s10.done を送り、s10.done ができてから、s10.txt が無いのを見る
        input.tap()
        input.typeText("echo done > ~/s10.done")
        enter.tap()
        enter.tap()
        XCTAssertTrue(waitUntil(within: 20) { self.pcText("A", "s10.done") != nil }, "PC 側に s10.done ができない")
        XCTAssertNil(pcText("A", "s10.txt"), "切れている間の入力が、つながった後に PC へ送られた（s10.txt ができた）")
        XCTAssertEqual(biometryCount(), before + 1, "行 5 の後、認証の記録が増えた（自動でもう一度聞いている）")

        // 行 6: 中継を止めて、起こす。起こした後、つなぎ直すのを待つ（中継が戻っても、つなぎ直さない = 送れる案内だけを見る）
        XCTAssertEqual(try bridge.run(["stop-relay"]).rc, 0, "中継を止められない")
        XCTAssertTrue(element(app, "screen.status").waitForExistence(timeout: 30), "中継を止めた後に、切れた帯が出ない")
        XCTAssertEqual(try bridge.run(["start-relay"]).rc, 0, "中継を起こせない")
        XCTAssertTrue(waitUntil(within: 60) { input.placeholderValue == sendablePlaceholder }, "中継を起こした後、入力欄の案内が送れるときの文にならない")
    }
}
