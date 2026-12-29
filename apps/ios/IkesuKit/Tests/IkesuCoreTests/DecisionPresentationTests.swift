import Foundation
import IkesuCore
import IkesuProtocol
import XCTest

// Kotlin の DecisionPresentationTest.kt の移し替え（通知用の関数の試験は移さない。設計 9.1）。
// 足したもの（parts・optionRows）は、K/MainActivity.kt:392-530 の文言と順で期待値を書いた。
final class DecisionPresentationTests: XCTestCase {
    private func json(_ text: String) throws -> JSONValue {
        try JSONValue(parsing: Data(text.utf8))
    }

    func testPermissionDetailsKeepFullValuesAndOrder() {
        let a = DecisionPresentation.permissionDetails(explanation: "説明", command: "printf 'long command'", warning: "危険")
        XCTAssertEqual(a.map(\.label), ["理由", "コマンド", "警告"])
        XCTAssertEqual(a.map(\.text), ["説明", "printf 'long command'", "危険"])
        let b = DecisionPresentation.permissionDetails(explanation: "", command: "echo x", warning: "")
        XCTAssertEqual(b.map(\.label), ["コマンド"])
        XCTAssertEqual(b.map(\.text), ["echo x"])
        let c = DecisionPresentation.permissionDetails(explanation: "説明", command: "echo one\necho two", warning: "危険", note: "画面の表示どおり（折り返しを含む）")
        XCTAssertEqual(c.map(\.label), ["理由", "注記", "コマンド", "警告"])
        XCTAssertEqual(c.map(\.text), ["説明", "画面の表示どおり（折り返しを含む）", "echo one\necho two", "危険"])
    }

    func testHeadingUsesOriginalTitleThenBodyThenKind() {
        XCTAssertEqual(DecisionPresentation.decisionHeading(title: "題名", body: "本文\n続き", kind: "agent_prompt"), "題名")
        XCTAssertEqual(DecisionPresentation.decisionHeading(title: "", body: "本文\n続き", kind: "ask"), "本文")
        XCTAssertEqual(DecisionPresentation.decisionHeading(title: "", body: "", kind: "command_guard"), "コマンドの承認")
        XCTAssertEqual(DecisionPresentation.decisionHeading(title: " ", body: "", kind: "other"), "判断待ち")
        // 見出し語の4種類と、既定（ほかの kind）
        XCTAssertEqual(DecisionPresentation.decisionHeading(title: "", body: "", kind: "tool_permission"), "ツールの許可")
        XCTAssertEqual(DecisionPresentation.decisionHeading(title: "", body: "", kind: "agent_prompt"), "エージェントの質問")
        XCTAssertEqual(DecisionPresentation.decisionHeading(title: "", body: "", kind: "ask"), "確認")
        XCTAssertEqual(DecisionPresentation.decisionHeading(title: "", body: "", kind: ""), "判断待ち")
    }

    func testHeadingFirstLineSplitsCRLFLikeKotlinLines() {
        // A22: 本文を行に分けるとき \r\n も1つの改行。見出しは一行目だけ。
        XCTAssertEqual(DecisionPresentation.decisionHeading(title: "", body: "一行目\r\n二行目", kind: "ask"), "一行目")
        XCTAssertEqual(DecisionPresentation.detailHeadingAndBody(title: "", body: "一行目\r\n二行目", kind: "ask").heading, "一行目")
        XCTAssertEqual(DecisionPresentation.detailHeadingAndBody(title: "", body: "一行目\r\n二行目", kind: "ask").body, "二行目")
    }

    func testDetailBodyKeepsTheSameLinesForCRLF() {
        let detail = DecisionPresentation.detailHeadingAndBody(title: "", body: "一行目\r\n二行目\r\n三行目\r四行目", kind: "ask")
        XCTAssertEqual(detail.heading, "一行目")
        XCTAssertEqual(detail.body, "二行目\n三行目\n四行目")
    }

    // 赤くない行は、理由が届いていても出さない（K/MainActivity.kt:280）
    func testUnflaggedUnitDropsItsReason() throws {
        let item = try json(#"{"approval_units":[{"text":"ls","verdict":"allow","target":"t","reason":"r","rule":"x"}]}"#)
        let units = DecisionPresentation.parts(item: item, locked: false, readOnly: false, connected: true).compactMap { part -> CommandUnit? in
            if case .unit(let unit) = part { return unit }
            return nil
        }
        XCTAssertEqual(units.map(\.notes), [[]])
        XCTAssertEqual(units.map(\.allowNote), ["確認なし"])
    }

    func testDetailNeverRepeatsTheQuestion() {
        // Claude's question: the bridge dropped the repeated title, so the first line is the heading.
        let q = DecisionPresentation.detailHeadingAndBody(title: "", body: "決めてほしい1点は？\n\n経緯: 再起動で止まった。", kind: "agent_prompt")
        XCTAssertEqual(q.heading, "決めてほしい1点は？")
        XCTAssertEqual(q.body, "経緯: 再起動で止まった。")
        // An older bridge still sends the title: its copy at the top of the body is dropped.
        let old = DecisionPresentation.detailHeadingAndBody(title: "決めてほしい1点は？", body: "決めてほしい1点は？\n\n経緯: 再起動で止まった。", kind: "agent_prompt")
        XCTAssertEqual(old.heading, "決めてほしい1点は？")
        XCTAssertEqual(old.body, "経緯: 再起動で止まった。")
        let same = DecisionPresentation.detailHeadingAndBody(title: "同じ 文", body: "同じ\n文", kind: "ask")
        XCTAssertEqual(same.heading, "同じ 文")
        XCTAssertEqual(same.body, "")
        let other = DecisionPresentation.detailHeadingAndBody(title: "実行確認: rm", body: "申請文：片付ける", kind: "command_guard")
        XCTAssertEqual(other.heading, "実行確認: rm")
        XCTAssertEqual(other.body, "申請文：片付ける")
        let empty = DecisionPresentation.detailHeadingAndBody(title: "", body: " ", kind: "agent_prompt")
        XCTAssertEqual(empty.heading, "エージェントの質問")
        XCTAssertEqual(empty.body, "")
    }

    func testOnlyUnavailablePreviewsShowTheFallback() {
        XCTAssertEqual(DecisionPresentation.optionSupplement(description: "", preview: "", previewUnavailable: false), "")
        XCTAssertEqual(DecisionPresentation.optionSupplement(description: "説明", preview: "", previewUnavailable: false), "説明")
        XCTAssertEqual(DecisionPresentation.optionSupplement(description: "説明", preview: "プレビュー", previewUnavailable: false), "説明\nプレビュー")
        XCTAssertEqual(DecisionPresentation.optionSupplement(description: "説明", preview: "", previewUnavailable: true), "説明\n画面で確認")
    }

    func testDeadlineAndCountAlwaysAppearTogether() {
        XCTAssertEqual(DecisionPresentation.deadlineAndCount(deadline: "", remaining: 0), "期限なし　｜　ほか 0 件")
        XCTAssertEqual(DecisionPresentation.deadlineAndCount(deadline: "期限 12:30（残り約5分）", remaining: 2), "期限 12:30（残り約5分）　｜　ほか 2 件")
    }

    func testCommandUnitRowsExplainOnlyFlaggedLines() {
        XCTAssertEqual(DecisionPresentation.unitNotes(target: "rm -rf out/", reason: "作業フォルダの外を消す", rule: "rm-paths"),
                       ["中で: rm -rf out/", "理由: 作業フォルダの外を消す ／ 規則 rm-paths"])
        XCTAssertEqual(DecisionPresentation.unitNotes(target: "", reason: "外を消す", rule: ""), ["理由: 外を消す"])
        XCTAssertEqual(DecisionPresentation.unitNotes(target: "", reason: "", rule: "r"), ["理由: 規則 r"])
        XCTAssertEqual(DecisionPresentation.unitNotes(target: "", reason: "", rule: ""), [])
        XCTAssertEqual(DecisionPresentation.isFlaggedVerdict("block"), true)
        XCTAssertEqual(DecisionPresentation.isFlaggedVerdict("ask"), true)
        XCTAssertEqual(DecisionPresentation.isFlaggedVerdict("allow"), false)
        XCTAssertEqual(DecisionPresentation.unitAllowNote("allow"), "確認なし")
        XCTAssertEqual(DecisionPresentation.unitAllowNote("unjudged"), "未判定")
        XCTAssertEqual(DecisionPresentation.unitJoiner("\n"), "⏎")
        XCTAssertEqual(DecisionPresentation.unitJoiner("&&"), "&&")
        XCTAssertEqual(DecisionPresentation.unitJoiner(""), "")
    }

    func testMultiSelectRowsShowCheckboxesAndACount() {
        // 2026-11-13: multi-select looked like single-select (only ✓ on chosen rows).
        XCTAssertEqual(DecisionPresentation.optionHeading(index: 0, label: "検索", multiSelect: true, checked: false), "☐ 1. 検索")
        XCTAssertEqual(DecisionPresentation.optionHeading(index: 1, label: "通知", multiSelect: true, checked: true), "☑ 2. 通知")
        XCTAssertEqual(DecisionPresentation.optionHeading(index: 0, label: "承認", multiSelect: false, checked: true), "✓ 1. 承認")
        XCTAssertEqual(DecisionPresentation.optionHeading(index: 1, label: "却下", multiSelect: false, checked: false), "2. 却下")
        XCTAssertEqual(DecisionPresentation.multiSelectGuide(selected: 2), "複数選べます。選んだら「回答する」で送ります（2つ選択中）")
        XCTAssertEqual(DecisionPresentation.multiSelectGuide(selected: 0), "複数選べます。選んだら「回答する」で送ります")
        XCTAssertEqual(DecisionPresentation.answerLabel(multiSelect: true, selected: 2), "回答する（2つ）")
        XCTAssertEqual(DecisionPresentation.answerLabel(multiSelect: true, selected: 0), "回答する")
        XCTAssertEqual(DecisionPresentation.answerLabel(multiSelect: false, selected: 1), "回答する")
    }

    func testOnlyNotifyFlagChangesKeepTheScreen() throws {
        func item(_ id: String, notify: Bool, title: String = "t") throws -> JSONValue {
            try json(#"{"id":"\#(id)","raw_title":"\#(title)","notify":\#(notify)}"#)
        }
        XCTAssertTrue(DecisionPresentation.sameForDisplay([try item("a", notify: true), try item("b", notify: false)],
                                                          [try item("a", notify: false), try item("b", notify: true)]))
        XCTAssertFalse(DecisionPresentation.sameForDisplay([try item("a", notify: true)], [try item("a", notify: true, title: "changed")]))
        XCTAssertFalse(DecisionPresentation.sameForDisplay([try item("a", notify: true)],
                                                           [try item("a", notify: true), try item("b", notify: true)]))
        XCTAssertFalse(DecisionPresentation.sameForDisplay([try item("a", notify: true), try item("b", notify: true)],
                                                           [try item("b", notify: true), try item("a", notify: true)]))
        XCTAssertTrue(DecisionPresentation.sameForDisplay([], []))
    }

    func testGroupedOptionsAreOneRowDefaultingToTheFirst() {
        XCTAssertEqual(DecisionPresentation.optionSlots(groups: []), [])
        XCTAssertEqual(DecisionPresentation.optionSlots(groups: ["", ""]), [[0], [1]])
        // The guard's space grants: 承認・任せる（1・3・6・12・24時間）・却下 are three rows.
        XCTAssertEqual(DecisionPresentation.optionSlots(groups: ["", "space", "space", "space", "space", "space", ""]),
                       [[0], [1, 2, 3, 4, 5], [6]])
        // Members apart still join the row of the first of them.
        XCTAssertEqual(DecisionPresentation.optionSlots(groups: ["x", "", "y", "x"]), [[0, 3], [1], [2]])
        XCTAssertEqual(DecisionPresentation.groupHeading("任せる（このスペースの rm）"), "任せる（このスペースの rm）")
        XCTAssertEqual(DecisionPresentation.groupHeading(""), "選ぶ")
        XCTAssertEqual(DecisionPresentation.choiceText(choiceLabel: "1時間", label: "1時間任せる（このスペースの rm）"), "1時間")
        XCTAssertEqual(DecisionPresentation.choiceText(choiceLabel: "", label: "1時間任せる"), "1時間任せる")
    }

    func testOptionSlotsReadTheGroupOfEachOption() throws {
        // 同じ group が2つ以上の選択肢は1行。group の無い（非オブジェクトの）要素は1行ずつ。
        let item = try json(#"{"options":[{"id":"a"},{"id":"b","group":"g"},{"id":"c","group":"g"},7]}"#)
        XCTAssertEqual(DecisionPresentation.optionSlots(item: item), [[0], [1, 2], [3]])
        XCTAssertEqual(DecisionPresentation.optionSlots(item: try json(#"{"title":"no options"}"#)), [])
    }

    // MARK: 足したもの（parts・optionRows。K/MainActivity.kt:392-530 の順と文言）

    func testLockedItemShowsOnlyLocationHeadingAndNote() throws {
        let item = try json(#"{"location":"PC｜p1","raw_title":"報告1","kind":"command_approval","locked":true,"title":"x","body":"中身"}"#)
        let parts = DecisionPresentation.parts(item: item, locked: true, readOnly: false, connected: false)
        XCTAssertEqual(parts, [.location("PC｜p1"), .lockedHeading("報告1"), .lockedNote])
    }

    func testLockedHeadingAlwaysUsesTheAgentPromptKind() throws {
        // C17: 見出しだけにするときの kind は、いつも agent_prompt。題が空なら「エージェントの質問」。
        let empty = try json(#"{"location":"p","kind":"command_approval"}"#)
        XCTAssertEqual(DecisionPresentation.parts(item: empty, locked: true, readOnly: false, connected: false)[1],
                       .lockedHeading("エージェントの質問"))
        // A22: raw_title だけがある（鍵のかかった）項目は、見出しが空でない。
        let titled = try json(#"{"location":"p","raw_title":"報告1","kind":"ask"}"#)
        XCTAssertEqual(DecisionPresentation.parts(item: titled, locked: true, readOnly: false, connected: false)[1],
                       .lockedHeading("報告1"))
    }

    func testReadOnlyBannerDependsOnConnection() throws {
        let item = try json(#"{"location":"p","title":"題","kind":"ask"}"#)
        XCTAssertEqual(DecisionPresentation.parts(item: item, locked: false, readOnly: true, connected: true)[1],
                       .readOnlyBanner(connected: true))
        XCTAssertEqual(DecisionPresentation.parts(item: item, locked: false, readOnly: true, connected: false)[1],
                       .readOnlyBanner(connected: false))
        // 閲覧のみでなければ、バナーは出ない。
        XCTAssertFalse(DecisionPresentation.parts(item: item, locked: false, readOnly: false, connected: true).contains(.readOnlyBanner(connected: true)))
        XCTAssertFalse(DecisionPresentation.parts(item: item, locked: false, readOnly: false, connected: false).contains(.readOnlyBanner(connected: false)))
    }

    func testQuestionLabelOnlyWhenNotBlank() throws {
        let blank = try json(#"{"location":"p","question_label":" \t ","title":"題"}"#)
        XCTAssertFalse(DecisionPresentation.parts(item: blank, locked: false, readOnly: false, connected: false).contains { if case .questionLabel = $0 { true } else { false } })
        let set = try json(#"{"location":"p","question_label":"質問","title":"題"}"#)
        XCTAssertEqual(DecisionPresentation.parts(item: set, locked: false, readOnly: false, connected: false)[1], .questionLabel("質問"))
    }

    func testApprovalUnitsReplaceTheCommandAndNumberTheRows() throws {
        let item = try json(#"""
        {"location":"p","kind":"command_guard","title":"題",
         "approval_units_heading":"実行するコマンド",
         "approval_command":"旧コマンド",
         "permission_explanation":"説明",
         "approval_units":[
           {"label":"cd","op":"","text":"out/","verdict":"allow","target":"","reason":"","rule":""},
           {"label":"rm","op":"&&","text":"-rf x","verdict":"block","target":"x","reason":"外を消す","rule":"rm-paths"},
           {"label":"echo","op":"\n","text":"done","verdict":"unjudged"},
           {"label":"ls","op":";","text":"-l","verdict":"ask","target":"","reason":"","rule":""},
           7
         ]}
        """#)
        let parts = DecisionPresentation.parts(item: item, locked: false, readOnly: false, connected: false)
        // 見出し語（approval_units_heading）は、units の前に1つ。
        XCTAssertTrue(parts.contains(.unitsHeading("実行するコマンド")))
        // コマンドの項目（approval_command）は、units があるので出ない。
        XCTAssertFalse(parts.contains { if case .permission(label: "コマンド", text: _) = $0 { true } else { false } })
        XCTAssertTrue(parts.contains(.permission(label: "理由", text: "説明")))
        // 番号は配列の位置 + 1（非オブジェクトの 7 は飛ばすが、番号は使う）。
        let units: [CommandUnit] = parts.compactMap { if case .unit(let u) = $0 { u } else { nil } }
        XCTAssertEqual(units.map(\.number), [1, 2, 3, 4])
        XCTAssertEqual(units.map(\.label), ["cd", "rm", "echo", "ls"])
        // 行の文字: joiner が空なら text だけ、そうでなければ「<joiner> <text>」、改行は ⏎。
        XCTAssertEqual(units.map(\.line), ["out/", "&& -rf x", "⏎ done", "; -l"])
        // 赤い行（ask・block）は notes を持ち、allowNote が空。そうでない行は逆。
        XCTAssertEqual(units.map(\.flagged), [false, true, false, true])
        XCTAssertEqual(units[1].notes, ["中で: x", "理由: 外を消す ／ 規則 rm-paths"])
        XCTAssertEqual(units[1].allowNote, "")
        XCTAssertEqual(units[0].notes, [])
        XCTAssertEqual(units[0].allowNote, "確認なし")
        XCTAssertEqual(units[2].allowNote, "未判定")
        XCTAssertEqual(units[3].notes, [])
        XCTAssertEqual(units[3].allowNote, "")
    }

    func testEmptyApprovalUnitsFallBackToTheCommand() throws {
        let item = try json(#"{"location":"p","title":"題","approval_units":[],"approval_units_heading":"見出し","approval_command":"echo x"}"#)
        let parts = DecisionPresentation.parts(item: item, locked: false, readOnly: false, connected: false)
        XCTAssertFalse(parts.contains { if case .unitsHeading = $0 { true } else { false } })
        XCTAssertTrue(parts.contains(.permission(label: "コマンド", text: "echo x")))
    }

    func testPermissionValuesCarryNoLabelWordExceptCommand() throws {
        let item = try json(#"{"location":"p","title":"題","permission_explanation":"理由文","permission_command_note":"注記文","permission_warning":"警告文","approval_command":"ls"}"#)
        let parts = DecisionPresentation.parts(item: item, locked: false, readOnly: false, connected: false)
        XCTAssertEqual(parts.filter { if case .permission = $0 { true } else { false } }, [
            .permission(label: "理由", text: "理由文"),
            .permission(label: "注記", text: "注記文"),
            .permission(label: "コマンド", text: "ls"),
            .permission(label: "警告", text: "警告文"),
        ])
    }

    func testWarningsAndDetailsInTheKotlinOrder() throws {
        let item = try json(#"""
        {"location":"p","title":"題","body":"本文","machine_down":true,
         "reauth_url":"https://x.example/login","retry_error":"再試行に失敗",
         "details":[{"label":"場所","value":"~/work"},{"label":"空","value":""},"壊れた"],
         "media_errors":["画像1が取れません","","画像2が取れません"],
         "deadline":"期限 12:30","queue_remaining":2}
        """#)
        let parts = DecisionPresentation.parts(item: item, locked: false, readOnly: false, connected: false)
        XCTAssertEqual(parts, [
            .location("p"),
            .heading("題"),
            .detail("場所：~/work"),
            .detail("空："),
            .warning("出どころのマシンに接続できないため送れません"),
            .warning("SSH の再承認が必要です\nhttps://x.example/login"),
            .warning("再試行に失敗"),
            .body("本文"),
            .media,
            .warning("画像1が取れません"),
            .warning("画像2が取れません"),
            .deadline("期限 12:30　｜　ほか 2 件"),
        ])
    }

    func testEmptyBodyAndNoOptionalsEmitNothingExtra() throws {
        let item = try json(#"{"location":"p","raw_title":"題","kind":"ask","body":""}"#)
        let parts = DecisionPresentation.parts(item: item, locked: false, readOnly: false, connected: false)
        // 本文が空なら body が無い。見出しは title・body から（raw_title は使わない）。題も本文も無ければ kind の既定。期限と件数は、無くても必ず出す。
        XCTAssertEqual(parts, [.location("p"), .heading("確認"), .media, .deadline("期限なし　｜　ほか 0 件")])
    }

    func testOptionRowsSingleOptionsAreRowsWithoutChoices() throws {
        let item = try json(#"""
        {"multi_select":false,"options":[
          {"id":"approve","label":"承認","description":"説明"},
          {"id":"hold","label":"保留","preview":"プレビュー"},
          {"id":"reject","label":"却下","preview_unavailable":true}
        ]}
        """#)
        let rows = DecisionPresentation.optionRows(item: item, selected: ["hold"], groupChoice: [:])
        XCTAssertEqual(rows.map(\.id), ["approve", "hold", "reject"])
        XCTAssertEqual(rows.map(\.heading), ["1. 承認", "✓ 2. 保留", "3. 却下"])
        XCTAssertEqual(rows.map(\.supplement), ["説明", "プレビュー", "画面で確認"])
        XCTAssertEqual(rows.map(\.checked), [false, true, false])
        XCTAssertEqual(rows.map(\.choices), [[], [], []])
        XCTAssertEqual(rows.map(\.group), [nil, nil, nil])
    }

    func testOptionRowsMultiSelectShowsCheckboxes() throws {
        let item = try json(#"{"multi_select":true,"options":[{"id":"a","label":"A"},{"id":"b","label":"B"}]}"#)
        let rows = DecisionPresentation.optionRows(item: item, selected: ["b"], groupChoice: [:])
        XCTAssertEqual(rows.map(\.heading), ["☐ 1. A", "☑ 2. B"])
        XCTAssertEqual(rows.map(\.checked), [false, true])
    }

    func testGroupedOptionsAreOneRowWithItsChoices() throws {
        var options: [String] = [#"{"id":"approve","label":"承認"}"#]
        for hours in [1, 3, 6, 12, 24] {
            options.append(#"{"id":"space_\#(hours)h","label":"\#(hours)時間任せる（このスペースの rm）","choice_label":"\#(hours)時間","group":"space","group_label":"任せる（このスペースの rm）"}"#)
        }
        options.append(#"{"id":"reject","label":"却下"}"#)
        let item = try json(#"{"multi_select":false,"options":[\#(options.joined(separator: ","))]}"#)

        // 既定は最初の選択肢（1時間）。行は3つ。
        let rows = DecisionPresentation.optionRows(item: item, selected: [], groupChoice: [:])
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows.map(\.id), ["approve", "space_1h", "reject"])
        XCTAssertEqual(rows[1].heading, "2. 任せる（このスペースの rm）")
        XCTAssertEqual(rows[1].supplement, "")
        XCTAssertEqual(rows[1].group, "space")
        XCTAssertEqual(rows[1].choices.map(\.id), ["space_1h", "space_3h", "space_6h", "space_12h", "space_24h"])
        XCTAssertEqual(rows[1].choices.map(\.text), ["1時間", "3時間", "6時間", "12時間", "24時間"])
        XCTAssertEqual(rows[0].group, nil)
        XCTAssertEqual(rows[0].choices, [])

        // groupChoice で選び直すと、その行の id が替わる（group は変わらない）。
        let picked = DecisionPresentation.optionRows(item: item, selected: [], groupChoice: ["space": "space_12h"])
        XCTAssertEqual(picked[1].id, "space_12h")
        XCTAssertEqual(picked[1].group, "space")
        // 選んでいる選択肢があれば、groupChoice より優先する。
        let selectedWins = DecisionPresentation.optionRows(item: item, selected: ["space_6h"], groupChoice: ["space": "space_12h"])
        XCTAssertEqual(selectedWins[1].id, "space_6h")
        // groupChoice に無い id は使わない（最初に戻る）。
        let stale = DecisionPresentation.optionRows(item: item, selected: [], groupChoice: ["space": "gone"])
        XCTAssertEqual(stale[1].id, "space_1h")
        // 選んでいる選択肢の行だけ checked（group の行は、中の1つでも選んでいれば checked）。
        let checked = DecisionPresentation.optionRows(item: item, selected: ["space_3h"], groupChoice: [:])
        XCTAssertEqual(checked.map(\.checked), [false, true, false])
        XCTAssertEqual(checked[1].id, "space_3h")
    }

    func testTwoGroupsWithTheSameHeadingKeepTheirOwnGroupValues() throws {
        let item = try json(#"""
        {"options":[
          {"id":"a1","label":"A1","group":"ga","group_label":"同じ見出し"},
          {"id":"a2","label":"A2","group":"ga","group_label":"同じ見出し"},
          {"id":"b1","label":"B1","group":"gb","group_label":"同じ見出し"},
          {"id":"b2","label":"B2","group":"gb","group_label":"同じ見出し"}
        ]}
        """#)
        let rows = DecisionPresentation.optionRows(item: item, selected: [], groupChoice: [:])
        XCTAssertEqual(rows.map(\.group), ["ga", "gb"])
        XCTAssertEqual(rows.map(\.id), ["a1", "b1"])
    }

    func testOptionRowsSkipNonObjectsButKeepTheRowNumber() throws {
        // 先頭が非オブジェクトの行は作らないが、後ろの行の番号は配列の位置で数える（Kotlin の withIndex と同じ）。
        let item = try json(#"{"options":[7,{"id":"b","label":"B"}]}"#)
        let rows = DecisionPresentation.optionRows(item: item, selected: [], groupChoice: [:])
        XCTAssertEqual(rows.map(\.heading), ["2. B"])
        XCTAssertEqual(rows.map(\.id), ["b"])
    }

    // MARK: 結合文字（U+0301）の直後の空白・記号・改行・同じに見える文字（Kotlin と同じ結果）

    // 題に全角の空白がある。空白を ASCII だけで見ると、本文の頭の1文字（「本」）まで消える。
    func testWideSpaceInTheTitleDoesNotEatTheBody() {
        let r = DecisionPresentation.detailHeadingAndBody(title: "作業\u{3000}確認", body: "作業\u{3000}確認\n本文です", kind: "ask")
        XCTAssertEqual(r.heading, "作業\u{3000}確認")
        XCTAssertEqual(r.body, "本文です")
        // 題と本文で、空白の種類だけが違う
        XCTAssertEqual(DecisionPresentation.detailHeadingAndBody(title: "作業\u{3000}確認", body: "作業 確認", kind: "ask").body, "")
    }

    func testCombiningMarkAfterSpaceInTitleKeepsKotlinResult() {
        // タイトルの空白の直後に結合文字。空白だけを除いて、本文の先頭と数える。
        let r = DecisionPresentation.detailHeadingAndBody(title: "題 \u{0301}名", body: "題 \u{0301}名\n本文", kind: "ask")
        XCTAssertEqual(r.heading, "題 \u{0301}名")
        XCTAssertEqual(r.body, "本文")
    }

    func testBodyStartingWithTitleFollowedByCombiningMarkIsStillDropped() {
        // 題の「A」の直後に結合文字（Á と同じ見え方）。Kotlin の startsWith は一致するので、先頭の A だけ落とす。
        let r = DecisionPresentation.detailHeadingAndBody(title: "A", body: "A\u{0301} 本文", kind: "ask")
        XCTAssertEqual(r.heading, "A")
        XCTAssertEqual(r.body, "\u{0301} 本文")
    }

    func testCanonicallyEqualButDifferentTitleIsNotDuplicateOfBody() {
        // 「é」（1文字）と「e＋結合記号」は、Swift の == では同じ、Kotlin では違う。本文と同じとは見なさない。
        let r = DecisionPresentation.detailHeadingAndBody(title: "é", body: "e\u{0301}", kind: "ask")
        XCTAssertEqual(r.heading, "é")
        XCTAssertEqual(r.body, "e\u{0301}")
    }

    func testFirstLineSplitsOnlyOnLineBreakUnits() {
        // 改行の直後の結合文字は、改行の次の行の頭。見出しは改行の前だけ。
        XCTAssertEqual(DecisionPresentation.decisionHeading(title: "", body: "一行目\n\u{0301}二行目", kind: "ask"), "一行目")
        XCTAssertEqual(DecisionPresentation.detailHeadingAndBody(title: "", body: "一行目\r\u{0301}二行目", kind: "ask").heading, "一行目")
    }

    func testSameForDisplayComparesCodeUnitsNotCharacters() throws {
        // 見せる内容が違う（Kotlin は文字列が違うと判定する）。Swift の == では同じになる組。
        let a = try JSONValue(parsing: Data(#"[{"id":"x","raw_title":"é"}]"#.utf8))
        let b = try JSONValue(parsing: Data(#"[{"id":"x","raw_title":"e\u0301"}]"#.utf8))
        XCTAssertFalse(DecisionPresentation.sameForDisplay([a], [b]))
        XCTAssertTrue(DecisionPresentation.sameForDisplay([a], [a]))
    }

    func testSelectedIdsAndGroupsAreComparedByCodeUnits() throws {
        // 選んだ id が見た目だけ同じ（é と e＋結合記号）なら、選んでいない扱い。
        let item = try JSONValue(parsing: Data(#"{"options":[{"id":"é","label":"A"},{"id":"b","label":"B"}]}"#.utf8))
        let rows = DecisionPresentation.optionRows(item: item, selected: ["e\u{0301}"], groupChoice: [:])
        XCTAssertEqual(rows.map(\.checked), [false, false])
        let same = DecisionPresentation.optionRows(item: item, selected: ["é"], groupChoice: [:])
        XCTAssertEqual(same.map(\.checked), [true, false])
        // group の名前が見た目だけ同じなら、別の組（Kotlin は別の文字列）。
        let groups = try JSONValue(parsing: Data(#"{"options":[{"id":"1","group":"é"},{"id":"2","group":"e\u0301"}]}"#.utf8))
        XCTAssertEqual(DecisionPresentation.optionSlots(item: groups), [[0], [1]])
        XCTAssertEqual(DecisionPresentation.optionSlots(groups: ["é", "e\u{0301}", "é"]), [[0, 2], [1]])
    }

    func testMarksAfterSymbolsDoNotHideThem() {
        // 通知の表示で使う文字（｜ や ： の直後に結合文字）も、そのまま残る。
        XCTAssertEqual(DecisionPresentation.detailHeadingAndBody(title: "", body: "場所：\u{0301}x", kind: "ask").heading, "場所：\u{0301}x")
    }

    // MARK: 変数の行（Android の variableLines と同じ。赤い行の変数・approval_variables・鍵がかかった時は出さない）

    private func variableParts(_ parts: [DecisionPart]) -> [String] {
        parts.compactMap { if case .variable(let line) = $0 { return line } else { return nil } }
    }

    private func units(_ parts: [DecisionPart]) -> [CommandUnit] {
        parts.compactMap { if case .unit(let u) = $0 { return u } else { return nil } }
    }

    func testVariableLinesKeepEveryPreparedLineInOrder() {
        // Kotlin の variableLinesKeepEveryPreparedLine と同じ入力。空の文は除き、残りは全部、順のまま
        XCTAssertEqual(DecisionPresentation.variableLines([]), [])
        XCTAssertEqual(DecisionPresentation.variableLines([.string("$temp = /tmp/x"), .string(""), .string("$n は空です")]),
                       ["$temp = /tmp/x", "$n は空です"])
        // 文字列でない要素は飛ばす（数・null・配列・オブジェクト）
        XCTAssertEqual(DecisionPresentation.variableLines([.int(1), .string("a"), .null, .array([]), .object([:]), .string("b")]), ["a", "b"])
    }

    func testVariablesOfAFlaggedUnitAreShownOthersAreNot() throws {
        let item = try json(#"{"approval_units":[{"text":"ls","verdict":"allow","variables":["$a = 1"]},{"text":"rm -rf x","verdict":"block","variables":["$b = 2","",3]}]}"#)
        let got = units(DecisionPresentation.parts(item: item, locked: false, readOnly: false, connected: true))
        XCTAssertEqual(got.map(\.flagged), [false, true])
        XCTAssertEqual(got[0].variables, [], "赤くない行では、変数は空")
        XCTAssertEqual(got[1].variables, ["$b = 2"], "赤い行は、空の文と文字列でない要素を除いて残す")
    }

    func testApprovalVariablesComeAfterPermissionAndBeforeDetailsInOrder() throws {
        let item = try json(#"""
        {"permission_explanation":"説明","details":[{"label":"ラベル","value":"値"}],
         "approval_variables":["$x = 1","","$y = 2"]}
        """#)
        let parts = DecisionPresentation.parts(item: item, locked: false, readOnly: false, connected: true)
        XCTAssertEqual(variableParts(parts), ["$x = 1", "$y = 2"], "空の文は除き、順は保つ")
        let permission = try XCTUnwrap(parts.firstIndex(of: .permission(label: "理由", text: "説明")))
        let variable = try XCTUnwrap(parts.firstIndex(of: .variable("$x = 1")))
        let detail = try XCTUnwrap(parts.firstIndex(of: .detail("ラベル：値")))
        XCTAssertLessThan(permission, variable)
        XCTAssertLessThan(variable, detail, "permission の全部の後・detail の前")
    }

    func testNotArrayVariablesGiveNothing() throws {
        let item = try json(#"{"approval_variables":"文字","approval_units":[{"text":"x","verdict":"ask","variables":{"a":1}}]}"#)
        let parts = DecisionPresentation.parts(item: item, locked: false, readOnly: false, connected: true)
        XCTAssertEqual(variableParts(parts), [])
        XCTAssertEqual(units(parts).map(\.variables), [[]])
    }

    func testLockedItemShowsNoVariables() throws {
        let item = try json(#"{"location":"PC｜p1","raw_title":"報告1","approval_variables":["$x = 1"],"approval_units":[{"text":"rm","verdict":"block","variables":["$y = 2"]}]}"#)
        let parts = DecisionPresentation.parts(item: item, locked: true, readOnly: false, connected: false)
        XCTAssertEqual(parts, [.location("PC｜p1"), .lockedHeading("報告1"), .lockedNote], "見出しだけの時は、今と同じで何も出さない")
    }

    // MARK: 読み上げの開始位置と、部品の名前（VoiceOver が見出しから読む）

    /// 鍵がかかっていない時は、読み上げを見出し（.heading）から始める
    func testSpokenStartIsTheHeadingWhenUnlocked() throws {
        let item = try json(#"{"location":"PC｜p1","raw_title":"報告1"}"#)
        let parts = DecisionPresentation.parts(item: item, locked: false, readOnly: false, connected: true)
        let start = try XCTUnwrap(DecisionPresentation.spokenStart(parts))
        guard case .heading = parts[start] else { return XCTFail("読み上げの開始は見出しのはず: \(parts)") }
    }

    /// 鍵がかかっている時は、読み上げを鍵の見出し（.lockedHeading）から始める
    func testSpokenStartIsTheLockedHeadingWhenLocked() throws {
        let item = try json(#"{"location":"PC｜p1","raw_title":"報告1"}"#)
        let parts = DecisionPresentation.parts(item: item, locked: true, readOnly: false, connected: false)
        let start = try XCTUnwrap(DecisionPresentation.spokenStart(parts))
        guard case .lockedHeading = parts[start] else { return XCTFail("読み上げの開始は鍵の見出しのはず: \(parts)") }
    }

    /// 部品が無ければ、読み上げの開始も無い
    func testSpokenStartIsNilForEmptyParts() {
        XCTAssertNil(DecisionPresentation.spokenStart([]))
    }

    /// 閲覧のみの帯や質問のラベルが足されても、見出しの名前は "heading" のまま。足す前の部品の名前も変わらない
    func testPartKeysKeepHeadingStableWhenBannerOrQuestionLabelIsAdded() {
        let base: [DecisionPart] = [.location("p"), .heading("題"), .detail("a")]
        let withBanner: [DecisionPart] = [.readOnlyBanner(connected: false)] + base
        let withLabel: [DecisionPart] = [.location("p"), .questionLabel("質問"), .heading("題"), .detail("a")]
        let baseKeys = DecisionPresentation.partKeys(base)
        XCTAssertEqual(baseKeys, ["location#0", "heading", "detail#0"])
        XCTAssertEqual(DecisionPresentation.partKeys(withBanner), ["readOnlyBanner#0", "location#0", "heading", "detail#0"])
        XCTAssertEqual(DecisionPresentation.partKeys(withLabel), ["location#0", "questionLabel#0", "heading", "detail#0"])
        XCTAssertTrue(Set(baseKeys).isSubset(of: Set(DecisionPresentation.partKeys(withBanner))), "足す前の名前が、足した後も全部ある")
        XCTAssertTrue(Set(baseKeys).isSubset(of: Set(DecisionPresentation.partKeys(withLabel))), "足す前の名前が、足した後も全部ある")
    }

    /// 同じ種類の部品が3つあっても、名前は重ならない（ForEach の id になるため）
    func testPartKeysAreUnique() {
        let keys = DecisionPresentation.partKeys([.detail("a"), .detail("b"), .detail("c")])
        XCTAssertEqual(keys, ["detail#0", "detail#1", "detail#2"])
        XCTAssertEqual(Set(keys).count, keys.count)
    }
}
