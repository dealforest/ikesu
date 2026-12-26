import XCTest

/// 入力欄の案内が「送れる」ときの文（画面が開いて送れるようになった印）
let sendablePlaceholder = "ここに打って Enter で送る（空で Enter は改行を送る）"

/// 条件が成り立つまで、状態を見て待つ（期限つき。決まった時間は待たない）
@MainActor
func waitUntil(within seconds: TimeInterval, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "poll")], timeout: 0.2)
    }
    return condition()
}

/// 押せる状態（あって、押せる）になるまで待つ
@MainActor
func waitHittable(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
    waitUntil(within: timeout) { element.exists && element.isHittable }
}

/// 画面が開いて送れるようになるまで待つ（つながった後に判断待ちが届く）
@MainActor
func waitForScreenReady(_ app: XCUIApplication) {
    let input = app.descendants(matching: .any)["screen.input"]
    XCTAssertTrue(waitUntil(within: 30) { input.exists && input.placeholderValue == sendablePlaceholder },
                  "画面が開かない（入力欄の案内が送れるときの文にならない）: \(input.placeholderValue ?? "（無い）")")
}

/// 判断待ちの行（識別子の後ろは行の ID。見出しの文字で探す）
@MainActor
func decisionRow(_ app: XCUIApplication, title: String) -> XCUIElement {
    app.descendants(matching: .any)
        .matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "decisions.row.", title))
        .firstMatch
}

/// answer-of の出力から、回答の選択肢（result.decision.answer.option_id）を取る。
/// 出力は、1行目が状態（answered rc=0 など）、2行目が JSON。読めなければ nil
func answeredOptionID(_ out: String) -> String? {
    for line in out.split(whereSeparator: \.isNewline) {
        guard let data = String(line).data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let decision = result["decision"] as? [String: Any],
              let answer = decision["answer"] as? [String: Any],
              let optionID = answer["option_id"] as? String
        else { continue }
        return optionID
    }
    return nil
}
