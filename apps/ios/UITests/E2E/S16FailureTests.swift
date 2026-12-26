import XCTest

/// S16 回答を送った後に切れる（iPhone）・S17a ほかで回答済み（送る前）・S17b ほかで回答済み（送ったのと競う。iPhone）。
/// 設計 9.3 の S16・S17a・S17b と、手順の表（ios-tasks.md の T29）が正。
/// S16・S17b は「一時停止で順を毎回作れるか」が未確認。作れなければ、未達として親に報告する（試験は消さない）。
@MainActor
final class S16FailureTests: E2ECase {
    private var fixtures: Fixtures {
        Fixtures(bridge: bridge, directory: e2eDirectory)
    }

    /// S16: 回答を送った後に切れる。bridge A を止めて回答 → 中継を止める → bridge と中継を起こす
    func testS16AnswerThenCut() throws {
        let f = fixtures
        try f.resetHost()
        try f.setBiometry(.approve)
        let app = f.launchFresh()
        try f.registerA(app: app)
        try f.ask("s16")

        // 1: ベル → 行 → 選択肢 → 回答する（bridge A は一時停止）→ 送信中の表示
        openDecision(app, title: "S16 判断", marker: "ikesu-s16")
        let bridgeFrozen = try f.bridge.run(["freeze-bridge", "A"])
        XCTAssertEqual(bridgeFrozen.rc, 0, "bridge A を止められない: \(bridgeFrozen.err)")
        app.descendants(matching: .any)["decisions.option.ok"].tap()
        let answer = app.descendants(matching: .any)["decisions.answer"]
        XCTAssertTrue(answer.waitForExistence(timeout: 10) && answer.isHittable, "回答するボタンが押せない")
        answer.tap()
        XCTAssertTrue(waitUntil(within: 10) { answer.exists && answer.label.contains("送信中") },
                      "回答が「送信中」にならない: \(answer.exists ? answer.label : "（無い）")")

        // 2: 中継を止める → 切れた知らせ（パネルの中）と、本文は残る
        let relayStopped = try f.bridge.run(["stop-relay"])
        XCTAssertEqual(relayStopped.rc, 0, "中継を止められない: \(relayStopped.err)")
        let cut = app.descendants(matching: .any)["screen.toast"]
        XCTAssertTrue(waitUntil(within: 20) { cut.exists && cut.label.contains("接続が切れました。つながったら、回答を送り直します") },
                      "切れた知らせが出ない: \(cut.exists ? cut.label : "（無い）")")
        XCTAssertTrue(bodyMarker("ikesu-s16", in: app).exists, "切れた時に本文が消えた")

        // 3: bridge を再開し、中継を起こす → つなぎ直した後に送り直され、「回答しました」になる。パネルは閉じる
        let thawed = try f.bridge.run(["thaw-bridge", "A"])
        XCTAssertEqual(thawed.rc, 0, "bridge A を再開できない: \(thawed.err)")
        let relayStarted = try f.bridge.run(["start-relay"])
        XCTAssertEqual(relayStarted.rc, 0, "中継を起こせない: \(relayStarted.err)")
        let done = app.descendants(matching: .any)["screen.toast"]
        XCTAssertTrue(waitUntil(within: 60) { done.exists && done.label == "回答しました" },
                      "「回答しました」の知らせが出ない: \(done.exists ? done.label : "（無い）")")
        let bell = app.descendants(matching: .any)["screen.bell"]
        XCTAssertTrue(waitUntil(within: 15) { bell.exists && bell.isHittable }, "パネルが閉じず、ベルが押せない")
        XCTAssertFalse(app.descendants(matching: .any)["decisions.back"].exists, "パネルが閉じていない（戻るが残っている）")

        // PC 側: 選んだ選択肢で1回だけ終わっている
        let result = try f.bridge.run(["answer-of", "s16"])
        XCTAssertEqual(result.rc, 0, "answer-of が失敗: \(result.err)")
        XCTAssertTrue(result.out.hasPrefix("answered rc=0"), "判断待ちが回答されていない: \(result.out)")
        XCTAssertTrue(result.out.contains("ok"), "選んだ選択肢（ok）で終わっていない: \(result.out)")
    }

    /// S17a: ほかで回答済み（送る前）。開いていた本文が消えて一覧に戻り、件数が 1 になる。落ちない
    func testS17aAnsweredElsewhereBeforeSend() throws {
        let f = fixtures
        try f.resetHost()
        try f.setBiometry(.approve)
        let app = f.launchFresh()
        try f.registerA(app: app)
        try f.ask("s17a-1")
        try f.ask("s17a-2")

        // 1: ベル → 1件目 → 本文
        openDecision(app, title: "S17a 判断 1", marker: "ikesu-s17a-1")

        // 2: PC 側で1件目に答える → 詳細が閉じて一覧に戻り、件数が 1
        let answered = try f.bridge.run(["answer", "s17a-1", "ok"])
        XCTAssertEqual(answered.rc, 0, "PC 側の回答が失敗: \(answered.err)")
        let count = app.descendants(matching: .any)["decisions.count"]
        XCTAssertTrue(waitUntil(within: 20) { count.exists && count.label.hasSuffix(" 1 件") },
                      "件数が 1 にならない（一覧に戻らない）: \(count.exists ? count.label : "（無い）")")
        XCTAssertTrue(decisionRow(app, title: "S17a 判断 2").exists, "残りの 2件目の行が無い")
        XCTAssertFalse(app.descendants(matching: .any)["decisions.body"].exists, "回答済みの本文が残っている")
        XCTAssertFalse(decisionRow(app, title: "S17a 判断 1").exists, "回答済みの行が残っている")
        XCTAssertFalse(bodyMarker("ikesu-s17a-1", in: app).exists, "回答済みの本文の文字が画面に残っている")
    }

    /// S17b: ほかで回答済み（送ったのと競う）。送信待ちが残らず、詳細が閉じて一覧に戻り、件数が 0 になる
    func testS17bAnsweredElsewhereRacingSend() throws {
        let f = fixtures
        try f.resetHost()
        try f.setBiometry(.approve)
        let app = f.launchFresh()
        try f.registerA(app: app)
        try f.ask("s17b")

        // 1: bridge A を止めて、アプリで回答する → 「送信中」
        openDecision(app, title: "S17b 判断", marker: "ikesu-s17b")
        let frozen = try f.bridge.run(["freeze-bridge", "A"])
        XCTAssertEqual(frozen.rc, 0, "bridge A を止められない: \(frozen.err)")
        app.descendants(matching: .any)["decisions.option.ok"].tap()
        let answer = app.descendants(matching: .any)["decisions.answer"]
        XCTAssertTrue(answer.waitForExistence(timeout: 10) && answer.isHittable, "回答するボタンが押せない")
        answer.tap()
        XCTAssertTrue(waitUntil(within: 10) { answer.exists && answer.label.contains("送信中") },
                      "回答が「送信中」にならない: \(answer.exists ? answer.label : "（無い）")")

        // 2: PC 側で答え（ikesu に直接届く）、bridge を再開する → 知らせが出て、送信待ちが解ける
        let elsewhere = try f.bridge.run(["answer", "s17b", "ng"])
        XCTAssertEqual(elsewhere.rc, 0, "PC 側の回答が失敗: \(elsewhere.err)")
        let thawed = try f.bridge.run(["thaw-bridge", "A"])
        XCTAssertEqual(thawed.rc, 0, "bridge A を再開できない: \(thawed.err)")

        let toast = app.descendants(matching: .any)["screen.toast"]
        XCTAssertTrue(waitUntil(within: 60) { toast.exists && !toast.label.isEmpty },
                      "一時の知らせが出ない")
        // 2通りの返事のどちらか（ほかの窓口で回答された / 回答できなかった・PC の文）。「回答しました」ではない
        XCTAssertFalse(toast.label.contains("回答しました"), "この端末の回答が通ったように見える: \(toast.label)")

        let count = app.descendants(matching: .any)["decisions.count"]
        XCTAssertTrue(waitUntil(within: 20) { count.exists && count.label.hasSuffix(" 0 件") },
                      "件数が 0 にならない（送信待ちが残っている）: \(count.exists ? count.label : "（無い）")")
        XCTAssertFalse(decisionRow(app, title: "S17b 判断").exists, "回答された行が残っている")
        XCTAssertFalse(app.descendants(matching: .any)["decisions.answer"].exists, "送信中の詳細が残っている")
    }

    // MARK: 試験の中だけの道具

    /// ベル → 行 → 本文（決まった文字）が出るまで。詳細の鍵が無いことは、ここでは見ない（認証は approve）
    private func openDecision(_ app: XCUIApplication, title: String, marker: String) {
        waitForScreenReady(app)
        let bell = app.descendants(matching: .any)["screen.bell"]
        XCTAssertTrue(bell.waitForExistence(timeout: 15), "ベル（screen.bell）が無い")
        bell.tap()  // 押すのは tap()（isHittable を待たない。手順の表の「押す」の決まり）
        let row = decisionRow(app, title: title)
        XCTAssertTrue(row.waitForExistence(timeout: 15), "判断待ちの行が出ない")
        row.tap()
        XCTAssertTrue(bodyMarker(marker, in: app).waitForExistence(timeout: 30), "本文が出ない（認証の後）")
    }

    /// 判断待ちの行（識別子は decisions.row.<行の番号つきの ID>。見出しの文字で探す）
    private func decisionRow(_ app: XCUIApplication, title: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "decisions.row.", title))
            .firstMatch
    }

    /// 画面が開いて送れるようになるまで待つ（入力欄の案内が、送れるときの文。つながった後に判断待ちが届く）
    private func waitForScreenReady(_ app: XCUIApplication) {
        let input = app.descendants(matching: .any)["screen.input"]
        let sendable = "ここに打って Enter で送る（空で Enter は改行を送る）"
        XCTAssertTrue(waitUntil(within: 30) { input.exists && input.placeholderValue == sendable },
                      "画面が開かない（入力欄の案内が送れるときの文にならない）: \(input.placeholderValue ?? "（無い）")")
    }

    /// 条件が成り立つまで、状態を見て待つ（期限つき。決まった時間は待たない）
    private func waitUntil(within seconds: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            _ = XCTWaiter().wait(for: [XCTestExpectation(description: "poll")], timeout: 0.2)
        }
        return condition()
    }
}
