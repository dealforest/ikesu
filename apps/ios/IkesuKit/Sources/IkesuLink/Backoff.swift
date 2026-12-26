public enum Backoff {
    public static func delay(attempt: Int, bridgeAway: Bool, slow: Bool) -> Duration {
        if bridgeAway { return .seconds(2) }
        if slow { return .seconds(60) }
        let k = min(max(attempt, 0), 5)
        return min(.seconds(60), .seconds(2 << k))
    }
}   // bridgeAway なら 2秒。slow（HTTP 401・1008 の rate limit の2つだけ）なら、**初回から** 60秒に固定。**HTTP 429（中継の接続の枠が一杯）は slow でない** = ふつうの切断。そうでなければ min(60秒, 2秒 << min(attempt, 5))
