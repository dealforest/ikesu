import XCTest
import UserNotifications
@testable import Ikesu
import IkesuFeatures

/// 通知の中身・ボタン・分け方・委譲先の試験（PR-S1 番号 6: N1〜N4・L1）
@MainActor final class LocalNotificationsTests: XCTestCase {
    private var folder: URL!

    /// 試験の前の3つの口（tearDown で戻す）
    private var savedEntry: (openDecisions: (@MainActor () -> Void)?, snooze: (@MainActor () async -> Void)?, fired: (@MainActor () -> Void)?)?

    override func setUp() async throws {
        folder = try makeTempFolder()
        savedEntry = (OutsideEntry.openDecisions, OutsideEntry.snooze, OutsideEntry.fired)
    }

    /// N1: 依頼の中身は、決めた物だけ（本文・音・カテゴリ・固定の識別子・10分の引き金）。ほかの項目は空・無し
    func testN1_requestHasOnlyTheFixedContent() throws {
        let r = ReminderNotice.request(after: .seconds(600))
        XCTAssertEqual(r.identifier, "ikesu.remind")
        XCTAssertEqual(r.content.body, "あとで確かめる時間です")
        XCTAssertEqual(r.content.sound, .default)
        XCTAssertEqual(r.content.categoryIdentifier, "ikesu.remind")
        let trigger = try XCTUnwrap(r.trigger as? UNTimeIntervalNotificationTrigger)
        XCTAssertEqual(trigger.timeInterval, 600)
        XCTAssertFalse(trigger.repeats)
        XCTAssertEqual(r.content.title, "")
        XCTAssertEqual(r.content.subtitle, "")
        XCTAssertEqual(r.content.threadIdentifier, "")
        XCTAssertEqual(r.content.targetContentIdentifier ?? "", "")
        XCTAssertEqual(r.content.launchImageName, "")
        XCTAssertNil(r.content.filterCriteria)
        XCTAssertTrue(r.content.userInfo.isEmpty)
        XCTAssertTrue(r.content.attachments.isEmpty)
        XCTAssertNil(r.content.badge)
        XCTAssertEqual(r.content.interruptionLevel, .active)
    }

    /// N2: カテゴリは1つ。ボタンは2つ（「開く」だけが前面へ出る）。認証は要らない・文字の入力ではない
    func testN2_oneCategoryWithTwoPlainButtons() throws {
        let categories = ReminderNotice.categories()
        XCTAssertEqual(categories.count, 1)
        let category = try XCTUnwrap(categories.first)
        XCTAssertEqual(category.identifier, "ikesu.remind")
        XCTAssertTrue(category.intentIdentifiers.isEmpty)
        XCTAssertEqual(category.actions.count, 2)
        let open = category.actions[0]
        let snooze = category.actions[1]
        XCTAssertEqual(open.identifier, "ikesu.remind.open")
        XCTAssertTrue(open.options.contains(.foreground), "開く は前面へ出す")
        XCTAssertEqual(snooze.identifier, "ikesu.remind.snooze")
        XCTAssertFalse(snooze.options.contains(.foreground), "もう10分後 は裏のまま")
        for action in category.actions {
            XCTAssertFalse(action.options.contains(.authenticationRequired))
            XCTAssertFalse(action is UNTextInputNotificationAction)
        }
    }

    /// N3: 依頼を2回作っても、識別子は同じ（予約は1つだけになる）
    func testN3_identifierIsFixed() {
        let first = ReminderNotice.request(after: .seconds(600))
        let second = ReminderNotice.request(after: .seconds(600))
        XCTAssertEqual(first.identifier, second.identifier)
    }

    /// N4: 押された通知の分け方。通常の押下と「開く」は開く。「もう10分後」は戻す。払った・知らない操作・別の識別子は無視
    func testN4_routeSortsTheCases() {
        XCTAssertEqual(ReminderNotice.route(identifier: "ikesu.remind", action: UNNotificationDefaultActionIdentifier), .open)
        XCTAssertEqual(ReminderNotice.route(identifier: "ikesu.remind", action: "ikesu.remind.open"), .open)
        XCTAssertEqual(ReminderNotice.route(identifier: "ikesu.remind", action: "ikesu.remind.snooze"), .snooze)
        XCTAssertEqual(ReminderNotice.route(identifier: "ikesu.remind", action: UNNotificationDismissActionIdentifier), .ignore)
        XCTAssertEqual(ReminderNotice.route(identifier: "ikesu.remind", action: "unknown"), .ignore)
        XCTAssertEqual(ReminderNotice.route(identifier: "other", action: "ikesu.remind.snooze"), .ignore)
    }

    /// L1: 起動（IkesuApp.init の install）で、通知の委譲先になっている。組み立て（Live）の reminders も、同じ実体
    func testL1_launchInstallsDelegateAndLiveUsesTheSameObject() throws {
        XCTAssertTrue(UNUserNotificationCenter.current().delegate === LocalNotifications.shared, "委譲先は、この実体")
        let deps = try Live.dependencies(cover: PrivacyCoverWindow())
        XCTAssertTrue((deps.reminders as AnyObject) === LocalNotifications.shared, "組み立ての予約も、同じ実体")
    }

    // MARK: 押された後の振る舞い（N5）。配線（wire）と、押された通知の振る舞い（perform）

    override func tearDown() async throws {
        if let saved = savedEntry {         // 試験の終わりに、3つの口を試験の前の値へ戻す
            OutsideEntry.openDecisions = saved.openDecisions
            OutsideEntry.snooze = saved.snooze
            OutsideEntry.fired = saved.fired
        }
        try? FileManager.default.removeItem(at: folder)
    }

    /// 予約を、偽物の足すで止められる、アプリ（PC 1台・前面）
    private func frontApp(_ reminders: HeldReminders) async throws -> AppModel {
        let cover = PrivacyCoverWindow()
        let app = AppModel(makeTestDependencies(cover: cover, secrets: MemorySecrets(),
                                                operateKey: SecureEnclaveOperateKey(secrets: MemorySecrets()),
                                                machinesFile: folder.appendingPathComponent("machines.json"),
                                                mediaRoot: folder, reminders: reminders))
        app.start()
        try app.addMachine(machineOf("A"))
        app.captureStateChanged(.inactive)
        await app.scenePhaseChanged(.active)
        return app
    }

    /// N5a: 配線の後の「開く」は、一覧を開く。覚えた知らせは、まだ鳴らない時は鳴ったにしない（10分の経過は kit の R20 で確かめる）
    func testN5a_openAfterWireOpensTheListAndKeepsAReminderNotYetDue() async throws {
        let reminders = HeldReminders()
        defer { reminders.releaseAdd(false) }   // 途中で落ちても、足すの答えを返して、待ちを残さない
        let app = try await frontApp(reminders)
        OutsideEntry.wire(app)
        app.reminders.toggle(ReminderModel.Target(id: "A~d1", source: "A"))
        try await waitFor { reminders.adds == 1 }
        reminders.releaseAdd(true)
        try await waitFor { app.reminders.isSet(for: "A~d1") }
        await LocalNotifications.perform(.open)
        XCTAssertTrue(app.ui.showDecisions, "「開く」は一覧を開く")
        XCTAssertTrue(app.reminders.isSet(for: "A~d1"), "まだ10分たっていないので、鳴ったにはしない")
    }

    /// N5b: 「もう10分後」は、予約が済むまで戻らない。足すを止めておき、終わっていない事を見てから進める
    func testN5b_snoozeReturnsOnlyAfterTheReminderIsAdded() async throws {
        let reminders = HeldReminders()
        defer { reminders.releaseAdd(false) }   // 途中で落ちても、足すの答えを返して、待ちを残さない
        let app = try await frontApp(reminders)
        OutsideEntry.wire(app)
        let done = Flag()
        let task = Task { @MainActor in
            await LocalNotifications.perform(.snooze)
            done.on = true
        }
        try await waitFor { reminders.adds == 1 }
        for _ in 0..<200 { await Task.yield() }
        XCTAssertFalse(done.on, "予約が済むまで戻らない")
        XCTAssertTrue(app.reminders.asking, "予約を聞いている間")
        reminders.releaseAdd(true)
        await task.value
        XCTAssertTrue(done.on, "予約が済んだら戻る")
        guard case .set(nil, _, false) = app.reminders.state else {
            return XCTFail("対象の無い予約になっていない: \(app.reminders.state)")
        }
    }

    /// N5c: 「無視」（ボタン以外・別の通知）は、何も起こさない。一覧も開かず、予約も変わらない
    func testN5c_ignoreDoesNothing() async throws {
        let reminders = HeldReminders()
        defer { reminders.releaseAdd(false) }   // 途中で落ちても、足すの答えを返して、待ちを残さない
        let app = try await frontApp(reminders)
        OutsideEntry.wire(app)
        await LocalNotifications.perform(.ignore)
        for _ in 0..<200 { await Task.yield() }
        XCTAssertFalse(app.ui.showDecisions)
        XCTAssertEqual(reminders.adds, 0)
        XCTAssertEqual(app.reminders.state, .none)
    }

    /// N5d: 配線していない時（入口が nil）は、「開く」も「もう10分後」も何も起こさない
    func testN5d_nothingHappensBeforeWire() async throws {
        let reminders = HeldReminders()
        defer { reminders.releaseAdd(false) }   // 途中で落ちても、足すの答えを返して、待ちを残さない
        let app = try await frontApp(reminders)
        OutsideEntry.openDecisions = nil
        OutsideEntry.snooze = nil
        OutsideEntry.fired = nil
        await LocalNotifications.perform(.open)
        await LocalNotifications.perform(.snooze)
        for _ in 0..<200 { await Task.yield() }
        XCTAssertFalse(app.ui.showDecisions)
        XCTAssertEqual(reminders.adds, 0)
        XCTAssertEqual(app.reminders.state, .none)
    }
}

/// 試験の印（@MainActor の Task から、終わったかを見る）
@MainActor final class Flag {
    var on = false
}

/// 予約の偽物。足すは、試験が返事を決めるまで止まる（押した後、予約が済むまで戻らないことを見るため）
@MainActor final class HeldReminders: ReminderScheduling {
    private(set) var adds = 0
    private var held: CheckedContinuation<Bool, Never>?
    func prepare() async -> ReminderPermission { .allowed(summaryOn: false) }
    func add(after: Duration) async -> Bool {
        adds += 1
        return await withCheckedContinuation { held = $0 }
    }
    /// 止めている足すに、返事をする
    func releaseAdd(_ ok: Bool) {
        held?.resume(returning: ok)
        held = nil
    }
    func cancelPending() {}
    func clearDelivered() {}
}
