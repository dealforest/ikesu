import XCTest

/// S8 裏へ回ったときのロックと解除、S9 認証をやめる・鍵が無効（設計 9.3 の S8・S9、手順の表）。
@MainActor
final class S08LifecycleTests: E2ECase {
    private var fixtures: Fixtures {
        Fixtures(bridge: bridge, directory: e2eDirectory)
    }

    private let sendableHint = "ここに打って Enter で送る（空で Enter は改行を送る）"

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

    /// パネルを閉じる（詳細 → 一覧 → 閉じる）。閉じたことは、端末の ベル が押せて、戻る が無いことで見る
    private func closePanel(_ app: XCUIApplication) {
        element(app, "decisions.back").tap()  // 詳細 → 一覧
        XCTAssertTrue(element(app, "decisions.count").waitForExistence(timeout: 10), "一覧の件数（decisions.count）が出ない")
        element(app, "decisions.back").tap()  // 一覧 → 閉じる
        let bell = element(app, "screen.bell")
        XCTAssertTrue(waitUntil(10) { bell.isHittable && !self.element(app, "decisions.back").exists }, "パネルが閉じない")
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

    // MARK: - S8

    func testS8LockAfterBackground() throws {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()
        try fixtures.registerA(app: app)
        waitForSendable(app)
        let specS8 = try XCTUnwrap(Fixtures.asks["s8"])
        let specS4 = try XCTUnwrap(Fixtures.asks["s4"])

        // 行 1: 入力欄に文字を打ってから（送らない）、ベル → 行 → 本文を見る
        let input = element(app, "screen.input")
        input.tap()
        input.typeText("echo kept >> ~/s8.txt")  // 送らない
        try fixtures.ask("s8")
        XCTAssertTrue(try fixtures.waitForPending(title: specS8.title, pc: "A", within: 30), "判断待ち（s8）が一覧に出ない")
        element(app, "screen.bell").tap()
        let row = decisionRow(app, title: specS8.title)
        XCTAssertTrue(row.waitForExistence(timeout: 20), "判断待ちの行が出ない")
        row.tap()
        XCTAssertTrue(bodyMarker(specS8.marker, in: app).waitForExistence(timeout: 20), "認証の後に、本文の決まった文字が出ない")

        // 行 2: 認証を wait にして、ホームへ出て、PC 側で1件足して、戻る
        try fixtures.setBiometry(.wait)
        XCUIDevice.shared.press(.home)
        try fixtures.ask("s4")
        XCTAssertTrue(try fixtures.waitForPending(title: specS4.title, pc: "A", within: 30), "裏にいる間の判断待ち（s4）が一覧に出ない")
        app.activate()
        XCTAssertTrue(waitUntil(20) { app.state == .runningForeground }, "アプリが前面に戻らない")

        // 行 2 の確かめ: 一覧の件数（2）が見え、新しい行があり、本文の文字は画面のどこにも無い
        XCTAssertTrue(element(app, "decisions.count").waitForExistence(timeout: 20), "戻った後、一覧の件数（decisions.count）が出ない")
        XCTAssertTrue(decisionRow(app, title: specS4.title).waitForExistence(timeout: 20), "裏で足した判断待ちの行が出ない")
        XCTAssertFalse(bodyMarker(specS8.marker, in: app).exists, "裏へ回った後、詳細の本文が残っている")

        // 行 3: 同じ行を押す → 鍵の表示のまま（本文が無い）
        decisionRow(app, title: specS8.title).tap()
        XCTAssertTrue(element(app, "decisions.unlock").waitForExistence(timeout: 20), "戻った後、鍵の表示（decisions.unlock）が出ない")
        XCTAssertFalse(bodyMarker(specS8.marker, in: app).exists, "認証の前に、本文を出した")

        // 行 4: approve にして、その場で待つ（同じ詳細に、本文が出る）
        try fixtures.setBiometry(.approve)
        XCTAssertTrue(bodyMarker(specS8.marker, in: app).waitForExistence(timeout: 30), "認証の後、同じ詳細に本文が出ない")

        // 行 5: パネルを閉じる
        closePanel(app)

        // 行 6: 入力欄に、裏へ回る前に打った文字が残っているのを見て、空にする（PC へは送られていない）
        XCTAssertEqual((input.value as? String) ?? "", "echo kept >> ~/s8.txt", "裏へ回る前に打った文字が、入力欄に残っていない")
        XCTAssertNil(pcText("A", "s8.txt"), "打ちかけの文字が PC へ送られた")
        clearInput(app)

        // 行 7: echo back を送る（画面を開き直さない）
        XCTAssertTrue(waitUntil(20) { input.placeholderValue == self.sendableHint }, "入力欄の案内が送れるときの文にならない")
        input.tap()
        input.typeText("echo back >> ~/s8.txt")
        XCTAssertEqual((input.value as? String) ?? "", "echo back >> ~/s8.txt", "打った文字が入力欄に入っていない")
        let enter = element(app, "screen.enter")
        enter.tap()
        enter.tap()
        XCTAssertTrue(waitUntil(20) { self.pcText("A", "s8.txt")?.split(separator: "\n").map(String.init).contains("back") == true },
                      "PC 側の s8.txt に back の行が出ない: [\(pcText("A", "s8.txt") ?? "無い")] 欄: [\((input.value as? String) ?? "nil")] 案内: \(input.placeholderValue ?? "nil")")
        let got = (pcText("A", "s8.txt") ?? "").split(separator: "\n").map(String.init)
        XCTAssertEqual(got, ["back"], "PC 側の s8.txt に、裏へ回る前の文字が入っている")
    }

    // MARK: - S9

    func testS9KeyCancelAndInvalidatedPhone() throws {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let first = fixtures.launchFresh()
        try fixtures.registerA(app: first)
        waitForSendable(first)
        first.terminate()

        // 起こす前に、記録の数 n0 を覚える。認証は cancel
        try fixtures.setBiometry(.cancel)
        let n0 = biometryCount()
        let app = XCUIApplication()
        app.launchEnvironment["IKESU_HOOK_DIR"] = fixtures.hooksDirectory.path  // 登録は残す（IKESU_HOOK_RESET は付けない）
        app.launch()

        // 行 1: 起こした後、鍵がかかっている。記録がちょうど1行増える（起動の自動の認証が1回、cancel で終わる）
        let status = element(app, "screen.status")
        XCTAssertTrue(status.waitForExistence(timeout: 30), "鍵がかかった帯（screen.status）が出ない")
        XCTAssertTrue(status.label.contains("顔・指紋で開くと出ます。"), "鍵の文が違う: \(status.label)")
        let action = element(app, "screen.statusAction")
        XCTAssertTrue(action.waitForExistence(timeout: 10), "顔・指紋で開く（screen.statusAction）が無い")
        XCTAssertTrue(waitUntil(30) { self.biometryCount() >= n0 + 1 }, "起動の自動の認証の記録が出ない")
        XCTAssertEqual(biometryCount(), n0 + 1, "起動の時の認証の記録が、ちょうど1行増えていない")
        let n = biometryCount()

        // 追加: 登録のときに読んだ鍵の1行（前の値）を控える
        func settingsPath() {
            element(app, "screen.machine").tap()
            let settings = element(app, "screen.settings")
            XCTAssertTrue(settings.waitForExistence(timeout: 10), "設定への入口（screen.settings）が出ない")
            settings.tap()
        }
        settingsPath()
        let deviceLine = element(app, "settings.deviceLine")
        XCTAssertTrue(deviceLine.waitForExistence(timeout: 10), "鍵の1行（settings.deviceLine）が出ない")
        let keyBefore = deviceLine.label
        element(app, "settings.close").tap()

        // 行 2: 「顔・指紋で開く」を押す（cancel）。記録は増えず、案内は出ない
        action.tap()
        XCTAssertTrue(waitUntil(20) { self.element(app, "screen.statusAction").isHittable }, "やめた後、顔・指紋で開く（screen.statusAction）が押せない")
        XCTAssertEqual(biometryCount(), n + 1, "やめた時に、記録がちょうど1行増えていない")
        XCTAssertFalse(element(app, "screen.banner").exists, "やめた時に案内（screen.banner）が出た")

        // 行 3: invalidated に替えて、もう1回押す → 鍵を作り直す
        try fixtures.setBiometry(.invalidated)
        element(app, "screen.statusAction").tap()
        XCTAssertTrue(waitUntil(20) { self.biometryCount() == n + 2 }, "鍵が無効の時の記録が、ちょうど1行増えていない")
        let banner = element(app, "screen.banner")
        XCTAssertTrue(banner.waitForExistence(timeout: 20), "鍵を作り直した後の案内（screen.banner）が出ない")
        XCTAssertTrue(banner.label.contains("鍵を作り直しました。各 PC に登録し直してください"), "案内の文が違う: \(banner.label)")

        // 行 4: 設定で、鍵の1行が変わったのを見る
        settingsPath()
        let deviceLineAfter = element(app, "settings.deviceLine")
        XCTAssertTrue(deviceLineAfter.waitForExistence(timeout: 10), "鍵の1行（settings.deviceLine）が出ない")
        XCTAssertNotEqual(deviceLineAfter.label, keyBefore, "鍵を作り直したのに、鍵の1行が変わっていない")
        XCTAssertEqual(biometryCount(), n + 2, "設定を開いた後に、認証の記録が増えた（自動でもう一度聞いている）")
    }
}
