import XCTest
import UserNotifications
@testable import Ikesu
import IkesuFeatures

/// 通知の中身・ボタン・分け方・委譲先の試験（PR-S1 番号 6: N1〜N4・L1）
@MainActor final class LocalNotificationsTests: XCTestCase {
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
}
