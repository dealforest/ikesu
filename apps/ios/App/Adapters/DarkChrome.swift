import SwiftUI
import UIKit

/// 窓の根の画面だけを暗くする。overrideUserInterfaceStyle は、その画面と子に効き、窓の上に出るシートには効かないので、シートは窓の見え方（OS）に従う。OS の値は読まない
struct DarkChrome: UIViewRepresentable {
    func makeUIView(context: Context) -> ChromeView { ChromeView() }
    func updateUIView(_ view: ChromeView, context: Context) { view.applyDark() }

    final class ChromeView: UIView {
        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
            accessibilityElementsHidden = true
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            applyDark()
        }

        /// 付いた時には、根の画面がまだ無いことがある（窓の根を後から入れる）。配置のたびに、同じ値を入れ直す
        override func layoutSubviews() {
            super.layoutSubviews()
            applyDark()
        }

        /// 根の画面を暗くする。付けた時と、画面を作り直した時（updateUIView）に、同じ1行を呼ぶ
        func applyDark() {
            window?.rootViewController?.overrideUserInterfaceStyle = .dark
        }
    }
}

/// 試験が読むための印（画面の中の配色）。画面には出ない
struct SchemeMark: View {
    let id: String
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        TestMark(id: id, text: colorScheme == .dark ? "dark" : "light")
    }
}
