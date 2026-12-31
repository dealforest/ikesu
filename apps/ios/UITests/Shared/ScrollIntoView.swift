import XCTest

/// スクロールする一覧の中の物を、見えて押せるまで送る。試験は一覧を swipeUp・swipeDown で直接送らない。
/// 「押せる」は、isHittable に加えて、真ん中が画面の下の端（ホームへ戻る操作の帯）より上にあること。isHittable は端に数ポイント見えただけで true になり、
/// その時のタップは帯に落ちて、何も起きない（測って確かめた: 高さ 874 の画面で、貼り付けの欄を y = 871.7 で3回押しても、キーボードが付かなかった）。
/// 送り方: 一覧の中ほどから引き、止めてから離す（press → drag → hold）。距離は一覧の高さの 35%。
/// 下へ `maxSwipes` 回、無ければ上へ `maxSwipes` 回まで送る。見つかったら true。上にあると分かっている物は `upFirst` で上から探す。
/// 下に固定したバーがある画面では、そのバーを `above` に渡す。バーの下にもぐった物も isHittable は true で、押すとバーのボタンに当たる
/// （測って確かめた: 選択肢 y = 784〜828 がバー y = 756〜840 の下にあっても true。押すと「あとで」が効いて、一覧へ戻った）。
/// 試験の「無い」を確かめる物は、この関数を通さない（先に、残る行か戻った画面を見てから exists を見る）。
@MainActor
@discardableResult
func scrollIntoView(_ element: XCUIElement, in list: XCUIElement, maxSwipes: Int = 8, upFirst: Bool = false, above cover: XCUIElement? = nil) -> Bool {
    let homeStrip: CGFloat = 34
    // 上の帯（ナビゲーションバー）の下にもぐった物は、isHittable が真でも、押すと帯に当たる（S18 で、部品の枠を測って確かめた）
    let bar = list.navigationBars.firstMatch
    func belowBar() -> Bool { !bar.exists || element.frame.minY >= bar.frame.maxY }
    // 真ん中が、バーの上の端より 22pt（押せる大きさの下限 44pt の半分）以上、上にあること
    func aboveCover() -> Bool {
        guard let cover, cover.exists else { return true }
        return element.frame.midY + 22 <= cover.frame.minY
    }
    func reachable() -> Bool { element.exists && element.isHittable && element.frame.midY < list.frame.maxY - homeStrip && belowBar() && aboveCover() }
    if reachable() { return true }
    let distance: CGFloat = 0.35
    let middle: CGFloat = 0.5
    let down = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: middle))
    let downTo = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: middle - distance))
    let up = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: middle))
    let upTo = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: middle + distance))
    for (from, to) in upFirst ? [(up, upTo), (down, downTo)] : [(down, downTo), (up, upTo)] {
        for _ in 0..<maxSwipes {
            from.press(forDuration: 0.02, thenDragTo: to, withVelocity: .default, thenHoldForDuration: 0.1)
            if element.exists || element.waitForExistence(timeout: 1), reachable() { return true }
        }
    }
    return false
}
