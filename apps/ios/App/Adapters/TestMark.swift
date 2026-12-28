import SwiftUI
import UIKit

/// **AppTests が「この部品が画面に出ているか」を見るための目印**（空の UIView に accessibilityIdentifier を付けただけ。**UI テストからは「画面にある」（exists）で見る。isHittable では見ない**: シートが前にあると false。測って確かめた: 大きさは付けた入れ物と同じで、シートが前にあっても見つかり、付く・消えるを待てる。触れない = isUserInteractionEnabled が false。読み上げに出ない = isAccessibilityElement は false のまま。大きさ・見た目を変えない）。
/// 使い方: 見たい部品に .background(TestMark(id: "mark.…")) を付ける。**名前は mark. で始める**（UI テストの識別子 = SwiftUI の .accessibilityIdentifier とは別。そちらは、読み上げが動いていない時はアプリの中に木が作られないので、AppTests からは見つからない。 iOS 27.0 の iPhone・iPad のシミュレータで測った）。
/// **付けるのは、試験が見る所だけ**（**mark.screen.accepts** = ScreenView に、app.screen.acceptsUserInput が true の間だけ付ける。**これだけは UI テスト（E2E）が見る**: ikesu のメニュー・ダイアログの後、次の入力へ進む前に待つ。ほかは AppTests が見る: mark.root.content = RootView の中身の入れ物、mark.decisions.answer = 詳細の「回答する」、mark.viewer.message = ViewerHost の、開けなかった理由の文と閉じるボタンの入れ物、mark.native.<shownID> = NativeSheet の題の入れ物、mark.screen.menu・mark.screen.machine・mark.screen.space・mark.screen.bell = PC の画面の上の帯の4つ、mark.settings.deviceLine = 設定の鍵の1行（出ている時だけ））。動きを変える口ではない（差し込み口ではない。配布するビルドにも入る）
/// **識別子の付け方（決まりは、ここ1か所）**:
/// (1) **識別子と目印の両方を付ける物は、識別子が先、目印が後**（.accessibilityIdentifier(…) の後ろに .background(TestMark(…))）。逆だと、識別子が目印にも付いて2個になり、UI テストから押せないと見える。
/// (2) **識別子は、押す物・読む物にじかに付ける**（行や帯の入れ物に付けない）。
/// (3) **入れ物に識別子を付けるなら、先に .accessibilityElement(children: .contain) が要る**（無いと、中の識別子と目印が、UI テストから1つも見つからない）。**そう付けるのは root.content の1か所だけ**（RootView の中身の入れ物）。
struct TestMark: UIViewRepresentable {
    let id: String
    /// 目印が指す文字（途中の文字の表示の文）。試験が、表示の文が替わったかを、読めるように持つ（画面には出ない）
    var text: String?
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.accessibilityIdentifier = id
        view.accessibilityLabel = text
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {
        view.accessibilityIdentifier = id   // 行の並びが変わると、同じ入れ物に別の id が来る（添字で付ける目印）
        view.accessibilityLabel = text
    }
}
