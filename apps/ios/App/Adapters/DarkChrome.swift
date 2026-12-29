import SwiftUI
import UIKit

/// 窓の根の画面だけを暗くする。overrideUserInterfaceStyle は、その画面と子に効き、窓の上に出るシートには効かないので、シートは窓の見え方（OS）に従う。OS の値は読まない
struct DarkChrome: UIViewRepresentable {
    func makeUIView(context: Context) -> ChromeView { ChromeView() }
    func updateUIView(_ view: ChromeView, context: Context) {}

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
