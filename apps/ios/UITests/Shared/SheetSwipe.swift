import XCTest

/// シートを下へ払う。UI テストで「シートを払う・下げる」は、この関数だけを通す（試験に swipeDown を直接書かない）。
/// 速い払い方（velocity .fast）を使う。ふつうの速さの swipeDown や、欄・題をつかむ形は、閉じるシートも閉じない。
/// `gone` を渡すと、その要素が消えるまで最大3回まで払う（状態を見て待つ。決まった時間は待たない）。
/// 返り値は、`gone` が消えたか（`gone` が nil のときは常に true）。
@MainActor
@discardableResult
func swipeSheetDown(in app: XCUIApplication, until gone: XCUIElement? = nil) -> Bool {
    guard let gone else {
        app.swipeDown(velocity: .fast)
        return true
    }
    for _ in 0..<3 {
        app.swipeDown(velocity: .fast)
        if gone.waitForNonExistence(timeout: 2) {
            return true
        }
    }
    return false
}
