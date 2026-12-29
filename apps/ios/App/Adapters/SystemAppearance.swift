import SwiftUI
import UIKit
import IkesuFeatures

extension SystemAppearance {
    /// 場面（UIWindowScene）の見え方。窓の上書き（preferredColorScheme）は場面には効かない
    static func of(_ scene: UIWindowScene?) -> SystemAppearance {
        scene?.traitCollection.userInterfaceStyle == .dark ? .dark : .light
    }
}

/// OS の見え方を読んで渡す。窓の見え方が変わった時も、場面を読み直す（窓の上書きを読まない）
struct SystemAppearanceProbe: UIViewRepresentable {
    let onChange: (SystemAppearance) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onChange = onChange
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.onChange = onChange
    }

    final class ProbeView: UIView {
        var onChange: ((SystemAppearance) -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: ProbeView, _: UITraitCollection) in
                view.report()
            }
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        func report() {
            onChange?(SystemAppearance.of(window?.windowScene))
        }
    }
}

/// 試験が読むための印（窓の中の配色）。画面には出ない
struct SchemeMark: View {
    let id: String
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        TestMark(id: id, text: colorScheme == .dark ? "dark" : "light")
    }
}

extension View {
    /// シート・全画面の中身の根元に付ける。配色は OS の見え方に従う（PC の画面と同じ窓が暗くても）
    func followsSystemAppearance(_ app: AppModel) -> some View {
        background(SchemeMark(id: "mark.follows.scheme"))
            .preferredColorScheme(app.ui.systemAppearance == .dark ? .dark : .light)
    }
}
