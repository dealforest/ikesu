import IkesuFeatures

/// 通知・近道が、モデルへ届く、ただ1つの口。起動に失敗した時は nil のまま（何も起きない）
@MainActor enum OutsideEntry {
    static var openDecisions: (@MainActor () -> Void)?
    static var snooze: (@MainActor () async -> Void)?
    static var fired: (@MainActor () -> Void)?

    /// 起動の配線（IkesuApp から1回だけ呼ぶ）。通知・近道の3つの口を app につなぐ（弱い参照。アプリの中で持つ者は、ここだけ）
    static func wire(_ app: AppModel) {
        openDecisions = { [weak app] in app?.requestDecisionsFromOutside() }
        snooze = { [weak app] in await app?.reminders.snoozed() }
        fired = { [weak app] in app?.reminders.fired() }
    }
}
