import XCTest
import IkesuCore
import IkesuLink
import IkesuFeatures

/// 入力欄（送る・修飾キーとの組み合わせ・声から戻す・外付けキー・端末を選ぶ状態）
@MainActor final class InputLineModelTests: XCTestCase {
    private struct Fixture {
        let app: AppModel
        let w: World
        let link: FakeLink
        let keys: ExtraKeysModel
        let line: InputLineModel
    }

    private func operable() async throws -> Fixture {
        let (app, w, link) = try await openedScreen()
        let keys = ExtraKeysModel(app: app)
        return Fixture(app: app, w: w, link: link, keys: keys, line: InputLineModel(app: app, keys: keys))
    }

    private func sent(_ link: FakeLink) -> [Data] {
        link.sent.compactMap { m -> Data? in
            guard m["type"]?.stringValue == "screen_input", let s = m["data"]?.stringValue else { return nil }
            return Data(base64Encoded: s)
        }
    }

    /// 送った入力は、開いている画面（screen 5。openedScreen）へ、1通ずつ届く（送り先の番号も見る）
    private func assertInputsGoToOpenedScreen(_ link: FakeLink, file: StaticString = #filePath, line: UInt = #line) {
        let inputs = link.sent.filter { $0["type"]?.stringValue == "screen_input" }
        XCTAssertEqual(inputs.count, sent(link).count, "入力の通数が、送ったデータの数と違う", file: file, line: line)
        for m in inputs {
            XCTAssertEqual(m["screen"]?.intValue, 5, "入力の送り先の画面が 5 ではない", file: file, line: line)
        }
    }

    private let ctrl = ExtraKey(label: "CTRL", main: .modifier(.ctrl))

    private func pressCtrl(_ f: Fixture) {
        f.keys.touchDown(ctrl, y: 0); f.keys.touchUp()
    }

    // MARK: 入力の変化と修飾キー

    func testTypingWithoutModifierOnlyUpdatesText() async throws {
        let f = try await operable()
        f.line.changed("c")
        XCTAssertEqual(f.line.text, "c")
        XCTAssertTrue(sent(f.link).isEmpty, "修飾キーが無ければ送らない")
    }

    func testInsertedCharacterWithCtrlIsSentAndRemoved() async throws {
        let f = try await operable()
        pressCtrl(f)
        f.line.changed("c")
        XCTAssertEqual(sent(f.link), [KeyBytes.text("c", mods: .ctrl)], "CTRL を待ったまま c を打つと、Ctrl+C")
        XCTAssertEqual(f.line.text, "", "送った文字は欄から取り除く")
        XCTAssertEqual(f.keys.pendingMods, [], "送れた時に CTRL は外れる")
    }

    func testInsertedCharacterInMiddleIsDetected() async throws {
        let f = try await operable()
        f.line.restore("ab")
        pressCtrl(f)
        f.line.changed("aXb")
        XCTAssertEqual(sent(f.link), [KeyBytes.text("X", mods: .ctrl)], "途中に挿入された文字を送る")
        XCTAssertEqual(f.line.text, "ab", "挿入の前の文字に戻す")
    }

    func testInsertedCharacterAtFrontIsDetected() async throws {
        let f = try await operable()
        f.line.restore("ab")
        pressCtrl(f)
        f.line.changed("Xab")
        XCTAssertEqual(sent(f.link), [KeyBytes.text("X", mods: .ctrl)], "先頭に挿入された文字も送る")
    }

    func testPastedTwoCharactersAreNotSent() async throws {
        let f = try await operable()
        pressCtrl(f)
        f.line.changed("cd")
        XCTAssertTrue(sent(f.link).isEmpty, "1文字の挿入でないものは送らない")
        XCTAssertEqual(f.line.text, "cd")
        XCTAssertEqual(f.keys.pendingMods, .ctrl, "送らなければ、CTRL は残す")
    }

    func testDeletionIsNotSent() async throws {
        let f = try await operable()
        f.line.restore("ab")
        pressCtrl(f)
        f.line.changed("a")
        XCTAssertTrue(sent(f.link).isEmpty, "削除は送らない")
        XCTAssertEqual(f.line.text, "a")
    }

    func testRestoredTextIsNotTreatedAsTyped() async throws {
        let f = try await operable()
        f.line.restore("c")
        pressCtrl(f)
        f.line.changed("c")
        XCTAssertTrue(sent(f.link).isEmpty, "声から戻した文字は、打った文字として扱わない")
        XCTAssertEqual(f.keys.pendingMods, .ctrl)
    }

    func testControlCharacterIsNotSent() async throws {
        let f = try await operable()
        pressCtrl(f)
        f.line.changed("\u{01}")
        XCTAssertTrue(sent(f.link).isEmpty, "0x20 より小さい文字は送らない")
    }

    func testStoppedChangeKeepsTextAndModifierAndSendsNothing() async throws {
        let f = try await operable()
        pressCtrl(f)
        f.line.stopped = true
        f.line.changed("c")
        XCTAssertTrue(sent(f.link).isEmpty, "上に物が出ている間は、CTRL を待っていても送らない")
        XCTAssertEqual(f.line.text, "c", "止めた時は文字を残す")
        XCTAssertEqual(f.keys.pendingMods, .ctrl, "止めた時は修飾キーを残す")
    }

    func testCharacterAfterStopSendsWithKeptModifier() async throws {
        let f = try await operable()
        pressCtrl(f)
        f.line.stopped = true
        f.line.changed("c")
        f.line.stopped = false
        f.line.changed("cd")
        XCTAssertEqual(sent(f.link), [KeyBytes.text("d", mods: .ctrl)], "止めた後の1字は、残した CTRL で送る")
        XCTAssertEqual(f.line.text, "c", "送った文字は欄から取り除き、止める前の文字は残す")
    }

    func testFailedSendKeepsTextAndModifier() async throws {
        let (app, w) = startedApp()
        let keys = ExtraKeysModel(app: app)
        let line = InputLineModel(app: app, keys: keys)
        keys.touchDown(ctrl, y: 0); keys.touchUp()
        line.changed("c")
        XCTAssertEqual(line.text, "c", "送れなかった時は文字を残す")
        XCTAssertEqual(keys.pendingMods, .ctrl, "送れなかった時は修飾キーを残す")
        XCTAssertNil(app.ui.toast, "打った文字の送れなかった時は知らせない（知らせは Enter・≡・追加のキーの最初の一打）")
        _ = w
    }

    // MARK: 送る（Enter・⏎）

    func testSubmitSendsLineAndClears() async throws {
        let f = try await operable()
        f.line.restore("hi")
        f.line.submit()
        XCTAssertEqual(sent(f.link), [Data("hi".utf8)])
        assertInputsGoToOpenedScreen(f.link)
        XCTAssertEqual(f.line.text, "", "送れた時は欄を空にする")
    }

    /// ⏎（送るボタン）の「送信」: 文字があれば、文字を1回だけ送る。改行は足さない（Enter を続けて送らない）
    func testSubmitTextSendsTextOnceWithoutNewline() async throws {
        let f = try await operable()
        f.line.restore("ls -la")
        f.line.submit()
        let all = sent(f.link)
        XCTAssertEqual(all, [Data("ls -la".utf8)], "文字だけを、1回だけ送る（改行を足さない）")
        assertInputsGoToOpenedScreen(f.link)
        XCTAssertFalse(all.contains { $0.contains(0x0d) || $0.contains(0x0a) }, "文字の送信に、改行（CR・LF）が混ざっている")
    }

    /// ⏎（送るボタン）の「改行」: 欄が空なら、Enter を1回だけ送る。ほかの物は送らない
    func testSubmitEmptySendsExactlyOneEnter() async throws {
        let f = try await operable()
        f.line.submit()
        XCTAssertEqual(sent(f.link), [KeyBytes.code(.enter, mods: [], cursorApp: false)!], "欄が空なら、Enter を1回だけ送る")
        assertInputsGoToOpenedScreen(f.link)
    }

    func testSubmitEmptySendsEnterWithModifier() async throws {
        let f = try await operable()
        f.keys.touchDown(ExtraKey(label: "SHIFT", main: .modifier(.shift)), y: 0); f.keys.touchUp()
        f.line.submit()
        XCTAssertEqual(sent(f.link), [KeyBytes.code(.enter, mods: .shift, cursorApp: false)!], "欄が空なら、⇧⏎")
        XCTAssertEqual(f.keys.pendingMods, [], "送れた時に外れる")
    }

    func testSubmitSingleCharacterWithCtrl() async throws {
        let f = try await operable()
        f.line.restore("c")
        pressCtrl(f)
        f.line.submit()
        XCTAssertEqual(sent(f.link), [KeyBytes.text("c", mods: .ctrl)], "ちょうど1文字なら、修飾キーを付ける")
        XCTAssertEqual(f.line.text, "")
    }

    func testSubmitTwoCharactersKeepsModifier() async throws {
        let f = try await operable()
        f.line.restore("cd")
        pressCtrl(f)
        f.line.submit()
        XCTAssertEqual(sent(f.link), [Data("cd".utf8)], "2文字以上は、修飾キーを付けずに送る")
        XCTAssertEqual(f.keys.pendingMods, .ctrl, "修飾キーは残す")
    }

    /// Return で送れなかった時、認証を始めるのは、見ている PC に鍵がかかっている時だけ
    func testFailedSubmitAuthenticatesOnlyTheLockedViewedPC() async throws {
        for locked in [false, true] {
            let f = try await operable()
            if locked {
                f.app.connections.lock(source: "a", reason: .operateRequired)
            } else {
                _ = try await addHandshaken(f.app, f.w, machineOf("b"))
                f.link.finish(LinkClose(kind: .other))
                try await waitFor { f.app.connections.sources["a"]?.auth == .disconnected }
            }
            f.line.restore("hi")
            let before = f.w.key.signing.calls
            f.line.submit()
            await settle()
            XCTAssertNotNil(f.app.ui.toast)
            XCTAssertEqual(f.w.key.signing.calls - before, locked ? 1 : 0, "鍵 \(locked)")
            XCTAssertEqual(f.line.text, "hi")
        }
    }

    /// スペースの一覧が全面に開いている間（声の入力の間は、欄が出ている）: PC は文字も Enter も捨てるので、送らず、下書きと修飾キーを残して知らせる。閉じれば送れる
    func testSubmitKeepsTheDraftWhileTheSpacesListIsOpen() async throws {
        let f = try await operable()
        func emit(_ panes: String, spaces: Bool) async throws {
            let before = f.app.screen.panes
            let json = #"{"kind":"panes","cols":80,"rows":24,"panes":[\#(panes)],"spaces":\#(spaces)}"#
            let bytes = Data([0x1B]) + Data("]7767;ikesu-ui;".utf8) + Data(Data(json.utf8).base64EncodedString().utf8) + Data([0x07])
            f.link.emit(.message(jmsg("screen_data", ["screen": .int(5), "data": .string(bytes.base64EncodedString())])))
            try await waitFor { f.app.screen.panes != before }
        }
        try await emit(#"{"id":1,"x":1,"y":3,"w":78,"h":20}"#, spaces: false)
        try await emit("", spaces: true)
        XCTAssertTrue(f.app.screen.spacesOpen, "前提: 一覧が開いている")
        f.line.changed("下書き")
        pressCtrl(f)
        f.line.submit()
        XCTAssertTrue(sent(f.link).isEmpty, "PC へ送らない")
        XCTAssertEqual(f.line.text, "下書き")
        XCTAssertEqual(f.keys.pendingMods, .ctrl)
        XCTAssertEqual(f.app.ui.toast, "スペースの一覧を閉じてから送ってください")
        try await emit(#"{"id":1,"x":1,"y":3,"w":78,"h":20}"#, spaces: false)
        f.line.submit()
        XCTAssertEqual(sent(f.link), [Data("下書き".utf8)])
        XCTAssertEqual(f.line.text, "")
    }

    func testSubmitFailureShowsToastAndKeepsText() async throws {
        let (app, w) = startedApp()
        let keys = ExtraKeysModel(app: app)
        let line = InputLineModel(app: app, keys: keys)
        line.restore("hi")
        line.submit()
        XCTAssertEqual(line.text, "hi", "送れなかった時は文字を残す")
        XCTAssertNotNil(app.ui.toast)
        _ = w
    }

    // MARK: 外付けキー

    func testHardwareKeyPrintableIsAccepted() async throws {
        let f = try await operable()
        XCTAssertTrue(f.line.hardwareKey(usage: 4, characters: "a", charactersIgnoringModifiers: "a", mods: []))
        XCTAssertEqual(sent(f.link), [Data("a".utf8)])
        f.line.hardwareKeyReleased(usage: 4)
    }

    func testHardwareKeyModifierOnlyIsRejectedAndStopsRepeat() async throws {
        let f = try await operable()
        XCTAssertFalse(f.line.hardwareKey(usage: 224, characters: "", charactersIgnoringModifiers: "", mods: []))
        XCTAssertTrue(sent(f.link).isEmpty)
    }

    func testHardwareKeyOnceSendsOneCharacter() async throws {
        let f = try await operable()
        f.line.hardwareKeyOnce(usage: 4, characters: "a", charactersIgnoringModifiers: "a", mods: [])
        await settle()
        XCTAssertEqual(sent(f.link), [Data("a".utf8)], "一回の呼び出しで一打")
    }

    func testHardwareKeyDoesNotConsumePendingModifier() async throws {
        let f = try await operable()
        pressCtrl(f)
        XCTAssertTrue(f.line.hardwareKey(usage: 4, characters: "x", charactersIgnoringModifiers: "x", mods: []))
        XCTAssertEqual(f.keys.pendingMods, .ctrl, "外付けキーは、待っている修飾キーを外さない")
    }

    // MARK: 端末を選ぶ状態・片付け

    func testTerminalChosenStartsTrueAndFollowsEditing() async throws {
        let f = try await operable()
        XCTAssertTrue(f.line.terminalChosen)
        f.line.fieldEditingBegan()
        XCTAssertFalse(f.line.terminalChosen)
        f.line.terminalChosenByUser()
        XCTAssertTrue(f.line.terminalChosen)
    }

    func testSelectedMachineChangedClearsText() async throws {
        let f = try await operable()
        f.line.restore("abc")
        f.line.selectedMachineChanged(to: "b")
        XCTAssertEqual(f.line.text, "", "PC を替えたら、打ちかけの文字を捨てる")
    }

    func testHardwareKeysStoppedCancelsRepeat() async throws {
        let f = try await operable()
        f.line.hardwareKeysStopped()
        f.w.clock.advance(by: .milliseconds(10))
        XCTAssertEqual(sent(f.link), [], "止めても、何も送らない")
    }

    private func menuOpenOnScreen5(_ f: Fixture) async throws {
        let text = #"{"kind":"menu","title":"pick","sel":0,"filterable":false,"items":[{"label":"a","detail":"","separator":false,"disabled":false,"status":""}]}"#
        let b = Data([0x1B]) + Data("]7767;ikesu-ui;".utf8) + Data(Data(text.utf8).base64EncodedString().utf8) + Data([0x07])
        f.link.emit(.message(jmsg("screen_data", ["screen": .int(5), "data": .string(b.base64EncodedString())])))
        try await waitFor { f.app.screen.menu != nil }
    }

    func testChangedAfterPCSwitchUsesEmptyPreviousText() async throws {
        let f = try await operable()
        f.line.restore("a")
        f.line.selectedMachineChanged(to: "b")
        pressCtrl(f)
        f.line.changed("ba")
        XCTAssertTrue(sent(f.link).isEmpty, "PC を替えたら、前に見た文字も空になる")
    }

    func testReplacementIsNotSent() async throws {
        let f = try await operable()
        f.line.restore("ab")
        pressCtrl(f)
        f.line.changed("xcd")
        XCTAssertTrue(sent(f.link).isEmpty, "置き換えは、1文字の挿入ではないので送らない")
        XCTAssertEqual(f.line.text, "xcd")
    }

    func testEnterWithControlCharacterKeepsModifierAndSendsRaw() async throws {
        let f = try await operable()
        f.line.restore("\u{01}")
        pressCtrl(f)
        f.line.submit()
        XCTAssertEqual(sent(f.link), [Data([0x01])], "制御の1文字には修飾キーを付けず、そのまま送る")
        XCTAssertEqual(f.keys.pendingMods, .ctrl, "修飾キーは残す")
    }

    func testEnterWhileHeldKeepsTextWithoutToast() async throws {
        let f = try await operable()
        try await menuOpenOnScreen5(f)
        f.line.restore("hi")
        f.line.submit()
        XCTAssertEqual(f.line.text, "hi", "持っている時は文字を残す")
        XCTAssertNil(f.app.ui.toast, "持っている時は知らせない")
        XCTAssertTrue(sent(f.link).isEmpty)
    }

    func testHardwareRepeatStopsWhenKeyNotSent() async throws {
        let f = try await operable()
        XCTAssertTrue(f.line.hardwareKey(usage: 4, characters: "a", charactersIgnoringModifiers: "a", mods: []))
        try await waitFor { f.w.clock.waiting >= 1 }
        XCTAssertFalse(f.line.hardwareKey(usage: 224, characters: "", charactersIgnoringModifiers: "", mods: []))
        f.w.clock.advance(by: .milliseconds(500))
        await settle()
        XCTAssertEqual(sent(f.link).count, 1, "送らないキーを押したら、くり返しを止める")
    }

    func testHardwareKeyRepeatsWhileHeld() async throws {
        let f = try await operable()
        XCTAssertTrue(f.line.hardwareKey(usage: 4, characters: "a", charactersIgnoringModifiers: "a", mods: []))
        try await waitFor { f.w.clock.waiting >= 1 }
        f.w.clock.advance(by: .milliseconds(350))
        try await waitFor { self.sent(f.link).count == 2 }
        XCTAssertEqual(sent(f.link).count, 2, "押し続けるとくり返す")
    }

    func testHardwareKeyOnceDoesNotRepeat() async throws {
        let f = try await operable()
        f.line.hardwareKeyOnce(usage: 4, characters: "a", charactersIgnoringModifiers: "a", mods: [])
        await settle()
        f.w.clock.advance(by: .seconds(1))
        await settle()
        XCTAssertEqual(sent(f.link).count, 1, "一打は、離した知らせを自分で出すので、くり返さない")
    }

    /// キーの一覧の「入力欄の Return」（KeyGuide の1行目）: 文字があれば文字を送り、空なら Enter を送る（入力欄の道を見る）
    func testGuideReturnSendsTheLineWhenFilledAndEnterWhenEmpty() async throws {
        let f = try await operable()
        f.line.restore("ls")
        f.line.submit()
        XCTAssertEqual(sent(f.link), [Data("ls".utf8)], "文字がある → その文字を送る")
        f.line.submit()   // 欄は送って空になっている
        XCTAssertEqual(sent(f.link), [Data("ls".utf8), KeyBytes.code(.enter, mods: [], cursorApp: false)!], "空 → Enter を送る")
    }

    /// 表の「入力欄を編集している間の Ctrl+Tab」: 本番の入力欄の道（hardwareKeyOnce）で、PC へ1通だけ届く
    func testGuideCtrlTabFromTheFieldReachesThePCOnce() async throws {
        let f = try await operable()
        f.line.fieldEditingBegan()
        f.line.hardwareKeyOnce(usage: 43, characters: "\t", charactersIgnoringModifiers: "\t", mods: .ctrl)
        XCTAssertEqual(sent(f.link), [Data("\u{1b}[9;5u".utf8)], "PC へは Ctrl+Tab の1通だけ")
    }

    /// 変換の途中に届いた声の結果は、変換が終わるまで欄へ入らず、終わった後に末尾へ1回だけ足す
    func testVoiceResultHeldWhileComposingIsAddedOnceAfterwards() async throws {
        let f = try await operable()
        f.line.text = "か"
        f.line.compositionChanged(true)
        f.line.restore("後")
        XCTAssertEqual(f.line.text, "か", "変換の途中は、欄へ入らない")
        f.line.compositionChanged(false)
        XCTAssertEqual(f.line.text, "か後")
        f.line.compositionChanged(false)
        XCTAssertEqual(f.line.text, "か後", "1回だけ足す")
        XCTAssertEqual(sent(f.link), [])
    }

    /// 待っていた声の結果は、PC を替えたら捨てる（変換が終わっても、足さない）
    func testHeldVoiceResultIsDroppedWhenMachineChanges() async throws {
        let f = try await operable()
        f.line.compositionChanged(true)
        f.line.restore("後")
        f.line.selectedMachineChanged(to: nil)
        f.line.compositionChanged(false)
        XCTAssertEqual(f.line.text, "")
    }

    /// 変換の途中に PC を替えたら、変換は終わり（欄は空）。新しい PC で話した文字は、すぐ欄へ入る
    func testChangingMachineWhileComposingEndsCompositionAndLaterSpeechGoesIntoField() async throws {
        let f = try await operable()
        f.line.text = "か"
        f.line.compositionChanged(true)
        f.line.selectedMachineChanged(to: nil)
        XCTAssertFalse(f.line.composing, "PC を替えたら、変換は終わっている")
        XCTAssertEqual(f.line.text, "")
        f.line.restore("後")
        XCTAssertEqual(f.line.text, "後", "新しい PC では、すぐ欄へ入る")
    }

    /// 変換の途中で CTRL を待たせて1字送った（モデルが欄を戻す）: 変換は終わり、待っていた話した文字は戻した欄の末尾に1回だけ入る
    func testModifierSendWhileComposingEndsCompositionAndAddsSpokenTextOnce() async throws {
        let f = try await operable()
        f.keys.touchDown(ctrl, y: 0); f.keys.touchUp()
        f.line.compositionChanged(true)
        f.line.restore("後")
        f.line.changed("c")
        XCTAssertEqual(sent(f.link), [KeyBytes.text("c", mods: .ctrl)], "待っている CTRL で c を送る")
        XCTAssertFalse(f.line.composing, "モデルが欄を戻したら、変換は終わっている")
        XCTAssertEqual(f.line.text, "後", "待っていた話した文字は、欄の末尾に1回だけ入る")
        f.line.compositionChanged(false)
        XCTAssertEqual(f.line.text, "後", "2回目の知らせでは増えない")
    }

    /// 変換の途中で送った（⏎ の道）: PC へ出るのは変換中の文字だけ。話した文字は、空の欄に残る
    func testSendWhileComposingSendsOnlyTheComposedTextAndKeepsSpokenText() async throws {
        let f = try await operable()
        f.line.text = "か"
        f.line.compositionChanged(true)
        f.line.restore("後")
        f.line.submit()
        XCTAssertEqual(sent(f.link), [Data("か".utf8)], "PC へは変換中の文字だけ")
        XCTAssertEqual(f.line.text, "後", "話した文字は、空の欄に残る")
        XCTAssertFalse(f.line.composing)
    }

    /// 声の結果が入った後の改行は、「前後」を1通送る（結果は、改行を押す前に欄へ入っている）
    func testSubmitAfterResultSendsTheWholeLineOnce() async throws {
        let f = try await operable()
        f.line.text = "前"
        f.line.restore("後")
        f.line.submit()
        XCTAssertEqual(sent(f.link), [Data("前後".utf8)])
        assertInputsGoToOpenedScreen(f.link)
    }

    // MARK: 声の結果が、押している最中に入る（確かめていない文字を送らない）

    /// ⏎ を押している間に声の結果が欄へ入っても、離した時は送らない。欄は「前後」のまま。押し直すと1通で「前後」
    func testSubmitHeldWhileVoiceResultLandsSendsNothingOnRelease() async throws {
        let f = try await operable()
        f.keys.onAction = { [line = f.line] action in if action == .submit { line.submit() } }
        f.line.text = "前"
        f.keys.touchDown(ExtraKey(label: "⏎", main: .action(.submit)), y: 0)
        f.line.restore("後")
        f.keys.touchUp()
        XCTAssertEqual(sent(f.link), [], "押している間に入った文字は、離しても送らない")
        XCTAssertEqual(f.line.text, "前後", "欄には結果が残る")
        f.keys.touchDown(ExtraKey(label: "⏎", main: .action(.submit)), y: 0)
        f.keys.touchUp()
        XCTAssertEqual(sent(f.link), [Data("前後".utf8)], "押し直すと1通で「前後」")
        assertInputsGoToOpenedScreen(f.link)
    }

    /// ⏎ を押している間に、変換が決まって声の文が足されても（変換中の結果の後の確定）、離した時は送らない。押し直すと1通で「前後」
    func testSubmitHeldWhileComposingEndsSendsNothingOnRelease() async throws {
        let f = try await operable()
        f.keys.onAction = { [line = f.line] action in if action == .submit { line.submit() } }
        f.line.text = "前"
        f.line.compositionChanged(true)
        f.line.restore("後")
        f.keys.touchDown(ExtraKey(label: "⏎", main: .action(.submit)), y: 0)
        f.line.compositionChanged(false)
        f.keys.touchUp()
        XCTAssertEqual(sent(f.link), [], "押している間に変換が決まって足された文は、離しても送らない")
        XCTAssertEqual(f.line.text, "前後", "欄には全文が残る")
        f.keys.touchDown(ExtraKey(label: "⏎", main: .action(.submit)), y: 0)
        f.keys.touchUp()
        XCTAssertEqual(sent(f.link), [Data("前後".utf8)], "押し直すと1通で「前後」")
        assertInputsGoToOpenedScreen(f.link)
    }

    /// ⏎ 以外（矢印）を押している間に声の結果が入っても、矢印は止まらず、離した時に1通送られる
    func testArrowHeldWhileVoiceResultLandsStillSendsOnce() async throws {
        let f = try await operable()
        f.keys.onAction = { [line = f.line] action in if action == .submit { line.submit() } }
        let up = Data([0x1b, 0x5b, 0x41])
        f.keys.touchDown(ExtraKey(label: "↑", main: .bytes(up)), y: 0)
        f.line.restore("後")
        f.keys.touchUp()
        XCTAssertEqual(sent(f.link), [up], "矢印は止まらず、離した時に1通")
    }

    // MARK: 声で足した全文（lastSpoken）

    /// 足した時に、全文を覚える
    func testSpokenTextIsRememberedWhenAdded() async throws {
        let f = try await operable()
        XCTAssertNil(f.line.lastSpoken, "前提: 最初は無い")
        f.line.restore("後")
        XCTAssertEqual(f.line.lastSpoken, "後")
        XCTAssertEqual(f.line.text, "後")
    }

    /// 2回続けて足したら、つなげる（欄の文字も、両方）
    func testSpokenTextJoinsWhenAddedTwice() async throws {
        let f = try await operable()
        f.line.restore("後")
        f.line.restore("前")
        XCTAssertEqual(f.line.lastSpoken, "後前")
        XCTAssertEqual(f.line.text, "後前")
    }

    /// 利用者が文字を打つと、全文は消える（欄の続きではなくなる）
    func testSpokenTextIsClearedWhenTheFieldIsTyped() async throws {
        let f = try await operable()
        f.line.restore("後")
        f.line.changed("後x")
        XCTAssertNil(f.line.lastSpoken)
    }

    /// 欄が、知らせ（changed）の前に書き換えられていても、次の声の文は前の全文に続けない（全文は「後」だけ）
    func testSpokenTextIsNotContinuedWhenFieldWasRewrittenBeforeNextSpeech() async throws {
        let f = try await operable()
        f.line.restore("前")
        f.line.text = "修正"
        f.line.restore("後")
        XCTAssertEqual(f.line.text, "修正後", "欄は書き換えた後に足す")
        XCTAssertEqual(f.line.lastSpoken, "後", "前の声の文は、もう重ねに出さない")
    }

    /// 送れた時は、全文も消える（欄は空）
    func testSpokenTextIsClearedWhenSent() async throws {
        let f = try await operable()
        f.line.restore("後")
        f.line.submit()
        XCTAssertEqual(sent(f.link).count, 1, "前提: 送れた")
        XCTAssertEqual(f.line.text, "")
        XCTAssertNil(f.line.lastSpoken)
    }

    /// 送れなかった時は、文字も全文も残る
    func testSpokenTextStaysWhenSendFails() async throws {
        let f = try await operable()
        f.line.restore("後")
        f.app.connections.lock(source: "a", reason: .operateRequired)
        f.line.submit()
        await settle()
        XCTAssertEqual(f.line.text, "後", "前提: 送れなかった")
        XCTAssertEqual(f.line.lastSpoken, "後")
    }

    /// PC を替えたら、全文も消える（前の PC で足した文字は、新しい PC の欄へ続かない）
    func testSpokenTextIsClearedWhenMachineChanges() async throws {
        let f = try await operable()
        f.line.restore("後")
        f.line.selectedMachineChanged(to: nil)
        XCTAssertNil(f.line.lastSpoken)
    }

    /// 変換が終わった後に、待っていた声の結果を足すと、全文に入る
    func testSpokenTextIsRememberedWhenHeldResultIsAddedAfterComposition() async throws {
        let f = try await operable()
        f.line.compositionChanged(true)
        f.line.restore("後")
        XCTAssertNil(f.line.lastSpoken, "前提: 変換の途中は、まだ足していない")
        f.line.compositionChanged(false)
        XCTAssertEqual(f.line.lastSpoken, "後")
    }
}
