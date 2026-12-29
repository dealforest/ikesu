import XCTest
import IkesuProtocol
import IkesuLink
@testable import IkesuFeatures

final class CoordinatorTests: XCTestCase {
    /// E5: 操作できると、その PC の認証の帯を消す
    @MainActor func testE5_clearsAuthBannerForThatPC() async throws {
        let (app, w) = startedApp()
        let link = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.calls == 1 }
        app.showBanner("顔・指紋で開いた時間が切れました", source: "A", kind: .auth)
        link.emit(.message(jmsg("operate_ok")))
        try await waitFor { app.connections.sources["A"]?.auth == .operable }
        XCTAssertNil(app.ui.banner)
    }

    /// E9: 操作の期限切れ。今見ている PC だけ知らせを出す
    @MainActor func testE9_operateExpiredLocksAndToastForCurrentOnly() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("A"))
        let b = try await addOperable(app, w, machineOf("B"))
        a.emit(.message(jmsg("operate_expired")))
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        XCTAssertEqual(app.ui.toast, "顔・指紋で開いた時間が切れました")
        app.ui.toast = nil
        b.emit(.message(jmsg("operate_expired")))
        try await waitFor { app.connections.sources["B"]?.auth == .headingsOnly }
        XCTAssertNil(app.ui.toast, "今見ていない PC では出さない")
    }

    /// E9: 鍵の片付けは、登録された片付けの先頭の回答・取得・画面・片付けの順（ここでは片付けが届くこと）
    @MainActor func testE9_operateExpiredSweepsSweepers() async throws {
        let (app, w) = startedApp()
        let sweeper = FakeSweeper()
        app.register(sweeper)
        let a = try await addOperable(app, w, machineOf("A"))
        a.emit(.message(jmsg("operate_expired")))
        try await waitFor { !sweeper.scopes.isEmpty }
        XCTAssertEqual(sweeper.scopes, [.machine(source: "A", reason: .operateExpired)])
    }

    /// E10: 文字列の sequence の operate required は、認証の帯を出し、鍵をかける
    @MainActor func testE10_operateRequiredStringSeqLocksAndBanner() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("A"))
        a.emit(.message(jmsg("error", ["message": .string("operate required"), "sequence": .string("s1")])))
        try await waitFor { app.ui.banner != nil }
        XCTAssertEqual(app.ui.banner?.kind, .auth)
        XCTAssertEqual(app.ui.banner?.source, "A")
        XCTAssertEqual(app.ui.banner?.text, "顔・指紋で開いた時間が切れました。開き直してから、もう一度回答してください")
        XCTAssertEqual(app.connections.sources["A"]?.auth, .headingsOnly)
    }

    /// E11: sequence のキーが無い operate required は、期限切れと同じ（知らせも）
    @MainActor func testE11_missingSeqOperateRequiredLocksAndToast() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("A"))
        a.emit(.message(jmsg("error", ["message": .string("operate required")])))
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        XCTAssertEqual(app.ui.toast, "顔・指紋で開いた時間が切れました")
        XCTAssertNil(app.ui.banner, "E11 は帯を出さない")
    }

    /// E11: sequence が null の operate required も同じ扱い（開く待ちには触らない）
    @MainActor func testE11_nullSeqOperateRequiredLocksWithoutOpenFailure() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("A"))
        a.emit(.message(jmsg("error", ["message": .string("operate required"), "sequence": .null])))
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        XCTAssertEqual(app.ui.toast, "顔・指紋で開いた時間が切れました")
    }

    /// E12: 鍵が合わない。自動の認証を止め、帯は1つ。捨てた物が無いので、1つ目の文だけ（最後に「。」は付けない）
    @MainActor func testE12_suppressDiscardAndOneMergedBanner() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("A"))
        a.emit(.message(jmsg("error", ["message": .string("operate rejected")])))
        try await waitFor { app.ui.banner != nil }
        XCTAssertEqual(app.ui.banner?.text, "この PC に登録された鍵と合いません。PC に登録し直してください")
        XCTAssertEqual(app.ui.banner?.kind, .auth)
        XCTAssertEqual(app.connections.sources["A"]?.autoUnlockSuppressed, true)
    }

    /// E13: 別の PC の同じ sequence の結果は、受け入れない（知らせも出ない）
    @MainActor func testE13_otherPCSameSequenceIgnored() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("A"))
        _ = a
        a.emit(.message(jmsg("answer_result", ["sequence": .string("zz"), "status": .string("answered")])))
        for _ in 0..<200 { await Task.yield() }   // 起きないことを見る（待つ時間は決めない）
        XCTAssertNil(app.ui.toast)
    }

    /// E14a: later の返事（判断待ちが見つからない）は一時の知らせ。開く待ちには触らない
    @MainActor func testE14a_laterNotFoundToastKeepsOpenWait() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("A"))
        a.emit(.message(jmsg("error", ["message": .string("判断待ちが見つかりません")])))
        try await waitFor { app.ui.toast != nil }
        XCTAssertEqual(app.ui.toast, "PC 側: 判断待ちが見つかりません")
        XCTAssertNil(app.ui.banner)
    }

    /// E15a: sequence が null で、operate required 以外の error は、そのほかの帯だけ（開く待ちに触らない）
    @MainActor func testE15a_nullSeqErrorBannerOnlyKeepsOpening() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("A"))
        a.emit(.message(jmsg("error", ["message": .string("boom"), "sequence": .null])))
        try await waitFor { app.ui.banner != nil }
        XCTAssertEqual(app.ui.banner?.kind, .other)
        XCTAssertEqual(app.ui.banner?.text, "PC 側: boom")
        XCTAssertEqual(app.ui.banner?.source, "A")
    }

    /// E14b: 保存できなかった（今の画面の PC の知らせ）は一時の知らせ
    @MainActor func testE14b_saveFailedToasts() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("A"))
        a.emit(.message(jmsg("error", ["message": .string("保存できませんでした")])))
        try await waitFor { app.ui.toast != nil }
        XCTAssertEqual(app.ui.toast, "PC 側: 保存できませんでした")
    }

    /// E19: 切れた時、送り直す回答が無ければ知らせは出ない
    @MainActor func testE19_noPendingNoToast() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("A"))
        a.finish(LinkClose(kind: .timeout))
        try await waitFor { app.connections.sources["A"]?.auth == .disconnected }
        XCTAssertNil(app.ui.toast)
    }

    /// E20: 取り消し。片付けは全部の理由を通り、再接続を予約しない（作り直しは起きない）
    @MainActor func testE20_revokedLocksDropsAllNoRetry() async throws {
        let (app, w) = startedApp()
        let sweeper = FakeSweeper()
        app.register(sweeper)
        let a = try await addOperable(app, w, machineOf("A"))
        a.finish(LinkClose(kind: .revoked))
        try await waitFor { !sweeper.scopes.isEmpty }
        XCTAssertEqual(sweeper.scopes, [.machine(source: "A", reason: .revoked)])
        XCTAssertEqual(w.links.made.count, 1, "取り消しの PC は、勝手に作り直さない")
    }

    /// E27: 接続を作れなかった。片付けは準備できなかった理由で通り、再接続を予約しない
    @MainActor func testE27_makeLinkFailureLocksNoRetry() async throws {
        let (app, w) = startedApp()
        let sweeper = FakeSweeper()
        app.register(sweeper)
        w.links.makeError = FakeFailure()
        try app.addMachine(machineOf("A"))
        try await waitFor { !sweeper.scopes.isEmpty }
        XCTAssertEqual(sweeper.scopes, [.machine(source: "A", reason: .prepareFailed)])
        XCTAssertEqual(w.links.made.count, 0)
    }

    /// E23: 鍵を作り直すと、全部の PC を止めて、片付けは PC ごとに1回
    @MainActor func testE23_resetsAllPCsAndSuppressesAll() async throws {
        let (app, w) = startedApp()
        let sweeper = FakeSweeper()
        app.register(sweeper)
        _ = try await addOperable(app, w, machineOf("A"))
        app.regenerateOperateKey()
        XCTAssertEqual(sweeper.scopes, [.machine(source: "A", reason: .keyRegenerated)])
        XCTAssertEqual(app.connections.sources["A"]?.autoUnlockSuppressed, true)
    }

    /// E15: 開く要求の待ちでない stale beat は、そのほかの帯（開く待ちには触らない）
    @MainActor func testE15_staleBeatNotOpeningOtherBanner() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("A"))
        a.emit(.message(jmsg("error", ["message": .string("stale beat")])))
        try await waitFor { app.ui.banner != nil }
        XCTAssertEqual(app.ui.banner?.kind, .other)
        XCTAssertEqual(app.ui.banner?.text, "PC 側: stale beat")
    }

    /// E14: 開く要求の待ちでない permission denied は、そのほかの帯
    @MainActor func testE14_permissionDeniedNotOpeningOtherBanner() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("A"))
        a.emit(.message(jmsg("error", ["message": .string("permission denied")])))
        try await waitFor { app.ui.banner != nil }
        XCTAssertEqual(app.ui.banner?.kind, .other)
    }

    /// 文字列の sequence の error で、回答の送信待ちが無ければ何も出さない（E13）
    @MainActor func testE13_stringSeqErrorWithoutPendingIsNothing() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("A"))
        a.emit(.message(jmsg("error", ["message": .string("boom"), "sequence": .string("zz")])))
        for _ in 0..<200 { await Task.yield() }
        XCTAssertNil(app.ui.toast)
        XCTAssertNil(app.ui.banner)
    }

    /// 数字の sequence は、どれでもない型として無視する
    @MainActor func testE13_numericSequenceIgnored() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("A"))
        a.emit(.message(jmsg("error", ["message": .string("operate required"), "sequence": .int(5)])))
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(app.connections.sources["A"]?.auth, .operable, "鍵はかからない")
        XCTAssertNil(app.ui.toast)
    }

    /// E19: 切れた時は、登録された片付けにも、再接続への移りを渡す
    @MainActor func testE19_transportLostSweepsSweepers() async throws {
        let (app, w) = startedApp()
        let sweeper = FakeSweeper()
        app.register(sweeper)
        let a = try await addOperable(app, w, machineOf("A"))
        a.finish(LinkClose(kind: .timeout))
        try await waitFor { !sweeper.scopes.isEmpty }
        XCTAssertEqual(sweeper.scopes, [.transportLost(source: "A")])
    }

    /// U4: 書きかけを鍵の片付けで捨てた PC は、また操作できた時に、知らせを1回だけ出す（まだ操作できない間は出さない）
    /// 壊し方: 印を入れない（draftsDropped.formUnion を外す）と、知らせが出ずに落ちる
    @MainActor func testDroppedDraftNotifiesOnceWhenThatPCIsOperableAgain() async throws {
        let (app, w) = startedApp()
        await uncovered(app)
        _ = try await addOperable(app, w, machineOf("A"))
        var written = Draft()
        written.text = "書きかけ"
        app.answers.setDraft(written, for: "A~d1")
        app.coordinator.sweep(.machine(source: "A", reason: .operateExpired))
        XCTAssertNil(app.ui.toast, "片付けの時点では出さない（操作できるまで待つ）")
        XCTAssertEqual(app.coordinator.draftsDropped, ["A"], "書きかけを捨てた PC の印が付く")
        app.coordinator.handle(.becameOperable(source: "A"))
        XCTAssertEqual(app.ui.toast, "安全のため、書きかけの回答と添付を消しました", "操作できた時に知らせる")
        XCTAssertTrue(app.coordinator.draftsDropped.isEmpty, "知らせて、印は外れる")
        app.ui.toast = nil
        app.coordinator.handle(.becameOperable(source: "A"))
        XCTAssertNil(app.ui.toast, "2回目は出さない")
    }

    /// U4: 印は PC ごと。A の印が残っている間に B が先に操作できても、B では出さず、A が操作できた時に出す
    @MainActor func testDroppedDraftMarkStaysForItsOwnPCOnly() async throws {
        let (app, w) = startedApp()
        await uncovered(app)
        let linkA = try await addOperable(app, w, machineOf("A"))
        var written = Draft()
        written.text = "書きかけ"
        app.answers.setDraft(written, for: "A~d1")
        linkA.emit(.message(jmsg("operate_expired")))   // 本物の道: A が鍵で止まり、書きかけを捨てて印が付く
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        try await waitFor { app.coordinator.draftsDropped == ["A"] }
        _ = try await addOperable(app, w, machineOf("B"))   // B が先に操作できる
        XCTAssertFalse(app.ui.toast?.contains("安全のため、書きかけの回答と添付を消しました") ?? false, "B が先に操作できても、A の印では出さない")
        XCTAssertEqual(app.coordinator.draftsDropped, ["A"], "A の印は残る")
        // B の認証（unlockTapped）は、鍵がかかっている A にも認証を送る。A の operate への答え
        try await waitFor { linkA.sent.contains { $0.string("type") == "operate" } }
        linkA.emit(.message(jmsg("operate_ok")))
        try await waitFor { app.connections.sources["A"]?.auth == .operable }
        XCTAssertEqual(app.ui.toast?.components(separatedBy: "安全のため、書きかけの回答と添付を消しました").count, 2, "A が操作できた時に1回出る")
        XCTAssertTrue(app.coordinator.draftsDropped.isEmpty)
    }

    /// U4（Astra 2回目 1）: 登録が残る理由（作り直しの失敗）の後も、印は残り、復旧して操作できた時に1回知らせる
    /// 壊し方: .prepareFailed を登録を外す側へ戻すと、印が消えて落ちる
    @MainActor func testPrepareFailedKeepsTheMarkAndNotifiesAfterRecovery() async throws {
        let (app, w) = startedApp()
        await uncovered(app)
        _ = try await addOperable(app, w, machineOf("A"))
        var written = Draft()
        written.text = "書きかけ"
        app.answers.setDraft(written, for: "A~d1")
        app.coordinator.sweep(.machine(source: "A", reason: .operateExpired))
        XCTAssertEqual(app.coordinator.draftsDropped, ["A"], "（前提）印が付いている")
        app.coordinator.sweep(.machine(source: "A", reason: .prepareFailed))   // 登録は残る（接続を作れなかった）
        XCTAssertEqual(app.coordinator.draftsDropped, ["A"], "登録が残るので、印は残る")
        app.coordinator.handle(.becameOperable(source: "A"))   // 復旧して、操作できた
        XCTAssertEqual(app.ui.toast?.components(separatedBy: "安全のため、書きかけの回答と添付を消しました").count, 2, "知らせは1回")
        XCTAssertTrue(app.coordinator.draftsDropped.isEmpty, "知らせたら印は外れる")
    }

    /// U4（Astra 2回目 1）: 断られた認証（.operateRejected）で捨てた書きかけも、次に操作できた時に1回知らせる。lastCount は今までどおり（送信待ちの数）
    /// 壊し方: .operateRejected を登録を外す側へ戻すと、印が付かず落ちる
    @MainActor func testOperateRejectedNotifiesOnNextOperable() async throws {
        let (app, w) = startedApp()
        await uncovered(app)
        _ = try await addOperable(app, w, machineOf("A"))
        var written = Draft()
        written.text = "書きかけ"
        app.answers.setDraft(written, for: "A~d1")
        app.coordinator.sweep(.machine(source: "A", reason: .operateRejected))
        XCTAssertEqual(app.coordinator.draftsDropped, ["A"], "断られたら、印を付ける")
        XCTAssertEqual(app.coordinator.lastCount, 0, "送信待ちの回答の数は今までどおり（書きかけの下書きだけでは増えない）")
        XCTAssertNil(app.ui.toast, "（前提）まだ知らせない")
        app.coordinator.handle(.becameOperable(source: "A"))
        XCTAssertEqual(app.ui.toast?.components(separatedBy: "安全のため、書きかけの回答と添付を消しました").count, 2, "次に操作できた時に1回")
        XCTAssertTrue(app.coordinator.draftsDropped.isEmpty)
    }

    /// U4（Astra 2回目 1）: 登録を外された（.revoked・.machineRemoved）時は、印を消し、後で操作できても知らせない
    @MainActor func testRevokedAndMachineRemovedClearWithoutNotice() async throws {
        for reason in [LockReason.revoked, .machineRemoved] {
            let (app, w) = startedApp()
            await uncovered(app)
            _ = try await addOperable(app, w, machineOf("A"))
            var written = Draft()
            written.text = "書きかけ"
            app.answers.setDraft(written, for: "A~d1")
            app.coordinator.sweep(.machine(source: "A", reason: .operateExpired))
            app.coordinator.sweep(.machine(source: "A", reason: reason))
            XCTAssertTrue(app.coordinator.draftsDropped.isEmpty, "\(reason): 印は消える")
            app.coordinator.handle(.becameOperable(source: "A"))
            XCTAssertFalse(app.ui.toast?.contains("安全のため、書きかけの回答と添付を消しました") ?? false, "\(reason): 知らせない")
        }
    }

    /// U4: 空の下書きだけを捨てた PC には、印を付けない（書きかけではないので知らせない）
    @MainActor func testBlankDraftLeavesNoMark() async throws {
        let (app, w) = startedApp()
        _ = try await addOperable(app, w, machineOf("A"))
        app.answers.setDraft(Draft(), for: "A~d1")
        app.coordinator.sweep(.machine(source: "A", reason: .operateExpired))
        XCTAssertTrue(app.coordinator.draftsDropped.isEmpty, "空の下書きでは印が付かない")
    }

    /// U4: 登録を外した PC の印は捨てる（後から同じ PC が来ても、知らせない）
    @MainActor func testMachineRemovedClearsTheMark() async throws {
        let (app, w) = startedApp()
        _ = try await addOperable(app, w, machineOf("A"))
        var written = Draft()
        written.text = "書きかけ"
        app.answers.setDraft(written, for: "A~d1")
        app.coordinator.sweep(.machine(source: "A", reason: .operateExpired))
        XCTAssertEqual(app.coordinator.draftsDropped, ["A"], "（前提）印が付いている")
        app.coordinator.sweep(.machine(source: "A", reason: .machineRemoved))
        XCTAssertTrue(app.coordinator.draftsDropped.isEmpty, "登録を外したら印は消える")
        app.coordinator.handle(.becameOperable(source: "A"))
        XCTAssertNil(app.ui.toast, "消えた PC の印では出さない")
    }

    /// U4: ③（全部の PC の片付け）でも、書きかけを捨てた PC に印が付き、その PC が操作できた時に知らせる
    @MainActor func testAllSweepMarksDroppedDraftsForLaterNotice() async throws {
        let (app, w) = startedApp()
        await uncovered(app)
        _ = try await addOperable(app, w, machineOf("A"))
        var written = Draft()
        written.text = "書きかけ"
        app.answers.setDraft(written, for: "A~d1")
        app.coordinator.sweep(.all)
        XCTAssertEqual(app.coordinator.draftsDropped, ["A"], "③でも印が付く")
        app.coordinator.handle(.becameOperable(source: "A"))
        XCTAssertEqual(app.ui.toast, "安全のため、書きかけの回答と添付を消しました")
    }
}
