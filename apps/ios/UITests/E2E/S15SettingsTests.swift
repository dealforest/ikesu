import XCTest

/// S15 設定（iPhone。A・B に登録済み。認証は approve で始める）。設計 9.3 の S15・手順の表の S15 が正。
/// 見る順: 鍵を作り直す前に認証を wait に替える → つなぎ直した後は自動で認証が出ない → ベルで1回だけ出て止まる →
/// 止まっている間に本文が無い → approve → 断られる → 増えない。
/// 「増えない」を見る窓（20 秒）は、設計の決めた窓。状態の印（つなぎ直した印・帯の文）を先に待ってから数える。
@MainActor
final class S15SettingsTests: E2ECase {
    private var fixtures: Fixtures {
        Fixtures(bridge: bridge, directory: e2eDirectory)
    }

    /// 入力欄の案内が「送れるとき」の文（設計 6.7）

    // 標準の上限（UI テスト 30 秒）を超える。速くできない理由: 2台の登録（各約 20 秒）と、設計 9.3 の S15 が決めた
    // 「期限まで見る」窓（B の見出しが出ないことを、20 秒のあいだ見る）、鍵の作り直しと認証の状態を待つ。
    func testS15aDecisionsAndDeletion() throws {
        let f = fixtures
        try f.resetHost()
        try f.setBiometry(.approve)
        let app = f.launchFresh()
        try f.registerAandB(app: app)
        try f.ask("s15-a")
        waitForScreenReady(app)

        // 1: A の判断待ちの本文を見ておき、パネルを閉じる
        openDecision(app, title: "S15 A の見出し", marker: "ikesu-s15-a")
        closePanel(app)

        // 2: 設定を開き、B を左へはじいて「外す」→「やめる」（何も変わらない）→もう一度はじいて「外す」→「外す」（一覧から消える）
        openSettings(app)
        let rowB = app.descendants(matching: .any)["settings.machine.B"]
        scrollInto(rowB, app)
        let swipeB = revealSwipeDelete(app, row: settingsRowCell(app, "B"), swipeID: "settings.swipeDelete.B")
        XCTAssertTrue(swipeB.isHittable, "はじきで「外す」（settings.swipeDelete.B）が出ない")
        swipeB.tap()
        XCTAssertTrue(app.alerts.staticTexts["B を外しますか？"].firstMatch.waitForExistence(timeout: 10), "「B を外しますか？」の確認が出ない")
        app.alerts.buttons["やめる"].firstMatch.tap()
        XCTAssertTrue(waitUntil(within: 10) { !app.alerts.firstMatch.exists }, "「やめる」で確認が閉じない")
        XCTAssertTrue(app.descendants(matching: .any)["settings.machine.B"].exists, "「やめる」で B が消えた")
        closeSwipe(app)   // はじきを閉じてから、もう一度はじく
        let swipeB2 = revealSwipeDelete(app, row: settingsRowCell(app, "B"), swipeID: "settings.swipeDelete.B")
        XCTAssertTrue(swipeB2.isHittable, "もう一度のはじきで「外す」が出ない")
        swipeB2.tap()
        XCTAssertTrue(app.alerts.staticTexts["B を外しますか？"].firstMatch.waitForExistence(timeout: 10), "2回目の確認が出ない")
        app.alerts.buttons["外す"].firstMatch.tap()
        let rowA = app.descendants(matching: .any)["settings.machine.A"]
        XCTAssertTrue(waitUntil(within: 10) { rowA.exists && !app.descendants(matching: .any)["settings.machine.B"].exists },
                      "「外す」で B が設定の一覧から消えない")

        // 3: 設定を閉じて、切り替えの一覧を見る（A がある・B が無い）→ 閉じる
        closeSettings(app)
        let machine = app.descendants(matching: .any)["screen.machine"]
        XCTAssertTrue(waitUntil(within: 10) { machine.exists && machine.isHittable }, "PC 名（screen.machine）が押せない")
        machine.tap()
        let machineA = app.descendants(matching: .any)["screen.machine.A"]
        XCTAssertTrue(waitHittable(machineA, timeout: 10), "切り替えの一覧に A が無い")
        XCTAssertFalse(app.descendants(matching: .any)["screen.machine.B"].exists, "設定から外した B が、切り替えの一覧に残っている")
        app.descendants(matching: .any)["screen.machines.close"].tap()
        XCTAssertTrue(waitUntil(within: 10) { machine.isHittable }, "切り替えの一覧が閉じない")

        // 5: パネルを開き、A の見出しを見る（1台を外した時に、残った PC の見出しは消えない）
        openDecision(app, title: "S15 A の見出し", marker: "ikesu-s15-a")
        closePanel(app)

        // 6: PC の B に判断待ちを作り（PC 側の list で確かめる）、一覧を開いたまま、期限まで B の見出しが出ないのを見る
        openDecisionsListOnly(app)
        try f.ask("s15-b")
        XCTAssertTrue(try f.waitForPending(title: "S15 B の見出し", pc: "B", within: 20), "PC 側で B の判断待ちが作られていない")
        let bHeading = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "decisions.row.", "S15 B の見出し")).firstMatch
        let count = app.descendants(matching: .any)["decisions.count"]
        XCTAssertTrue(waitUntil(within: 2) { count.exists && count.label.hasSuffix(" 1 件") }, "件数が 1 件にならない")
        // 期限（20 秒）のあいだ、B の見出しは出ない。出れば、外した PC との接続が閉じていない
        let limit = Date().addingTimeInterval(20)
        while Date() < limit {
            XCTAssertFalse(bHeading.exists, "外した PC（B）の見出しが届いた（接続が閉じていない）")
            _ = XCTWaiter().wait(for: [XCTestExpectation(description: "poll")], timeout: 0.5)
        }
        XCTAssertTrue(count.exists && count.label.hasSuffix(" 1 件"), "期限のあとも件数が 1 件のまま: \(count.exists ? count.label : "（無い）")")
        XCTAssertTrue(decisionRow(app, title: "S15 A の見出し").exists, "A の見出しの行が無い")

    }

    /// S15 の後半（7〜14）: 鍵の作り直し・つなぎ直し・ベル・断られた鍵・閉じる。前半（1〜6）の PC の削除の後と同じ状態（PC は A だけ）から始める
    func testS15bKeyRegenerationAndRefusal() throws {
        let f = fixtures
        try f.resetHost()
        try f.setBiometry(.approve)
        let app = f.launchFresh()
        try f.registerA(app: app)
        try f.ask("s15-a")
        waitForScreenReady(app)
        openDecisionsListOnly(app)   // 前半の終わり（6）と同じ: 判断待ちの一覧を開いたまま
        let count = app.descendants(matching: .any)["decisions.count"]

        // 7: 認証を wait に替え、パネルを閉じ、設定で鍵を作り直す（鍵の1行が変わる）
        try f.setBiometry(.wait)
        closePanel(app)
        openSettings(app)
        let deviceLine = app.descendants(matching: .any)["settings.deviceLine"]
        XCTAssertTrue(waitHittable(deviceLine, timeout: 10), "鍵の1行（settings.deviceLine）が無い")
        let keyBefore = deviceLine.label
        let regen = app.descendants(matching: .any)["settings.regenerateKey"]
        let logBefore = biometryLineCount(f)   // 押す前に数える（押した直後の自動の認証を見逃さないため）
        XCTAssertTrue(scrollIntoView(regen, in: app), "「鍵を作り直す」が見えない")
        regen.tap()
        let question = app.alerts.staticTexts["この端末の鍵を作り直しますか？"].firstMatch
        XCTAssertTrue(question.waitForExistence(timeout: 10), "「この端末の鍵を作り直しますか？」の確認が出ない")
        app.alerts.buttons["やめる"].firstMatch.tap()
        XCTAssertTrue(waitUntil(within: 10) { !app.alerts.firstMatch.exists }, "「やめる」で確認が閉じない")
        XCTAssertTrue(scrollIntoView(deviceLine, in: app, upFirst: true), "鍵の1行が見えない")
        XCTAssertEqual(deviceLine.label, keyBefore, "「やめる」で、鍵の1行が変わった")
        XCTAssertTrue(scrollIntoView(regen, in: app), "「鍵を作り直す」が見えない")
        regen.tap()
        XCTAssertTrue(question.waitForExistence(timeout: 10), "2回目の確認が出ない")
        app.alerts.buttons["作り直す"].firstMatch.tap()
        XCTAssertTrue(waitUntil(within: 10) { !app.alerts.firstMatch.exists }, "「作り直す」で確認が閉じない")
        XCTAssertTrue(scrollIntoView(deviceLine, in: app, upFirst: true), "鍵の1行が見えない")
        XCTAssertTrue(waitUntil(within: 15) { deviceLine.exists && deviceLine.label != keyBefore }, "鍵を作り直しても、鍵の1行が変わらない")

        // 8: 設定を閉じ、つなぎ直すのを待つ（つなぎ直した印 = 鍵がかかった文とボタン）。自動では認証が出ない
        closeSettings(app)
        let statusAction = app.descendants(matching: .any)["screen.statusAction"]
        let keyText = app.descendants(matching: .any)["screen.status"]
        XCTAssertTrue(waitLabel(keyText, contains: "顔・指紋で開くと出ます", timeout: 30), "つなぎ直した印の文（鍵がかかった文）が出ない: \(keyText.exists ? keyText.label : "（無い）")")
        XCTAssertTrue(waitLabel(statusAction, equals: "顔・指紋で開く", timeout: 10), "つなぎ直した後のボタンの題が「顔・指紋で開く」でない: \(statusAction.exists ? statusAction.label : "（無い）")")
        XCTAssertEqual(biometryLineCount(f), logBefore, "鍵を作り直した後、つなぎ直した時に自動で認証が出た")

        // 9: ベルを押す（ここで1回だけ認証が始まり、wait で止まる）
        openDecisionsListOnly(app)
        XCTAssertTrue(waitUntil(within: 20) { biometryLineCount(f) == logBefore + 1 }, "ベルで認証が1回出ない")
        XCTAssertEqual(biometryLineCount(f), logBefore + 1, "ベルで認証が1回より多く出た")

        // 10: A の行を押し、鍵の表示を見る（本文は無い）
        let rowA2 = decisionRow(app, title: "S15 A の見出し")
        XCTAssertTrue(waitHittable(rowA2, timeout: 10), "A の行が無い")
        rowA2.tap()
        XCTAssertTrue(waitLabel(app.descendants(matching: .any)["decisions.unlock"], equals: "顔・指紋で開く", timeout: 10), "鍵の表示（顔・指紋で開く）が出ない")
        XCTAssertFalse(app.descendants(matching: .any)["decisions.body"].exists, "鍵の間に本文が出ている")
        XCTAssertFalse(bodyMarker("ikesu-s15-a", in: app).exists, "鍵を作り直した時に、読めていた本文が画面に残っている")

        // 11: approve に進め、断られるのを待つ → 帯が「この PC に登録された鍵と合いません」、詳細は閉じて一覧に戻る
        try f.setBiometry(.approve)
        // 帯は、詳細と一覧の両方に付く（移る途中は2つ同時にある）。探すのは最初の1つ。二重に残る事は、下で一覧に戻った後にちょうど1つを見る
        let banner = app.descendants(matching: .any).matching(identifier: "decisions.banner").firstMatch
        XCTAssertTrue(waitUntil(within: 60) { banner.exists && banner.isHittable && banner.label.contains("この PC に登録された鍵と合いません") },
                      "断られた帯が出ない: \(banner.exists ? banner.label : "（無い）")")
        XCTAssertTrue(waitUntil(within: 10) { count.exists && count.label.hasSuffix(" 1 件") && rowA2.exists },
                      "断られた後、一覧に戻らない（件数・A の見出し）")
        let bannerAll = app.descendants(matching: .any).matching(identifier: "decisions.banner")
        XCTAssertTrue(waitUntil(within: 10) { bannerAll.count == 1 }, "一覧に戻った後、帯（decisions.banner）がちょうど1つでない（今: \(bannerAll.count)）")

        // 12: A を開き直し、鍵の表示のまま（本文は無い）
        decisionRow(app, title: "S15 A の見出し").tap()
        XCTAssertTrue(waitLabel(app.descendants(matching: .any)["decisions.unlock"], equals: "顔・指紋で開く", timeout: 10), "開き直しても鍵の表示が出ない")
        XCTAssertFalse(bodyMarker("ikesu-s15-a", in: app).exists, "断られた後に、本文が出ている")

        // 13: PC の A に新しい判断待ちを1件作り、一覧へ戻って届くのを待つ（記録は増えない）
        closeDetailToList(app)
        try f.ask("s4")
        XCTAssertTrue(waitUntil(within: 30) { count.exists && count.label.hasSuffix(" 2 件") }, "新しい判断待ちが届かない（件数が 2 にならない）")
        XCTAssertTrue(waitHittable(decisionRow(app, title: "S4 判断"), timeout: 10), "新しく作った判断待ち（S4 判断）の見出しが一覧に出ない")
        XCTAssertTrue(banner.exists, "断られた帯が「戻る」を隠して、一覧から消えた")
        XCTAssertEqual(biometryLineCount(f), logBefore + 1, "断られた後、つなぎ直すたびに自動で署名をくり返した")

        // 14: 帯の「閉じる」を本当に押すと、帯が消える（一覧に残る物は、ほかに無い）
        let close = app.descendants(matching: .any).matching(identifier: "decisions.banner.close").firstMatch
        XCTAssertTrue(waitHittable(close, timeout: 10), "帯の「閉じる」（decisions.banner.close）が押せない")
        close.tap()
        XCTAssertTrue(waitUntil(within: 10) { !banner.exists }, "「閉じる」を押しても、帯が消えない")
    }

    // MARK: 試験の中だけの道具

    /// ベル → 行 → 本文（決まった文字）。押すのは tap()（isHittable を待たない）
    private func openDecision(_ app: XCUIApplication, title: String, marker: String) {
        openDecisionsListOnly(app)
        let row = decisionRow(app, title: title)
        XCTAssertTrue(waitHittable(row, timeout: 15), "判断待ちの行が出ない: \(title)")
        row.tap()
        XCTAssertTrue(waitHittable(bodyMarker(marker, in: app), timeout: 30), "本文の決まった文字が出ない（認証の後）")
        XCTAssertTrue(app.descendants(matching: .any)["decisions.body"].exists, "本文（decisions.body）が出ない")
    }

    /// ベルを押して、判断待ちの一覧を開く（開いていれば何もしない）
    private func openDecisionsListOnly(_ app: XCUIApplication) {
        let count = app.descendants(matching: .any)["decisions.count"]
        if count.exists { return }
        XCTAssertTrue(openDecisionList(app), "判断待ちの一覧が開かない")
    }

    /// 詳細 →「戻る」→ 一覧（一覧に戻る）
    private func closeDetailToList(_ app: XCUIApplication) {
        if panelDetailIsShown(app) { XCTAssertTrue(panelBackToList(app), "詳細の戻るで一覧へ戻らない") }
    }

    /// パネルを閉じる: 一覧の「戻る」で閉じる（ベルが押せて、戻るが無い）
    private func closePanel(_ app: XCUIApplication) {
        closeDetailToList(app)
        XCTAssertTrue(panelCloseByButton(app), "パネルが閉じない")
    }

    /// 設定を開く（端末の PC 名の一覧から「設定」）
    private func openSettings(_ app: XCUIApplication) {
        let machine = app.descendants(matching: .any)["screen.machine"]
        XCTAssertTrue(waitUntil(within: 10) { machine.exists && machine.isHittable }, "PC 名（screen.machine）が押せない")
        machine.tap()
        let settings = app.descendants(matching: .any)["screen.settings"]
        XCTAssertTrue(waitHittable(settings, timeout: 10), "PC 名の一覧に「設定」が出ない")
        settings.tap()
        XCTAssertTrue(waitHittable(app.descendants(matching: .any)["settings.close"], timeout: 10), "設定が開かない")
    }

    /// 設定を閉じる（閉じ終わるまで待つ）
    private func closeSettings(_ app: XCUIApplication) {
        let close = app.descendants(matching: .any)["settings.close"]
        XCTAssertTrue(waitHittable(close, timeout: 10), "設定の「閉じる」（settings.close）が無い")
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10), "設定が閉じない")
    }

    /// PC を1台だけ登録して、はじき（行の文・全幅・はじきの「外す」）の確かめ。全幅では消えず、確認を通って初めて消える
    func testS15SwipeRemoveAsksFirst() throws {
        let f = fixtures
        try f.resetHost()
        try f.setBiometry(.approve)
        let app = f.launchFresh()
        try f.registerA(app: app)
        openSettings(app)
        XCTAssertEqual(app.descendants(matching: .any)["settings.close"].label, "閉じる", "閉じるの読み上げの名前が「閉じる」でない")
        let rowA = app.descendants(matching: .any)["settings.machine.A"]
        scrollInto(rowA, app)
        // 普通の大きさ: 行に「外す」のボタンは無い（外すのは、はじいた時に出る「外す」だけ）
        XCTAssertFalse(app.descendants(matching: .any)["settings.delete.A"].exists, "行に「外す」のボタン（settings.delete.A）が残っている")
        // 行の文を触っても、確認は出ない
        rowA.tap()
        XCTAssertFalse(app.alerts.firstMatch.waitForExistence(timeout: 3), "PC の名前を触っただけで、外すの確認が出た")
        // 全幅のはじき（行の右端から左端まで。画面の端は使わない: iPad では、設定が真ん中に小さく出て、画面の端は行の外）。確認は出ず、行も残る
        let cell = app.cells.containing(.any, identifier: "settings.machine.A").firstMatch
        func swipeWholeRow() {
            cell.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))
                .press(forDuration: 0.1, thenDragTo: cell.coordinate(withNormalizedOffset: CGVector(dx: 0.0, dy: 0.5)))
        }
        XCTAssertGreaterThan(cell.frame.width, 300, "（前提）行の枠が取れていない: \(cell.frame)")
        swipeWholeRow()
        XCTAssertFalse(app.alerts.firstMatch.waitForExistence(timeout: 3), "全幅のはじきで、外すの確認が出た")
        XCTAssertTrue(rowA.exists, "全幅のはじきで、A が一覧から消えた")
        // はじきで出た「外す」→ 確認 →「やめる」で、A は残る
        let swipeA = app.descendants(matching: .any)["settings.swipeDelete.A"]
        XCTAssertTrue(waitHittable(swipeA, timeout: 10), "はじきで「外す」（settings.swipeDelete.A）が出ない")
        XCTAssertGreaterThanOrEqual(swipeA.frame.width, 44, "はじきの「外す」の幅が 44pt より小さい")
        XCTAssertGreaterThanOrEqual(swipeA.frame.height, 44, "はじきの「外す」の高さが 44pt より小さい")
        swipeA.tap()
        XCTAssertTrue(app.alerts.staticTexts["A を外しますか？"].firstMatch.waitForExistence(timeout: 10), "はじきの「外す」で確認が出ない")
        app.alerts.buttons["やめる"].firstMatch.tap()
        XCTAssertTrue(waitUntil(within: 10) { !app.alerts.firstMatch.exists }, "「やめる」で確認が閉じない")
        XCTAssertTrue(rowA.exists, "「やめる」で A が消えた")
        // もう一度はじき → 「外す」→ 確認の「外す」で、A が一覧から消える
        rowA.tap()
        swipeWholeRow()
        XCTAssertTrue(waitHittable(swipeA, timeout: 10), "もう一度のはじきで「外す」が出ない")
        swipeA.tap()
        XCTAssertTrue(app.alerts.staticTexts["A を外しますか？"].firstMatch.waitForExistence(timeout: 10), "2回目の確認が出ない")
        app.alerts.buttons["外す"].firstMatch.tap()
        XCTAssertTrue(waitUntil(within: 10) { !app.descendants(matching: .any)["settings.machine.A"].exists },
                      "確認の「外す」で、A が設定の一覧から消えない")
    }

    /// 文字が大きい時は、「外す」は指紋の下に置き、指紋は全部読める（前の行の文を狭めない）
    func testS15RowLayoutAtLargeText() throws {
        let f = fixtures
        try f.resetHost()
        try f.setBiometry(.approve)
        let first = f.launchFresh()
        try f.registerA(app: first)
        first.terminate()
        let app = XCUIApplication()
        app.launchEnvironment["IKESU_HOOK_DIR"] = f.hooksDirectory.path
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        app.launch()
        openSettings(app)
        let rowA = app.descendants(matching: .any)["settings.machine.A"]
        scrollInto(rowA, app)
        let fingerprintA = app.descendants(matching: .any)["settings.machine.fingerprint.A"]
        XCTAssertEqual(fingerprintA.label.filter { $0 == ":" }.count, 7, "指紋が全部出ていない: \(fingerprintA.label)")
        // 大きい文字でも、はじきの「外す」から確認まで行ける（行に「外す」のボタンは無い）
        let swipeA = revealSwipeDelete(app, row: settingsRowCell(app, "A"), swipeID: "settings.swipeDelete.A")
        XCTAssertTrue(swipeA.isHittable, "大きい文字で、はじきの「外す」（settings.swipeDelete.A）が出ない")
        swipeA.tap()
        XCTAssertTrue(app.alerts.staticTexts["A を外しますか？"].firstMatch.waitForExistence(timeout: 10), "大きい文字で、はじきの「外す」から確認が出ない")
        app.alerts.buttons["やめる"].firstMatch.tap()
    }

    /// PC の画面の一覧（切り替えの一覧）で、B を左へはじいて外す。確認の「やめる」では残り、確認の「外す」で一覧から消え、一覧は開いたまま（保存の文は出ない）
    func testS15ListSwipeRemoveKeepsTheListOpen() throws {
        let f = fixtures
        try f.resetHost()
        try f.setBiometry(.approve)
        let app = f.launchFresh()
        try f.registerAandB(app: app)
        waitForScreenReady(app)
        let machine = app.descendants(matching: .any)["screen.machine"]
        XCTAssertTrue(waitHittable(machine, timeout: 10), "PC 名（screen.machine）が押せない")
        machine.tap()
        let rowB = app.descendants(matching: .any)["screen.machine.B"]
        XCTAssertTrue(waitHittable(rowB, timeout: 10), "切り替えの一覧に B が出ない")
        let swipeB = revealSwipeDelete(app, row: rowB, swipeID: "screen.machine.swipeDelete.B")
        XCTAssertTrue(swipeB.isHittable, "一覧のはじきで「外す」（screen.machine.swipeDelete.B）が出ない")
        swipeB.tap()
        XCTAssertTrue(app.alerts.staticTexts["B を外しますか？"].firstMatch.waitForExistence(timeout: 10), "一覧のはじきの「外す」で確認が出ない")
        app.alerts.buttons["やめる"].firstMatch.tap()
        XCTAssertTrue(waitUntil(within: 10) { !app.alerts.firstMatch.exists }, "「やめる」で確認が閉じない")
        XCTAssertTrue(rowB.exists, "「やめる」で B が一覧から消えた")
        closeSwipe(app)   // はじきを閉じてから、もう一度はじく（一覧の行は、タップすると PC を替えるので閉じるのにタップしない）
        let swipeB2 = revealSwipeDelete(app, row: rowB, swipeID: "screen.machine.swipeDelete.B")
        XCTAssertTrue(swipeB2.isHittable, "もう一度のはじきで「外す」が出ない")
        swipeB2.tap()
        XCTAssertTrue(app.alerts.staticTexts["B を外しますか？"].firstMatch.waitForExistence(timeout: 10), "2回目の確認が出ない")
        app.alerts.buttons["外す"].firstMatch.tap()
        XCTAssertTrue(waitUntil(within: 10) { !app.descendants(matching: .any)["screen.machine.B"].exists },
                      "確認の「外す」で、B が一覧から消えない")
        // 一覧は開いたまま（閉じる・A の行が残る）。保存の失敗の文は出ない
        XCTAssertTrue(app.descendants(matching: .any)["screen.machines.close"].isHittable, "外した後に、一覧が閉じた")
        XCTAssertTrue(app.descendants(matching: .any)["screen.machine.A"].exists, "外した後に、A の行が無い")
        XCTAssertFalse(app.staticTexts["PC の一覧を保存できませんでした。もう一度試してください"].exists, "保存の失敗の文が出た")
    }

    /// PC の一覧で、行を長押しして入れ替える。保存を見る: 入れ替えた順番は、アプリを開き直しても残る（一番上の PC が、起動の時に選ばれる）。
    /// 順番: (1) B を A の上へ → 一覧は開いたまま、今見ている PC は A のまま。(2) 閉じて、開き直す → 上は B、一覧は B・A。
    /// (3) 上の B を A の下へ → 一覧は開いたまま、A・B。(4) 歯車の端（中心から 18pt 外）を押しても設定が開く。
    func testS15ListReorderKeepsTheCurrentPC() throws {
        let f = fixtures
        try f.resetHost()
        try f.setBiometry(.approve)
        let first = f.launchFresh()
        try f.registerAandB(app: first)
        waitForScreenReady(first)
        let machine = first.descendants(matching: .any)["screen.machine"]
        XCTAssertTrue(waitHittable(machine, timeout: 10), "PC 名（screen.machine）が押せない")
        machine.tap()
        let rowA = first.descendants(matching: .any)["screen.machine.A"]
        let rowB = first.descendants(matching: .any)["screen.machine.B"]
        XCTAssertTrue(waitHittable(rowB, timeout: 10), "切り替えの一覧に B が出ない")
        XCTAssertLessThan(rowA.frame.minY, rowB.frame.minY, "前提: 最初は A が上")

        // (1) B を長押しして A の上へ。一覧は開いたまま、今見ている PC は A のまま
        rowB.press(forDuration: 1.0, thenDragTo: rowA)
        XCTAssertTrue(waitUntil(within: 10) { rowB.frame.minY < rowA.frame.minY }, "長押しして動かすと、B が A より上に替わらない")
        XCTAssertTrue(first.descendants(matching: .any)["screen.machines.close"].isHittable, "動かした後に、一覧が閉じた")
        XCTAssertEqual(machine.label.filter { $0 != " " }, "A▾", "並べ替えで、今見ている PC が替わった: \(machine.label)")

        // (2) 閉じて、アプリを開き直す。一番上の B が最初に選ばれ、一覧も保存のとおり B・A
        first.buttons["screen.machines.close"].tap()
        XCTAssertTrue(waitHittable(machine, timeout: 10), "一覧を閉じた後に、PC 名が出ない")
        first.terminate()
        let app = XCUIApplication()
        app.launchEnvironment["IKESU_HOOK_DIR"] = f.hooksDirectory.path
        app.launch()
        waitForScreenReady(app)
        let machine2 = app.descendants(matching: .any)["screen.machine"]
        XCTAssertTrue(waitHittable(machine2, timeout: 10), "開き直した後に、PC 名が押せない")
        XCTAssertEqual(machine2.label.filter { $0 != " " }, "B▾", "起動し直すと、一番上の B が選ばれない（保存が残っていない）: \(machine2.label)")
        machine2.tap()
        let rowA2 = app.descendants(matching: .any)["screen.machine.A"]
        let rowB2 = app.descendants(matching: .any)["screen.machine.B"]
        XCTAssertTrue(waitHittable(rowB2, timeout: 10), "開き直した後の一覧に B が出ない")
        XCTAssertLessThan(rowB2.frame.minY, rowA2.frame.minY, "開き直すと、保存のとおり B が上")

        // (3) 上の行 B を A の下へ。一覧は開いたまま、A・B
        rowB2.press(forDuration: 1.0, thenDragTo: rowA2)
        XCTAssertTrue(waitUntil(within: 10) { rowA2.frame.minY < rowB2.frame.minY }, "上の行を下へ動かすと、A が上へ戻らない")
        XCTAssertTrue(app.descendants(matching: .any)["screen.machines.close"].isHittable, "下へ動かした後に、一覧が閉じた")

        // (4) 歯車は、丸の端の方（中心から 18pt 外）を押しても開く
        let gear = app.descendants(matching: .any)["screen.settings"]
        XCTAssertTrue(waitHittable(gear, timeout: 10), "歯車が押せない")
        let w = gear.frame.width
        gear.coordinate(withNormalizedOffset: CGVector(dx: (w / 2 + 18) / w, dy: 0.5)).tap()
        XCTAssertTrue(waitHittable(app.descendants(matching: .any)["settings.close"], timeout: 10), "中心から18pt外を押しても、設定が開かない")
    }

    /// 並べ替えの保存に失敗したら、行は元の上下に戻り、失敗の文が出る。起動し直しても、保存された順番（A が上）のまま
    func testS15ListReorderSaveFailureRestoresTheRows() throws {
        let f = fixtures
        try f.resetHost()
        try f.setBiometry(.approve)
        let first = f.launchFresh()
        try f.registerAandB(app: first)
        waitForScreenReady(first)
        let machine = first.descendants(matching: .any)["screen.machine"]
        XCTAssertTrue(waitHittable(machine, timeout: 10), "PC 名（screen.machine）が押せない")
        machine.tap()
        let rowA = first.descendants(matching: .any)["screen.machine.A"]
        let rowB = first.descendants(matching: .any)["screen.machine.B"]
        XCTAssertTrue(waitHittable(rowB, timeout: 10), "切り替えの一覧に B が出ない")
        XCTAssertLessThan(rowA.frame.minY, rowB.frame.minY, "前提: 最初は A が上")

        // 保存を失敗させる（受け渡しのフォルダに印を置く。試験用ビルドだけの入口）
        let flag = f.hooksDirectory.appendingPathComponent("machines.save.fail")
        try "1".write(to: flag, atomically: true, encoding: .utf8)
        rowB.press(forDuration: 1.0, thenDragTo: rowA)
        let failure = first.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "一覧を保存できませんでした")).firstMatch
        XCTAssertTrue(waitUntil(within: 15) { failure.exists }, "保存に失敗しても、失敗の文が出ない")
        Thread.sleep(forTimeInterval: 1.5)   // 並べ替えの動きが落ち着くのを待つ（見た目が元に戻るまで）
        XCTAssertLessThan(rowA.frame.minY, rowB.frame.minY, "保存に失敗したのに、行の上下が動いたまま（元に戻らない）")
        XCTAssertTrue(first.descendants(matching: .any)["screen.machines.close"].isHittable, "失敗の後も、一覧が開いたまま")

        // 印を外して閉じ、起動し直す。保存された順番（A が上）のまま
        try FileManager.default.removeItem(at: flag)
        first.buttons["screen.machines.close"].tap()
        XCTAssertTrue(waitHittable(machine, timeout: 10), "一覧を閉じた後に、PC 名が出ない")
        first.terminate()
        let app = XCUIApplication()
        app.launchEnvironment["IKESU_HOOK_DIR"] = f.hooksDirectory.path
        app.launch()
        waitForScreenReady(app)
        let machine2 = app.descendants(matching: .any)["screen.machine"]
        XCTAssertTrue(waitHittable(machine2, timeout: 10), "開き直した後に、PC 名が押せない")
        XCTAssertEqual(machine2.label.filter { $0 != " " }, "A▾", "保存は変わっていない（一番上の A が選ばれる）: \(machine2.label)")
    }

    /// 切り替えの確かめが出ている間: A をはじくと、外すの確認の題は「A を外しますか？」（やめる で残る）。行を長押しして動かしても、順番は変わらない
    /// 順番: 並べ替えで B・A（見ているのは A）→ 閉じて下書きを打つ → B を押して確かめを出す → その下の A をはじく → やめる → 長押しで A を B の上へ動かしても、B・A のまま
    func testS15SwitchConfirmKeepsSwipeAskingAndBlocksReorder() throws {
        let f = fixtures
        try f.resetHost()
        try f.setBiometry(.approve)
        let app = f.launchFresh()
        try f.registerAandB(app: app)
        waitForScreenReady(app)
        let machine = app.descendants(matching: .any)["screen.machine"]
        XCTAssertTrue(waitHittable(machine, timeout: 10), "PC 名（screen.machine）が押せない")
        machine.tap()
        XCTAssertTrue(waitHittable(app.descendants(matching: .any)["screen.machine.B"], timeout: 10), "一覧に B が出ない")
        // 並べ替えで B を A の上へ（見ているのは A のまま）
        app.descendants(matching: .any)["screen.machine.B"].press(forDuration: 1.0, thenDragTo: app.descendants(matching: .any)["screen.machine.A"])
        XCTAssertTrue(waitUntil(within: 10) { app.descendants(matching: .any)["screen.machine.B"].frame.minY < app.descendants(matching: .any)["screen.machine.A"].frame.minY }, "前提: B を A の上へ動かせない")
        app.descendants(matching: .any)["screen.machines.close"].tap()
        XCTAssertTrue(waitHittable(machine, timeout: 10), "一覧を閉じた後に、PC 名が出ない")
        // 下書きを打つ（送っていない文字がある時に、別の PC へ替えようとすると確かめが出る）
        let input = app.descendants(matching: .any)["screen.input"]
        XCTAssertTrue(waitHittable(input, timeout: 10), "入力欄が押せない")
        input.tap()
        input.typeText("x")
        machine.tap()
        let rowB = app.descendants(matching: .any)["screen.machine.B"]
        let rowA = app.descendants(matching: .any)["screen.machine.A"]
        XCTAssertTrue(waitHittable(rowB, timeout: 10), "一覧に B が出ない（2回目）")
        // B を押す → 確かめが出る（B の下に、文・切り替える・やめる）
        rowB.tap()
        let confirm = app.descendants(matching: .any)["screen.machines.confirm"]
        XCTAssertTrue(waitHittable(confirm, timeout: 10), "下書きがあるのに、確かめが出ない")
        // その下の A をはじく → 外すの確認の題は「A を外しますか？」
        let swipeA = revealSwipeDelete(app, row: rowA, swipeID: "screen.machine.swipeDelete.A")
        XCTAssertTrue(waitHittable(swipeA, timeout: 10), "確かめの下の A を、はじいても「外す」が出ない")
        swipeA.tap()
        XCTAssertTrue(app.alerts.staticTexts["A を外しますか？"].firstMatch.waitForExistence(timeout: 10), "確かめの間にはじくと、「A を外しますか？」が出ない")
        app.alerts.buttons["やめる"].firstMatch.tap()
        XCTAssertTrue(waitUntil(within: 10) { !app.alerts.firstMatch.exists }, "「やめる」で確認が閉じない")
        XCTAssertTrue(app.descendants(matching: .any)["screen.machine.A"].exists, "「やめる」で A が消えた")
        XCTAssertTrue(confirm.exists, "はじいた後も、確かめが残っていない")
        // 確かめの間は、行を長押しして動かしても順番は変わらない（A を B の上へ）
        let a = app.descendants(matching: .any)["screen.machine.A"]
        let b = app.descendants(matching: .any)["screen.machine.B"]
        a.press(forDuration: 1.0, thenDragTo: b)
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertLessThan(b.frame.minY, a.frame.minY, "確かめの間に動いて、順番が変わった（B・A のまま）")
    }

    /// 一覧の中の物を見えるまで送る（UITests/Shared の関数だけを使う）
    private func scrollInto(_ element: XCUIElement, _ app: XCUIApplication) {
        let limit = Date().addingTimeInterval(60)
        var found = false
        while !found && Date() < limit {
            found = scrollIntoView(element, in: app, maxSwipes: 1)
        }
        XCTAssertTrue(found, "一覧の中に \(element.identifier) が見えない")
    }

    /// 認証の記録（HookOperateKey が署名を求められるたびに1行足す）の行数
    private func biometryLineCount(_ f: Fixtures) -> Int {
        let url = f.hooksDirectory.appendingPathComponent("biometry.log")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
        return text.split(separator: "\n").count
    }

}
