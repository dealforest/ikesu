import SwiftUI
import UIKit

/// 画面のキーボードが出ているか。ただ1つの判定（ほかは、ここの値を読むだけ）。
/// キーボードの枠の知らせ（出る・動く・隠れる）を受け、画面と重なる高さで決める。外付けキーボードを使う時に下に出る細い帯は「出ていない」（書いている途中の欄から、フォーカスを外さないため）。
/// iPad の浮いたキーボードは、画面に入っている高さで決める（小さくても 120 を超えれば「出ている」）。
@MainActor @Observable final class KeyboardWatch {
    /// 画面に出ている高さの境（pt）。細い帯（外付けキーボードの候補の帯など）はこれより低い
    static let shownThreshold: CGFloat = 120

    private(set) var onScreen = false
    @ObservationIgnored private var tokens: [NSObjectProtocol] = []
    @ObservationIgnored private var center: NotificationCenter?

    /// 知らせを受け始める（画面が出た時に1度）。作っただけでは受けない（SwiftUI が作って捨てる分で、受け口を残さないため）。
    /// 画面の大きさは、知らせが来るたびに読む（回転の後も、今の向きで判定するため）。試験は `screenBounds` で大きさを決める
    func start(center: NotificationCenter = .default, screenBounds: @escaping @MainActor () -> CGRect = KeyboardWatch.currentScreenBounds) {
        stop()
        self.center = center
        let handler: @Sendable (Notification) -> Void = { [weak self] note in
            // 知らせの中身は、ここで値にして取り出す（知らせそのものは、画面の側へ渡さない）
            let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect) ?? .zero
            let screen = note.object as? UIScreen
            // 別のアプリ（iPad の分割表示など）のキーボードは、この窓の入力ではない。値が無い時は、今までどおり自分の物とみなす
            let local = (note.userInfo?[UIResponder.keyboardIsLocalUserInfoKey] as? Bool) ?? true
            MainActor.assumeIsolated {   // 受け口は .main の列なので、いつも画面の側で動く
                self?.onScreen = local && Self.isShown(frame: frame, in: screen?.bounds ?? screenBounds())
            }
        }
        tokens.append(center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main, using: handler))
        tokens.append(center.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main, using: handler))
        tokens.append(center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onScreen = false }
        })
    }

    /// 今の窓の画面の大きさ（前面の窓のある場面。場面がまだ無ければ .zero = 「出ていない」になる）
    static func currentScreenBounds() -> CGRect {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.screen.bounds ?? .zero
    }

    /// 知らせを受けるのをやめる（画面が消えた時）
    func stop() {
        if let center { tokens.forEach { center.removeObserver($0) } }
        tokens = []
        center = nil
        onScreen = false   // 消えた画面の値を、次に出た時に残さない
    }

    /// 枠が画面（の中）と重なる高さで決める（純粋な関数。試験は、枠と画面の大きさを変えて見る）
    static func isShown(frame: CGRect, in screen: CGRect) -> Bool {
        frame.intersection(screen).height > shownThreshold
    }
}

private struct KeyboardOnScreenKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// 画面のキーボードが出ているか（ScreenView が KeyboardWatch の値を入れる。そのほかの場所では false）
    var keyboardOnScreen: Bool {
        get { self[KeyboardOnScreenKey.self] }
        set { self[KeyboardOnScreenKey.self] = newValue }
    }
}

/// 中身を送る画面（設定・判断待ちの詳細・ikesu のメニューとダイアログ）の、スクロールでキーボードを閉じる決まり。
/// キーボードが出ている間は、送った時にすぐ閉じる（.immediately）。出ていない時は、今までどおり指の動きに合わせて閉じる（.interactively）。
extension View {
    func dismissesKeyboardOnScroll() -> some View {
        modifier(ScrollKeyboardDismissal())
    }
}

struct ScrollKeyboardDismissal: ViewModifier {
    @Environment(\.keyboardOnScreen) private var shown

    func body(content: Content) -> some View {
        content.scrollDismissesKeyboard(Self.mode(shown: shown))
    }

    /// 出ている時は .immediately、出ていない時は .interactively（試験は、この関数の値で見る）
    static func mode(shown: Bool) -> ScrollDismissesKeyboardMode {
        shown ? .immediately : .interactively
    }
}
