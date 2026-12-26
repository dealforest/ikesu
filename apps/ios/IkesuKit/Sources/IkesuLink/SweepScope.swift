public enum SweepScope: Equatable, Sendable {   // 設計 7.6 の片付けの3種類
    case transportLost(source: String)   // ①
    case machine(source: String, reason: LockReason)   // ②
    case all   // ③
}
