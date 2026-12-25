import XCTest

/// スクロールする一覧の中の物を、見えて押せる（isHittable）まで送る。試験は一覧を swipeUp・swipeDown で直接送らない。
/// 送り方: 一覧の中ほどから引き、止めてから離す（press → drag → hold）。距離は一覧の高さの 35%。
/// 下へ `maxSwipes` 回、無ければ上へ `maxSwipes` 回まで送る。見つかったら true。
/// 試験の「無い」を確かめる物は、この関数を通さない（先に、残る行か戻った画面を見てから exists を見る）。
@MainActor
@discardableResult
func scrollIntoView(_ element: XCUIElement, in list: XCUIElement, maxSwipes: Int = 8) -> Bool {
    if element.exists && element.isHittable { return true }
    let distance: CGFloat = 0.35
    let middle: CGFloat = 0.5
    let down = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: middle))
    let downTo = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: middle - distance))
    let up = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: middle))
    let upTo = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: middle + distance))
    for _ in 0..<maxSwipes {
        down.press(forDuration: 0.02, thenDragTo: downTo, withVelocity: .default, thenHoldForDuration: 0.1)
        if element.waitForExistence(timeout: 1), element.isHittable { return true }
    }
    for _ in 0..<maxSwipes {
        up.press(forDuration: 0.02, thenDragTo: upTo, withVelocity: .default, thenHoldForDuration: 0.1)
        if element.waitForExistence(timeout: 1), element.isHittable { return true }
    }
    return false
}
