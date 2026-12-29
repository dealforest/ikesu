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

    /// 知らせを受け始める（画面が出た時に1度）。作っただけでは受けない（SwiftUI が作って捨てる分で、受け口を残さないため）
    func start(center: NotificationCenter = .default, screen: CGRect = UIScreen.main.bounds) {
        stop()
        self.center = center
        let handler: (Notification) -> Void = { [weak self] note in
            let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect) ?? .zero
            self?.onScreen = Self.isShown(frame: frame, in: screen)
        }
        tokens.append(center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main, using: handler))
        tokens.append(center.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main, using: handler))
        tokens.append(center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] _ in
            self?.onScreen = false
        })
    }

    /// 知らせを受けるのをやめる（画面が消えた時）
    func stop() {
        if let center { tokens.forEach { center.removeObserver($0) } }
        tokens = []
        center = nil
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
