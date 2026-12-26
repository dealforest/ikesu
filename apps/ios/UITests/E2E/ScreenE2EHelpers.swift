import XCTest

/// 画面のシナリオ（S6・S7・S8・S9・S10・S12）が共有する、本物の相手と画面の部品を見る道具。
/// 試験の中だけに持っていた物を、ここへ1つにまとめた（同じ中身を4つのファイルに書かない）。
extension E2ECase {
    /// 入力欄の案内が「送れるとき」の文（ScreenStatus.inputPlaceholder の canInput の文）
    static let sendableHint = "ここに打って Enter で送る（空で Enter は改行を送る）"
    /// 入力欄の案内が「切れている間」の文
    static let disconnectedHint = "再接続中（送信できません）"

    /// 状態を見て待つ（期限つき。決まった時間は待たない）
    func waitUntil(_ timeout: TimeInterval, _ condition: @escaping () -> Bool) -> Bool {
        let predicate = NSPredicate { _, _ in condition() }
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: nil)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    /// 識別子で部品を探す（ボタン・欄・帯など、種類を決めない）
    func element(_ app: XCUIApplication, _ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier]
    }

    /// 見出しに、その文字を含む判断待ちの行
    func decisionRow(_ app: XCUIApplication, title: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'decisions.row.' AND label CONTAINS %@", title))
            .firstMatch
    }

    /// 入力欄が、送れるときの案内になるまで待つ（登録の後、画面が開くまでは Enter が送られない）
    func waitForSendable(_ app: XCUIApplication) {
        let input = element(app, "screen.input")
        XCTAssertTrue(input.waitForExistence(timeout: 20), "入力欄（screen.input）が出ない")
        XCTAssertTrue(waitUntil(20) { input.placeholderValue == Self.sendableHint },
                      "入力欄の案内が、送れるときの文にならない: \(input.placeholderValue ?? "nil")")
    }

    /// PC の HOME のファイルを読む（無ければ nil）
    func pcText(_ pc: String, _ path: String) -> String? {
        guard let r = try? bridge.run(["read", pc, path]), r.rc == 0 else { return nil }
        return r.out
    }

    /// 差し込み口の認証の記録の行数（HookSigner が署名を求められるたびに1行足す）
    func biometryCount() -> Int {
        let file = Fixtures(bridge: bridge, directory: e2eDirectory).hooksDirectory.appendingPathComponent("biometry.log")
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").count
    }

    /// 入力欄の値を空にする。caret を文の末尾へ送る（右の端を押す）から、画面のキーボードの削除で1字ずつ消す。空になるまで（空の欄の削除は何もしない）
    func clearInput(_ app: XCUIApplication) {
        let input = element(app, "screen.input")
        input.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
        let delete = app.keyboards.keys["delete"]
        for _ in 0..<40 {
            let value = (input.value as? String) ?? ""
            if value.isEmpty || value == Self.sendableHint { return }
            if delete.exists { delete.tap() } else { input.typeText(XCUIKeyboardKey.delete.rawValue) }
        }
    }

    /// パネルを閉じる（詳細 → 一覧 → 閉じる）。閉じたことは、端末の ベル が押せて、戻る が無いことで見る
    func closePanel(_ app: XCUIApplication) {
        element(app, "decisions.back").tap()  // 詳細 → 一覧
        XCTAssertTrue(element(app, "decisions.count").waitForExistence(timeout: 10), "一覧の件数（decisions.count）が出ない")
        element(app, "decisions.back").tap()  // 一覧 → 閉じる
        let bell = element(app, "screen.bell")
        XCTAssertTrue(waitUntil(10) { bell.isHittable && !self.element(app, "decisions.back").exists }, "パネルが閉じない")
    }
}
