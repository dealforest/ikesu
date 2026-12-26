import XCTest
import IkesuProtocol
import IkesuLink
@testable import IkesuFeatures

final class UnlockCoordinatorTests: XCTestCase {
    @MainActor func testStartWithoutKeyNoSign() async throws {
        let (app, w) = startedApp(key: false)
        _ = try await addHandshaken(app, w, machineOf("A"))
        XCTAssertEqual(w.key.signing.calls, 0)
    }

    @MainActor func testStartWithKeyAndPCAuthOnce() async throws {
        let (app, w) = startedApp()
        _ = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.calls == 1 }
        XCTAssertEqual(w.key.signing.calls, 1)
    }

    @MainActor func testUserTappedNoTargetNoSign() {
        let (app, w) = startedApp()
        app.unlockTapped()
        XCTAssertEqual(w.key.signing.calls, 0)
    }

    /// 認証を出している最中の (a) は、印を立てるだけで、もう1回は出さない（最初の署名は止めている）
    @MainActor func testUserTappedWhileSigningDoesNotStack() async throws {
        let (app, w) = startedApp(key: true)
        w.key.signing.setHold(true)
        _ = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.pendingCount == 1 }
        app.unlockTapped()
        app.unlockTapped()
        XCTAssertEqual(w.key.signing.calls, 1, "認証を出している間は重ねない")
    }

    @MainActor func testSetDecisionsShownTrueRaisesUserTapped() async throws {
        let (app, w) = startedApp()
        let link = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.calls == 1 }
        link.emit(.message(jmsg("operate_ok")))   // 操作できる PC には、相手が無いので (a) は何もしない
        try await waitFor { app.connections.sources["A"]?.auth == .operable }
        app.setDecisionsShown(true)
        XCTAssertEqual(w.key.signing.calls, 1)
    }

    @MainActor func testSetTerminalVisibleNoRaise() async throws {
        let (app, w) = startedApp()
        _ = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.calls == 1 }
        app.setTerminalVisible(true)
        app.setTerminalVisible(false)
        XCTAssertEqual(w.key.signing.calls, 1)
    }

    /// 認証の結果が cancelled なら、待っている間に立った印も含めて全部下りる。続けて認証は出ない
    @MainActor func testCancelledClearsEveryMark() async throws {
        let (app, w) = startedApp()
        w.key.signing.setHold(true)
        _ = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.pendingCount == 1 }
        app.unlockTapped()   // 待っている間に立つ印
        w.key.signing.resolveNext(.cancelled)
        try await waitFor { w.key.signing.pendingCount == 0 }
        await settle()
        XCTAssertEqual(w.key.signing.calls, 1, "取り消された後は、印が無いので出ない")
    }

    @MainActor func testUnavailableSignatureBannerNoRegenerate() async throws {
        let (app, w) = startedApp()
        w.key.signing.setOutcome(.unavailable("鍵を読めませんでした。もう一度「顔・指紋で開く」を押してください"))
        _ = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { app.ui.banner != nil }
        await settle()
        XCTAssertEqual(app.ui.banner?.kind, .auth)
        XCTAssertNil(app.ui.banner?.source)
        XCTAssertEqual(w.key.signing.calls, 1, "印を下ろしたので、続けて出ない")
        XCTAssertEqual(w.key.resets, 1, "作り直しは、鍵が無効と分かった時だけ（起動時の作成の1回だけ）")
    }

    @MainActor func testKeyInvalidatedRegeneratesOnce() async throws {
        let (app, w) = startedApp()
        w.key.signing.setHold(true)   // すぐ返すと、握手を見る前に作り直しまで進む
        _ = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.pendingCount == 1 }
        w.key.signing.resolveNext(.keyInvalidated)
        try await waitFor { w.key.resets == 2 }   // 起動時の作成 1 + 作り直し 1
        XCTAssertEqual(w.key.resets, 2)
    }

    /// 署名を送れた後は、同じ握手で2回目の認証は出ない
    @MainActor func testSignedSentNoResign() async throws {
        let (app, w) = startedApp()
        _ = try await addOperable(app, w, machineOf("A"))
        app.unlockTapped()
        await settle()
        XCTAssertEqual(w.key.signing.calls, 1)
    }

    /// 止めた PC は、(a) の印があるときだけ認証に入る（自動の (b)(c) では入らない）
    @MainActor func testUserTappedIncludesSuppressedPC() async throws {
        let (app, w) = startedApp()
        let link = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.calls == 1 }
        link.emit(.message(jmsg("error", ["message": .string("operate rejected")])))   // 止めた PC になる
        try await waitFor { app.connections.sources["A"]?.autoUnlockSuppressed == true }
        app.unlock.raise(.foreground)
        await settle()
        XCTAssertEqual(w.key.signing.calls, 1, "止めた PC は、自動では認証に入らない")
        app.unlockTapped()
        try await waitFor { w.key.signing.calls == 2 }
        XCTAssertEqual(w.key.signing.calls, 2, "(a) は止めた PC も含める")
    }

    /// 認証の最中に立った印は消えず、結果が返った後の check で1回だけ使われる（送るものが無くなれば何もしない）
    @MainActor func testMarkRaisedWhileSigningCheckedAfterResult() async throws {
        let (app, w) = startedApp()
        w.key.signing.setHold(true)
        _ = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.pendingCount == 1 }
        app.unlockTapped()
        w.key.signing.resolveNext(.signed(Data()))
        try await waitFor { w.key.signing.pendingCount == 0 }
        XCTAssertEqual(w.key.signing.calls, 1, "送った後は、相手が無いので2回目は出ない")
    }

    /// 鍵が無い時は、印を立てても認証を出さず、印も残さない（鍵を作った後の判定に持ち越さない）
    @MainActor func testNoKeyMarkDropped() async throws {
        let (app, w) = startedApp(key: false)
        _ = try await addHandshaken(app, w, machineOf("A"))
        app.unlock.raise(.foreground)
        await settle()   // 認証が出るなら、ここまでに出ている
        XCTAssertEqual(w.key.signing.calls, 0)
    }
}
