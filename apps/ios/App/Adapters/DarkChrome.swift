import SwiftUI
import UIKit

/// 窓の根の画面を暗くする。overrideUserInterfaceStyle は、その画面と子に効き、窓の上に出るシートには効かない（PC の画面から出すシートは DarkSheet を付ける。判断待ちのパネルのシートとビューアは、OS に従う）。OS の値は読まない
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

/// PC の画面から出すシート（PC の一覧・設定・メニュー・📎 など）を、端末の明るい設定でも暗くする（2026-12-30 の決定。PC の画面はいつも黒いので、白いシートだと別のアプリに見える）。
/// preferredColorScheme は、付けたシートにだけ効く（下の画面と窓には効かない。試験で見る）
struct DarkSheet: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(SchemeMark(id: "mark.sheet.scheme"))
            .preferredColorScheme(.dark)
    }
}

/// OS の明暗に従うシート・全画面の重ね（判断待ちのパネル・ビューア）の中身に付ける。
/// 暗いシート（DarkSheet）が閉じきる前に次を出すと、SwiftUI は入れ物の画面を使い回し、暗い指定を残す（iOS 27.0 で測った。明るい設定でも、次の中身が暗いまま）。中身が付いた時に、その指定を外す
struct FollowsOSScheme: UIViewRepresentable {
    func makeUIView(context: Context) -> ResetView { ResetView() }
    func updateUIView(_ view: ResetView, context: Context) { view.reset() }

    final class ResetView: UIView {
        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
            accessibilityElementsHidden = true
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            reset()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            reset()
        }

        /// この中身の入れ物（重ねて出された画面）の指定だけを外す。窓の根の画面（横に並ぶパネル）には触らない
        func reset() {
            guard window != nil else { return }
            var next: UIResponder? = self
            while let current = next, !(current is UIViewController) { next = current.next }
            guard var holder = next as? UIViewController else { return }
            while let parent = holder.parent { holder = parent }
            guard holder.presentingViewController != nil, holder.overrideUserInterfaceStyle != .unspecified else { return }
            holder.overrideUserInterfaceStyle = .unspecified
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
