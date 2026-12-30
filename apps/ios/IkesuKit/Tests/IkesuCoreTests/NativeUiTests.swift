import Foundation
import XCTest
import IkesuCore
import IkesuProtocol

/// 合図（OSC 7767）の切り出し・メニューの行の対応づけ・ダイアログの判定・入力の整え方・矢印の列を確かめる。
/// 期待値は Kotlin（K/NativeUi.kt・K/ScreenActivity.kt・KT/NativeUiTest.kt）の動きと、設計の決まりから決めた。
final class NativeUiTests: XCTestCase {
    private let E = "\u{1B}"
    private let BEL = "\u{07}"

    // MARK: - 試験の部品

    /// 合図の1回分（ESC ] 7767 ; ikesu-ui ; <base64 JSON> BEL）。
    private func signal(_ json: String) -> Data {
        Data((E + "]7767;ikesu-ui;" + Data(json.utf8).base64EncodedString() + BEL).utf8)
    }

    private func json(_ text: String) -> JSONValue {
        try! JSONValue(parsing: Data(text.utf8))
    }

    /// 合図の JSON を base64 にし、空白で `total` バイトまで埋めた合図（base64 の中の空白は読まない）。
    private func paddedSignal(_ jsonText: String, total: Int) -> Data {
        let head = Array((E + "]7767;ikesu-ui;").utf8)
        var body = Array(Data(jsonText.utf8).base64EncodedString().utf8)
        precondition(head.count + body.count <= total + 1)
        body += Array(repeating: UInt8(ascii: " "), count: total - body.count)
        return Data(head + body + [0x07])
    }

    private func item(_ label: String, detail: String = "", status: String = "", separator: Bool = false, disabled: Bool = false, index: Int = 0, title: String = "T") -> NativeMenuItem {
        NativeMenuItem(title: title, label: label, detail: detail, status: status, separator: separator, disabled: disabled, index: index)
    }

    /// 行の番号は、並んだ順（0 から）に付け直す。
    private func menu(_ rows: [NativeMenuItem], title: String = "T", selected: Int = -1, filterable: Bool = false) -> NativeMenu {
        let numbered = rows.enumerated().map { offset, row in
            NativeMenuItem(title: row.title, label: row.label, detail: row.detail, status: row.status,
                           separator: row.separator, disabled: row.disabled, index: offset)
        }
        return NativeMenu(title: title, items: numbered, selected: selected, filterable: filterable)
    }

    private func dialog(title: String = "t", detail: String = "d", input: String? = nil, confirm: String = "", cancel: String = "", noButtons: Bool = false, continueOnly: Bool = false, lines: [String] = []) -> NativeDialog {
        NativeDialog(title: title, message: ([detail] + lines).filter { !$0.isEmpty }.joined(separator: "\n"), input: input, noButtons: noButtons, continueOnly: continueOnly, confirm: confirm, cancel: cancel, detail: detail)
    }

    // MARK: - 合図の切り出し（NativeUiScanner）

    func testSignalSplitAtEveryPositionIsFoundOnceAndNeverDrawn() {
        let bytes = Data("abc".utf8) + signal(#"{"kind":"menu","sel":0}"#) + Data("def".utf8)
        for cut in 0...bytes.count {
            for cut2 in cut...bytes.count {
                var scanner = NativeUiScanner()
                let a = scanner.scan(bytes.subdata(in: 0..<cut))
                let b = scanner.scan(bytes.subdata(in: cut..<cut2))
                let c = scanner.scan(bytes.subdata(in: cut2..<bytes.count))
                let kinds = (a.signals + b.signals + c.signals).compactMap { $0.string("kind") as String? }
                XCTAssertEqual(kinds, ["menu"], "cut \(cut),\(cut2)")
                XCTAssertEqual(String(decoding: a.screen + b.screen + c.screen, as: UTF8.self), "abcdef", "cut \(cut),\(cut2)")
            }
        }
    }

    func testPartialPrefixIsHeldAndReleasedWhenItMismatches() {
        var scanner = NativeUiScanner()
        let first = scanner.scan(Data("x\(E)]77".utf8))
        XCTAssertEqual(String(decoding: first.screen, as: UTF8.self), "x")
        // 途中まで合った列が外れたら、持っていた分を画面へ出す（ESC の後の普通の文字は、そのまま出る）。
        let second = scanner.scan(Data("X\(E)z".utf8))
        XCTAssertEqual(String(decoding: second.screen, as: UTF8.self), "\(E)]77X\(E)z")
        XCTAssertEqual(second.signals.count, 0)
    }

    func testOtherEscapesAreNotSignals() {
        let text = "\(E)]0;title\(BEL)\(E)[31mred\(E)]77x"
        var scanner = NativeUiScanner()
        let result = scanner.scan(Data(text.utf8))
        XCTAssertEqual(result.signals.count, 0)
        XCTAssertEqual(String(decoding: result.screen, as: UTF8.self), text)
    }

    func testSignalsAreFoundInOneChunkInOrder() {
        var scanner = NativeUiScanner()
        let bytes = signal(#"{"kind":"menu"}"#) + Data("|".utf8) + signal(#"{"kind":"dialog"}"#)
        let result = scanner.scan(bytes)
        XCTAssertEqual(result.signals.map { $0.string("kind") }, ["menu", "dialog"])
        XCTAssertEqual(String(decoding: result.screen, as: UTF8.self), "|")
    }

    func testSignalAtTheSizeLimitIsKeptAndOneByteOverIsDropped() {
        let text = #"{"kind":"menu","title":"x"}"#
        var scanner = NativeUiScanner()
        let kept = scanner.scan(paddedSignal(text, total: NativeUiScanner.max))
        XCTAssertEqual(kept.signals.map { $0.string("kind") }, ["menu"])
        XCTAssertEqual(kept.screen, Data())

        var scanner2 = NativeUiScanner()
        let dropped = scanner2.scan(paddedSignal(text, total: NativeUiScanner.max + 1))
        XCTAssertEqual(dropped.signals.count, 0)
        XCTAssertEqual(dropped.screen, Data(), "上限を超えた合図は画面にも出ない")
    }

    func testOversizedSignalIsDroppedAndTheScanContinues() {
        var scanner = NativeUiScanner()
        let big = Data("a\(E)]7767;ikesu-ui;".utf8) + Data(repeating: UInt8(ascii: "A"), count: NativeUiScanner.max + 10) + Data([0x07]) + Data("b".utf8)
        let result = scanner.scan(big)
        XCTAssertEqual(result.signals.count, 0)
        XCTAssertEqual(String(decoding: result.screen, as: UTF8.self), "ab")
        XCTAssertEqual(scanner.scan(signal(#"{"kind":"none"}"#)).signals, [json(#"{"kind":"none"}"#)], "捨てた後の合図は、また読める")
    }

    // 入口の途中で ESC がもう1つ来たら、そこから新しい入口として読む（外すと、合図が文字として描かれる）
    func testEscapeInsideThePartialPrefixStartsANewSignal() {
        for head in [E, "\(E)]", "\(E)]7767;ikesu-ui"] {
            var scanner = NativeUiScanner()
            let result = scanner.scan(Data(head.utf8) + signal(#"{"kind":"none"}"#))
            XCTAssertEqual(result.signals.count, 1, head)
            XCTAssertEqual(result.screen, Data(head.utf8))
        }
    }

    func testBadSignalsAreDroppedWithoutReachingTheScreen() {
        let bad = [
            "[1]",            // JSON だが、オブジェクトではない
            "3",              // 数だけ
            "{",              // 途中で切れた JSON
            "",               // 空
        ]
        for text in bad {
            var scanner = NativeUiScanner()
            let result = scanner.scan(Data((E + "]7767;ikesu-ui;" + Data(text.utf8).base64EncodedString() + BEL).utf8))
            XCTAssertEqual(result.signals.count, 0, text)
            XCTAssertEqual(result.screen, Data(), text)
        }
        // base64 として読めない（文字が1つ余る）合図も、画面へは出さずに捨てる。
        var scanner = NativeUiScanner()
        let odd = scanner.scan(Data((E + "]7767;ikesu-ui;A" + BEL + "z").utf8))
        XCTAssertEqual(odd.signals.count, 0)
        XCTAssertEqual(String(decoding: odd.screen, as: UTF8.self), "z")
    }

    func testBase64WithLineBreaksOrPaddingWithoutEqualsIsAccepted() {
        // Java の MIME 復号（Kotlin 側）と同じく、base64 の中の改行や空白は読まず、詰め（=）が無くても読む。
        var scanner = NativeUiScanner()
        let text = #"{"kind":"menu"}"#
        let encoded = Data(text.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
        let withBreak = String(encoded.prefix(4)) + "\r\n" + String(encoded.dropFirst(4))
        let result = scanner.scan(Data((E + "]7767;ikesu-ui;" + withBreak + BEL).utf8))
        XCTAssertEqual(result.signals.map { $0.string("kind") }, ["menu"])
    }

    /// 同じ入力を、塊の切り方を変えて何通りか流しても、結果が同じこと（でたらめな列でも）。
    func testRandomBytesGiveTheSameResultForAnyChunking() {
        var seed: UInt64 = 0x5eed
        func next() -> UInt64 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return seed >> 33 }
        let alphabet: [UInt8] = Array(E.utf8) + Array("]7767;ikesu-ui[_G\\".utf8) + [0x07, 0x41, 0x2b, 0x2f, 0x3d, 0x20, 0x0a, 0x80]
        for _ in 0..<300 {
            let n = Int(next() % 80) + 1
            let bytes = Data((0..<n).map { _ in alphabet[Int(next() % UInt64(alphabet.count))] })
            var whole = NativeUiScanner()
            let w = whole.scan(bytes)
            var split = NativeUiScanner()
            var screen = Data()
            var signals: [JSONValue] = []
            var start = 0
            while start < bytes.count {
                let end = min(bytes.count, start + Int(next() % 5) + 1)
                let r = split.scan(bytes.subdata(in: start..<end))
                screen += r.screen
                signals += r.signals
                start = end
            }
            XCTAssertEqual(screen, w.screen)
            XCTAssertEqual(signals, w.signals)
        }
    }

    // MARK: - メニュー（NativeMenu.decode・row(for:from:)・filtered）

    func testMenuDecodesRowsSelectionAndFlags() throws {
        let m = try XCTUnwrap(NativeMenu.decode(json(#"{"kind":"menu","title":"Main","sel":2,"filterable":true,"items":[{"label":"a","detail":"d","status":"s"},{"separator":true},{"label":"b","disabled":true},{"label":"c"}]}"#)))
        XCTAssertEqual(m.title, "Main")
        XCTAssertEqual(m.selected, 2)
        XCTAssertTrue(m.filterable)
        XCTAssertEqual(m.items.map { $0.label }, ["a", "", "b", "c"])
        XCTAssertEqual(m.items.map { $0.index }, [0, 1, 2, 3])
        XCTAssertEqual(m.items.map { $0.title }, ["Main", "Main", "Main", "Main"], "行の JSON には題が無いので、全部の行に一覧の題を入れる")
        XCTAssertEqual(m.items[0].detail, "d")
        XCTAssertEqual(m.items[0].status, "s")
        XCTAssertTrue(m.items[1].separator)
        XCTAssertTrue(m.items[2].disabled)
        XCTAssertFalse(m.items[3].disabled)
    }

    func testMenuDefaultsAndNonObjectRows() throws {
        let m = try XCTUnwrap(NativeMenu.decode(json(#"{"kind":"menu","items":[{"label":"a"},5]}"#)))
        XCTAssertEqual(m.selected, -1, "sel が無ければ -1")
        XCTAssertFalse(m.filterable)
        XCTAssertEqual(m.title, "")
        // オブジェクトでない行は、空の行として数える（Kotlin の JSONObject() と同じ。数が合わないと Enter の数がずれる）。
        XCTAssertEqual(m.items.map { $0.label }, ["a", ""])
        XCTAssertEqual(m.items.map { $0.index }, [0, 1])
        XCTAssertNil(NativeMenu.decode(json(#"{"kind":"dialog"}"#)))
        XCTAssertNil(NativeMenu.decode(json(#"{"title":"no kind"}"#)))
    }

    func testRowFindsTheSameRowByIndexWhenTheListIsUnchangedEvenWithDuplicateLabels() {
        let old = menu([item("x"), item("x"), item("y")], selected: 0)
        let new = menu([item("x"), item("x"), item("y")], selected: 2)
        XCTAssertEqual(new.row(for: old.items[1], from: old), 1, "同じ文字の行が並んでも、押した番号の行")
        XCTAssertEqual(new.row(for: old.items[0], from: old), 0)
    }

    func testStatusAloneDoesNotChangeTheRowMatch() {
        let old = menu([item("a", status: "1"), item("b", status: "1")])
        let new = menu([item("a", status: "2"), item("b", status: "2")])
        XCTAssertEqual(new.row(for: old.items[1], from: old), 1)
    }

    func testRowIsNotFoundWhenOnlyTheTitleDiffers() {
        let old = menu([item("a", title: "A"), item("b", title: "A")], title: "A")
        let new = menu([item("a", title: "B"), item("b", title: "B")], title: "B")
        for row in old.items {
            XCTAssertNil(new.row(for: row, from: old), "題だけが違う別の一覧には、どの行も当たらない")
        }
    }

    func testRowMovesWhenOneRowIsAddedInFront() {
        let labels = (0..<10).map { "r\($0)" }
        let old = menu(labels.enumerated().map { item($0.element, index: $0.offset) })
        let new = menu([item("new")] + labels.enumerated().map { item($0.element, index: $0.offset + 1) })
        XCTAssertEqual(new.row(for: old.items[7], from: old), 8, "中身で探して、ずれた番号")
    }

    func testTwoMatchesOrNoMatchGiveNil() {
        let old = menu([item("a"), item("b")])
        let twoMatches = menu([item("b"), item("a"), item("b")])
        XCTAssertNil(twoMatches.row(for: old.items[1], from: old))
        let noMatch = menu([item("a"), item("c")])
        XCTAssertNil(noMatch.row(for: old.items[1], from: old))
    }

    func testRowThatBecameDisabledOrSeparatorIsNotFound() {
        let old = menu([item("a"), item("b")])
        let disabled = menu([item("a"), item("b", disabled: true)])
        XCTAssertNil(disabled.row(for: old.items[1], from: old))
        let separator = menu([item("a"), item("b", separator: true)])
        XCTAssertNil(separator.row(for: old.items[1], from: old))
    }

    func testFilteredMatchesLabelOrDetailCaseInsensitivelyAndKeepsIndex() {
        let rows = [
            item("main", index: 0),
            item("", separator: true, index: 1),
            item("b", detail: "contains MAIN here", index: 2),
            item("c", index: 3),
        ]
        let m = menu(rows, filterable: true)
        XCTAssertEqual(m.filtered("MAIN").map { $0.index }, [0, 2], "区切りは絞り込み中は出さない。詳細だけの一致も出る")
        XCTAssertEqual(m.filtered("zzz").map { $0.index }, [])
        XCTAssertEqual(m.filtered("").map { $0.index }, [0, 1, 2, 3], "空の query は全部")
        XCTAssertEqual(m.filtered("c").map { $0.label }, ["b", "c"], "detail の contains にも c が入るので、b も出る")
        // 絞り込んだ行で押しても、元の一覧の番号で当たる。
        let picked = m.filtered("MAIN")[1]
        XCTAssertEqual(m.row(for: picked, from: m), 2)
    }

    // MARK: - ダイアログ（NativeDialog）

    func testDialogDecodesButtonsMessageAndInput() throws {
        let d = try XCTUnwrap(NativeDialog.decode(json(#"{"kind":"dialog","title":"Delete?","detail":"d1","lines":["l1","","l2"],"confirm":"delete","cancel":"keep","no_buttons":true,"continue_only":false,"input":"abc"}"#)))
        XCTAssertEqual(d.title, "Delete?")
        XCTAssertEqual(d.message, "d1\nl1\nl2", "空の行は除く")
        XCTAssertEqual(d.confirmLabel, "delete")
        XCTAssertEqual(d.cancelLabel, "keep")
        XCTAssertTrue(d.noButtons)
        XCTAssertFalse(d.continueOnly)
        XCTAssertEqual(d.input, "abc")
    }

    func testDialogInputIsNilOnlyWhenMissingOrNull() throws {
        XCTAssertNil(try XCTUnwrap(NativeDialog.decode(json(#"{"kind":"dialog"}"#))).input)
        XCTAssertNil(try XCTUnwrap(NativeDialog.decode(json(#"{"kind":"dialog","input":null}"#))).input)
        XCTAssertEqual(try XCTUnwrap(NativeDialog.decode(json(#"{"kind":"dialog","input":""}"#))).input, "", "空の入力欄は、入力欄がある")
    }

    func testDialogWithEmptyConfirmHasNoConfirmButton() throws {
        let d = try XCTUnwrap(NativeDialog.decode(json(#"{"kind":"dialog","title":"t"}"#)))
        XCTAssertNil(d.confirmLabel, "confirm が空なら、決定のボタンを出さない（OK で埋めない）")
        XCTAssertEqual(d.cancelLabel, "やめる")
        XCTAssertNil(d.input)
        XCTAssertEqual(d.message, "")
        let c = try XCTUnwrap(NativeDialog.decode(json(#"{"kind":"dialog","title":"t","continue_only":true}"#)))
        XCTAssertNil(c.confirmLabel)
        let e = try XCTUnwrap(NativeDialog.decode(json(#"{"kind":"dialog","title":"t","continue_only":true,"confirm":"続ける"}"#)))
        XCTAssertEqual(e.confirmLabel, "続ける")
        XCTAssertNil(NativeDialog.decode(json(#"{"kind":"menu"}"#)))
    }

    func testSameQuestionIgnoresInputTextAndLines() {
        let base = dialog(input: "abc", lines: ["x"])
        XCTAssertTrue(base.sameQuestion(as: dialog(input: "xyz", lines: ["x"])), "入力の文字だけが違う")
        XCTAssertTrue(base.sameQuestion(as: dialog(input: "abc", lines: ["y"])), "lines だけが違う")
    }

    func testSameQuestionChangesWithEachQuestionPart() {
        let base = dialog(title: "t", input: "abc", confirm: "c", cancel: "k", noButtons: false, continueOnly: false)
        XCTAssertFalse(base.sameQuestion(as: dialog(title: "u", input: "abc", confirm: "c", cancel: "k")), "題")
        XCTAssertFalse(base.sameQuestion(as: dialog(title: "t", input: "abc", confirm: "d", cancel: "k")), "confirm")
        XCTAssertFalse(base.sameQuestion(as: dialog(title: "t", input: "abc", confirm: "c", cancel: "j")), "cancel")
        XCTAssertFalse(base.sameQuestion(as: dialog(title: "t", input: "abc", confirm: "c", cancel: "k", noButtons: true)), "no_buttons")
        XCTAssertFalse(base.sameQuestion(as: dialog(title: "t", input: "abc", confirm: "c", cancel: "k", continueOnly: true)), "continue_only")
        XCTAssertFalse(base.sameQuestion(as: dialog(title: "t", input: nil, confirm: "c", cancel: "k")), "入力欄の有る無し")
    }

    func testDetailCountsOnlyWhenThereIsAnInputField() {
        XCTAssertFalse(dialog(detail: "d1", input: "a").sameQuestion(as: dialog(detail: "d2", input: "a")), "入力欄のある物は、detail も比べる")
        XCTAssertTrue(dialog(detail: "d1", input: nil).sameQuestion(as: dialog(detail: "d2", input: nil)), "入力欄の無い物の detail は比べない（画面の幅で切り詰められる）")
    }

    func testClosesMatchesThePCsButtonNames() {
        XCTAssertTrue(dialog(cancel: "cancel").closes(.cancel))
        XCTAssertTrue(dialog(cancel: "").closes(.cancel), "空は「やめる」で、閉じる操作")
        XCTAssertFalse(dialog(cancel: "back").closes(.cancel))
        XCTAssertTrue(dialog(confirm: "close").closes(.confirm))
        XCTAssertTrue(dialog(confirm: "cancel").closes(.confirm), "PC の SSH 確認")
        XCTAssertFalse(dialog(confirm: "delete").closes(.confirm))
        XCTAssertFalse(dialog(confirm: "rename").closes(.confirm))
        XCTAssertFalse(dialog(confirm: "next").closes(.confirm))
        XCTAssertFalse(dialog(confirm: "close panes").closes(.confirm), "前の部分だけが同じ名前は閉じる操作ではない")
        XCTAssertFalse(dialog(confirm: "").closes(.confirm))
    }

    func testSanitizeInputTurnsNewlineRunsIntoOneSpaceAndDropsControls() {
        XCTAssertEqual(NativeDialog.sanitizeInput("hello\r\nworld"), "hello world")
        XCTAssertEqual(NativeDialog.sanitizeInput("a\n\n\nb"), "a b")
        XCTAssertEqual(NativeDialog.sanitizeInput("x\(E)[31my"), "x[31my", "ESC は除く")
        XCTAssertEqual(NativeDialog.sanitizeInput("a\u{85}b\u{7F}c\tb"), "abcb", "C1・DEL・タブは除く")
        XCTAssertEqual(NativeDialog.sanitizeInput("a\r\u{01}\nb"), "a  b", "改行の続きは、間に制御文字があれば別の続きとして数える")
        XCTAssertEqual(NativeDialog.sanitizeInput("日本語 ok"), "日本語 ok")
        XCTAssertEqual(NativeDialog.sanitizeInput(""), "")
    }

    // MARK: - 結合文字（印の直後に U+0301 が付いても、見落とさず・誤って一致させない）

    func testCombiningMarkAfterACharacterStillMatchesTheSearchLikeKotlin() {
        let rows = [item("c\u{301}", detail: "x", index: 0), item("e\u{301}", detail: "y", index: 1), item("\u{E9}", detail: "z", index: 2)]
        let m = menu(rows, filterable: true)
        XCTAssertEqual(m.filtered("c").map { $0.index }, [0], "c の後ろの結合文字は、c の一致を消さない（Kotlin の contains と同じ）")
        XCTAssertEqual(m.filtered("e").map { $0.index }, [1])
        XCTAssertEqual(m.filtered("e\u{301}").map { $0.index }, [1], "結合文字を含む query は、同じ印の列だけに当たる")
        XCTAssertEqual(m.filtered("\u{E9}").map { $0.index }, [2])
        XCTAssertEqual(m.filtered("e\u{301}").map { $0.index }, [1], "é（1文字）は e + 結合文字（2文字）と別の文字")
    }

    func testRowMatchComparesScalarsNotVisibleCharacters() {
        // 見た目が同じ「é」（1文字）と「e + 結合文字」（2文字）は、一覧の中で別の行。内容で探すと当たらない。
        let old = menu([item("\u{E9}"), item("b")])
        let new = menu([item("e\u{301}"), item("b")])
        XCTAssertNil(new.row(for: old.items[0], from: old))
    }

    func testCombiningMarkDoesNotChangeTheCommandWords() {
        XCTAssertTrue(dialog(cancel: "back\u{301}").closes(.cancel), "back に結合文字が付けば、別の字（閉じる操作）。印の列で比べる")
        XCTAssertFalse(dialog(cancel: "back").closes(.cancel))
        XCTAssertFalse(dialog(confirm: "close\u{301}").closes(.confirm))
        XCTAssertTrue(dialog(confirm: "close").closes(.confirm))
        XCTAssertFalse(dialog(title: "t", confirm: "c\u{301}", cancel: "k").sameQuestion(as: dialog(title: "t", confirm: "c", cancel: "k")))
    }

    func testCombiningMarkAfterControlsIsKeptOrDroppedByTheControlOnly() {
        XCTAssertEqual(NativeDialog.sanitizeInput("a\r\u{301}\nb"), "a \u{301} b", "改行の後の結合文字は、そのまま残る")
        XCTAssertEqual(NativeDialog.sanitizeInput("a\u{301}\u{7}b"), "a\u{301}b", "BEL だけを除き、前の結合文字は残す")
    }

    func testCombiningMarkAfterTheSignalTerminatorIsDrawnNotLost() {
        var scanner = NativeUiScanner()
        let bytes = signal(#"{"kind":"menu"}"#) + Data("\u{301}x".utf8)
        let result = scanner.scan(bytes)
        XCTAssertEqual(result.signals.count, 1)
        XCTAssertEqual(String(decoding: result.screen, as: UTF8.self), "\u{301}x")
    }

    // MARK: - ペインの範囲とスペース名（TerminalPaneLayout）

    func testPaneRectEndsAreExclusive() {
        let r = TerminalPaneRect(left: 0, top: 0, right: 10, bottom: 5)
        XCTAssertTrue(r.contains(x: 9, y: 4))
        XCTAssertFalse(r.contains(x: 10, y: 4), "右の外")
        XCTAssertFalse(r.contains(x: 0, y: 5), "下の外")
        XCTAssertFalse(r.contains(x: -1, y: 0))
    }

    /// 上下に分けた画面（上のペインの高さを決める。1行目は見出し、間に枠の1行）
    private func split(rows: Int, upper: Int) -> TerminalPaneLayout {
        TerminalPaneLayout.decode(json(#"{"cols":40,"rows":\#(rows),"panes":[{"id":1,"x":0,"y":1,"w":40,"h":\#(upper)},{"id":2,"x":0,"y":\#(upper + 2),"w":40,"h":\#(rows - upper - 2)}]}"#))
    }

    /// 画面の大きさが変わっても、指を置いたペインの中を指し続ける（分け方が偏っていても、どのマスでも）
    func testPanePlaceStaysInTheSamePane() throws {
        for (old, new) in [(split(rows: 12, upper: 3), split(rows: 32, upper: 9)), (split(rows: 32, upper: 9), split(rows: 12, upper: 3)),
                           (split(rows: 20, upper: 14), split(rows: 44, upper: 30))] {
            for row in 1...old.size.rows {
                let was = old.paneAt(cols: 40, rows: old.size.rows, x: 6, y: row - 1)
                guard let place = old.place(col: 7, row: row) else {
                    XCTAssertNil(was, "ペインの中なら、場所が分かる")
                    continue
                }
                XCTAssertEqual(old.cell(of: place)?.row, row, "変わっていなければ、同じマス")
                let now = try XCTUnwrap(new.cell(of: place))
                XCTAssertEqual(now.col, 7)
                let rect = try XCTUnwrap(new.paneAt(cols: 40, rows: new.size.rows, x: now.col - 1, y: now.row - 1))
                XCTAssertEqual(rect.top == 1, was?.top == 1, "\(row)行目: 上は上、下は下")
            }
        }
    }

    /// 並べ直した知らせかを見分ける（大きさが変わると、PC は並べ直す前に1度、新しい大きさと前の範囲を知らせる）
    func testMovedTellsARealRedrawFromTheOldPanes() {
        let old = split(rows: 24, upper: 7)
        let stale = TerminalPaneLayout.decode(json(#"{"cols":40,"rows":48,"panes":[{"id":1,"x":0,"y":1,"w":40,"h":7},{"id":2,"x":0,"y":9,"w":40,"h":15}]}"#))
        XCTAssertFalse(stale.moved(from: old), "大きさだけ新しい")
        XCTAssertFalse(TerminalPaneLayout.decode(json(#"{"cols":40,"rows":12,"panes":[{"id":1,"x":0,"y":1,"w":40,"h":7}]}"#)).moved(from: old), "はみ出すペインを除いただけ")
        XCTAssertFalse(TerminalPaneLayout.decode(json(#"{"cols":40,"rows":48,"panes":[]}"#)).moved(from: old), "何か重なっている")
        XCTAssertTrue(split(rows: 48, upper: 14).moved(from: old))
        XCTAssertTrue(split(rows: 25, upper: 7).moved(from: old), "下のペインだけが1行伸びた")
        XCTAssertTrue(old.moved(from: nil))
    }

    /// ペインの外・番号の無いペイン・なくなったペイン・同じ番号が2つ、では、場所を決めない
    func testPanePlaceIsNilWhenThePaneIsUnknown() throws {
        let layout = split(rows: 12, upper: 3)
        XCTAssertNil(layout.place(col: 1, row: 1), "見出しの行")
        XCTAssertNil(layout.place(col: 1, row: 5), "枠の行")
        XCTAssertNil(layout.place(col: 1, row: 40), "画面の外")
        XCTAssertNil(TerminalPaneLayout.decode(json(#"{"cols":40,"rows":20,"panes":[{"x":0,"y":0,"w":10,"h":5}]}"#)).place(col: 1, row: 1), "番号が無い")
        let place = try XCTUnwrap(layout.place(col: 1, row: 2))
        XCTAssertNil(TerminalPaneLayout.decode(json(#"{"cols":40,"rows":12,"panes":[{"id":2,"x":0,"y":0,"w":40,"h":12}]}"#)).cell(of: place), "閉じられた")
        XCTAssertNil(TerminalPaneLayout.decode(json(#"{"cols":40,"rows":12,"panes":[{"id":1,"x":0,"y":0,"w":9,"h":9},{"id":1,"x":9,"y":0,"w":9,"h":9}]}"#)).cell(of: place), "番号が重なる")
    }

    func testPaneAtFindsThePaneOnlyForTheSameSize() {
        let layout = TerminalPaneLayout.decode(json(#"{"kind":"panes","cols":40,"rows":20,"panes":[{"x":0,"y":0,"w":10,"h":5},{"x":10,"y":0,"w":30,"h":20}]}"#))
        XCTAssertEqual(layout.paneAt(cols: 40, rows: 20, x: 9, y: 4), TerminalPaneRect(left: 0, top: 0, right: 10, bottom: 5))
        XCTAssertEqual(layout.paneAt(cols: 40, rows: 20, x: 10, y: 4), TerminalPaneRect(left: 10, top: 0, right: 40, bottom: 20))
        XCTAssertNil(layout.paneAt(cols: 40, rows: 20, x: 10, y: 20), "画面の外")
        XCTAssertNil(layout.paneAt(cols: 41, rows: 20, x: 0, y: 0), "大きさが違う")
    }

    func testOverlappingPanesGiveNoPane() {
        let layout = TerminalPaneLayout.decode(json(#"{"cols":40,"rows":20,"panes":[{"x":0,"y":0,"w":10,"h":5},{"x":5,"y":0,"w":10,"h":5}]}"#))
        XCTAssertNil(layout.paneAt(cols: 40, rows: 20, x: 7, y: 0), "2つに重なる位置は、どちらとも決めない")
        XCTAssertEqual(layout.paneAt(cols: 40, rows: 20, x: 4, y: 0)?.left, 0)
        XCTAssertEqual(layout.paneAt(cols: 40, rows: 20, x: 12, y: 0)?.left, 5)
    }

    func testPaneWithBadBoundsIsDroppedOneByOne() {
        // 1つずつ、ちょうどの境目と1超えで見る（cols 40・rows 20）。
        func at(_ pane: String, _ x: Int, _ y: Int) -> TerminalPaneRect? {
            TerminalPaneLayout.decode(json(#"{"cols":40,"rows":20,"panes":[\#(pane)]}"#)).paneAt(cols: 40, rows: 20, x: x, y: y)
        }
        XCTAssertNotNil(at(#"{"x":0,"y":0,"w":40,"h":20}"#, 39, 19), "全部の範囲はちょうど通る")
        XCTAssertNil(at(#"{"x":40,"y":0,"w":1,"h":1}"#, 39, 0), "x が cols と同じ（外）")
        XCTAssertNil(at(#"{"x":-1,"y":0,"w":1,"h":1}"#, 0, 0), "x が負")
        XCTAssertNil(at(#"{"x":0,"y":0,"w":0,"h":1}"#, 0, 0), "w が 0")
        XCTAssertNotNil(at(#"{"x":10,"y":0,"w":30,"h":1}"#, 39, 0), "x + w がちょうど cols")
        XCTAssertNil(at(#"{"x":10,"y":0,"w":31,"h":1}"#, 39, 0), "x + w が cols の1超え")
        XCTAssertNotNil(at(#"{"x":0,"y":10,"w":1,"h":10}"#, 0, 19), "y + h がちょうど rows")
        XCTAssertNil(at(#"{"x":0,"y":10,"w":1,"h":11}"#, 0, 19), "y + h が rows の1超え")
        XCTAssertNil(at(#"{"x":0,"y":0,"w":1,"h":0}"#, 0, 0), "h が 0")
    }

    func testPaneCountMustFitTheGridAndNonObjectRowsAreSkipped() {
        // 個数は、オブジェクトでない行も数えて、cols × rows（4）まで。4個はちょうど通る。
        let fits = TerminalPaneLayout.decode(json(#"{"cols":2,"rows":2,"panes":[5,{"x":1,"y":1,"w":1,"h":1},{"x":0,"y":0,"w":1,"h":1},{"x":1,"y":0,"w":1,"h":1}]}"#))
        XCTAssertNotNil(fits.paneAt(cols: 2, rows: 2, x: 1, y: 1), "4個（オブジェクトでない1個を含む）はちょうど通り、オブジェクトでない行だけ飛ばす")
        XCTAssertNotNil(fits.paneAt(cols: 2, rows: 2, x: 0, y: 0))
        let tooMany = TerminalPaneLayout.decode(json(#"{"cols":2,"rows":2,"panes":[{"x":0,"y":0,"w":1,"h":1},{"x":1,"y":0,"w":1,"h":1},{"x":0,"y":1,"w":1,"h":1},{"x":1,"y":1,"w":1,"h":1},{"x":0,"y":0,"w":1,"h":1}]}"#))
        XCTAssertNil(tooMany.paneAt(cols: 2, rows: 2, x: 1, y: 1), "5個は cols × rows を超えるので、配置ごと空")
    }

    func testHugeOrNonPositiveSizesGiveAnEmptyLayout() {
        let pane = #"[{"x":0,"y":0,"w":1,"h":1}]"#
        let huge = TerminalPaneLayout.decode(json(#"{"cols":4000000000,"rows":4000000000,"panes":\#(pane)}"#))
        XCTAssertNil(huge.paneAt(cols: 4000000000, rows: 4000000000, x: 0, y: 0))
        XCTAssertNil(huge.space)
        let justOver = TerminalPaneLayout.decode(json(#"{"cols":2147483648,"rows":1,"panes":\#(pane)}"#))
        XCTAssertNil(justOver.paneAt(cols: 2147483648, rows: 1, x: 0, y: 0), "Int32 の1超え")
        let maxInt32 = TerminalPaneLayout.decode(json(#"{"cols":2147483647,"rows":1,"panes":\#(pane)}"#))
        XCTAssertNotNil(maxInt32.paneAt(cols: 2147483647, rows: 1, x: 0, y: 0), "Int32 のちょうど")
        let zero = TerminalPaneLayout.decode(json(#"{"cols":0,"rows":1,"panes":\#(pane)}"#))
        XCTAssertNil(zero.paneAt(cols: 0, rows: 1, x: 0, y: 0))
        let missing = TerminalPaneLayout.decode(json(#"{"cols":5,"rows":5}"#))
        XCTAssertNil(missing.paneAt(cols: 5, rows: 5, x: 0, y: 0), "panes が無い")
    }

    func testSpaceNameIsTrimmedAndOnlyNonEmptyStrings() {
        XCTAssertEqual(TerminalPaneLayout.decode(json(#"{"kind":"panes","cols":40,"rows":20,"panes":[],"spaces":false,"space":"  ikesu の Android ヘッダー "}"#)).space, "ikesu の Android ヘッダー")
        XCTAssertNil(TerminalPaneLayout.decode(json(#"{"kind":"panes","cols":40,"rows":20,"panes":[]}"#)).space)
        XCTAssertNil(TerminalPaneLayout.decode(json(#"{"kind":"panes","cols":40,"rows":20,"panes":[],"space":"  "}"#)).space)
        XCTAssertNil(TerminalPaneLayout.decode(json(#"{"kind":"panes","cols":40,"rows":20,"panes":[],"space":3}"#)).space)
    }

    /// PC の配置の決まり（internal/model/geometry.go の PanesArea・PaneContentRect）で、外枠の並びから、届く範囲を作る
    private func layout(cols: Int, rows: Int, borders: Bool = true, _ outer: [(x: Int, y: Int, w: Int, h: Int)]) -> TerminalPaneLayout {
        let panes = outer.enumerated().map { index, r -> String in
            let framed = borders && r.w > 2 && r.h > 2
            return #"{"id":\#(index),"x":\#(r.x + (framed ? 1 : 0)),"y":\#(r.y + (framed ? 1 : 0)),"w":\#(r.w - (framed ? 2 : 0)),"h":\#(r.h - (framed ? 2 : 0))}"#
        }.joined(separator: ",")
        return TerminalPaneLayout.decode(json(#"{"kind":"panes","cols":\#(cols),"rows":\#(rows),"panes":[\#(panes)]}"#))
    }

    /// 同じ分け方を、スマホ用（上の2行の下・いちばん下の行まで）と、広い画面用（タブの 0〜2 行の下・操作の1行の上・左の一覧の右）に置いて、必ず見分ける。
    /// 縦の列の幅と、その中の行の高さを、枠の付かない小さなペイン（1・2）も混ぜて、総当たりで作る
    func testPhoneShapeIsToldApartForEverySplit() {
        func splits(_ total: Int, _ small: [Int]) -> [[Int]] {
            var all: [[Int]] = [[total]]
            for a in small + [total / 2] { all += [[a, total - a], [total - a, a]] }
            for a in small { for b in small { all += [[a, b, total - a - b], [a, total - a - b, b], [total - a - b, a, b]] } }
            return all.filter { $0.allSatisfy { $0 > 0 } }
        }
        var checked = 0
        let cols = 50, rows = 24
        for borders in [true, false] {
            for (left, right, top, bottom, phone) in [(0, 0, 2, 0, true), (0, 0, 0, 1, false), (0, 0, 1, 1, false), (0, 0, 2, 1, false),
                                                      (2, 0, 2, 1, false), (20, 0, 2, 1, false), (0, 20, 2, 1, false)] {
                let width = cols - left - right, height = rows - top - bottom
                for columns in splits(width, [1, 2, 3]) {
                    let heights = splits(height, [1, 2, 3, 4])
                    for pick in 0..<heights.count {
                        var outer: [(x: Int, y: Int, w: Int, h: Int)] = []
                        var x = left
                        for (n, w) in columns.enumerated() {   // 列ごとに、違う分け方を当てる
                            var y = top
                            for h in heights[(pick + n * 7) % heights.count] { outer.append((x, y, w, h)); y += h }
                            x += w
                        }
                        let drawn = layout(cols: cols, rows: rows, borders: borders, outer)
                        if drawn.isPhoneShaped != phone { return XCTFail("見分け違い: 枠 \(borders) 左 \(left) 右 \(right) 上 \(top) 下 \(bottom) \(outer)") }
                        checked += 1
                    }
                }
            }
        }
        XCTAssertGreaterThan(checked, 10_000)
    }

    /// 形が分からない・途中の配置は、スマホ用と言わない
    func testPhoneShapeIsFalseWhenUnknown() {
        XCTAssertFalse(layout(cols: 50, rows: 24, []).isPhoneShaped, "範囲が無ければ、分からない")
        let stale = TerminalPaneLayout.decode(json(#"{"kind":"panes","cols":55,"rows":24,"panes":[{"id":1,"x":1,"y":3,"w":48,"h":20}]}"#))
        XCTAssertFalse(stale.isPhoneShaped, "幅だけ替わった直後の、前の範囲のままの知らせ")
        XCTAssertFalse(layout(cols: 50, rows: 3, borders: false, [(0, 0, 50, 3)]).isPhoneShaped, "3行以下は、広い画面用でも操作の行が無い")
    }

    /// 幅は、届いた配置で覚える。見ていない幅は、既定の境目（64）までだけ続いているとみなす
    func testPhoneLayoutWidthIsLearnedFromTheLayouts() {
        func phone(_ cols: Int) -> TerminalPaneLayout { layout(cols: cols, rows: 24, [(0, 2, cols, 22)]) }
        func wide(_ cols: Int) -> TerminalPaneLayout { layout(cols: cols, rows: 24, [(0, 2, cols, 21)]) }
        var width = PhoneLayoutWidth()
        XCTAssertFalse(width.covers(50), "何も見ていない")
        width.learn(layout(cols: 50, rows: 24, []))
        XCTAssertFalse(width.covers(50), "範囲の無い配置では、何も分からない")
        width.learn(phone(50))
        XCTAssertTrue(width.covers(40) && width.covers(50) && width.covers(64))
        XCTAssertFalse(width.covers(65), "既定の境目より広い幅は、見るまで言わない")
        XCTAssertFalse(width.covers(0))
        width.learn(wide(60))
        XCTAssertTrue(width.covers(59))
        XCTAssertFalse(width.covers(60), "境目を狭くしてある PC")
        width.learn(phone(80))
        XCTAssertTrue(width.covers(80), "境目を広くしてある PC")
        XCTAssertFalse(width.covers(81))
        width.learn(wide(50))
        XCTAssertFalse(width.covers(40), "スマホ用を見ていた幅より狭い所で広い形が来た: 設定が替わったので、見直す")
    }

    // MARK: - 選んだ行へ送る矢印（MenuKeys.step）

    func testStepMovesOneRowAtATimeOverSeparatorsAndDisabledRows() {
        let items: [(separator: Bool, disabled: Bool)] = [(false, false), (true, false), (false, true), (false, false)]
        XCTAssertEqual(MenuKeys.step(items: items, from: 0, to: 3), Data("\(E)[B".utf8))
        XCTAssertEqual(MenuKeys.step(items: items, from: 3, to: 0), Data("\(E)[A".utf8))
        XCTAssertEqual(MenuKeys.step(items: items, from: 3, to: 3), Data([13]), "今の行なら Enter")
        XCTAssertEqual(MenuKeys.step(items: items, from: -1, to: 0), Data("\(E)[B".utf8), "今の行が無ければ、下へ")
    }

    func testStepRefusesSeparatorDisabledAndOutOfRange() {
        let items: [(separator: Bool, disabled: Bool)] = [(false, false), (true, false), (false, true), (false, false)]
        XCTAssertNil(MenuKeys.step(items: items, from: 0, to: 2), "無効な行")
        XCTAssertNil(MenuKeys.step(items: items, from: 0, to: 1), "区切りの行")
        XCTAssertNil(MenuKeys.step(items: items, from: 0, to: 4))
        XCTAssertNil(MenuKeys.step(items: items, from: 0, to: -1))
        // 区切りと無効は、(区切り, 無効) の組で見る。取り違えると、この2つが入れ替わって通る。
        XCTAssertNil(MenuKeys.step(items: [(false, false), (false, true)], from: 0, to: 1))
        XCTAssertNotNil(MenuKeys.step(items: [(false, false), (true, false)], from: 0, to: 0))
    }

    func testStepCountsTenRowsWithASeparatorInTheMiddle() {
        var items: [(separator: Bool, disabled: Bool)] = Array(repeating: (false, false), count: 10)
        items[4] = (true, false)
        XCTAssertEqual(MenuKeys.step(items: items, from: 0, to: 9), Data("\(E)[B".utf8))
        XCTAssertEqual(MenuKeys.step(items: items, from: 9, to: 0), Data("\(E)[A".utf8))
        XCTAssertNil(MenuKeys.step(items: items, from: 0, to: 4))
        XCTAssertNil(MenuKeys.step(items: items, from: 0, to: 10))
    }
}
