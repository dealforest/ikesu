import XCTest

/// 押せる（isHittable）ようになるまで、状態を見て待つ。もう押せれば、すぐ true。期限までに押せなければ false。
/// 向きを変えた後・前へ戻った後は、画面が動いている間だけ押せないので、1度だけ見て決めない（回転の 0.35 秒後に見て、落ちたことがある）
@MainActor
func becomesHittable(_ element: XCUIElement, within seconds: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while true {
        if element.exists && element.isHittable { return true }
        if Date() >= deadline { return false }
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
}
