import XCTest

/// キーボードを閉じる決まり（設計 6.3）の通し試験。本物の PC と中継を使う（E1 だけが流す）。
/// (a) 端末のなぞりで、キーボードが閉じ、打った文字が残り、端末が広がり、残った文字が PC に届く。
/// (b) 判断の詳細のコメントの欄で、本文をなぞると閉じ、コメントの文字が残る。
/// (c) 設定の接続情報の欄で、一覧をなぞると閉じ、欄の文字が残る。
/// (d) 押しただけ・2回押しでは、閉じない。
/// 写真は、試験の途中で XCTAttachment（画面全体の静止画）として残る。試験の後、.build の結果から取り出す。
@MainActor
final class KeyboardDismissE2ETests: E2ECase {
    private var fixtures: Fixtures {
        Fixtures(bridge: bridge, directory: e2eDirectory)
    }

    /// 起こして登録し、送れる状態まで待つ
    private func startRegistered() throws -> XCUIApplication {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()
        try fixtures.registerA(app: app)
        waitForScreenReady(app)
        return app
    }

    /// 写真（画面全体の静止画）を、試験の結果に残す
    private func photo(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// ⏎ を押す（押せるまで待つ）
    private func tapEnter(_ app: XCUIApplication) {
        let enter = element(app, "screen.enter")
        XCTAssertTrue(waitHittable(enter), "⏎ が押せない")
        enter.tap()
    }

    /// 1行ずつの中身（末尾の空行を除く）
    private func lines(_ text: String?) -> [String] {
        guard let text else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    /// PC で cat を始め、入力欄に文字を打てる状態にする（なぞりの後に打った文字を PC が受けるかを見るため）
    private func startCatOnPC(_ app: XCUIApplication, file: String) {
        let input = element(app, "screen.input")
        input.tap()
        input.typeText("cat > ~/\(file)")
        let enter = element(app, "screen.enter")
        enter.tap()
        enter.tap()
        XCTAssertTrue(waitUntil(within: 20) { self.pcText("A", file) != nil }, "PC 側で cat が始まらない（\(file)）")
    }

    /// (a) 端末をなぞる → キーボードが閉じ、文字が残り、端末が広がり、Enter で文字が PC に届く
    func testTerminalDragClosesKeyboardKeepsTextAndSendsIt() throws {
        let app = try startRegistered()
        let file = "kb-a.txt"
        startCatOnPC(app, file: file)

        let input = element(app, "screen.input")
        input.tap()
        input.typeText("keep")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "キーボードが出ない")
        let terminal = element(app, "screen.terminal")
        let shownHeight = terminal.frame.height
        photo("kb-a-1-keyboard-shown")

        let start = terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -120)), withVelocity: .slow, thenHoldForDuration: 0.3)
        photo("kb-a-2-after-drag")

        XCTAssertTrue(waitGone(app.keyboards.firstMatch, timeout: 10), "なぞっても、キーボードが閉じない")
        XCTAssertEqual(input.value as? String, "keep", "閉じた後、打った文字が残っていない")
        XCTAssertTrue(waitUntil(within: 15) { terminal.frame.height > shownHeight },
                      "閉じた後も、端末が広がらない（大きさの止めが解けていない）: \(shownHeight) → \(terminal.frame.height)")
        photo("kb-a-3-after-resize")

        tapEnter(app)   // 文字だけを送る（改行は付かない）
        tapEnter(app)   // 欄が空の Enter が、改行を送る（S06 と同じ決まり）
        let arrived = waitUntil(within: 20) { self.lines(self.pcText("A", file)).contains("keep") }
        photo("kb-a-4-after-enter")
        XCTAssertTrue(arrived, "残した文字が PC に届かない: PC=\(self.pcText("A", file) ?? "無い") 入力欄=\((input.value as? String) ?? "nil")")
    }

    /// (d) 短く押しただけでは、キーボードを閉じない（2回押しは、ペインのメニューを出すので、ここでは使わない）
    func testShortPressKeepsKeyboard() throws {
        let app = try startRegistered()
        let input = element(app, "screen.input")
        input.tap()
        input.typeText("x")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "キーボードが出ない")
        let terminal = element(app, "screen.terminal")
        photo("kb-d-0-before-tap")
        terminal.tap()
        XCTAssertFalse(waitGone(app.keyboards.firstMatch, timeout: 3), "短く押しただけで、キーボードが閉じた")
        photo("kb-d-1-after-tap")
        XCTAssertEqual(input.value as? String, "x", "押した後、打った文字が残っていない")
    }

    /// (b) 判断の詳細のコメントの欄。本文をなぞると閉じ、コメントの文字が残る
    func testDecisionCommentScrollClosesKeyboardKeepsComment() throws {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()
        try fixtures.registerA(app: app)
        try fixtures.ask("s5-1")
        let ask = Fixtures.asks["s5-1"]!
        XCTAssertTrue(try fixtures.waitForPending(title: ask.title, pc: "A", within: 30), "判断待ちが list A に出ない")
        XCTAssertTrue(element(app, "mark.screen.accepts").waitForExistence(timeout: 30), "画面が次の入力を受けられる状態にならない")
        XCTAssertTrue(openDecisionDetail(app, title: ask.title), "判断の詳細が出ない")
        XCTAssertTrue(waitHittable(bodyMarker(ask.marker, in: app), timeout: 30), "本文が出ない")
        let comment = element(app, "decisions.comment")
        let detailScroll = app.scrollViews.containing(.any, identifier: "decisions.comment").firstMatch
        XCTAssertTrue(scrollIntoView(comment, in: detailScroll, maxSwipes: 30), "コメントの欄が出ない")
        comment.tap()
        comment.typeText("kept")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "キーボードが出ない")
        photo("kb-b-1-comment-keyboard")

        // 本文の上（キーボードより上）から、上へなぞる
        let from = bodyMarker(ask.marker, in: app).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -160)), withVelocity: .slow, thenHoldForDuration: 0.3)
        photo("kb-b-2-after-scroll")

        XCTAssertTrue(waitGone(app.keyboards.firstMatch, timeout: 10), "本文をなぞっても、コメントのキーボードが閉じない")
        XCTAssertTrue(((comment.value as? String) ?? "").contains("kept"), "閉じた後、コメントの文字が残っていない: \(comment.value as? String ?? "nil")")
    }

    /// (c) 設定の接続情報の欄。一覧をなぞると閉じ、欄の文字が残る
    func testSettingsLinkFieldScrollClosesKeyboardKeepsText() throws {
        let app = try startRegistered()
        fixtures.openSettings(app)
        let link = element(app, "settings.linkInput")
        XCTAssertTrue(scrollIntoView(link, in: app), "接続情報の欄（settings.linkInput）が出ない")
        link.tap()
        link.typeText("abc")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "キーボードが出ない")
        photo("kb-c-1-settings-keyboard")

        // キーボードより上の所から、上へなぞる（キーボードの下の部品から始めると、一覧が動かない）
        let from = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -160)), withVelocity: .slow, thenHoldForDuration: 0.3)
        photo("kb-c-2-after-scroll")

        XCTAssertTrue(waitGone(app.keyboards.firstMatch, timeout: 10), "設定の一覧をなぞっても、キーボードが閉じない")
        XCTAssertTrue(((link.value as? String) ?? "").contains("abc"), "閉じた後、欄の文字が残っていない")
    }
}
