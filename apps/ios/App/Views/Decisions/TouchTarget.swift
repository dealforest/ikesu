import SwiftUI

extension View {
    /// 枠つきボタン（.bordered）の題に付ける、押せる大きさの下限（ラベルの側で、枠を含めて 44pt 以上になる）。
    /// 外側の frame では、枠の外の空きが増えるだけで、指が当たる所は変わらない。ラベルに付ければ、枠は題の外に足される。
    func borderedTouchLabel() -> some View {
        frame(minWidth: 44, minHeight: 44)
    }
}
