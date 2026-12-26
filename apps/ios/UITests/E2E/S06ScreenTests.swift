import XCTest

/// S6 画面を開いて打つ・S7 ikesu のメニューとダイアログ（設計 9.3 の S6・S7、手順の表）。
/// 初めの状態: A に登録済み・認証は approve。PC の出力は見張りの read（A の HOME のファイル）で確かめる。
@MainActor
final class S06ScreenTests: E2ECase {
    private var fixtures: Fixtures {
        Fixtures(bridge: bridge, directory: e2eDirectory)
    }

    /// 入力欄の案内が「送れるとき」の文（ScreenStatus.inputPlaceholder の canInput の文）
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

    /// 入力欄が、送れるときの案内になるまで待つ（登録の後、画面が開くまでは Enter が送られない）
    private func waitForSendable(_ app: XCUIApplication) {
        let input = element(app, "screen.input")
        XCTAssertTrue(input.waitForExistence(timeout: 20), "入力欄（screen.input）が出ない")
        XCTAssertTrue(waitUntil(20) { input.placeholderValue == self.sendableHint },
                      "入力欄の案内が、送れるときの文にならない: \(input.placeholderValue ?? "nil")")
    }

    /// 入力欄の値が空（値の表示は、空のとき案内の文を返すことがあるので、両方を空とみなす）
    private func assertInputEmpty(_ app: XCUIApplication, _ note: String) {
        let input = element(app, "screen.input")
        let value = (input.value as? String) ?? ""
        XCTAssertTrue(value.isEmpty || value == sendableHint, "入力欄が空でない（\(note)）: \(value)")
    }

    /// PC の HOME のファイルを読む（無ければ nil）
    private func pcText(_ pc: String, _ path: String) -> String? {
        guard let r = try? bridge.run(["read", pc, path]), r.rc == 0 else { return nil }
        return r.out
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
        waitForSendable(app)
        return app
    }

    // MARK: - S6 画面を開いて打つ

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
        XCTAssertTrue(waitUntil(20) { self.lines(self.pcText("A", s6)).contains("one") },
                      "PC 側の s6.txt に one の行が出ない: \(pcText("A", s6) ?? "無い")")

        typeIntoInput(app, "echo tw")
        tapEnter(app)
        typeIntoInput(app, "o >> ~/s6.txt")
        tapEnter(app)
        tapEnter(app)
        XCTAssertTrue(waitUntil(20) { self.lines(self.pcText("A", s6)).contains("two") },
                      "PC 側の s6.txt に two の行が出ない")

        // 行 2: `echo "--'" >> ~/s6.txt`。最初の4つ（" - - '）は画面のキーボードのキーを1つずつ押す
        typeIntoInput(app, "echo ")
        let more = app.keyboards.keys["more"]
        XCTAssertTrue(more.waitForExistence(timeout: 10), "画面のキーボードの「more」が出ない（記号の面へ行けない）")
        more.tap()
        for key in ["\"", "-", "-", "'"] {
            let k = app.keyboards.keys[key]
            XCTAssertTrue(k.waitForExistence(timeout: 5), "キー \(key) が出ない")
            k.tap()
        }
        typeIntoInput(app, "\" >> ~/s6.txt")
        tapEnter(app)
        tapEnter(app)
        XCTAssertTrue(waitUntil(20) { self.lines(self.pcText("A", s6)).contains("--'") },
                      "PC 側の行が --' にならない（iOS の変換が入った可能性）: \(pcText("A", s6) ?? "無い")")

        // 行 3: sleep を動かす。文字の後と空の欄の Enter は Return（typeText("\n")）で打つ
        let input = element(app, "screen.input")
        input.typeText("touch ~/s6.started; sleep 30; echo late >> ~/s6.txt")
        input.typeText("\n")
        XCTAssertTrue(element(app, "screen.keyboard.hide").waitForExistence(timeout: 5), "Return の後にフォーカスが残っていない")
        input.typeText("\n")
        XCTAssertTrue(waitUntil(20) { (try? self.bridge.run(["read", "A", "s6.started"]))?.rc == 0 },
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
          XCTAssertTrue(waitUntil(5) { self.lines(self.pcText("A", s6)).contains("after") },
                      "Ctrl+C の後の after の行が、5秒のうちに足されない: \(self.pcText("A", s6) ?? "無い") 欄: \((self.element(app, "screen.input").value as? String) ?? "nil")")

        // 行 7・8: 🎤 を押して録音中 → もう一度押して待機
        assertInputEmpty(app, "🎤 の前")
        let voice = element(app, "screen.voice")
        XCTAssertTrue(voice.waitForExistence(timeout: 5) && voice.isHittable, "🎤 が押せない")
        voice.tap()
        XCTAssertTrue(waitUntil(10) { (voice.value as? String) == "録音中" }, "🎤 が録音中にならない: \((voice.value as? String) ?? "nil")")
        voice.tap()
        XCTAssertTrue(waitUntil(20) { (voice.value as? String) == "待機" }, "🎤 が待機に戻らない: \((voice.value as? String) ?? "nil")")

        // 行 9: voice の行がまだ無いことを見てから、ce >> ~/s6.txt を打って送る（音声の文字は入力欄に入らない）
        XCTAssertFalse(lines(pcText("A", s6)).contains("voice"), "音声の文字が、送る前に PC へ届いている")
        assertInputEmpty(app, "🎤 の後")
        typeIntoInput(app, "ce >> ~/s6.txt")
        tapEnter(app)
        tapEnter(app)
        XCTAssertTrue(waitUntil(20) { self.lines(self.pcText("A", s6)).contains("voice") },
                      "PC 側の s6.txt に voice の行が出ない")

        // 最後に、全部の行を見る（late は、Ctrl+C の後に出ない。30秒の sleep は待たない）
        let got = lines(pcText("A", s6))
        XCTAssertEqual(got, ["one", "two", "--'", "after", "voice"], "s6.txt の行が違う")
    }

    // MARK: - S7 ikesu のメニューとダイアログ
    //
    // 未達（報告済み）: 端末の長押し（手順の表の 1 行目）は、`screen.terminal` の識別子を探す。アプリには、この識別子が無い
    // （App/Views/Screen/TerminalContainer.swift・ScreenView.swift に無い）。識別子が付くまで、この先の手順は流せない。
    // 手順の表の残り（2〜7 行目）は、識別子が付いてから書いて確かめる。

    func testS7MenuAndDialog() throws {
        let app = try startRegisteredApp()
        let terminal = element(app, "screen.terminal")
        XCTAssertTrue(terminal.exists, "端末（screen.terminal）の識別子が無い。手順の表 S7 の 1 行目が進めない")
    }

    func testS7LandscapeDialog() throws {
        let app = try startRegisteredApp()
        let terminal = element(app, "screen.terminal")
        XCTAssertTrue(terminal.exists, "端末（screen.terminal）の識別子が無い。手順の表 S7 の 7 行目が進めない")
    }

    func testS7IPadTabMenu() throws {
        let app = try startRegisteredApp()
        let terminal = element(app, "screen.terminal")
        XCTAssertTrue(terminal.exists, "端末（screen.terminal）の識別子が無い。手順の表 S7 の 6 行目が進めない")
    }
}
