import XCTest
import IkesuLink
@testable import IkesuFeatures

/// 「10分後に知らせる」の状態の試験（PR-S1 番号 5: R1〜R22）。OS の答えは FakeReminders で試験が返す。時計は FakeClock と壁の時計
final class ReminderModelTests: XCTestCase {
    private let a = ReminderModel.Target(id: "d1", source: "A")
    private let b = ReminderModel.Target(id: "d2", source: "A")

    /// 終わりに見る: 「無し」なら OS の予約も無い。まだ鳴っていない予約があれば、OS にも残っている
    @MainActor private func settle(_ app: AppModel, _ w: World) async {
        w.reminders.resolveAll()
        for _ in 0..<200 { await Task.yield() }
        switch app.reminders.state {
        case .none: XCTAssertFalse(w.reminders.pending, "無しなのに OS に予約が残っている")
        case .set(_, _, false): XCTAssertTrue(w.reminders.pending, "まだ鳴っていない予約が、OS に無い")
        default: break
        }
    }

    /// 許可 → 受付 → 返事まで進め、予約を成立させる（番号 n の答え）
    @MainActor private func setReminder(_ app: AppModel, _ w: World, _ t: ReminderModel.Target, prepare: Int = 0, add: Int = 0) async throws {
        app.reminders.toggle(t)
        try await waitFor { w.reminders.calls.last == "prepare" && w.reminders.calls.filter { $0 == "prepare" }.count == prepare + 1 }
        w.reminders.replyPrepare(prepare, .allowed(summaryOn: false))
        try await waitFor { w.reminders.calls.filter { $0 == "add" }.count == add + 1 }
        w.reminders.acceptAdd(add)
        w.reminders.replyAdd(add, true)
        try await waitFor { app.reminders.isSet(for: t.id) }
    }

    /// R1: 押す → 許可 → 受付 → 返事。聞いている間は asking、後は予約の時刻・知らせの文
    @MainActor func testR1_pressAskAcceptThenSet() async throws {
        let (app, w) = startedApp()
        app.reminders.toggle(a)
        XCTAssertTrue(app.reminders.asking, "聞いている間")
        try await setReminder(app, w, a)
        XCTAssertNotEqual(app.reminders.title(for: "d1"), "10分後", "予約の時刻が出る")
        XCTAssertTrue(app.reminders.spoken(for: "d1").hasSuffix("の知らせを取り消す"))
        XCTAssertEqual(w.reminders.calls, ["prepare", "add"])
        XCTAssertTrue(app.ui.toast?.hasPrefix("10分後（") == true, "予約できた知らせ")
        await settle(app, w)
    }

    /// R2: 要約がオンなら、知らせが2行になる
    @MainActor func testR2_summaryOnAddsSecondLine() async throws {
        let (app, w) = startedApp()
        app.reminders.toggle(a)
        try await waitFor { w.reminders.calls == ["prepare"] }
        w.reminders.replyPrepare(0, .allowed(summaryOn: true))
        try await waitFor { w.reminders.calls == ["prepare", "add"] }
        w.reminders.acceptAdd(0)
        w.reminders.replyAdd(0, true)
        try await waitFor { app.reminders.isSet(for: "d1") }
        XCTAssertTrue(app.ui.toast?.contains("\n通知の要約がオンなので、遅れる事があります") == true)
        await settle(app, w)
    }

    /// R3: 断られた・失敗した・OS が足せなかった時は「無し」。断られた・失敗した時は add を呼ばない
    @MainActor func testR3_deniedFailedAndAddRefusedLeaveNothing() async throws {
        for reply in [ReminderPermission.denied, .failed] {
            let (app, w) = startedApp()
            app.reminders.toggle(a)
            try await waitFor { w.reminders.calls == ["prepare"] }
            w.reminders.replyPrepare(0, reply)
            try await waitFor { app.reminders.state == .none }
            XCTAssertFalse(w.reminders.calls.contains("add"), "\(reply) では add を呼ばない")
            XCTAssertFalse(w.reminders.pending)
            XCTAssertTrue(app.ui.toast != nil)
            await settle(app, w)
        }
        let (app, w) = startedApp()
        app.reminders.toggle(a)
        try await waitFor { w.reminders.calls == ["prepare"] }
        w.reminders.replyPrepare(0, .allowed(summaryOn: false))
        try await waitFor { w.reminders.calls == ["prepare", "add"] }
        w.reminders.replyAdd(0, false)
        try await waitFor { app.reminders.state == .none }
        XCTAssertEqual(app.ui.toast, "知らせを予約できませんでした", "OS が足せなかった")
        await settle(app, w)
    }

    /// R4: 予約の質問で、もう一度押すと取り消す（cancelPending が1回・「知らせを取り消しました」）
    @MainActor func testR4_pressingSameQuestionCancels() async throws {
        let (app, w) = startedApp()
        try await setReminder(app, w, a)
        app.reminders.toggle(a)
        XCTAssertEqual(app.reminders.state, .none)
        XCTAssertEqual(w.reminders.calls.filter { $0 == "cancel" }.count, 1)
        XCTAssertTrue(app.ui.toast?.hasSuffix("知らせを取り消しました") == true, "1秒以内の知らせは、行を足す")
        await settle(app, w)
    }

    /// R5: 鳴った（deliver）後に10分たつと「鳴った」になる。別の質問で押すと、届いた分を片付けて、成立する
    @MainActor func testR5_deliveredThenOtherQuestionClearsDelivered() async throws {
        let (app, w) = startedApp()
        try await setReminder(app, w, a)
        w.reminders.deliver()
        w.clock.advance(by: .seconds(600))
        try await waitFor { if case .set(_, _, true) = app.reminders.state { return true } else { return false } }
        app.reminders.toggle(b)
        XCTAssertFalse(w.reminders.delivered, "押した時点で、届いた分は消えている（enter）")
        XCTAssertFalse(app.reminders.isSet(for: "d1"))
        try await setReminder(app, w, b, prepare: 1, add: 1)
        XCTAssertTrue(app.reminders.isSet(for: "d2"))
        await settle(app, w)
    }

    /// R6: 別の質問を押すと、前の予約は OS から消える（pending が false）。その後は、前の予約が鳴らない。対照: 断られたら無し
    @MainActor func testR6_switchingQuestionRemovesOldFromOS() async throws {
        let (app, w) = startedApp()
        try await setReminder(app, w, a)
        app.reminders.toggle(b)
        XCTAssertFalse(w.reminders.pending, "聞き始めた時点で、A は OS から消えている")
        try await waitFor { w.reminders.calls.filter { $0 == "prepare" }.count == 2 }
        w.clock.advance(by: .seconds(600))
        XCTAssertFalse(w.reminders.delivered, "前の予約は鳴らない")
        w.reminders.replyPrepare(1, .denied)
        try await waitFor { app.reminders.state == .none }
        XCTAssertFalse(w.reminders.pending, "対照: 断られたら無し・OS にも無い")
        await settle(app, w)
    }

    /// R7: 聞いている間に、その質問が一覧から消えた（ended）→ 許可の返事が来ても、予約しない
    @MainActor func testR7_endedWhileAskingNeverAdds() async throws {
        let (app, w) = startedApp()
        app.reminders.toggle(b)
        try await waitFor { w.reminders.calls == ["prepare"] }
        app.reminders.ended(id: "d2")
        w.reminders.replyPrepare(0, .allowed(summaryOn: false))
        try await waitFor { app.reminders.state == .none }
        XCTAssertFalse(w.reminders.calls.contains("add"), "add を呼ばない")
        XCTAssertNil(app.ui.toast, "知らせ 0")
        await settle(app, w)
    }

    /// R8: add を呼んだ後・受付の前に片付いた → 受付の後に、予約を消す（cancelPending）・知らせ 0
    @MainActor func testR8_endedAfterAddCancelsOnAcceptance() async throws {
        let (app, w) = startedApp()
        app.reminders.toggle(b)
        try await waitFor { w.reminders.calls == ["prepare"] }
        w.reminders.replyPrepare(0, .allowed(summaryOn: false))
        try await waitFor { w.reminders.calls == ["prepare", "add"] }
        app.reminders.ended(id: "d2")
        w.reminders.acceptAdd(0)
        w.reminders.replyAdd(0, true)
        try await waitFor { app.reminders.state == .none }
        XCTAssertFalse(w.reminders.pending, "足された予約を消す")
        XCTAssertNil(app.ui.toast)
        await settle(app, w)
    }

    /// R9: 聞いている間に、もう一度押す・もう10分後（snoozed）は、何もしない（prepare は1回のまま）
    @MainActor func testR9_askingIgnoresSecondPressAndSnooze() async throws {
        let (app, w) = startedApp()
        app.reminders.toggle(a)
        app.reminders.toggle(a)
        await app.reminders.snoozed()
        try await waitFor { w.reminders.calls.count == 1 }
        XCTAssertEqual(w.reminders.calls, ["prepare"], "1度に1つ")
        w.reminders.replyPrepare(0, .failed)
        try await waitFor { app.reminders.state == .none }
        await settle(app, w)
    }

    /// R10: 答えた・ほかで答えた・取り消し・期限切れ（ended）で、予約は消える。対象が違えば消えない
    @MainActor func testR10_endedRemovesOnlyTheSameQuestion() async throws {
        let (app, w) = startedApp()
        try await setReminder(app, w, a)
        app.reminders.ended(id: "other")
        XCTAssertTrue(app.reminders.isSet(for: "d1"), "別の質問の終わりでは消えない")
        app.reminders.ended(id: "d1")
        XCTAssertEqual(app.reminders.state, .none)
        XCTAssertFalse(w.reminders.pending)
        await settle(app, w)
    }

    /// R13: 片付け ①・②・③ では、予約は消えない（sweep は予約に触らない）
    @MainActor func testR13_sweepsDoNotTouchReminder() async throws {
        let (app, w) = startedApp()
        try await setReminder(app, w, a)
        await app.scenePhaseChanged(.background)                  // ③ の裏回り（片付けの前に、裏へ回る）
        XCTAssertTrue(app.reminders.isSet(for: "d1"), "裏へ回っても消えない")
        XCTAssertTrue(w.reminders.pending, "OS の予約も残る")
        app.coordinator.sweep(.transportLost(source: "A"))
        app.coordinator.sweep(.machine(source: "A", reason: .operateExpired))
        XCTAssertTrue(app.reminders.isSet(for: "d1"), "消えない")
        XCTAssertTrue(w.reminders.pending)
        await settle(app, w)
    }

    /// R14: 予約の PC が取り消された（.revoked）と消えるが、別の PC では消えない
    @MainActor func testR14_revokedMachineRemovesItsReminder() async throws {
        let (app, w) = startedApp()
        try await setReminder(app, w, a)
        app.reminders.machineGone(source: "B")
        XCTAssertTrue(app.reminders.isSet(for: "d1"), "対照: 別の PC では消えない")
        app.reminders.machineGone(source: "A")
        XCTAssertEqual(app.reminders.state, .none)
        XCTAssertFalse(w.reminders.pending)
        await settle(app, w)
    }

    /// R15: 対象の無い予約（snoozed から入る）は、最後の1台が消えると消える。起動の時（一覧を読む前）は、何も取り消さない
    @MainActor func testR15_allMachinesGoneClearsTargetless() async throws {
        let (app, w) = startedApp()
        XCTAssertFalse(w.reminders.calls.contains("cancel"), "起動の時は、何も取り消さない")
        let snooze = Task { @MainActor in await app.reminders.snoozed() }
        try await waitFor { w.reminders.calls == ["prepare"] }
        w.reminders.replyPrepare(0, .allowed(summaryOn: false))
        try await waitFor { w.reminders.calls == ["prepare", "add"] }
        w.reminders.acceptAdd(0)
        w.reminders.replyAdd(0, true)
        await snooze.value
        XCTAssertTrue(w.reminders.pending, "対象の無い予約が OS にある")
        app.reminders.allMachinesGone()
        XCTAssertEqual(app.reminders.state, .none)
        XCTAssertFalse(w.reminders.pending)
        await settle(app, w)
    }

    /// R16: 10分たつと「鳴った」になる（取り消しは呼ばない）。title は「10分後」に戻る。pending は true のまま
    @MainActor func testR16_tenMinutesRingsWithoutCancel() async throws {
        let (app, w) = startedApp()
        try await setReminder(app, w, a)
        let cancels = w.reminders.calls.filter { $0 == "cancel" }.count
        w.clock.advance(by: .seconds(600))
        try await waitFor { if case .set(_, _, true) = app.reminders.state { return true } else { return false } }
        XCTAssertEqual(app.reminders.title(for: "d1"), "10分後")
        XCTAssertEqual(w.reminders.calls.filter { $0 == "cancel" }.count, cancels, "取り消しを呼ばない")
        XCTAssertTrue(w.reminders.pending, "OS には残っている")
        await settle(app, w)
    }

    /// R21: A が鳴った後に B を予約しても、B の予約は変わらない。fired・snoozed で、prepare は増えない
    @MainActor func testR21_snoozeDoesNotTouchAnotherReminder() async throws {
        let (app, w) = startedApp()
        try await setReminder(app, w, a)
        w.clock.advance(by: .seconds(600))
        try await waitFor { if case .set(_, _, true) = app.reminders.state { return true } else { return false } }
        try await setReminder(app, w, b, prepare: 1, add: 1)
        let prepares = w.reminders.calls.filter { $0 == "prepare" }.count
        app.reminders.fired()
        let snooze = Task { @MainActor in await app.reminders.snoozed() }
        for _ in 0..<200 { await Task.yield() }   // 起きないことを見る（待つ時間は決めず、順番を譲る）
        XCTAssertTrue(app.reminders.isSet(for: "d2"), "B の予約は変わらない")
        XCTAssertEqual(w.reminders.calls.filter { $0 == "prepare" }.count, prepares, "prepare は増えない")
        w.reminders.resolveAll()   // 誤って待つ実装でも、試験は終わる
        await snooze.value
        await settle(app, w)
    }

    /// R22: A が鳴ってから A が片付く → snoozed で、対象の無い予約になる。断られたら、その知らせが出る
    @MainActor func testR22_snoozeAfterEndedMakesTargetless() async throws {
        let (app, w) = startedApp()
        try await setReminder(app, w, a)
        w.clock.advance(by: .seconds(600))
        try await waitFor { if case .set(_, _, true) = app.reminders.state { return true } else { return false } }
        app.reminders.ended(id: "d1")
        let snooze = Task { @MainActor in await app.reminders.snoozed() }
        try await waitFor { w.reminders.calls.last == "prepare" }
        w.reminders.replyPrepare(w.reminders.calls.filter { $0 == "prepare" }.count - 1, .allowed(summaryOn: false))
        try await waitFor { w.reminders.calls.filter { $0 == "add" }.count == 2 }   // 2回目の add（最初の予約の分の次）が受けられるまで待つ
        let add = 1
        w.reminders.acceptAdd(add)
        w.reminders.replyAdd(add, true)
        await snooze.value
        XCTAssertFalse(app.reminders.isSet(for: "d1"), "対象は無い")
        XCTAssertTrue(w.reminders.pending, "対象の無い予約が OS にある")
        await settle(app, w)
    }

    /// R17: 鳴った後の「もう10分後」は、返事が来るまで終わらない。返事の後は、予約がある（鳴った分は、また予約される）
    @MainActor func testR17_snoozeWaitsForReplyThenSets() async throws {
        let (app, w) = startedApp()
        try await setReminder(app, w, a)
        w.clock.advance(by: .seconds(600))
        try await waitFor { if case .set(_, _, true) = app.reminders.state { return true } else { return false } }
        let snooze = Task { @MainActor in await app.reminders.snoozed() }
        try await waitFor { w.reminders.calls.last == "prepare" }
        w.reminders.replyPrepare(1, .allowed(summaryOn: false))
        try await waitFor { w.reminders.calls.filter { $0 == "add" }.count == 2 }
        w.reminders.acceptAdd(1)
        w.reminders.replyAdd(1, true)
        await snooze.value
        XCTAssertTrue(app.reminders.isSet(for: "d1"), "鳴った予約が、また予約される")
        XCTAssertTrue(w.reminders.pending)
        await settle(app, w)
    }

    /// R18: 10分たったのに、まだ「鳴った」になっていない（expiry が来ていない）時も、「もう10分後」は、対象を引き継いで予約し直す
    @MainActor func testR18_snoozeKeepsTargetWhenTimeAlreadyPassed() async throws {
        let (app, w) = startedApp()
        try await setReminder(app, w, a)
        w.clock.moveTimeOnly(by: .seconds(600))   // 時計は進めるが、expiry は起こさない
        let snooze = Task { @MainActor in await app.reminders.snoozed() }
        try await waitFor { w.reminders.calls.last == "prepare" }
        w.reminders.replyPrepare(1, .allowed(summaryOn: false))
        try await waitFor { w.reminders.calls.filter { $0 == "add" }.count == 2 }
        w.reminders.acceptAdd(1)
        w.reminders.replyAdd(1, true)
        await snooze.value
        XCTAssertTrue(app.reminders.isSet(for: "d1"), "対象を引き継いで、予約し直す")
        await settle(app, w)
    }

    /// R19: 10分たった後に同じ質問を押すのは、取り消しではなく、新しく予約する（「取り消しました」は出ない）
    @MainActor func testR19_pressAfterTenMinutesSetsAgain() async throws {
        let (app, w) = startedApp()
        try await setReminder(app, w, a)
        w.clock.moveTimeOnly(by: .seconds(600))
        try await setReminder(app, w, a, prepare: 1, add: 1)
        XCTAssertFalse((app.ui.toast ?? "").contains("取り消し"), "取り消しではない")
        XCTAssertTrue(app.reminders.isSet(for: "d1"))
        await settle(app, w)
    }

    /// R20: 時計（Date）だけを1時間進めても、10分の判定は変わらない。同じ質問で押すと、取り消しになる
    @MainActor func testR20_dateDoesNotDecideTheTenMinutes() async throws {
        let (app, w) = startedApp()
        try await setReminder(app, w, a)
        w.wallNow.withLock { $0 = $0.addingTimeInterval(3600) }
        app.reminders.toggle(a)
        XCTAssertEqual(app.reminders.state, .none, "取り消しになる（Date では決めない）")
        XCTAssertTrue(app.ui.toast?.hasSuffix("知らせを取り消しました") == true)
        await settle(app, w)
    }

    /// 3: 返事を待つ間に裏へ回り、そのまま予約が成った時は、前面へ戻っても「10分後に知らせます」を出さない
    @MainActor func testSuccessWhileInBackgroundSaysNothingWhenBackAtFront() async throws {
        let (app, w) = startedApp()
        app.reminders.toggle(a)
        try await waitFor { w.reminders.calls == ["prepare"] }
        await app.scenePhaseChanged(.background)
        w.reminders.replyPrepare(0, .allowed(summaryOn: false))
        try await waitFor { w.reminders.calls == ["prepare", "add"] }
        w.reminders.acceptAdd(0)
        w.reminders.replyAdd(0, true)
        try await waitFor { app.reminders.isSet(for: "d1") }
        await app.scenePhaseChanged(.active)
        XCTAssertFalse(app.ui.toast?.contains("知らせます") == true, "裏で成った予約の文は、前面へ戻っても出ない")
        await settle(app, w)
    }
}
