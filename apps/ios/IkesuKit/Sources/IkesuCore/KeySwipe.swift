/// Kotlin の KeySwipe と同じ（K/KeySwipe.kt:8-41）。違いは1つ: waitsForRelease のキー（ESC）は、はじいたその場では打たず、泡を見せた後に、上で離した時だけ打つ。VoiceDownKey（音量ボタン用）は移さない
public final class KeySwipe {
    public enum Press: Equatable, Sendable { case main, alternative }
    private let hasAlternative: Bool
    private let threshold: Double
    private let waitsForRelease: Bool
    private var downY = 0.0
    private var done = false   // この1回の指の動きで、もう打つことは無い（重ねて打たない）
    public init(hasAlternative: Bool, threshold: Double, waitsForRelease: Bool = false) {
        self.hasAlternative = hasAlternative
        self.threshold = threshold
        self.waitsForRelease = waitsForRelease
    }
    public private(set) var up = false                     // 指がしきい値より上にある（離すと別のキーが打たれる）
    public func down(y: Double) {
        downY = y
        up = false
        done = false
    }
    public func move(y: Double, bubbleShown: Bool) -> (changed: Bool, press: Press?) {
        if done { return (false, nil) }
        let nowUp = hasAlternative && downY - y > threshold
        let changed = nowUp != up
        up = nowUp
        // 泡を出していないで上へ素早くはじいたら、その場で代わりのキーを1回だけ打つ
        if up && !bubbleShown && !waitsForRelease {
            done = true
            return (changed, .alternative)
        }
        return (changed, nil)
    }
    public func release(bubbleShown: Bool) -> Press? {
        if done { return nil }
        done = true
        if up && bubbleShown { return .alternative }
        if up || bubbleShown { return nil }   // 泡を出して、下で離したら何も打たない。泡を見せないまま上で離した時も（離した時だけ打つキーで、離した知らせで初めて上がったと分かった）、何も打たない
        return .main
    }
    public func cancel() { done = true }
}
