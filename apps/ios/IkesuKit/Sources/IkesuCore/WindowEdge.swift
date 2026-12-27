/// iPad の窓の下の縁。iPadOS は、窓の下の縁と左右の角から動かし始めた指を「窓の大きさを変える」と受け取り、アプリには渡さない。
/// 下の段のキー（ESC）を上へはじけるように、キーを、その範囲の上に置く
public enum WindowEdge {
    /// 取られる高さ（点）。iPadOS 27 のシミュレータで測った: 角は、下から 44 で取られ、56 では取られない（縁は 32 で取られ、44 では取られない）
    public static let resizeBand = 56.0
    /// ふだんの、下の段の下の空き
    public static let plainGap = 4.0

    /// 下の段の下に置く空き。safeBottom = 下の安全領域（キーボードが出ている間は、その高さなので、余分な空きは要らない）
    public static func bottomGap(isPad: Bool, safeBottom: Double) -> Double {
        isPad ? max(plainGap, resizeBand - safeBottom) : plainGap
    }
}
