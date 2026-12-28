import SwiftUI

extension View {
    /// 枠つきボタン（.bordered）の題に付ける、押せる大きさの下限。枠を含めた大きさが 44pt になるよう、枠の余白を引いた値を付ける。
    /// 余白は測った値（標準の文字の大きさ・1文字でも同じ）: 縦 14pt（片側 7）・横 24pt（片側 12）。
    /// 題の下限は 縦 44 − 14 = 30、横 44 − 24 = 20。横は小数の誤差で 43.9999 になるので、1pt 足して 21（枠を含めて 45）。
    /// 外側に frame を付けると、枠の外の空きが増えるだけで押せる所は変わらない。
    func borderedTouchLabel() -> some View {
        frame(minWidth: 21, minHeight: 30)
    }
}
