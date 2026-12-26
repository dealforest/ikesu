import XCTest

/// S6 画面を開いて打つ・S7 ikesu のメニューとダイアログ（設計 9.3 の S6・S7、手順の表）。
/// 初めの状態: A に登録済み・認証は approve。PC の出力は見張りの read（A の HOME のファイル）で確かめる。
@MainActor
final class S06ScreenTests: E2ECase {
    private var fixtures: Fixtures {
        Fixtures(bridge: bridge, directory: e2eDirectory)
    }

    /// 入力欄の値が空（値の表示は、空のとき案内の文を返すことがあるので、両方を空とみなす）
    private func assertInputEmpty(_ app: XCUIApplication, _ note: String) {
        let input = element(app, "screen.input")
        let value = (input.value as? String) ?? ""
        XCTAssertTrue(value.isEmpty || value == sendablePlaceholder, "入力欄が空でない（\(note)）: \(value)")
    }

    /// 1行ずつの中身（末尾の空行を除く）
    private func lines(_ text: String?) -> [String] {
        guard let text else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    /// 入力欄に文字を打って、⏎ のボタンで送る（文字だけ。改行は付かない）
    private func typeIntoInput(_ app: XCUIApplication, _ text: String) {
        let input = element(app, "screen.input")
        input.tap()
        input.typeText(text)
    }

    private func tapEnter(_ app: XCUIApplication) {
        let enter = element(app, "screen.enter")
        XCTAssertTrue(enter.isHittable, "⏎ が押せない")
        enter.tap()
    }

    /// 起こして登録し、送れる状態まで待つ（S6・S7 の初めの状態）
    private func startRegisteredApp(approve: Bool = true) throws -> XCUIApplication {
        try fixtures.resetHost()
        try fixtures.setBiometry(approve ? .approve : .wait)
        try fixtures.setHookFile("speech", "echo voi")  // 🎤 の文字起こし（差し込み口。起こす前に書く）
        let app = fixtures.launchFresh()
        try fixtures.registerA(app: app)
        waitForScreenReady(app)
        return app
    }

    // MARK: - S6 画面を開いて打つ

    // 標準の上限（30秒）を超える理由（slow-tests.d/T29.txt に親が書く理由と同じ）: 1行ごとに入力欄へ打って送り、PC 側のファイルができるのを待つ。画面のキーボードの記号の面へ行って1字ずつ押す。音声は録音の開始と停止を待つ
    func testS6TypingAndKeys() throws {
        let app = try startRegisteredApp()
        let s6 = "s6.txt"

        // 行 1: `echo on` → Enter（文字だけ）、`e >> ~/s6.txt` → Enter → 空の Enter。`two` も同じ形
        typeIntoInput(app, "echo on")
        tapEnter(app)
        assertInputEmpty(app, "1 の文字を送った後")
        typeIntoInput(app, "e >> ~/s6.txt")
        tapEnter(app)
        tapEnter(app)
        XCTAssertTrue(waitUntil(within: 20) { self.lines(self.pcText("A", s6)).contains("one") },
                      "PC 側の s6.txt に one の行が出ない: \(pcText("A", s6) ?? "無い")")

        typeIntoInput(app, "echo tw")
        tapEnter(app)
        typeIntoInput(app, "o >> ~/s6.txt")
        tapEnter(app)
        tapEnter(app)
        XCTAssertTrue(waitUntil(within: 20) { self.lines(self.pcText("A", s6)).contains("two") },
                      "PC 側の s6.txt に two の行が出ない")

        // 行 2: `echo "--'" >> ~/s6.txt`。最初の4つ（" - - '）は画面のキーボードのキーを1つずつ押す
        typeIntoInput(app, "echo ")
        let more = app.keyboards.keys["more"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 10), "画面のキーボードの「more」が出ない（記号の面へ行けない）")
        more.tap()
        for key in ["\"", "-", "-", "'"] {
            let k = app.keyboards.keys[key].firstMatch
            XCTAssertTrue(k.waitForExistence(timeout: 5), "キー \(key) が出ない")
            k.tap()
        }
        typeIntoInput(app, "\" >> ~/s6.txt")
        tapEnter(app)
        tapEnter(app)
        XCTAssertTrue(waitUntil(within: 20) { self.lines(self.pcText("A", s6)).contains("--'") },
                      "PC 側の行が --' にならない（iOS の変換が入った可能性）: \(pcText("A", s6) ?? "無い")")

        // 行 3: sleep を動かす。文字の後と空の欄の Enter は Return（typeText("\n")）で打つ
        let input = element(app, "screen.input")
        input.typeText("touch ~/s6.started; sleep 30 && echo late >> ~/s6.txt")
        input.typeText("\n")
        XCTAssertTrue(element(app, "screen.keyboard.hide").waitForExistence(timeout: 5), "Return の後にフォーカスが残っていない")
        input.typeText("\n")
        XCTAssertTrue(waitUntil(within: 20) { (try? self.bridge.run(["read", "A", "s6.started"]))?.rc == 0 },
                      "PC 側に s6.started ができない（sleep が動いていない）")

        // 行 4・5: 段を開き、CTRL → c（Ctrl+C で sleep を止める）
        let handle = element(app, "screen.keys.handle")
        XCTAssertTrue(handle.waitForExistence(timeout: 5), "追加のキーの取っ手（screen.keys.handle）が無い")
        if handle.label == "キーを開く" { handle.tap() }
        let ctrl = element(app, "screen.key.CTRL")
        XCTAssertTrue(ctrl.waitForExistence(timeout: 5) && ctrl.isHittable, "CTRL が押せない")
        ctrl.tap()
        typeIntoInput(app, "c")

        // 行 6: echo after（Ctrl は付かない）
        typeIntoInput(app, "echo after >> ~/s6.txt")
        tapEnter(app)
        tapEnter(app)
        XCTAssertTrue(waitUntil(within: 5) { self.lines(self.pcText("A", s6)).contains("after") },
                      "Ctrl+C の後の after の行が、5秒のうちに足されない: \(self.pcText("A", s6) ?? "無い") 欄: \((element(app, "screen.input").value as? String) ?? "nil")")

        // 行 7・8: 🎤 を押して録音中 → もう一度押して待機
        assertInputEmpty(app, "🎤 の前")
        let voice = element(app, "screen.voice")
        XCTAssertTrue(voice.waitForExistence(timeout: 5) && voice.isHittable, "🎤 が押せない")
        voice.tap()
        XCTAssertTrue(waitUntil(within: 10) { (voice.value as? String) == "録音中" }, "🎤 が録音中にならない: \((voice.value as? String) ?? "nil")")
        voice.tap()
        XCTAssertTrue(waitUntil(within: 20) { (voice.value as? String) == "待機" }, "🎤 が待機に戻らない: \((voice.value as? String) ?? "nil")")

        // 行 9: voice の行がまだ無いことを見てから、ce >> ~/s6.txt を打って送る（音声の文字は入力欄に入らない）
        XCTAssertFalse(lines(pcText("A", s6)).contains("voice"), "音声の文字が、送る前に PC へ届いている")
        assertInputEmpty(app, "🎤 の後")
        typeIntoInput(app, "ce >> ~/s6.txt")
        tapEnter(app)
        tapEnter(app)
        XCTAssertTrue(waitUntil(within: 20) { self.lines(self.pcText("A", s6)).contains("voice") },
                      "PC 側の s6.txt に voice の行が出ない")

        // 最後に、全部の行を見る（late は、Ctrl+C の後に出ない。30秒の sleep は待たない）
        let got = lines(pcText("A", s6))
        XCTAssertEqual(got, ["one", "two", "--'", "after", "voice"], "s6.txt の行が違う")
    }

    // MARK: - S7 ikesu のメニューとダイアログ

    /// PC の画面の開いた回数（見張りの screen-opens）。開き直しの記録の数
    private func screenOpens() -> Int {
        Int((try? bridge.run(["screen-opens", "A"]).out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? "") ?? -1
    }

    /// PC のペインの一覧（見張りの pane-list）の文字
    private func paneList() -> String {
        (try? bridge.run(["pane-list", "A"]).out) ?? ""
    }

    /// 端末の真ん中を長押し →「右クリック」で、ペインのメニュー（シート）を開く
    private func openPaneMenu(_ app: XCUIApplication) {
        let terminal = element(app, "screen.terminal")
        XCTAssertTrue(terminal.waitForExistence(timeout: 10), "端末（screen.terminal）が出ない")
        terminal.press(forDuration: 1.0)
        let rightClick = element(app, "termMenu.rightClick")
        XCTAssertTrue(rightClick.waitForExistence(timeout: 10), "長押しのメニューの「右クリック」が出ない")
        rightClick.tap()
        XCTAssertTrue(element(app, "nativeMenu.item.0").waitForExistence(timeout: 20), "PC のメニュー（nativeMenu.item.0）が出ない")
    }

    /// 「Rename pane」の行（名前の文字で探す。番号は PC の並びで決まる）
    private func renameItem(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'nativeMenu.item.' AND label CONTAINS 'Rename pane'"))
            .firstMatch
    }

    /// 「Rename pane」を選んで、ダイアログ（欄）が出るまで待つ
    private func chooseRename(_ app: XCUIApplication) {
        let item = renameItem(app)
        XCTAssertTrue(item.waitForExistence(timeout: 10), "「Rename pane」の行が無い")
        if !item.isHittable { scrollIntoView(item, in: app) }  // 一覧の中の行は、見えるまで送る（UITests/Shared の関数）
        item.tap()
        XCTAssertTrue(element(app, "nativeDialog.input").waitForExistence(timeout: 20), "名前を入れる欄（nativeDialog.input）が出ない")
    }

    /// 取り消し・決定の後に、PC の合図が済んで次を送れること（目印 mark.screen.accepts・入力欄の案内・PC の画面の開いた数）
    private func assertBackToTerminal(_ app: XCUIApplication, opensBefore: Int) {
        let menu = element(app, "screen.menu")
        XCTAssertTrue(waitUntil(within: 20) { menu.isHittable }, "端末が前に戻らない（screen.menu が押せない）")
        XCTAssertTrue(element(app, "mark.screen.accepts").waitForExistence(timeout: 20), "PC の合図が済まない（mark.screen.accepts が無い）")
        let input = element(app, "screen.input")
        XCTAssertTrue(waitUntil(within: 20) { input.placeholderValue == sendablePlaceholder }, "入力欄の案内が、送れるときの文にならない")
        XCTAssertEqual(screenOpens(), opensBefore, "3秒の開き直しで先へ進んだ（画面を開いた記録が増えた）")
    }

    /// S7 の1行目〜5行目（iPhone・iPad）。ペインは1つで、名前が付いていない
    // 標準の上限（30秒）を超える理由（slow-tests.d/T29.txt に親が書く理由と同じ）: ペインのメニューとダイアログを4回開閉する。取り消しと決定のあと、PC の合図と画面の開き直しの数を待つ
    func testS7MenuAndDialog() throws {
        let app = try startRegisteredApp()
        let opens0 = screenOpens()

        // 行 1: 端末の真ん中を長押し →「右クリック」で、ペインのメニュー（シート）を開く
        openPaneMenu(app)

        // 行 2: 「Rename pane」を選ぶ → ダイアログが出る
        chooseRename(app)

        // 行 3: ボタンの名前と欄（空）を見て、欄に別の名前を入れ、書いている途中のままシートを下へ払う（取り消し）
        let ok = element(app, "nativeDialog.ok")
        let cancel = element(app, "nativeDialog.cancel")
        XCTAssertEqual(ok.label, "rename", "決定のボタンの名前が PC の付けたものでない")
        XCTAssertEqual(cancel.label, "cancel", "取り消しのボタンの名前が PC の付けたものでない")
        let field = element(app, "nativeDialog.input")
        XCTAssertTrue(((field.value as? String) ?? "").isEmpty, "取り消しの時、欄が空でない")
        field.tap()
        field.typeText("cancel-name")
        swipeSheetDown(in: app, until: field)
        assertBackToTerminal(app, opensBefore: opens0)
        XCTAssertFalse(paneList().contains("cancel-name"), "取り消したのに、PC のペインの名前が変わった")

        // 行 4: 同じ道でダイアログを出し、欄が空なのを見て、名前を入れて決定
        openPaneMenu(app)
        chooseRename(app)
        let field2 = element(app, "nativeDialog.input")
        XCTAssertTrue(((field2.value as? String) ?? "").isEmpty, "ダイアログの欄が空でない（前の回の文字が残った）")
        field2.tap()
        field2.typeText("s7-ok")
        element(app, "nativeDialog.ok").tap()
        assertBackToTerminal(app, opensBefore: opens0)
        XCTAssertTrue(waitUntil(within: 20) { self.paneList().contains("s7-ok") }, "決定した名前が、PC のペインの一覧に出ない")

        // 行 5: メニューを開き、区切りの行を押してから、選ばずに閉じ、echo closed を打つ
        openPaneMenu(app)
        let separator = element(app, "nativeMenu.item.2")
        XCTAssertTrue(separator.waitForExistence(timeout: 10), "区切りの行（nativeMenu.item.2）が無い")
        let before = paneList()
        separator.tap()
        XCTAssertTrue(element(app, "nativeMenu.item.0").exists, "区切りの行を押したら、メニューが閉じた（nativeMenu.item.2 の存在: \(separator.exists)、画面の部品: \(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'nativeMenu.'")).count)）")
        XCTAssertEqual(paneList(), before, "区切りの行を押して、PC のペインの一覧が変わった")
        swipeSheetDown(in: app, until: element(app, "nativeMenu.item.0"))
        assertBackToTerminal(app, opensBefore: opens0)
        let input = element(app, "screen.input")
        input.tap()
        input.typeText("echo closed >> ~/s7.txt")
        let enter = element(app, "screen.enter")
        enter.tap()
        enter.tap()
        XCTAssertTrue(waitUntil(within: 20) { (try? self.bridge.run(["read", "A", "s7.txt"]).out)?.contains("closed") == true },
                      "選ばずに閉じた後、PC 側の s7.txt に closed の行が出ない")
    }

    /// S7 の横向き（iPhone だけ）: 横向きにして、追加のキーの3段を開き、同じ道でダイアログを出し、欄を押して、名前を入れて決定
    // 標準の上限（30秒）を超える理由（slow-tests.d/T29.txt に親が書く理由と同じ）: 横向きにしてキーの段を開き、ダイアログの欄のキーボードで端末の高さが変わらないことを、画面の大きさの変化を待って見る
    func testS7LandscapeDialog() throws {
        let app = try startRegisteredApp()
        let opens0 = screenOpens()
        XCTAssertTrue(element(app, "mark.screen.accepts").waitForExistence(timeout: 20), "横にする前に、PC の合図（mark.screen.accepts）が画面に無い")
        XCUIDevice.shared.orientation = .landscapeLeft

        let handle = element(app, "screen.keys.handle")
        XCTAssertTrue(handle.waitForExistence(timeout: 10), "追加のキーの取っ手（screen.keys.handle）が無い")
        if handle.label == "キーを開く" { handle.tap() }

        openPaneMenu(app)
        chooseRename(app)
        let terminal = element(app, "screen.terminal")
        let heightBefore = terminal.frame.height
        let field = element(app, "nativeDialog.input")
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 20), "欄を押したのに、画面のキーボードが出ない")
        XCTAssertEqual(terminal.frame.height, heightBefore, "シートの欄のキーボードで、後ろの端末の高さが変わった（前 \(heightBefore)・今 \(terminal.frame.height)）")
        field.typeText("land-ok")
        element(app, "nativeDialog.ok").tap()
        assertBackToTerminal(app, opensBefore: opens0)
        XCTAssertTrue(waitUntil(within: 20) { self.paneList().contains("land-ok") }, "横向きで決めた名前が、PC のペインの一覧に出ない")
    }

    /// S7 の6行目（iPad だけ）: 端末の1行目・左から6文字目を長押し → 無効な行（3・4・5 番目）は選べない
    // 標準の上限（30秒）を超える理由（slow-tests.d/T29.txt に親が書く理由と同じ）: PC の stty size を読んでから、端末の1字の位置を長押しする。無効な行を3つ押して、閉じないのを待つ
    func testS7IPadTabMenu() throws {
        let app = try startRegisteredApp()
        let opens0 = screenOpens()

        // 列と行の数（PC の stty size）から、1字の大きさを決める
        let input = element(app, "screen.input")
        input.tap()
        input.typeText("stty size > ~/s7.size")
        let enter = element(app, "screen.enter")
        enter.tap()
        enter.tap()
        XCTAssertTrue(waitUntil(within: 20) { (try? self.bridge.run(["read", "A", "s7.size"]))?.rc == 0 }, "PC 側に s7.size ができない")
        let parts = ((try? bridge.run(["read", "A", "s7.size"]).out) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
        XCTAssertEqual(parts.count, 2, "stty size の出力の形が違う")
        let rows = Double(parts[0]) ?? 0
        let cols = Double(parts[1]) ?? 0
        XCTAssertGreaterThan(rows * cols, 0, "端末の行・列が読めない")

        let terminal = element(app, "screen.terminal")
        XCTAssertTrue(terminal.waitForExistence(timeout: 10), "端末（screen.terminal）が出ない")
        let frame = terminal.frame
        let cellWidth = frame.width / CGFloat(cols)
        let cellHeight = frame.height / CGFloat(rows)
        let target = terminal.coordinate(withNormalizedOffset: CGVector(dx: (cellWidth * 5.5) / frame.width,
                                                                        dy: (cellHeight * 0.5) / frame.height))
        target.press(forDuration: 1.0)
        let rightClick = element(app, "termMenu.rightClick")
        XCTAssertTrue(rightClick.waitForExistence(timeout: 10), "長押しのメニューの「右クリック」が出ない")
        rightClick.tap()
        XCTAssertTrue(element(app, "nativeMenu.item.3").waitForExistence(timeout: 20), "タブのメニュー（nativeMenu.item.3）が出ない")

        // 無効な行（3・4・5 番目）を押しても、選ばれず、シートは出たまま
        let before = paneList()
        for index in [3, 4, 5] {
            element(app, "nativeMenu.item.\(index)").tap()
            XCTAssertTrue(element(app, "nativeMenu.item.\(index)").exists && element(app, "nativeMenu.item.3").exists, "無効な行（\(index)）を押したら、メニューが閉じた")
        }
        XCTAssertEqual(paneList(), before, "無効な行を押して、PC のペインの一覧が変わった")
        swipeSheetDown(in: app, until: element(app, "nativeMenu.item.3"))
        assertBackToTerminal(app, opensBefore: opens0)
    }
}
