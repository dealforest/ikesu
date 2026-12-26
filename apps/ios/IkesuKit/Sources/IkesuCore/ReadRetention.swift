import IkesuProtocol
public enum DisconnectAction: Equatable, Sendable { case softRetain, hardLock }
/// Kotlin の ReadRetentionPolicy と同じ3つの操作（K/ReadRetention.kt）
public enum ReadRetentionPolicy {
    public static func onTransportLost(inForeground: Bool, wasOperable: Bool) -> DisconnectAction {   // 名前は Kotlin のまま。**呼ぶ側（ConnectionManager）は、wasOperable に、切れた時点の canReadBody を渡す**
        inForeground && wasOperable ? .softRetain : .hardLock
    }
    /// locked でないものに offline_readonly = true。オブジェクトでないものは捨てる（Kotlin の optJSONObject ?: continue）
    public static func markOfflineReadOnly(_ items: [JSONValue]) -> [JSONValue] {
        items.compactMap { item in
            guard case .object(var fields) = item else { return nil }
            if !item.bool("locked") { fields["offline_readonly"] = .bool(true) }
            return .object(fields)
        }
    }
    /// 再接続のとき、読んでいる未鎖の項目は、届いた notice を待つあいだも閲覧のみで残す。notify は届いた値（無ければ残した値、それも無ければ true）。
    public static func mergeNoticePreservingReadOnly(current: [JSONValue], incomingNoticeItems: [JSONValue]) -> [JSONValue] {
        var retainedById: [[UInt16]: [String: JSONValue]] = [:]   // Kotlin と同じ、UTF-16 の並びで比べる
        for item in current {
            guard case .object(var fields) = item else { continue }
            let id = item.string("id")
            if !id.isEmpty && !item.bool("locked") {
                fields["offline_readonly"] = .bool(true)
                retainedById[Array(id.utf16)] = fields
            }
        }
        if retainedById.isEmpty { return incomingNoticeItems }
        var out: [JSONValue] = []
        for notice in incomingNoticeItems {
            guard case .object(let noticeFields) = notice else { continue }
            if var retained = retainedById[Array(notice.string("id").utf16)] {
                retained["notify"] = .bool(notice["notify"]?.boolValue ?? retained["notify"]?.boolValue ?? true)
                out.append(.object(retained))
            } else {
                out.append(.object(noticeFields))
            }
        }
        return out
    }
}
