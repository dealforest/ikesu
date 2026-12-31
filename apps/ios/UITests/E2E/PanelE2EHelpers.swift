import XCTest

/// 判断待ちのパネル（S3・S13・S15・S16・PanelDetailsTests・NarrowDetailE2ETests が共有する道具）。
/// 押す所は、下の2つ（panelBackToList・panelCloseByButton）だけ。押さずに見る所は waitPanelGone・panelDetailIsShown。

/// 詳細が出ているか（一覧の行ではなく、詳細の中身で見る: 本文、鍵の表示（認証の前は本文が無い）、回答の行（本文が空の質問でも出る））
@MainActor func panelDetailIsShown(_ app: XCUIApplication) -> Bool {
    element(app, "decisions.body").exists || element(app, "decisions.unlock").exists || element(app, "decisions.answer").exists
}

/// 判断待ちの識別子（decisions.* ）が1つも無く、ベルが押せる（パネルが閉じた）のを待つ。何も押さない
@MainActor func waitPanelGone(_ app: XCUIApplication, within seconds: TimeInterval = 10) -> Bool {
    let bell = element(app, "screen.bell")
    let anyPanel = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "decisions.")).firstMatch
    return waitUntil(within: seconds) { bell.isHittable && !anyPanel.exists }
}

/// 詳細の「戻る」（今の画面に出ている物を探すだけ。押さない）。詳細が出ていなければ nil。
/// 広い幅は decisions.back。狭い幅は、詳細の navigationBar の中の、decisions.close でないボタン（系の戻る）
@MainActor func panelBackButton(_ app: XCUIApplication) -> XCUIElement? {
    guard panelDetailIsShown(app) else { return nil }
    let wide = element(app, "decisions.back")
    if wide.exists { return wide }
    return app.navigationBars.buttons.allElementsBoundByIndex.first(where: { $0.identifier != "decisions.close" })
}

/// 詳細の「戻る」で一覧へ戻す。広い幅は decisions.back。狭い幅は、詳細の navigationBar の中の、decisions.close でないボタン（系の戻る）。
/// 詳細が出ている事を先に確かめる。押した後、一覧（件数）が出て、詳細の本文が消えるまで待つ
@MainActor func panelBackToList(_ app: XCUIApplication) -> Bool {
    guard let back = panelBackButton(app) else { return false }
    guard waitHittable(back, timeout: 10) else { return false }
    back.tap()
    let count = element(app, "decisions.count")
    return waitUntil(within: 10) { count.exists && count.isHittable && !panelDetailIsShown(app) }
}

/// 一覧の「閉じる」（decisions.close）で閉じる。押した後、パネルが消えて、ベルが押せるまで待つ
@MainActor func panelCloseByButton(_ app: XCUIApplication) -> Bool {
    let close = element(app, "decisions.close")
    guard waitHittable(close, timeout: 10) else { return false }
    close.tap()
    if waitPanelGone(app) { return true }
    leavePanelEvidence(app)
    return false
}

/// 押したのにパネルが残った時の手がかり。その瞬間の画面と部品の一覧を、試験の結果に残す（iPad でまれに残った原因は、これで分かった。AppModel.ui の説明）
@MainActor private func leavePanelEvidence(_ app: XCUIApplication) {
    XCTContext.runActivity(named: "閉じるを押した後もパネルが残っている") { activity in
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        let tree = XCTAttachment(string: app.debugDescription)
        for a in [shot, tree] {
            a.lifetime = .keepAlways
            activity.add(a)
        }
    }
}

/// ベルを押す（押せる物が現れるまで待つ）。押したかどうかだけ返す。押した後に何が出るかは、呼ぶ側の助けが見る
@MainActor func tapBell(_ app: XCUIApplication) -> Bool {
    let bell = element(app, "screen.bell")
    guard bell.waitForExistence(timeout: 15) else { return false }
    bell.tap()
    return true
}

/// ベルの後に出る物を待つ: 詳細が出る（1件の直接）か、一覧の件数が出る（2件以上）か、どちらかになるまで。どちらになったかを返す
@MainActor private func awaitDecisionPanel(_ app: XCUIApplication, within seconds: TimeInterval = 20) -> (detail: Bool, list: Bool) {
    let count = element(app, "decisions.count")
    var result = (detail: false, list: false)
    _ = waitUntil(within: seconds) {
        result = (detail: panelDetailIsShown(app), list: count.exists)
        return result.detail || result.list
    }
    return result
}

/// (ii) 一覧へ行く助け: ベルを押す → 詳細が直に出たら「戻る」→ 一覧の件数が見えるまで待つ。1件でも一覧そのものを見る試験はこれを使う
@MainActor func openDecisionList(_ app: XCUIApplication) -> Bool {
    guard tapBell(app) else { return false }
    let shown = awaitDecisionPanel(app)
    if shown.detail {
        guard panelBackToList(app) else { return false }
    }
    // 一覧が前に出ている（数が押せる・詳細が背後に残っていない）まで待つ。exists だけでは、背後の一覧で通ってしまう
    let count = element(app, "decisions.count")
    return waitUntil(within: 20) { count.exists && count.isHittable && !panelDetailIsShown(app) }
}

/// 詳細の見出しに、題が出ているか（直に開いた詳細が、その質問かを見る。一覧の行は、詳細が出ている間は無い）
@MainActor private func detailShowsTitle(_ app: XCUIApplication, _ title: String) -> Bool {
    app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch.exists
}

/// (i) 詳細へ行く助け: ベルを押す → 1件なら、その題の詳細が直に出ている（何も押さない。題を確かめる）。一覧なら、その題の行を押す。詳細が出て題が合えば true
@MainActor func openDecisionDetail(_ app: XCUIApplication, title: String) -> Bool {
    guard tapBell(app) else { return false }
    let shown = awaitDecisionPanel(app)
    if !shown.detail {
        guard shown.list else { return false }
        let row = decisionRow(app, title: title)
        guard scrollIntoView(row, in: app) else { return false }
        row.tap()
    }
    return waitUntil(within: 20) { panelDetailIsShown(app) && detailShowsTitle(app, title) }
}

extension E2ECase {
    /// パネルを閉じる（詳細 → 一覧 → 閉じる）。閉じたことは、端末の ベル が押せて、判断待ちの識別子が無い事で見る
    func closeDecisionPanel(_ app: XCUIApplication) {
        if panelDetailIsShown(app) {
            XCTAssertTrue(panelBackToList(app), "詳細の戻るで一覧へ戻らない")
        }
        XCTAssertTrue(element(app, "decisions.count").waitForExistence(timeout: 10), "一覧の件数（decisions.count）が出ない")
        XCTAssertTrue(panelCloseByButton(app), "閉じるで判断待ちが閉じない")
    }
}
