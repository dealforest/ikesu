import XCTest

// 試験（S01・S03・S19）で共有する、状態を見て待つ助けと、画面の要素を探す助け。
// 待ちには上限の秒数があり、上限を超えたら false を返す（待ちを延ばして通すことはしない）。

/// 識別子で要素を探す（画面のどの階層にあっても）
func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
    app.descendants(matching: .any)[id]
}

/// 一覧の行（decisions.row.<機械の ID>~<端末向けの ID>）。ID は PC の判断待ちの ID と違うので、見出し（番号つきの題）の文で探す
func decisionRow(_ app: XCUIApplication, title: String) -> XCUIElement {
    app.descendants(matching: .any).matching(
        NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "decisions.row.", title)
    ).firstMatch
}

/// 選択肢の行（decisions.option.<何か>）が1つでも出ているか。最初の行の識別子で見つける
func anyOption(_ app: XCUIApplication) -> XCUIElement {
    app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "decisions.option.")).firstMatch
}

/// 行を左へはじいて、出た「外す」（swipeID の要素）を出す。行の中の、右の端から左へ引く（全幅のはじき）。押せるかは、呼ぶ側が見る
/// 要素の出る・押せるを待つのは waitHittable（上限は秒数で止める）。はじく前に、行が開いていれば、呼ぶ側が一度タップして閉じる
func revealSwipeDelete(_ app: XCUIApplication, row: XCUIElement, swipeID: String) -> XCUIElement {
    row.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))
        .press(forDuration: 0.1, thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)))
    let swipe = element(app, swipeID)
    _ = waitHittable(swipe, timeout: 10)
    return swipe
}

/// 設定の PC の行（セル）。はじくのは、セルの全幅で（名前の文字だけの幅では、横へ引けない）
func settingsRowCell(_ app: XCUIApplication, _ name: String) -> XCUIElement {
    app.cells.containing(.any, identifier: "settings.machine.\(name)").firstMatch
}

/// はじいて出ている「外す」を閉じる。開いた行の外（ナビゲーションの帯の中央）を押すと、表が開いた行を閉じる。
/// 行そのものを引き戻すと、開いた行は画面の外へずれていて、引く所が無いことがあるので使わない。一覧の行は、押すと PC を替えるので、閉じるのに行は押さない
func closeSwipe(_ app: XCUIApplication) {
    app.navigationBars.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
}

/// 押せる（前に出ていて isHittable）まで、状態を見て待つ
func waitHittable(_ element: XCUIElement, timeout: TimeInterval = 15) -> Bool {
    let predicate = NSPredicate(format: "exists == true AND isHittable == true")
    return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)],
                            timeout: timeout) == .completed
}

/// 照合の肯定が、見えていて押せる（指紋を見せ終えた）状態になるまで、状態を見て待つ。照合の肯定を押す前は必ずこれを使う
func waitConfirmReady(_ app: XCUIApplication, timeout: TimeInterval = 20) -> Bool {
    let confirm = app.buttons["pairing.confirm"].firstMatch
    let predicate = NSPredicate(format: "exists == true AND isHittable == true AND isEnabled == true")
    return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: confirm)],
                            timeout: timeout) == .completed
}

/// 画面から消えるまで、状態を見て待つ
func waitGone(_ element: XCUIElement, timeout: TimeInterval = 15) -> Bool {
    let predicate = NSPredicate(format: "exists == false")
    return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)],
                            timeout: timeout) == .completed
}

/// 前に出ていて（isHittable）、文が決まった値になるまで、状態を見て待つ（完全一致）。
/// 前のシートの後ろに残った文でも exists と label は合うので、押せることも条件にする
func waitLabel(_ element: XCUIElement, equals text: String, timeout: TimeInterval = 15) -> Bool {
    let predicate = NSPredicate(format: "exists == true AND isHittable == true AND label == %@", text)
    return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)],
                            timeout: timeout) == .completed
}

/// 設定が開ききるまで待つ（いちばん上の「閉じる」が押せる）。開く途中で中の物を探すと、「無い」と見て、要らないスクロールを始める
@MainActor
func waitSettingsOpen(_ app: XCUIApplication, timeout: TimeInterval = 15) -> Bool {
    waitHittable(element(app, "settings.close"), timeout: timeout)
}

/// 前に出ていて（isHittable）、文に、ある言葉を含むまで待つ
func waitLabel(_ element: XCUIElement, contains text: String, timeout: TimeInterval = 15) -> Bool {
    let predicate = NSPredicate(format: "exists == true AND isHittable == true AND label CONTAINS %@", text)
    return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)],
                            timeout: timeout) == .completed
}

/// 前に出たまま（isHittable）、文に、ある言葉を含まなくなるまで待つ。部品ごと消えた時は、含まなくなったことにしない
func waitLabel(_ element: XCUIElement, notContaining text: String, timeout: TimeInterval = 15) -> Bool {
    let predicate = NSPredicate(format: "exists == true AND isHittable == true AND NOT (label CONTAINS %@)", text)
    return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)],
                            timeout: timeout) == .completed
}

/// 一時の知らせ（screen.toast）が画面にあって、ある言葉を含むまで待つ。
/// 知らせは3秒で消えるので、1秒おきに見る XCTNSPredicateExpectation は使わない。timeout 0 は、今だけを見る。
/// 知らせは、下の部品を押せるように、わざと触れない部品にしてある（ToastView の allowsHitTesting(false)）。下に端末があると isHittable は false になるので、
/// 押せることでは見ない。前に出ていることは、前にあったシートが閉じたことと合わせて見る（知らせは、いちばん前の画面だけが出す）
@MainActor
func waitToast(_ app: XCUIApplication, contains text: String, timeout: TimeInterval = 15) -> Bool {
    let toast = element(app, "screen.toast")
    return waitUntil(within: timeout) { toast.exists && (try? toast.snapshot())?.label.contains(text) == true }
}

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

/// 画面が開いて送れるようになるまで待つ（つながった後に判断待ちが届く）
@MainActor
func waitForScreenReady(_ app: XCUIApplication) {
    let input = app.descendants(matching: .any)["screen.input"]
    XCTAssertTrue(waitUntil(within: 30) { input.exists && input.placeholderValue == sendablePlaceholder },
                  "画面が開かない（入力欄の案内が送れるときの文にならない）: \(input.placeholderValue ?? "（無い）")")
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

/// 照合の面の「PC の名前」と「鍵の指紋」を、項目名と値の組で確かめる。合わない所を文にして返す（空なら合っている）
@MainActor func pairingCheckProblems(_ app: XCUIApplication, name: String, fingerprint: String) -> [String] {
    var problems: [String] = []
    let nameItem = element(app, "pairing.check.name")
    if !nameItem.exists {
        problems.append("PC の名前の要素（pairing.check.name）が無い")
    } else if !(nameItem.label.contains("PC の名前") && nameItem.label.contains(name)) {
        problems.append("PC の名前の要素が「PC の名前」と「\(name)」の組でない: \(nameItem.label)")
    }
    let fingerprintItem = element(app, "pairing.check.fingerprint")
    if !fingerprintItem.exists {
        problems.append("鍵の指紋の要素（pairing.check.fingerprint）が無い")
    } else if fingerprintItem.label != fingerprint {
        problems.append("鍵の指紋が違う: \(fingerprintItem.label)（期待: \(fingerprint)）")
    }
    if !app.staticTexts["鍵の指紋"].exists { problems.append("項目名「鍵の指紋」が無い") }
    if !app.staticTexts["PC の名前"].exists { problems.append("項目名「PC の名前」が無い") }
    return problems
}

/// 一覧の行を長押しして、別の行の所まで動かす（並べ替え）。人の指のように、ゆっくり動かして、少し止めてから離す。
/// 標準の速さで動かしてすぐ離すと（52pt を約 0.05 秒）、一覧が行き先を決める前に離れ、まれに元の位置へ戻る（179 回に 2 回）
@MainActor func dragRow(_ row: XCUIElement, to target: XCUIElement) {
    row.press(forDuration: 1.0, thenDragTo: target, withVelocity: .slow, thenHoldForDuration: 0.3)
}
