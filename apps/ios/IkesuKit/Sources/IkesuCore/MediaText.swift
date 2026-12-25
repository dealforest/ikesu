import Foundation
public enum MediaText {
    /// 「1.2 MB」「340 KB」（K/MainActivity.kt:540-545 と同じ丸め）。0 以下は空
    public static func size(_ bytes: Int64) -> String {
        if bytes <= 0 { return "" }
        if bytes >= 1024 * 1024 { return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0)) }
        if bytes >= 1024 { return "\((bytes + 512) / 1024) KB" }
        return "\(bytes) B"
    }
    /// 「0:04」「12:30」。0 以下は空
    public static func length(milliseconds: Int64) -> String {
        if milliseconds <= 0 { return "" }
        let seconds = (milliseconds + 500) / 1000
        let rest = seconds % 60
        return "\(seconds / 60):" + (rest < 10 ? "0\(rest)" : "\(rest)")
    }
    /// K/SecureMediaStore.kt:63-68 の remainingLabel と同じ: 残りを分に切り上げ、1時間以上は「あと<時間>時間で自動削除」（時間は切り捨て）、1時間未満は「あと<分>分で自動削除」（最低 1分）
    public static func remaining(until expires: Date, now: Date) -> String {
        let ms = (expires.timeIntervalSince(now) * 1000).rounded()
        let remainingMs: Int64 = ms <= 0 ? 0 : Int64(min(ms, 9e15))
        let totalMinutes = max(1, (remainingMs + 59_999) / 60_000)
        let hours = totalMinutes / 60
        return hours >= 1 ? "あと\(hours)時間で自動削除" : "あと\(totalMinutes)分で自動削除"
    }
}
