import Foundation

/// 判断待ちの行に出す「経った時間」の文（作成時刻 ms から今まで）。時刻は引数で受け、本物の時計には頼まない。
/// 時刻が無い・0 以下・今より1分を超えて未来の値は、文を出さない（nil）。1分未満は「たった今」（未来59秒までは時計のずれとして同じ）。
public enum DecisionAge {
    public static func text(createdMs: Int64?, nowMs: Int64) -> String? {
        guard let created = createdMs, created > 0 else { return nil }
        let diff = nowMs - created
        if diff < -60_000 { return nil }
        if diff < 60_000 { return "たった今" }
        let minutes = diff / 60_000
        if minutes < 60 { return "\(minutes)分前" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)時間前" }
        return "\(hours / 24)日前"
    }
}
