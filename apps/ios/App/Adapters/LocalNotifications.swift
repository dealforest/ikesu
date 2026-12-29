import UserNotifications
import IkesuFeatures

/// 通知の中身。入れるのは5つだけ: 本文・音・カテゴリ・固定の識別子・時間の引き金
enum ReminderNotice {
    static let identifier = "ikesu.remind"
    static let category = "ikesu.remind"
    static let openAction = "ikesu.remind.open"
    static let snoozeAction = "ikesu.remind.snooze"
    static let body = "あとで確かめる時間です"
    enum Route: Equatable, Sendable { case open, snooze, ignore }

    static func request(after delay: Duration) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.body = body
        content.sound = .default
        content.categoryIdentifier = category
        let seconds = max(1, TimeInterval(delay.components.seconds))
        return UNNotificationRequest(identifier: identifier, content: content,
                                     trigger: UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false))
    }
    static func categories() -> Set<UNNotificationCategory> {
        let open = UNNotificationAction(identifier: openAction, title: "開く", options: [.foreground])
        let snooze = UNNotificationAction(identifier: snoozeAction, title: "もう10分後", options: [])
        return [UNNotificationCategory(identifier: category, actions: [open, snooze], intentIdentifiers: [], options: [])]
    }
    /// 押された通知を、3つに分ける（値だけ。試験から呼べる）
    static func route(identifier id: String, action: String) -> Route {
        guard id == identifier else { return .ignore }
        if action == snoozeAction { return .snooze }
        if action == openAction || action == UNNotificationDefaultActionIdentifier { return .open }
        return .ignore
    }
}

/// 通知の本物。UserNotifications を使うのは、このファイルだけ
@MainActor final class LocalNotifications: NSObject, ReminderScheduling, UNUserNotificationCenterDelegate {
    static let shared = LocalNotifications()        // アプリの終わりまで生きる（委譲先は弱い参照なので、ここで持つ）
    private let center = UNUserNotificationCenter.current()
    private override init() { super.init() }

    /// IkesuApp.init の最初に呼ぶ
    func install() {
        center.delegate = self
        center.setNotificationCategories(ReminderNotice.categories())
    }
    func prepare() async -> ReminderPermission {
        do {
            guard try await center.requestAuthorization(options: [.alert, .sound]) else { return .denied }
        } catch { return .failed }
        let summaryOn = await center.notificationSettings().scheduledDeliverySetting == .enabled
        return .allowed(summaryOn: summaryOn)
    }
    func add(after delay: Duration) async -> Bool {
        do { try await center.add(ReminderNotice.request(after: delay)); return true } catch { return false }
    }
    func cancelPending() { center.removePendingNotificationRequests(withIdentifiers: [ReminderNotice.identifier]) }
    func clearDelivered() { center.removeDeliveredNotifications(withIdentifiers: [ReminderNotice.identifier]) }

    /// 前面にいる時に鳴った: iOS の帯と音で出す
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let id = notification.request.identifier
        guard id == ReminderNotice.identifier else { return [] }
        await MainActor.run { OutsideEntry.fired?() }
        return [.banner, .sound]
    }
    /// 通知・通知のボタンが押された。「もう10分後」は、予約が済むまで戻らない
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let route = ReminderNotice.route(identifier: response.notification.request.identifier, action: response.actionIdentifier)
        await Self.perform(route)
    }

    /// 押された通知の振る舞い（試験から呼べる）。.ignore は何もしない。.open は「鳴った」にしてから一覧を開く。.snooze は予約が済むまで戻らない
    static func perform(_ route: ReminderNotice.Route) async {
        switch route {
        case .ignore: return
        case .snooze: await OutsideEntry.snooze?()
        case .open:
            OutsideEntry.fired?()
            OutsideEntry.openDecisions?()
        }
    }
}
