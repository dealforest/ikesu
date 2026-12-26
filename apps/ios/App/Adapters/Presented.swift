import SwiftUI

/// **SwiftUI のシート・全画面・アラートの isPresented に渡す Binding は、ここで作る**（App の中で isPresented の引数に渡す値は、どれも .presented( で始める。検査が見る）。
/// 標準の部品は、「閉じた」を遅れて（自分のコードで閉じた約 0.5 秒後に）、または余計に（出す場所が替わった時に、前の場所から）書く。そのまま受けると、後から出した別の物を閉じる（攻める役と親が iOS 27.0 の iPhone・iPad で測った）。
/// 形（このとおりに書く）:
///     get: isShown()
///     set: 渡された値が false で、**今も isShown() が true の時だけ** closed()。**true は何もしない**（出すのは、自分のコードだけ）
/// **isShown と closed の中では、モデルの今の値を読む**（@Environment の値や、描いた時の値を捕まえない）。回の番号は持たない（番号と比べる形は、中身が直接入れ替わった時に、払っても閉じなくなった。親が測った。設計 6.1）。
/// 使う所と、それぞれの「今、出しているか」・閉じる処理は、設計 6.1 の表
extension Binding where Value == Bool {
    @MainActor static func presented(_ isShown: @escaping @MainActor () -> Bool, closed: @escaping @MainActor () -> Void) -> Binding<Bool> {
        Binding<Bool>(
            get: { isShown() },
            set: { newValue in
                if !newValue, isShown() { closed() }
            })
    }
}
