/// Kotlin の KeySwipe と同じ（K/KeySwipe.kt:8-41）。VoiceDownKey（音量ボタン用）は移さない
public final class KeySwipe {
    public enum Press: Equatable, Sendable { case main, alternative }
    private let hasAlternative: Bool
    private let threshold: Double
    private var downY = 0.0
    private var done = false   // この1回の指の動きで、もう打つことは無い（重ねて打たない）
    public init(hasAlternative: Bool, threshold: Double) {
        self.hasAlternative = hasAlternative
        self.threshold = threshold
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
        if up && !bubbleShown {
            done = true
            return (changed, .alternative)
        }
        return (changed, nil)
    }
    public func release(bubbleShown: Bool) -> Press? {
        if done { return nil }
        done = true
        if bubbleShown && up { return .alternative }
        if bubbleShown { return nil }   // 泡を出して、下で離したら何も打たない
        return .main
    }
    public func cancel() { done = true }
}
