import XCTest

/// S12 大きさ（設計 9.3 の S12、手順の表）。iPhone 用と iPad 用で試験を分ける。
/// 初めの状態: A に登録済み。画面が開いている。コメントを書ける判断待ち1件（s5-1）。認証は approve。
/// ペインの大きさは、PC 側の `stty size`（`~/s12.now` へ1秒ごとに書く1行）で見る。
@MainActor
final class S12SizeTests: E2ECase {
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

    /// PC の `~/s12.now` の中身（「行 列」の `stty size` の出力）。無い・読めないときは nil
    private func sizeNow() -> String? {
        guard let r = try? bridge.run(["read", "A", "s12.now"]), r.rc == 0 else { return nil }
        let text = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// 列の数（`stty size` の2つ目）
    private func columns(_ size: String) -> Int? {
        let parts = size.split(separator: " ")
        guard parts.count == 2 else { return nil }
        return Int(parts[1])
    }

    /// 値が、前と違う値になるまで待つ（状態を見る。決まった時間は待たない）。違う値を返す。期限が過ぎたら nil
    private func waitForChangedSize(from old: String, within seconds: TimeInterval) -> String? {
        let limit = Date().addingTimeInterval(seconds)
        while Date() < limit {
            if let now = sizeNow(), now != old { return now }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return nil
    }

    /// 向きを変えて、PC 側の値が前と変わるのを待つ（向きは横か縦）
    private func rotate(landscape: Bool, from old: String) -> String? {
        XCUIDevice.shared.orientation = landscape ? .landscapeLeft : .portrait
        return waitForChangedSize(from: old, within: 30)
    }

    /// 判断待ち（s5-1）の行を開き、コメントの欄へ `abc` を入れる（パネルは開いたまま）
    private func openCommentDecision(_ app: XCUIApplication) throws {
        let spec = try XCTUnwrap(Fixtures.asks["s5-1"])
        try fixtures.ask("s5-1")
        XCTAssertTrue(try fixtures.waitForPending(title: spec.title, pc: "A", within: 30), "判断待ち（s5-1）が一覧に出ない")
        element(app, "screen.bell").tap()
        let row = decisionRow(app, title: spec.title)
        XCTAssertTrue(row.waitForExistence(timeout: 20), "判断待ちの行が出ない")
        row.tap()
        let comment = element(app, "decisions.comment")
        XCTAssertTrue(comment.waitForExistence(timeout: 20), "コメントの欄（decisions.comment）が出ない")
        comment.tap()
        comment.typeText("abc")
        XCTAssertEqual((comment.value as? String) ?? "", "abc", "コメントの欄に abc が入っていない")
    }

    /// 1〜2 の共通: 縦で `stty size` を1秒ごとに書き続け、キーボードを閉じ、横にして、大きさが変わるのを待つ
    private func startSizeLoopAndRotate(_ app: XCUIApplication) -> (portrait: String, landscape: String) {
        let input = element(app, "screen.input")
        input.tap()
        input.typeText("while :; do stty size > ~/s12.now; sleep 1; done")
        let enter = element(app, "screen.enter")
        enter.tap()
        enter.tap()
        XCTAssertTrue(waitUntil(20) { self.sizeNow() != nil }, "PC 側の ~/s12.now ができない")
        // キーボードを閉じる。閉じた後の大きさが a（閉じて、値が変わるのを待つ）
        let before = sizeNow() ?? ""
        let hide = element(app, "screen.keyboard.hide")
        if hide.waitForExistence(timeout: 5) { hide.tap() }
        XCTAssertFalse(element(app, "screen.keyboard.hide").exists, "キーボードが閉じていない")
        let a = waitForChangedSize(from: before, within: 30) ?? before

        guard let b = rotate(landscape: true, from: a) else {
            XCTFail("横にした後、ペインの大きさが変わらない（a: \(a)）")
            return (a, a)
        }
        XCTAssertGreaterThan(columns(b) ?? 0, columns(a) ?? 0, "横にした後の列が、縦より大きくない（a: \(a), b: \(b)）")
        return (a, b)
    }

    // MARK: - iPhone（(1)・(2)・(3) の、パネルを閉じたままの大きさ。パネルは (3) でシートとして開く）

    func testS12PhoneSize() throws {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()
        try fixtures.registerA(app: app)
        waitForSendable(app)

        // (1) 縦で、大きさの a を控え、キーボードを閉じる。(2) 横にして、値が変わるのを待つ（b）
        let (a, b) = startSizeLoopAndRotate(app)
        XCTAssertNotEqual(a, b, "向きを変えても、大きさを送らない")

        // (3) パネルを開いて（iPhone ではシート）、コメントに abc を入れ、向きを変える（下書きが残る）
        try openCommentDecision(app)
        // iPhone では、シートの後ろの大きさは見ない（表の確かめは、コメントの文字が残ること）
        XCUIDevice.shared.orientation = .portrait
        let comment = element(app, "decisions.comment")
        XCTAssertTrue(comment.waitForExistence(timeout: 10), "向きを変えた後、コメントの欄が無い")
        XCTAssertEqual((comment.value as? String) ?? "", "abc", "向きを変えると、詳細を作り直して下書きが消えた")
    }

    // MARK: - iPad（(1)〜(4)。広い幅で、パネルと端末が並ぶ）

    func testS12IPadSize() throws {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()
        try fixtures.registerA(app: app)
        waitForSendable(app)

        // (1) 縦で a を控え、キーボードを閉じる。横にして b
        let (a, b) = startSizeLoopAndRotate(app)
        XCTAssertNotEqual(a, b, "向きを変えても、大きさを送らない")

        // (2) 横のままパネルを開き、値が変わるのを待つ（c）。パネルが並ぶと、端末は狭くなる
        element(app, "screen.bell").tap()
        XCTAssertTrue(element(app, "decisions.count").waitForExistence(timeout: 20), "パネルが開かない")
        guard let c = waitForChangedSize(from: b, within: 30) else {
            XCTFail("パネルが並んだ後、ペインの大きさが変わらない（b: \(b)）")
            return
        }
        XCTAssertLessThan(columns(c) ?? Int.max, columns(b) ?? 0, "パネルが並んだ時に、狭くなった大きさを送っていない（b: \(b), c: \(c)）")

        // (3) パネルの行を開き、コメントに abc を入れ、向きを変える（縦にすると、下書きが残る）
        let spec = try XCTUnwrap(Fixtures.asks["s5-1"])
        try fixtures.ask("s5-1")
        XCTAssertTrue(try fixtures.waitForPending(title: spec.title, pc: "A", within: 30), "判断待ち（s5-1）が一覧に出ない")
        let row = decisionRow(app, title: spec.title)
        XCTAssertTrue(row.waitForExistence(timeout: 20), "判断待ちの行が出ない")
        row.tap()
        let comment = element(app, "decisions.comment")
        XCTAssertTrue(comment.waitForExistence(timeout: 20), "コメントの欄（decisions.comment）が出ない")
        comment.tap()
        comment.typeText("abc")
        XCTAssertEqual((comment.value as? String) ?? "", "abc", "コメントの欄に abc が入っていない")
        XCTAssertNotNil(rotate(landscape: false, from: c), "縦にしても、ペインの大きさが変わらない")
        XCTAssertTrue(comment.waitForExistence(timeout: 10), "向きを変えた後、コメントの欄が無い")
        XCTAssertEqual((comment.value as? String) ?? "", "abc", "向きを変えると、詳細を作り直して下書きが消えた")

        // (4) 広い iPad: 端末の入力欄に ab（送らない）→ コメントの欄へ移り、外付けキーで z → z を1つ除く → 端末を押し、Ctrl+C で止め、touch ~/s12
        let input = element(app, "screen.input")
        input.tap()
        input.typeText("ab")
        comment.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()  // 欄の右の端を押す（caret を文の末尾へ）
        comment.typeKey("z", modifierFlags: [])
        XCTAssertEqual((comment.value as? String) ?? "", "abcz", "外付けキーの z が、コメントに入らない")
        comment.typeText(XCUIKeyboardKey.delete.rawValue)  // 外付けの削除は欄で効かないことがあるので、文字の削除で1字消す
        XCTAssertTrue(waitUntil(5) { (comment.value as? String) == "abc" },
                      "z を1つ除いても、コメントが abc に戻らない: \((comment.value as? String) ?? "nil")")
        XCTAssertEqual((input.value as? String) ?? "", "ab", "入力欄の ab が、欄の移動で変わった")

        let terminal = element(app, "screen.terminal")
        XCTAssertTrue(terminal.waitForExistence(timeout: 10), "端末（screen.terminal）の識別子が無い（アプリに無い）")
        terminal.tap()
        app.typeKey("c", modifierFlags: .control)  // stty を書き続けるループを止める
        app.typeText("touch ~/s12")
        app.typeText("\n")
        XCTAssertTrue(waitUntil(20) { (try? self.bridge.run(["read", "A", "s12"]))?.rc == 0 },
                      "PC 側の HOME に s12 ができない")
        XCTAssertEqual((comment.value as? String) ?? "", "abc", "端末を押した後、コメントの欄が変わった")
    }
}
