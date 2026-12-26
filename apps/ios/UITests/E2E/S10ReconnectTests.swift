import XCTest

/// S10 切断と復帰（設計 9.3 の S10、手順の表）。初めの状態: A に登録済み。本文と画面が出ている。認証は approve。
/// 閲覧のみの間の、コメントの欄（キーボードが出ない）と、帯の「閉じる」（帯が消える）も見る（手順の表の後の追加）。
@MainActor
final class S10ReconnectTests: E2ECase {
    private var fixtures: Fixtures {
        Fixtures(bridge: bridge, directory: e2eDirectory)
    }

    private let sendableHint = "ここに打って Enter で送る（空で Enter は改行を送る）"
    private let disconnectedHint = "再接続中（送信できません）"

    /// 状態を見て待つ（期限つき。決まった時間は待たない）
    private func waitUntil(_ timeout: TimeInterval, _ condition: @escaping () -> Bool) -> Bool {
        let predicate = NSPredicate { _, _ in condition() }
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: nil)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    private func element(_ app: XCUIApplication, _ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier]
    }

    /// 見出しに、その文字を含む判断待ちの行
    private func decisionRow(_ app: XCUIApplication, title: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'decisions.row.' AND label CONTAINS %@", title))
            .firstMatch
    }

    private func waitForSendable(_ app: XCUIApplication) {
        let input = element(app, "screen.input")
        XCTAssertTrue(input.waitForExistence(timeout: 20), "入力欄（screen.input）が出ない")
        XCTAssertTrue(waitUntil(20) { input.placeholderValue == self.sendableHint },
                      "入力欄の案内が、送れるときの文にならない: \(input.placeholderValue ?? "nil")")
    }

    private func pcText(_ pc: String, _ path: String) -> String? {
        guard let r = try? bridge.run(["read", pc, path]), r.rc == 0 else { return nil }
        return r.out
    }

    /// 差し込み口の認証の記録の行数（HookSigner が署名を求められるたびに1行足す）
    private func biometryCount() -> Int {
        let file = fixtures.hooksDirectory.appendingPathComponent("biometry.log")
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").count
    }

    /// 入力欄の値を空にする。caret を文の末尾へ送る（右の端を押す）から、画面のキーボードの削除で1字ずつ消す。空になるまで（空の欄の削除は何もしない）
    private func clearInput(_ app: XCUIApplication) {
        let input = element(app, "screen.input")
        input.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
        let delete = app.keyboards.keys["delete"]
        for _ in 0..<40 {
            let value = (input.value as? String) ?? ""
            if value.isEmpty || value == sendableHint { return }
            if delete.exists { delete.tap() } else { input.typeText(XCUIKeyboardKey.delete.rawValue) }
        }
    }

    /// 本文の決まった文字が、画面のどこにも無い（名前の付いた物が無いだけでは足りない）
    private func assertBodyGone(_ app: XCUIApplication, _ marker: String, _ note: String) {
        XCTAssertFalse(bodyMarker(marker, in: app).exists, "本文の文字が画面に残っている（\(note)）")
    }

    func testS10ReconnectAndReturn() throws {
        let isPhone = { (app: XCUIApplication) in app.frame.width < 600 }
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()
        try fixtures.registerA(app: app)
        waitForSendable(app)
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
        if comment.exists {
            comment.tap()
            XCTAssertFalse(app.keyboards.firstMatch.waitForExistence(timeout: 2), "閲覧のみの間に、コメントの欄でキーボードが出た")
        }

        // 行 3: （iPhone は、先にパネルを閉じる）切れた帯を見て、入力欄に打って Enter を2回
        if phone {
            element(app, "decisions.back").tap()  // 詳細 → 一覧
            XCTAssertTrue(element(app, "decisions.count").waitForExistence(timeout: 10), "一覧の件数（decisions.count）が出ない")
            element(app, "decisions.back").tap()  // 一覧 → 閉じる
            let bell = element(app, "screen.bell")
            XCTAssertTrue(waitUntil(10) { bell.isHittable && !self.element(app, "decisions.back").exists }, "パネルが閉じない")
        }
        let status = element(app, "screen.status")
        XCTAssertTrue(status.waitForExistence(timeout: 20), "切れた帯（screen.status）が出ない")
        XCTAssertTrue(status.label.contains("回線が切れました"), "切れた帯の文が違う: \(status.label)")
        let input = element(app, "screen.input")
        XCTAssertTrue(waitUntil(10) { input.placeholderValue == self.disconnectedHint }, "切れている間の入力欄の案内が違う: \(input.placeholderValue ?? "nil")")
        input.tap()
        input.typeText("echo x >> ~/s10.txt")
        let enter = element(app, "screen.enter")
        enter.tap()
        enter.tap()
        let toast = element(app, "screen.toast")
        XCTAssertTrue(toast.waitForExistence(timeout: 10), "送れなかった知らせ（screen.toast）が出ない")
        XCTAssertTrue(toast.label.contains("回線が切れています。再接続後に送り直してください"), "知らせの文が違う: \(toast.label)")
        XCTAssertEqual((input.value as? String) ?? "", "echo x >> ~/s10.txt", "切れている間の入力が、入力欄に残っていない")

        // 行 4: bridge を起こし、送れるようになってから、打った文字が残っているのを見る（自動の認証を押さない）
        let before = biometryCount()
        XCTAssertEqual(try bridge.run(["start-bridge", "A"]).rc, 0, "bridge A を起こせない")
        XCTAssertTrue(waitUntil(60) { self.biometryCount() == before + 1 }, "自動の認証の記録が、ちょうど1行増えない（\(before) → \(biometryCount())）")
        XCTAssertFalse(element(app, "screen.statusAction").exists, "つなぎ直した後も、鍵がかかった印（screen.statusAction）が残っている")
        XCTAssertTrue(waitUntil(20) { input.placeholderValue == self.sendableHint }, "つながった後、入力欄の案内が送れるときの文にならない")
        XCTAssertEqual((input.value as? String) ?? "", "echo x >> ~/s10.txt", "つなぎ直した後に、打った文字が入力欄に残っていない")
        clearInput(app)
        enter.tap()  // 空の Enter

        // 行 5: echo done > ~/s10.done を送り、s10.done ができてから、s10.txt が無いのを見る
        input.tap()
        input.typeText("echo done > ~/s10.done")
        enter.tap()
        enter.tap()
        XCTAssertTrue(waitUntil(20) { self.pcText("A", "s10.done") != nil }, "PC 側に s10.done ができない")
        XCTAssertNil(pcText("A", "s10.txt"), "切れている間の入力が、つながった後に PC へ送られた（s10.txt ができた）")

        // 行 6: 中継を止めて、起こす。起こした後、つなぎ直すのを待つ（中継が戻っても、つなぎ直さない = 送れる案内だけを見る）
        XCTAssertEqual(try bridge.run(["stop-relay"]).rc, 0, "中継を止められない")
        XCTAssertTrue(element(app, "screen.status").waitForExistence(timeout: 30), "中継を止めた後に、切れた帯が出ない")
        XCTAssertEqual(try bridge.run(["start-relay"]).rc, 0, "中継を起こせない")
        XCTAssertTrue(waitUntil(60) { input.placeholderValue == self.sendableHint }, "中継を起こした後、入力欄の案内が送れるときの文にならない")
    }
}
