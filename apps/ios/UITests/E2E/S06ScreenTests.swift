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

    /// 入力欄に文字を打つ（改行は付かない）
    private func typeIntoInput(_ app: XCUIApplication, _ text: String) {
        let input = element(app, "screen.input")
        input.tap()
        input.typeText(text)
    }

    /// ⏎ を押す（押せるまで状態を見て待つ）
    private func tapEnter(_ app: XCUIApplication) {
        let enter = element(app, "screen.enter")
        XCTAssertTrue(waitHittable(enter), "⏎ が押せない")
        enter.tap()
    }

    /// 起こして登録し、送れる状態まで待つ（S6・S7 の初めの状態）。画面が1回以上開いたことも見る
    private func startRegisteredApp(approve: Bool = true) throws -> XCUIApplication {
        try fixtures.resetHost()
        try fixtures.setBiometry(approve ? .approve : .wait)
        try fixtures.setHookFile("speech", "echo voi")  // 🎤 の文字起こし（差し込み口。起こす前に書く）
        let app = fixtures.launchFresh()
        try fixtures.registerA(app: app)
        waitForScreenReady(app)
        XCTAssertGreaterThanOrEqual(try screenOpens(), 1, "画面を開いた記録（screen-opens）が1つも無い")
        return app
    }

    /// PC の画面の開いた回数（見張りの screen-opens）。相手と話せなければ試験を止める
    private func screenOpens() throws -> Int {
        try observeCount("screen-opens", "A")
    }

    /// PC のペインの一覧（見張りの pane-list）。相手と話せなければ試験を止める
    private func paneList() throws -> String {
        try observe("pane-list", "A")
    }

    // MARK: - S6 画面を開いて打つ

    // 標準の上限（30秒）を超える理由（slow-tests.d/e2e-screen.txt と同じ）: 1行ごとに入力欄へ打って送り、PC 側のファイルができるのを待つ。画面のキーボードの記号の面へ行って1字ずつ押す。音声は録音の開始と停止を待つ
    func testS6TypingAndKeys() throws {
        let app = try startRegisteredApp()
        let s6 = "s6.txt"

        // 行 1: `echo on`・`e >> ~/s6`・`.txt` を、1つずつ Enter で送る（どれも文字だけ）。ここではファイルができていない。空の Enter で初めて実行される。
        // 3つに分けるのは、途中の Enter が改行を送っていれば `s6` ができて残るから（すぐ見て「まだ無い」だけでは、PC の処理が遅れていても通ってしまう）
        typeIntoInput(app, "echo on")
        tapEnter(app)
        assertInputEmpty(app, "1 の文字を送った後")
        typeIntoInput(app, "e >> ~/s6")
        tapEnter(app)
        typeIntoInput(app, ".txt")
        tapEnter(app)
        XCTAssertNil(pcText("A", s6), "空の Enter の前に、PC の s6.txt ができている（文字だけで実行された）")
        tapEnter(app)
        XCTAssertTrue(waitUntil(within: 20) { self.lines(self.pcText("A", s6)) == ["one"] },
                      "PC 側の s6.txt が one の1行にならない: \(pcText("A", s6) ?? "無い")")
        XCTAssertNil(pcText("A", "s6"), "途中の Enter で、書きかけの行が実行された（s6 ができている）")

        // 同じ形で two。空の Enter の前は、まだ1行（one）のまま
        typeIntoInput(app, "echo tw")
        tapEnter(app)
        typeIntoInput(app, "o >> ~/s6.txt")
        tapEnter(app)
        XCTAssertEqual(lines(pcText("A", s6)), ["one"], "空の Enter の前に、two の行が増えている")
        tapEnter(app)
        XCTAssertTrue(waitUntil(within: 20) { self.lines(self.pcText("A", s6)) == ["one", "two"] },
                      "PC 側の s6.txt が one・two の2行にならない")

        // 行 2: `echo "--'" >> ~/s6.txt`。最初の4つ（" - - '）は画面のキーボードのキーを1つずつ押す
        typeIntoInput(app, "echo ")
        let more = app.keyboards.keys["more"].firstMatch
        XCTAssertTrue(waitHittable(more, timeout: 10), "画面のキーボードの「more」が押せない（記号の面へ行けない）")
        more.tap()
        for key in ["\"", "-", "-", "'"] {
            let k = app.keyboards.keys[key].firstMatch
            XCTAssertTrue(waitHittable(k, timeout: 5), "キー \(key) が押せない")
            k.tap()
        }
        typeIntoInput(app, "\" >> ~/s6.txt")
        tapEnter(app)
        XCTAssertEqual(lines(pcText("A", s6)), ["one", "two"], "空の Enter の前に、--' の行が増えている")
        tapEnter(app)
        XCTAssertTrue(waitUntil(within: 20) { self.lines(self.pcText("A", s6)) == ["one", "two", "--'"] },
                      "PC 側の行が --' にならない（iOS の変換が入った可能性）: \(pcText("A", s6) ?? "無い")")

        // 行 3: sleep を動かす。文字の後と空の欄の Enter は Return（typeText("\n")）で打つ
        let input = element(app, "screen.input")
        input.typeText("touch ~/s6.started; sleep 30 && echo late >> ~/s6.txt")
        input.typeText("\n")
        XCTAssertTrue(waitHittable(element(app, "screen.keyboard.hide"), timeout: 5), "Return の後にフォーカスが残っていない")
        input.typeText("\n")
        XCTAssertTrue(waitUntil(within: 20) { self.pcText("A", "s6.started") != nil },
                      "PC 側に s6.started ができない（sleep が動いていない）")

        // 行 4・5: 段を開き、CTRL → c（Ctrl+C で sleep を止める）
        let handle = element(app, "screen.keys.handle")
        XCTAssertTrue(waitHittable(handle), "追加のキーの取っ手（screen.keys.handle）が押せない")
        if handle.label == "キーを開く" { handle.tap() }
        XCTAssertTrue(waitLabel(handle, equals: "キーを閉じる"), "段を開いた後、取っ手が「キーを閉じる」にならない: \(handle.label)")
        let ctrl = element(app, "screen.key.CTRL")
        XCTAssertTrue(waitHittable(ctrl), "段を開いた後、CTRL が押せない")
        ctrl.tap()
        typeIntoInput(app, "c")

        // 行 6: echo after（Ctrl は付かない）
        typeIntoInput(app, "echo after >> ~/s6.txt")
        tapEnter(app)
        tapEnter(app)
        XCTAssertTrue(waitUntil(within: 5) { self.lines(self.pcText("A", s6)).contains("after") },
                      "Ctrl+C の後の after の行が、5秒のうちに足されない: \(self.pcText("A", s6) ?? "無い") 欄: \((element(app, "screen.input").value as? String) ?? "nil")")

        // 行 6 の続き: 文字だけを送った行を Ctrl+C で捨て、次の命令が終わっても、捨てた行は実行されていない（改行が一緒に送られていれば、先に実行されて残る）
        for piece in ["echo leak >> ~/s6", ".t", "xt"] {   // どの1つに改行が付いていても、`s6`・`s6.t`・`s6.txt` のどれかに `leak` が残る
            typeIntoInput(app, piece)
            tapEnter(app)
        }
        ctrl.tap()
        typeIntoInput(app, "c")
        typeIntoInput(app, "echo kept >> ~/s6.txt")
        tapEnter(app)
        tapEnter(app)
        XCTAssertTrue(waitUntil(within: 20) { self.lines(self.pcText("A", s6)).contains("kept") }, "捨てた行の後の命令が動かない: \(pcText("A", s6) ?? "無い")")
        XCTAssertFalse(lines(pcText("A", s6)).contains("leak"), "Enter の前に、文字と一緒に改行が送られている")
        for part in ["s6", "s6.t"] { XCTAssertNil(pcText("A", part), "書きかけの行が実行された（\(part) ができている）") }

        // 行 7・8: 🎤 を押して録音中 → もう一度押して待機
        assertInputEmpty(app, "🎤 の前")
        let voice = element(app, "screen.voice")
        XCTAssertTrue(waitHittable(voice), "🎤 が押せない")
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
        XCTAssertEqual(got, ["one", "two", "--'", "after", "kept", "voice"], "s6.txt の行が違う")
    }

    // MARK: - 追加のキーの文字を、入力欄へ入れる

    /// キーボードが出ている間、`/`・`|` のキーは入力欄のカーソルの所へ入り、続きと一緒に1回で PC へ届く。閉じた後は、すぐ PC へ届く
    func testSymbolKeysGoIntoTheFieldWhileTyping() throws {
        let app = try startRegisteredApp()
        let file = "keys.txt"
        startCat(app, file)
        let handle = element(app, "screen.keys.handle")
        XCTAssertTrue(waitHittable(handle), "追加のキーの取っ手（screen.keys.handle）が押せない")
        if handle.label == "キーを開く" { handle.tap() }
        let input = element(app, "screen.input")
        input.tap()
        XCTAssertTrue(waitHittable(element(app, "screen.keyboard.hide"), timeout: 10), "キーボードが出ていない")
        let slash = element(app, "screen.key./")
        XCTAssertTrue(waitHittable(slash), "/ のキーが押せない")
        slash.tap()
        XCTAssertTrue(waitUntil(within: 5) { (input.value as? String) == "/" }, "/ が入力欄に入らない: \((input.value as? String) ?? "nil")")
        input.typeText("compact ")
        element(app, "screen.key.|").tap()
        XCTAssertTrue(waitUntil(within: 5) { (input.value as? String)?.hasPrefix("/compact |") == true }, "続きの後の | が入力欄に入らない: \((input.value as? String) ?? "nil")")
        photoOfKeys("keys-in-field")
        tapEnter(app)
        tapEnter(app)
        XCTAssertTrue(waitUntil(within: 20) { self.lines(self.pcText("A", file)).contains("/compact |") }, "続きまでの1行が PC に届かない: \(pcText("A", file) ?? "無い")")

        // キーボードを閉じた後は、すぐ PC へ届く（欄には残らない）
        element(app, "screen.keyboard.hide").tap()
        XCTAssertTrue(waitGone(element(app, "screen.keyboard.hide"), timeout: 10), "キーボードが閉じない")
        XCTAssertTrue(waitHittable(slash), "閉じた後、/ のキーが押せない")
        slash.tap()
        element(app, "screen.key.#").tap()
        assertInputEmpty(app, "キーボードを閉じた後のキー")
        tapEnter(app)
        XCTAssertTrue(waitUntil(within: 20) { self.lines(self.pcText("A", file)) == ["/compact |", "/#"] }, "閉じた後のキーが、すぐ PC に届かない: \(pcText("A", file) ?? "無い")")
    }

    /// 画面全体の静止画を、試験の結果に残す
    private func photoOfKeys(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // MARK: - 音声の入力（本物の中継と bridge を相手に、PC が受けた入力をファイルで見る）

    /// 音声の差し込み口の文を消す。差し込み口のフォルダは試験をまたいで残るので、始めと終わりに消す
    private func clearVoiceHooks() {
        for name in ["speech.partials", "speech.segments", "speech.model", "speech.interrupt"] {
            try? FileManager.default.removeItem(at: fixtures.hooksDirectory.appendingPathComponent(name))
        }
    }

    /// 🎤 の値（録音中・待機）
    private func micValue(_ app: XCUIApplication) -> String {
        (element(app, "screen.voice").value as? String) ?? "nil"
    }

    /// PC で `cat > ~/<file>` を始める。cat は Enter ごとに、それまでの行を書く
    private func startCat(_ app: XCUIApplication, _ file: String) {
        typeIntoInput(app, "cat > ~/\(file)")
        // 2回押す。1回目は、欄の文字（cat > ~/file）を改行なしで送る（InputLineModel.submit は、欄が空でない時は文字だけ送る）。
        // 欄が空になった2回目で、改行（Enter）が届いて cat が始まる。ESC の試験と同じ2回。1回では、cat は始まらない（いつも同じ動き）
        tapEnter(app)
        tapEnter(app)
        XCTAssertTrue(waitUntil(within: 20) { self.pcText("A", file) != nil }, "PC 側で cat が始まらない（\(file)）")
    }

    /// 🎤 を押して録音中にし、途中の文字が欄の下に出るまで待つ。途中の文字は、1つ目（ZZPARTIAL）から2つ目（ZZPARTIAL2）に、表示の文が替わる（画面の文字の label で見る）。
    /// 1つ目だけを書いて録音を始め、画面に1つ目が出たのを見てから、2つ目を書き足す（混んでいても、1つ目を見逃さないように）
    private func startVoiceWithPartial(_ app: XCUIApplication) throws {
        try fixtures.setHookFile("speech.partials", "ZZPARTIAL")
        let mic = element(app, "screen.voice")
        XCTAssertTrue(waitHittable(mic), "🎤 が押せない")
        mic.tap()
        XCTAssertTrue(waitUntil(within: 10) { self.micValue(app) == "録音中" }, "🎤 が録音中にならない: \(micValue(app))")
        let partial = element(app, "screen.voice.partial")
        var seen: [String] = []
        XCTAssertTrue(waitUntil(within: 15) {
            let text = partial.exists ? partial.label : ""
            if seen.last != text { seen.append(text) }
            return text == "ZZPARTIAL"
        }, "途中の文字の1つ目（ZZPARTIAL）が出ない: \(seen)")
        try fixtures.setHookFile("speech.partials", "ZZPARTIAL\nZZPARTIAL2")
        XCTAssertTrue(waitUntil(within: 15) {
            let text = partial.exists ? partial.label : ""
            if seen.last != text { seen.append(text) }
            return text == "ZZPARTIAL2"
        }, "途中の文字が、2つ目（ZZPARTIAL2）まで出ない: \(seen)")
        XCTAssertTrue(seen.contains("ZZPARTIAL"), "途中の文字の1つ目（ZZPARTIAL）が、2つ目に替わる前に出ていない: \(seen)")
    }

    /// 途中の文字は、入力欄にも PC にも届かない。確定の文は、止めた後に PC へ直接打たれ、⏎ で行になる。途中の文字を入力欄へ入れると、この試験が落ちる
    func testVoicePartialNeverReachesThePC() throws {
        clearVoiceHooks()
        defer { clearVoiceHooks() }
        let app = try startRegisteredApp()
        try fixtures.setHookFile("speech", "kakutei")
        startCat(app, "v.txt")

        try startVoiceWithPartial(app)
        assertInputEmpty(app, "途中の文字が出ている間")
        tapEnter(app)
        XCTAssertTrue(waitUntil(within: 20) { self.pcText("A", "v.txt") == "\n" },
                      "途中の文字が PC に届いた（Enter の行が空でない）: \(pcText("A", "v.txt") ?? "無い")")

        let mic = element(app, "screen.voice")
        mic.tap()
        XCTAssertTrue(waitUntil(within: 20) { self.micValue(app) == "待機" }, "止めた後に待機に戻らない: \(micValue(app))")
        XCTAssertFalse(element(app, "screen.voice.partial").exists, "止めた後も、途中の文字が残っている")
        // 確定の文は入力欄へ入らず、PC へ直接打たれる（改行は付かないので、cat はまだ書かない）。⏎ で行になる
        tapEnter(app)
        XCTAssertTrue(waitUntil(within: 20) { self.pcText("A", "v.txt") == "\nkakutei\n" },
                      "PC が受けた入力が違う: \(pcText("A", "v.txt") ?? "無い")")
    }

    /// 録音中に電話などで音声が止められたら、録音は捨てられる（文字は送られない）。知らせが出て、待機に戻り、押さない間は録音しない。押し直すと、次の録音は普通に送れる。割り込みを入力欄へ送るように壊すと、この試験が落ちる
    func testVoiceInterruptionDropsTheRecording() throws {
        clearVoiceHooks()
        defer { clearVoiceHooks() }
        let app = try startRegisteredApp()
        try fixtures.setHookFile("speech", "kakutei")
        startCat(app, "vi.txt")

        try startVoiceWithPartial(app)
        try fixtures.setHookFile("speech.interrupt", "1")
        XCTAssertTrue(waitUntil(within: 15) { self.micValue(app) == "待機" }, "割り込みの後に待機に戻らない: \(micValue(app))")
        XCTAssertTrue(waitToast(app, contains: "電話などで音声が止められた"), "割り込みの知らせが出ない")
        assertInputEmpty(app, "割り込みの後")
        tapEnter(app)
        XCTAssertTrue(waitUntil(within: 20) { self.pcText("A", "vi.txt") == "\n" },
                      "割り込みの文字が PC に届いた: \(pcText("A", "vi.txt") ?? "無い")")
        XCTAssertFalse(waitUntil(within: 3) { self.micValue(app) == "録音中" }, "押していないのに録音が始まった")

        try startVoiceWithPartial(app)
        element(app, "screen.voice").tap()
        XCTAssertTrue(waitUntil(within: 20) { self.micValue(app) == "待機" }, "押し直した録音が止まらない")
        tapEnter(app)
        XCTAssertTrue(waitUntil(within: 20) { self.pcText("A", "vi.txt") == "\nkakutei\n" },
                      "押し直した録音が PC に届かない: \(pcText("A", "vi.txt") ?? "無い")")
    }

    /// 録音中に止めるつもりで押し続けている間に、割り込みで録音が止まったら、指を離しても録音は始まらない（押下は、押し始めの状態で決まる）
    func testVoiceHeldStopPressDoesNotStartAfterInterrupt() throws {
        clearVoiceHooks()
        defer { clearVoiceHooks() }
        let app = try startRegisteredApp()
        try fixtures.setHookFile("speech", "kakutei")
        startCat(app, "hold.txt")
        try startVoiceWithPartial(app)
        let mic = element(app, "screen.voice")
        let hooks = fixtures.hooksDirectory
        // 押している間（2 秒後）に、割り込みの合図を別の列から置く（XCUI の押下は、この列で待つ）。端末が混んで押し始めが遅れても、押している間に入るように、押す長さは 4 秒
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            try? "1".write(to: hooks.appendingPathComponent("speech.interrupt"), atomically: true, encoding: .utf8)
        }
        mic.press(forDuration: 4)
        XCTAssertFalse(waitUntil(within: 2) { self.micValue(app) == "録音中" }, "止めるつもりの押下が、割り込みの後に録音を始めた")
        XCTAssertEqual(micValue(app), "待機")
    }

    /// モデルの取得の間は、録音が始まらない。取得の間にもう一度押しても録音しない。取得できたあとも、押していないのに録音しない。もう一度押すと録音中になる。取得の完了で録音を始める（押していないのに録音を始める）ように壊すと、この試験が落ちる
    func testVoiceModelMissingNeverRecordsUntilPressedAgain() throws {
        clearVoiceHooks()
        defer { clearVoiceHooks() }
        let app = try startRegisteredApp()
        try fixtures.setHookFile("speech.model", "missing")
        let mic = element(app, "screen.voice")
        XCTAssertTrue(waitHittable(mic), "🎤 が押せない")
        mic.tap()
        XCTAssertTrue(waitToast(app, contains: "準備しています"), "取得の間の知らせが出ない")
        XCTAssertEqual(micValue(app), "待機", "取得の間に録音が始まった")

        mic.tap()
        XCTAssertFalse(waitUntil(within: 3) { self.micValue(app) == "録音中" }, "取得の間にもう一度押したら録音が始まった")
        XCTAssertEqual(micValue(app), "待機")

        try fixtures.setHookFile("speech.model", "installed")
        XCTAssertTrue(waitToast(app, contains: "準備ができました"), "取得できた知らせが出ない")
        XCTAssertFalse(waitUntil(within: 3) { self.micValue(app) == "録音中" }, "取得できたあと、押していないのに録音が始まった")
        XCTAssertEqual(micValue(app), "待機")

        mic.tap()
        XCTAssertTrue(waitUntil(within: 10) { self.micValue(app) == "録音中" }, "押したのに録音中にならない: \(micValue(app))")
        mic.tap()
        XCTAssertTrue(waitUntil(within: 20) { self.micValue(app) == "待機" }, "止まらない")
    }

    /// 取得に失敗したら、失敗の知らせが出て、録音は始まらない。取得し直せる状態で押すと、録音中になる
    func testVoiceModelFailureToastsAndRetries() throws {
        clearVoiceHooks()
        defer { clearVoiceHooks() }
        let app = try startRegisteredApp()
        try fixtures.setHookFile("speech.model", "fail")
        let mic = element(app, "screen.voice")
        XCTAssertTrue(waitHittable(mic), "🎤 が押せない")
        mic.tap()
        XCTAssertTrue(waitToast(app, contains: "準備できませんでした"), "取得に失敗した知らせが出ない")
        XCTAssertEqual(micValue(app), "待機", "取得に失敗したのに録音が始まった")

        try fixtures.setHookFile("speech.model", "installed")
        mic.tap()
        XCTAssertTrue(waitUntil(within: 10) { self.micValue(app) == "録音中" }, "取得し直して押しても録音中にならない: \(micValue(app))")
        mic.tap()
        XCTAssertTrue(waitUntil(within: 20) { self.micValue(app) == "待機" }, "止まらない")
    }

    // MARK: - S7 ikesu のメニューとダイアログ

    /// 端末の真ん中を長押し →「右クリック」で、ペインのメニュー（シート）を開く
    private func openPaneMenu(_ app: XCUIApplication) {
        let terminal = element(app, "screen.terminal")
        XCTAssertTrue(waitHittable(terminal, timeout: 10), "端末（screen.terminal）が押せない")
        terminal.press(forDuration: 1.0)
        let rightClick = element(app, "termMenu.rightClick")
        XCTAssertTrue(waitHittable(rightClick, timeout: 10), "長押しのメニューの「右クリック」が押せない")
        rightClick.tap()
        XCTAssertTrue(waitHittable(element(app, "nativeMenu.item.0"), timeout: 20), "PC のメニュー（nativeMenu.item.0）が前に出ない")
    }

    /// 「Rename pane」の行（名前の文字で探す。番号は PC の並びで決まる）
    private func renameItem(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'nativeMenu.item.' AND label CONTAINS 'Rename pane'"))
            .firstMatch
    }

    /// 「Rename pane」を選んで、ダイアログ（欄）が前に出るまで待つ
    private func chooseRename(_ app: XCUIApplication) {
        let item = renameItem(app)
        XCTAssertTrue(item.waitForExistence(timeout: 10), "「Rename pane」の行が無い")
        scrollIntoView(item, in: app)  // 一覧の中の行は、中央まで送る（端の一部だけ見えている時もタップがずれないように）
        item.tap()
        XCTAssertTrue(waitHittable(element(app, "nativeDialog.input"), timeout: 20), "名前を入れる欄（nativeDialog.input）が前に出ない")
    }

    /// 取り消し・決定の後に、PC の合図が済んで次を送れること（目印 mark.screen.accepts・入力欄の案内・PC の画面の開いた数）
    private func assertBackToTerminal(_ app: XCUIApplication, opensBefore: Int) throws {
        XCTAssertTrue(waitHittable(element(app, "screen.menu"), timeout: 20), "端末が前に戻らない（screen.menu が押せない）")
        // 目印は、設計 9.3 の例外（前に出ているかは見ない。PC の合図が済んだことだけを見る）
        XCTAssertTrue(element(app, "mark.screen.accepts").waitForExistence(timeout: 20), "PC の合図が済まない（mark.screen.accepts が無い）")
        let input = element(app, "screen.input")
        XCTAssertTrue(waitUntil(within: 20) { input.placeholderValue == sendablePlaceholder }, "入力欄の案内が、送れるときの文にならない")
        XCTAssertEqual(try screenOpens(), opensBefore, "3秒の開き直しで先へ進んだ（画面を開いた記録が増えた）")
    }

    /// ≡ でスペースの一覧を開くと（狭い幅）、題が「<PC> のスペース」、下の段が「PC」「設定」に替わる。× と、PC の側から一覧が閉じた時に戻り、打ちかけの文字は残る
    // 標準の上限（30秒）を超える理由（slow-tests.d/e2e-screen.txt と同じ）: 登録して PC の画面を開き、一覧を2回開閉する。そのたびに、本物の PC から届く配置を待つ
    func testSpacesListReplacesTheInputLine() throws {
        let app = try startRegisteredApp()
        let input = element(app, "screen.input")
        typeIntoInput(app, "kept")
        element(app, "screen.keyboard.hide").tap()
        XCTAssertTrue(waitGone(app.keyboards.firstMatch, timeout: 10), "前提: キーボードが閉じる")
        let terminal = element(app, "screen.terminal")
        let size = terminal.frame

        element(app, "screen.menu").tap()
        let title = element(app, "screen.spaces.title")
        XCTAssertTrue(title.waitForExistence(timeout: 20), "≡ を押しても、題が替わらない")
        XCTAssertEqual(title.label, "A のスペース")
        XCTAssertEqual(element(app, "screen.menu").label, "スペース一覧を閉じる")
        XCTAssertFalse(input.exists && input.isHittable, "一覧の間も、入力欄が押せる")
        XCTAssertEqual(terminal.frame, size, "一覧を開くと、端末の広さが変わる")
        photoOfKeys("spaces-open")

        // 「PC」は PC の一覧、「設定」は設定。閉じると、一覧の間のまま
        XCTAssertTrue(waitHittable(element(app, "screen.spaces.machines")), "「PC」が押せない")
        element(app, "screen.spaces.machines").tap()
        XCTAssertTrue(waitHittable(element(app, "screen.machine.A")), "PC の一覧が開かない")
        photoOfKeys("spaces-machines")
        closeMachineSheet(app)
        XCTAssertTrue(waitHittable(element(app, "screen.spaces.settings")), "「設定」が押せない")
        element(app, "screen.spaces.settings").tap()
        let close = element(app, "settings.close")
        XCTAssertTrue(waitHittable(close), "設定が開かない")
        photoOfKeys("spaces-settings")
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10), "設定が閉じない")

        // × で戻る
        element(app, "screen.menu").tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 20), "× を押しても、一覧が閉じない")
        XCTAssertTrue(waitHittable(input), "閉じた後、入力欄が押せない")
        XCTAssertEqual(input.value as? String, "kept", "打ちかけの文字が消えた")
        photoOfKeys("spaces-closed")

        // キーボードを出したまま ≡ を押すと、キーボードは閉じる
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "前提: キーボードが出る")
        element(app, "screen.menu").tap()
        XCTAssertTrue(title.waitForExistence(timeout: 20), "もう一度 ≡ を押しても、一覧が開かない")
        XCTAssertTrue(waitGone(app.keyboards.firstMatch, timeout: 10), "一覧が開いても、キーボードが残っている")

        // PC の側から一覧が閉じた時も戻る。今いるスペースの行を押すと、PC は一覧を閉じて、そのスペースのメニューを開く。
        // 1つ目のスペースの名前は、一覧の7行目（1行は約16pt。標準の文字の大きさ 13pt の時）
        terminal.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: size.width / 4, dy: 16 * 6.5)).tap()
        let menuClose = element(app, "nativeMenu.close")
        XCTAssertTrue(waitHittable(menuClose, timeout: 20), "今いるスペースを押しても、メニューが出ない")
        photoOfKeys("spaces-menu")
        menuClose.tap()
        XCTAssertTrue(waitHittable(input, timeout: 20), "メニューを閉じた後、入力欄が押せない")
        XCTAssertFalse(title.exists, "メニューを閉じた後、一覧の題が残っている")
        XCTAssertEqual(input.value as? String, "kept", "打ちかけの文字が消えた")
    }

    /// S7 の1行目〜5行目（iPhone・iPad）。ペインは1つで、名前が付いていない
    // 標準の上限（30秒）を超える理由（slow-tests.d/e2e-screen.txt と同じ）: ペインのメニューとダイアログを4回開閉する。取り消しと決定のあと、PC の合図と画面の開き直しの数を待つ
    func testS7MenuAndDialog() throws {
        let app = try startRegisteredApp()
        let opens0 = try screenOpens()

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
        try assertBackToTerminal(app, opensBefore: opens0)
        XCTAssertFalse(try paneList().contains("cancel-name"), "取り消したのに、PC のペインの名前が変わった")

        // 行 4: 同じ道でダイアログを出し、欄が空なのを見て、名前を入れて決定
        openPaneMenu(app)
        chooseRename(app)
        let field2 = element(app, "nativeDialog.input")
        XCTAssertTrue(((field2.value as? String) ?? "").isEmpty, "ダイアログの欄が空でない（前の回の文字が残った）")
        field2.tap()
        field2.typeText("s7-ok")
        element(app, "nativeDialog.ok").tap()
        try assertBackToTerminal(app, opensBefore: opens0)
        XCTAssertTrue(waitUntil(within: 20) { (try? self.paneList())?.contains("s7-ok") == true }, "決定した名前が、PC のペインの一覧に出ない")

        // 行 4 の後: メニューを開き、題の帯の「閉じる」で閉じる（払って閉じるのは行 5）
        openPaneMenu(app)
        let menuClose = element(app, "nativeMenu.close")
        XCTAssertTrue(waitHittable(menuClose), "メニューの「閉じる」（nativeMenu.close）が押せない")
        photoOfKeys("menu-table")
        menuClose.tap()
        try assertBackToTerminal(app, opensBefore: opens0)

        // 行 5: メニューを開き、区切りの空きを押してから、選ばずに閉じ、echo closed を打つ
        openPaneMenu(app)
        // 区切り（2番目）は行にならず、組の間の空きになる。空きを押しても、選ばれず、閉じない
        XCTAssertFalse(element(app, "nativeMenu.item.2").exists, "区切りが、押せる行（nativeMenu.item.2）として出ている")
        let above = element(app, "nativeMenu.item.1"), below = element(app, "nativeMenu.item.3")
        XCTAssertTrue(waitHittable(above, timeout: 10) && waitHittable(below, timeout: 10), "前提: 区切りの前後の行が見えている")
        let before = try paneList()
        XCTAssertTrue(before.contains("s7-ok"), "前提: 一覧に、見ているペインがある")
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: above.frame.midX, dy: (above.frame.maxY + below.frame.minY) / 2)).tap()
        XCTAssertTrue(waitHittable(element(app, "nativeMenu.item.0"), timeout: 10), "区切りの空きを押したら、メニューが閉じた")
        XCTAssertEqual(try paneList(), before, "区切りの空きを押して、PC のペインの一覧が変わった")
        swipeSheetDown(in: app, until: element(app, "nativeMenu.item.0"))
        try assertBackToTerminal(app, opensBefore: opens0)
        let input = element(app, "screen.input")
        input.tap()
        input.typeText("echo closed >> ~/s7.txt")
        let enter = element(app, "screen.enter")
        enter.tap()
        enter.tap()
        XCTAssertTrue(waitUntil(within: 20) { self.lines(self.pcText("A", "s7.txt")).contains("closed") },
                      "選ばずに閉じた後、PC 側の s7.txt に closed の行が出ない")
    }

    /// ESC を上へはじいて離すと、PC に exit と Enter が1回届く（cat が受けた行で見る）。iPad では、窓の下の縁の「大きさを変える」動きに取られない
    // 標準の上限（30秒）を超える理由（slow-tests.d/e2e-screen.txt と同じ）: 登録の済んだアプリを起動して PC の画面を開き、cat を始めてからはじく。PC 側のファイルに届くまで待つ
    func testEscapeSwipeReachesThePC() throws {
        let app = try startRegisteredApp()
        let input = element(app, "screen.input")
        let window = app.windows.firstMatch
        let key = element(app, "screen.key.ESC")
        XCTAssertTrue(waitHittable(key), "ESC が押せない")
        let resting = key.frame
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCTAssertGreaterThanOrEqual(window.frame.maxY - resting.maxY, 52, "ESC が、窓の下の縁（大きさを変える動きに取られる所）に近い")
        }
        input.tap()
        input.typeText("cat > ~/esc.txt")
        let enter = element(app, "screen.enter")
        enter.tap()
        enter.tap()
        XCTAssertTrue(waitUntil(within: 20) { self.pcText("A", "esc.txt") != nil }, "PC 側で cat が始まらない")
        element(app, "screen.keyboard.hide").tap()
        XCTAssertTrue(waitGone(app.keyboards.firstMatch, timeout: 10), "キーボードが閉じない（下の縁の近くで試すため）")

        XCTAssertTrue(waitUntil(within: 10) { key.frame == resting }, "キーボードを閉じても、下の段が元の高さに戻らない: \(resting) → \(key.frame)")
        let before = window.frame
        // キーの下の端の近くから始める（縁にいちばん近い所）
        let start = key.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -40)), withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertTrue(waitUntil(within: 20) { self.pcText("A", "esc.txt") == "exit\n" },
                      "ESC を上へはじいて離しても、exit が届かない: \(pcText("A", "esc.txt") ?? "（読めない）")")
        XCTAssertEqual(window.frame, before, "窓の大きさが変わった")
        // 続けて Enter を1回: 空の行がちょうど1つ増える（exit の後に、余分な Enter が届いていない）
        enter.tap()
        XCTAssertTrue(waitUntil(within: 20) { self.pcText("A", "esc.txt") == "exit\n\n" },
                      "exit の後に、余分な物が届いた: \(pcText("A", "esc.txt") ?? "（読めない）")")
    }

    /// S7 の横向き（iPhone だけ）: 横向きにして、追加のキーの段（横向きは1段）を開き、同じ道でダイアログを出し、欄を押して、名前を入れて決定
    // 標準の上限（30秒）を超える理由（slow-tests.d/e2e-screen.txt と同じ）: 横向きにしてキーの段を開き、ダイアログの欄のキーボードで端末の高さが変わらないことを、画面の大きさの変化を待って見る
    func testS7LandscapeDialog() throws {
        let app = try startRegisteredApp()
        let opens0 = try screenOpens()
        XCTAssertTrue(element(app, "mark.screen.accepts").waitForExistence(timeout: 20), "横にする前に、PC の合図（mark.screen.accepts）が画面に無い")

        // 横向きの寸法になってから、追加のキーの段を開く。段を開いた時だけ見えるキー（CTRL）が押せることを見てから、高さを比べる
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(waitForOrientation(app, landscape: true), "横向きの寸法にならない")

        let handle = element(app, "screen.keys.handle")
        XCTAssertTrue(waitHittable(handle), "追加のキーの取っ手（screen.keys.handle）が押せない")
        if handle.label == "キーを開く" { handle.tap() }
        XCTAssertTrue(waitLabel(handle, equals: "キーを閉じる"), "段を開いた後、取っ手が「キーを閉じる」にならない: \(handle.label)")
        XCTAssertTrue(waitHittable(element(app, "screen.key.CTRL")), "横向きで段を開いた後、段のキー（CTRL）が押せない")

        // 段とキーボードを両方出しても、上の帯・段・「キーボードを閉じる」が押せる。記号の組へ替えて戻せる
        element(app, "screen.input").tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 20), "入力欄を押したのに、画面のキーボードが出ない")
        for id in ["screen.keyboard.hide", "screen.menu", "screen.machine", "screen.bell", "screen.keys.handle", "screen.key.CTRL", "screen.key.⏎"] {
            XCTAssertTrue(waitHittable(element(app, id)), "横向きで段とキーボードを両方出した時に、\(id) が押せない")
        }
        // 待っている修飾キー（CTRL）は、そのキーの無い組へ替えた間も、取っ手に出る
        element(app, "screen.key.CTRL").tap()
        element(app, "screen.keys.page").tap()
        XCTAssertTrue(waitHittable(element(app, "screen.key.貼付")), "記号の組に替えても、貼付が押せない")
        XCTAssertTrue(waitUntil(within: 10) { element(app, "screen.keys.handle").value as? String == "CTRL" }, "待っている CTRL が、記号の組で見えない")
        element(app, "screen.keys.page").tap()
        XCTAssertTrue(waitHittable(element(app, "screen.key.CTRL")), "矢印の組に戻しても、CTRL が押せない")
        element(app, "screen.key.CTRL").tap()
        // 「閉じる」の外（上 1pt・左 2pt）を押しても閉じない（端末か取っ手）。真ん中を押すと閉じる
        let hideBox = element(app, "screen.keyboard.hide").frame
        func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x - app.frame.minX, dy: y - app.frame.minY))
        }
        point(hideBox.midX, hideBox.minY - 1).tap()
        XCTAssertTrue(element(app, "screen.keyboard.hide").exists, "「閉じる」の上 1pt を押したら、閉じた")
        point(hideBox.minX - 2, hideBox.midY).tap()
        XCTAssertTrue(element(app, "screen.keyboard.hide").exists, "「閉じる」の左 2pt の外を押したら、閉じた")
        element(app, "screen.keyboard.hide").tap()
        XCTAssertTrue(waitGone(app.keyboards.firstMatch, timeout: 10), "「キーボードを閉じる」で、キーボードが閉じない")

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
        try assertBackToTerminal(app, opensBefore: opens0)
        XCTAssertTrue(waitUntil(within: 20) { (try? self.paneList())?.contains("land-ok") == true }, "横向きで決めた名前が、PC のペインの一覧に出ない")
    }

    /// S7 の6行目（iPad だけ）: 端末の1行目・左から6文字目を長押し → 無効な行（3・4・5 番目）は選べない
    // 標準の上限（30秒）を超える理由（slow-tests.d/e2e-screen.txt と同じ）: PC の stty size を読んでから、端末の1字の位置を長押しする。無効な行を3つ押して、閉じないのを待つ
    func testS7IPadTabMenu() throws {
        let app = try startRegisteredApp()
        let opens0 = try screenOpens()

        // 列と行の数（PC の stty size）から、1字の大きさを決める
        let input = element(app, "screen.input")
        input.tap()
        input.typeText("stty size > ~/s7.size")
        let enter = element(app, "screen.enter")
        enter.tap()
        enter.tap()
        XCTAssertTrue(waitUntil(within: 20) { self.pcText("A", "s7.size") != nil }, "PC 側に s7.size ができない")
        let parts = (pcText("A", "s7.size") ?? "").trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
        XCTAssertEqual(parts.count, 2, "stty size の出力の形が違う")
        let rows = Double(parts[0]) ?? 0
        let cols = Double(parts[1]) ?? 0
        XCTAssertGreaterThan(rows * cols, 0, "端末の行・列が読めない")

        let terminal = element(app, "screen.terminal")
        XCTAssertTrue(waitHittable(terminal, timeout: 10), "端末（screen.terminal）が押せない")
        let frame = terminal.frame
        let cellWidth = frame.width / CGFloat(cols)
        let cellHeight = frame.height / CGFloat(rows)
        let target = terminal.coordinate(withNormalizedOffset: CGVector(dx: (cellWidth * 5.5) / frame.width,
                                                                        dy: (cellHeight * 0.5) / frame.height))
        target.press(forDuration: 1.0)
        let rightClick = element(app, "termMenu.rightClick")
        XCTAssertTrue(waitHittable(rightClick, timeout: 10), "長押しのメニューの「右クリック」が押せない")
        rightClick.tap()
        XCTAssertTrue(waitHittable(element(app, "nativeMenu.item.3"), timeout: 20), "タブのメニュー（nativeMenu.item.3）が前に出ない")

        // 無効な行（3・4・5 番目）を押しても、選ばれず、シートは出たまま（前に出ていて押せる）
        let before = try paneList()
        XCTAssertFalse(before.isEmpty, "前提: PC のペインの一覧が読める")
        for index in [3, 4, 5] {
            element(app, "nativeMenu.item.\(index)").tap()
            XCTAssertTrue(waitHittable(element(app, "nativeMenu.item.\(index)"), timeout: 5), "無効な行（\(index)）を押したら、メニューが閉じた")
            XCTAssertTrue(waitHittable(element(app, "nativeMenu.item.3"), timeout: 5), "無効な行（\(index)）を押したら、タブのメニューが閉じた")
        }
        XCTAssertEqual(try paneList(), before, "無効な行を押して、PC のペインの一覧が変わった")
        swipeSheetDown(in: app, until: element(app, "nativeMenu.item.3"))
        try assertBackToTerminal(app, opensBefore: opens0)
    }
}
