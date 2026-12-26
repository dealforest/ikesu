package kazuph.ikesu.decisions

import org.junit.Assert.assertEquals
import org.junit.Test

class DecisionPresentationTest {
    @Test fun permissionDetailsKeepFullValuesAndOrder() {
        assertEquals(listOf("理由" to "説明", "コマンド" to "printf 'long command'", "警告" to "危険"), permissionDetails("説明", "printf 'long command'", "危険"))
        assertEquals(listOf("コマンド" to "echo x"), permissionDetails("", "echo x", ""))
        assertEquals(listOf("理由" to "説明", "注記" to "画面の表示どおり（折り返しを含む）", "コマンド" to "echo one\necho two", "警告" to "危険"), permissionDetails("説明", "echo one\necho two", "危険", "画面の表示どおり（折り返しを含む）"))
    }
    @Test fun headingUsesOriginalTitleThenBodyThenKind() {
        assertEquals("題名", decisionHeading("題名", "本文\n続き", "agent_prompt"))
        assertEquals("本文", decisionHeading("", "本文\n続き", "ask"))
        assertEquals("コマンドの承認", decisionHeading("", "", "command_guard"))
        assertEquals("判断待ち", decisionHeading(" ", "", "other"))
    }
    @Test fun detailNeverRepeatsTheQuestion() {
        // Claude's question: the bridge dropped the repeated title, so the first line is the heading.
        assertEquals("決めてほしい1点は？" to "経緯: 再起動で止まった。", detailHeadingAndBody("", "決めてほしい1点は？\n\n経緯: 再起動で止まった。", "agent_prompt"))
        // An older bridge still sends the title: its copy at the top of the body is dropped.
        assertEquals("決めてほしい1点は？" to "経緯: 再起動で止まった。", detailHeadingAndBody("決めてほしい1点は？", "決めてほしい1点は？\n\n経緯: 再起動で止まった。", "agent_prompt"))
        assertEquals("同じ 文" to "", detailHeadingAndBody("同じ 文", "同じ\n文", "ask"))
        assertEquals("実行確認: rm" to "申請文：片付ける", detailHeadingAndBody("実行確認: rm", "申請文：片付ける", "command_guard"))
        assertEquals("エージェントの質問" to "", detailHeadingAndBody("", " ", "agent_prompt"))
    }
    @Test fun onlyUnavailablePreviewsShowTheFallback() {
        assertEquals("", optionSupplement("", "", false))
        assertEquals("説明", optionSupplement("説明", "", false))
        assertEquals("説明\nプレビュー", optionSupplement("説明", "プレビュー", false))
        assertEquals("説明\n画面で確認", optionSupplement("説明", "", true))
    }
    @Test fun deadlineAndCountAlwaysAppearTogether() {
        assertEquals("期限なし　｜　ほか 0 件", deadlineAndCount("", 0))
        assertEquals("期限 12:30（残り約5分）　｜　ほか 2 件", deadlineAndCount("期限 12:30（残り約5分）", 2))
    }
    @Test fun commandUnitRowsExplainOnlyFlaggedLines() {
        assertEquals(listOf("中で: rm -rf out/", "理由: 作業フォルダの外を消す ／ 規則 rm-paths"), unitNotes("rm -rf out/", "作業フォルダの外を消す", "rm-paths"))
        assertEquals(listOf("理由: 外を消す"), unitNotes("", "外を消す", ""))
        assertEquals(emptyList<String>(), unitNotes("", "", ""))
        assertEquals(true, isFlaggedVerdict("block")); assertEquals(false, isFlaggedVerdict("allow"))
        assertEquals("確認なし", unitAllowNote("allow")); assertEquals("未判定", unitAllowNote("unjudged"))
        assertEquals("⏎", unitJoiner("\n")); assertEquals("&&", unitJoiner("&&"))
    }
    @Test fun variableLinesKeepEveryPreparedLine() {
        assertEquals(emptyList<String>(), variableLines(null))
        assertEquals(listOf("\$temp = /tmp/x", "\$n は空です"), variableLines(org.json.JSONArray(listOf("\$temp = /tmp/x", "", "\$n は空です"))))
    }
    @Test fun multiSelectRowsShowCheckboxesAndACount() {
        // 2026-11-13: multi-select looked like single-select (only ✓ on chosen rows).
        assertEquals("☐ 1. 検索", optionHeading(0, "検索", multiSelect = true, checked = false))
        assertEquals("☑ 2. 通知", optionHeading(1, "通知", multiSelect = true, checked = true))
        assertEquals("✓ 1. 承認", optionHeading(0, "承認", multiSelect = false, checked = true))
        assertEquals("2. 却下", optionHeading(1, "却下", multiSelect = false, checked = false))
        assertEquals("複数選べます。選んだら「回答する」で送ります（2つ選択中）", multiSelectGuide(2))
        assertEquals("複数選べます。選んだら「回答する」で送ります", multiSelectGuide(0))
        assertEquals("回答する（2つ）", answerLabel(multiSelect = true, selected = 2))
        assertEquals("回答する", answerLabel(multiSelect = true, selected = 0))
        assertEquals("回答する", answerLabel(multiSelect = false, selected = 1))
    }
    @Test fun shownIdsAreOnlyThoseWithANotification() {
        val items = listOf("a" to true, "b" to false, "" to true, "a" to true, "c" to true)
        assertEquals(listOf("a", "c"), notifiedIds(items, true))
        assertEquals(emptyList<String>(), notifiedIds(items, false))
        assertEquals(emptyList<String>(), notifiedIds(emptyList(), true))
    }
    @Test fun aDecisionRingsOnlyOnceWhenThePcFocusMovesBackAndForth() {
        // First arrival rings.
        assertEquals(NotifyAction.ALERT, notifyAction(notify = true, shownBefore = false, alerted = false))
        // The same list again: nothing to do.
        assertEquals(NotifyAction.KEEP, notifyAction(notify = true, shownBefore = true, alerted = true))
        // The PC shows that space: the notification goes away.
        assertEquals(NotifyAction.CANCEL, notifyAction(notify = false, shownBefore = true, alerted = true))
        // The PC stops showing it: it comes back without sound or pop-up.
        assertEquals(NotifyAction.SILENT, notifyAction(notify = true, shownBefore = false, alerted = true))
    }
    @Test fun notificationButtonsOnlyWhileUnlocked() {
        fun item(locked: Boolean = false, multi: Boolean = false) = org.json.JSONObject().put("locked", locked).put("multi_select", multi)
            .put("options", org.json.JSONArray().put(org.json.JSONObject().put("id", "1").put("label", "はい")).put(org.json.JSONObject().put("id", "2").put("label", "いいえ")))
        assertEquals(listOf("1" to "はい", "2" to "いいえ"), notificationChoices(item(), operable = true))
        // Locked by the PC (only the heading arrived), or the phone is not unlocked: no buttons.
        assertEquals(null, notificationChoices(item(locked = true), operable = true))
        assertEquals(null, notificationChoices(item(), operable = false))
        // A multi-select answer needs the app.
        assertEquals(null, notificationChoices(item(multi = true), operable = true))
        assertEquals(null, notificationChoices(org.json.JSONObject().put("options", org.json.JSONArray()), operable = true))
    }
    @Test fun everyAnswerButtonHasItsOwnData() {
        // PendingIntents with the same data replace each other: each decision and choice must differ.
        val pairs = listOf("pc~1" to "1", "pc~1" to "2", "pc~2" to "1", "pc~1/2" to "1", "pc~1" to "2/1", "pc2~1" to "1")
        assertEquals(pairs.size, pairs.map { answerData(it.first, it.second) }.toSet().size)
    }
    @Test fun notificationContentChangesWithTheHeadingPlaceOrButtons() {
        fun item(title: String = "t", location: String = "PC｜p1") = org.json.JSONObject().put("raw_title", title).put("location", location)
            .put("options", org.json.JSONArray().put(org.json.JSONObject().put("id", "1").put("label", "はい")))
        val base = notificationContent(item(), operable = true)
        assertEquals(base, notificationContent(item(), operable = true))
        assert(base != notificationContent(item(title = "u"), operable = true))
        assert(base != notificationContent(item(location = "PC｜p2"), operable = true))
        assert(base != notificationContent(item(), operable = false))
    }
    @Test fun onlyNotifyFlagChangesKeepTheScreen() {
        fun item(id: String, notify: Boolean, title: String = "t") =
            org.json.JSONObject().put("id", id).put("raw_title", title).put("notify", notify)
        assertEquals(true, sameForDisplay(listOf(item("a", true), item("b", false)), listOf(item("a", false), item("b", true))))
        assertEquals(false, sameForDisplay(listOf(item("a", true)), listOf(item("a", true, "changed"))))
        assertEquals(false, sameForDisplay(listOf(item("a", true)), listOf(item("a", true), item("b", true))))
        assertEquals(false, sameForDisplay(listOf(item("a", true), item("b", true)), listOf(item("b", true), item("a", true))))
    }
    @Test fun groupedOptionsAreOneRowDefaultingToTheFirst() {
        assertEquals(emptyList<List<Int>>(), optionSlots(emptyList<String>()))
        assertEquals(listOf(listOf(0), listOf(1)), optionSlots(listOf("", "")))
        // The guard's space grants: 承認・任せる（1・3・6・12・24時間）・却下 are three rows.
        assertEquals(listOf(listOf(0), listOf(1, 2, 3, 4, 5), listOf(6)), optionSlots(listOf("", "space", "space", "space", "space", "space", "")))
        // Members apart still join the row of the first of them.
        assertEquals(listOf(listOf(0, 3), listOf(1), listOf(2)), optionSlots(listOf("x", "", "y", "x")))
        assertEquals("任せる（このスペースの rm）", groupHeading("任せる（このスペースの rm）"))
        assertEquals("選ぶ", groupHeading(""))
        assertEquals("1時間", choiceText("1時間", "1時間任せる（このスペースの rm）"))
        assertEquals("1時間任せる", choiceText("", "1時間任せる"))
    }
    @Test fun phoneNotificationKeepsOnlyTheDefaultOfAGroup() {
        val button = "任せる（このスペースの rm）"
        val options = org.json.JSONArray().put(org.json.JSONObject().put("id", "approve").put("label", "承認"))
        for (h in listOf(1, 3, 6, 12, 24)) options.put(org.json.JSONObject().put("id", "space_${h}h").put("label", "${h}時間$button").put("group", "space").put("group_label", button))
        options.put(org.json.JSONObject().put("id", "reject").put("label", "却下"))
        val item = org.json.JSONObject().put("options", options)
        val all = notificationChoices(item, operable = true)!!
        assertEquals(7, all.size)
        assertEquals(listOf("approve" to "承認", "space_1h" to "1時間$button", "reject" to "却下"), phoneNotificationChoices(item, all))
        assertEquals(3, optionSlots(item).size)
        val plain = org.json.JSONObject().put("options", org.json.JSONArray().put(org.json.JSONObject().put("id", "1").put("label", "はい")))
        assertEquals(listOf("1" to "はい"), phoneNotificationChoices(plain, notificationChoices(plain, operable = true)!!))
    }
}
