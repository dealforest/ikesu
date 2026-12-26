import Foundation

/// 端末の指の操作の計算（K/ScreenActivity.kt:1343-1446 の決まり）。
/// 単位は、行（rows）と秒。慣性の減り方は、Android の OverScroller（スプライン）の式を使う:
/// 摩擦 0.015、減速の率 ln(0.78)/ln(0.9)、変曲点 0.35。物理係数は Android の 160dpi の値を、1 行 16 点で行に直したもの。
public enum TerminalGestures {
    /// 端末の操作の状態（端数を持ち越す）。0 = 端数が無い
    public struct Scroll: Equatable, Sendable {
        public var remainder: Double
        public init() { remainder = 0 }
    }

    /// Android の式の定数。すべて、このファイルの中だけで使う
    private static let friction = 0.015
    private static let inflexion = 0.35
    private static let decelerationRate = log(0.78) / log(0.9)
    /// 物理係数（px）を 1 行の高さ（16 点）で割ったもの。速さと距離を行の単位で計算する
    private static let physicalCoefficient = 9.80665 * 39.37 * 160 * 0.84 / 16
    /// 3 行ぶんごとに、ホイール 1 つ（K/ScreenActivity.kt:1357-1366 の notch = 高さ × 3）
    private static let rowsPerNotch = 3.0

    /// 引きずった行数（正 = 指が下へ動いた = 古い行を見る = 上へのホイール）から、ホイールの数（符号つき）を出す。
    /// 3 行ごとに 1 つ。余りは state に持ち越す。0 に近い端数は 0 のまま残す（K/ScreenActivity.kt の toInt() と同じ、0 へ向かって切る）
    public static func wheelSteps(dragRows: Double, state: inout Scroll) -> Int {
        guard dragRows.isFinite else { return 0 }
        state.remainder += dragRows
        let notches = Int(state.remainder / rowsPerNotch)   // 0 へ向かって切る
        state.remainder -= Double(notches) * rowsPerNotch
        return notches
    }

    /// 離した時の速さ（行/秒。正 = 下へ）から、離してから elapsed 秒後までに動いた行の合計（符号つき）を返す。
    /// 速さが 0・時間が 0 以下なら 0。終わった後は、総距離のまま変わらない。
    /// 総距離は 0.35 × 速さ × 時間（Android の式と同じ）。位置は、初めの速さが離した速さに一致し、終わりで速さが 0 になる曲線。
    public static func inertia(velocity: Double, elapsed: Double) -> Double {
        let speed = abs(velocity)
        guard speed.isFinite, speed > 0, elapsed.isFinite, elapsed > 0 else { return 0 }
        let k = friction * physicalCoefficient
        let decel = log(inflexion * speed / k)
        let duration = exp(decel / (decelerationRate - 1))   // 続く時間（秒）
        let distance = inflexion * speed * duration           // 総距離（行）
        let u = min(elapsed / duration, 1)
        let moved = distance * (1 - pow(1 - u, 1 / inflexion))
        return velocity < 0 ? -moved : moved
    }

    /// 文字の大きさ。基準の大きさに倍率を掛け、7〜28 に収める（離したときに確定する値の計算）
    public static func fontSize(base: Double, scale: Double) -> Double {
        TerminalGeometry.clampFont(base * scale)
    }
}
