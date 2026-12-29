import SwiftUI
import UIKit
import IkesuCore
import IkesuFeatures
/// 外付けキーボードのキーを、押した・離したの両方の知らせで受ける、ただ1つの部品（設計 6.3。入力欄の側の Ctrl+Tab は、ここを通らない = 設計 6.3 の、Ctrl+Tab の項）。
/// **使う人から見た決まり: どの欄でも、書き始めたら端末から外れる。端末へ戻るのは、端末を押すか、キーボードを閉じた時だけ**（ダイアログ・絞り込みの欄に書いた後も同じ。欄に書いていなければ = 欄の無いメニューなど、閉じればそのまま端末に打てる）。
/// - **状態は1つ:「利用者が端末を選んでいる」= input.terminalChosen**（この部品は持たない。場面が作り直されて、この部品が新しくなっても、値は残る。初めは true）。変えるのは2つだけ:
///   (a) **どの欄でも、編集が始まった**（UITextField・UITextView の、始まりの知らせ2つ。viewDidLoad で受け始める。設定・ダイアログ・絞り込み・狭い幅のコメントも同じ。場合分けをしない）→ input.fieldEditingBegan()。
///   (b) takeKeys() → input.terminalChosenByUser()。
///   終わりの知らせは受けない（欄が消えた・無効になった・シートが勝手に閉じた・裏へ回って戻った、のどれでも、端末は取らない）。
/// - **式は1つ: 「shouldCaptureHardwareKeys（最後の update の値）かつ input.terminalChosen」**。canBecomeFirstResponder・見直し・pressesBegan で PC へ送るか、の3つが、同じこの式を見る。
///   **送るかどうかは、その場で変わる**（update・始まりの知らせ・takeKeys の直後の pressesBegan から、新しい値で決まる。止まる方も、戻る方も）。**次の回にするのは、第一応答者を取る・やめる、だけ**。
/// - **見直し**（式が true なら becomeFirstResponder()。false で、第一応答者ならやめる）**を頼むのは、update で shouldCaptureHardwareKeys の値が変わった時と、viewDidAppear だけ。次の回で1回だけ行う**（もう頼んであれば重ねない。
///   シートが閉じる間は、一瞬どこにもフォーカスが無い。その場で取ると、閉じる途中で欄が取り直せない）。
/// - **式が true から false に変わった時**（update・始まりの知らせ）は、input.hardwareKeysStopped() を呼ぶ（押し続けを止める）。
/// - pressesBegan: 式が false なら super へ渡す（第一応答者でなくても、iOS がこの部品を呼ぶことがある）。true なら、キーごとに input.hardwareKey(usage: key.keyCode の生の値, characters: key.characters,
///   charactersIgnoringModifiers: key.charactersIgnoringModifiers, mods: 修飾の4つを KeyMods に写した物)。false が返ったキーは super へ渡す（飲み込まない）。**文字の決まりは、ここに書かない**（HardwareKeyMap）。
///   pressesEnded・pressesCancelled: キーごとに input.hardwareKeyReleased(usage:)（式は見ない）。その後、super へ渡す。
/// - ScreenView は、HardwareKeyHost を body に条件なしで1つ置く（if・switch の中に置かない。.id を付けない）
final class HardwareKeyController: UIViewController {
    var input: InputLineModel?
    /// 最後の update で渡された、画面が操作できるか・何かが出ているか
    private var screenOperable = false
    private var presenting = false
    /// 見直しを頼んでいるか（頼んであれば、重ねない）
    private var reviewPending = false

    /// shouldCaptureHardwareKeys（最後の update の値）
    private var capture: Bool { KeyFocusPolicy.shouldCaptureHardwareKeys(screenOperable: screenOperable, presenting: presenting) }
    /// 式: capture かつ、利用者が端末を選んでいる
    private var sendsToTerminal: Bool {
        KeyGate.sends(screenOperable: screenOperable, stops: presenting, terminalChosen: input?.terminalChosen ?? false)
    }

    override var canBecomeFirstResponder: Bool { sendsToTerminal }

    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(self, selector: #selector(textEditingBegan(_:)),
                                               name: UITextField.textDidBeginEditingNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(textEditingBegan(_:)),
                                               name: UITextView.textDidBeginEditingNotification, object: nil)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        scheduleReview()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func update(screenOperable: Bool, presenting: Bool) {
        let before = sendsToTerminal
        let captureBefore = capture
        self.screenOperable = screenOperable
        self.presenting = presenting
        if before && !sendsToTerminal { input?.hardwareKeysStopped() }
        if captureBefore != capture { scheduleReview() }
    }

    /// **利用者が端末を選んだ**。**何もしない道は無い**: input.terminalChosenByUser() を呼び、shouldCaptureHardwareKeys が true なら、**すぐ** becomeFirstResponder()（ほかの欄が編集中でも取る。その欄は編集をやめる）。
    /// false なら（切れている・鍵がかかっている・何か出ている）、**窓の編集を終わらせる**（view.window?.endEditing(true)。欄にカーソルを残さない = つながった瞬間に、書いている途中の欄からキーを取ることが無い）。
    /// **呼ぶ道は1つ**: ScreenView の中の1つの関数（HardwareKeyBox.controller?.takeKeys()）。それを呼ぶのは3つ: 端末を短く押した（touch.onTerminalTapped。操作できない間も呼ぶ。**端末の入力欄が編集中なら呼ばない**）、
    /// 「キーボードを閉じる」を押した（入力欄のフォーカスを外した後）。**メニュー・ダイアログ・設定・コメント・パネルを閉じた時は呼ばない**。
    /// 端末のなぞり・ピンチが始まった（入力欄のキーボードが画面に出ている時だけ。閉じる操作と同じ道で、閉じてから呼ぶ。TerminalInteractionModel.gestureScrollBegan）。
    /// **SwiftUI が状態を書き換えている途中から呼ばない**（Binding の set、シートが閉じた知らせ = Binding.presented の closed、onChange の中など。**落ちる**: 欄に書いている途中でシートを払うと、endEditing がその場で画面を並べ直し、
    /// SwiftUI が書き換え途中の同じ状態をもう一度触って、Swift の実行時の検査（同時に触ることの禁止）がアプリを止める。両方の機種で測った。次の回に回す形も使わない = 前の欄へ戻ったカーソルを外してしまう）
    func takeKeys() {
        input?.terminalChosenByUser()
        if capture {
            becomeFirstResponder()
        } else {
            view.window?.endEditing(true)
        }
    }

    @objc func textEditingBegan(_ note: Notification) {
        let before = sendsToTerminal
        input?.fieldEditingBegan()
        if before && !sendsToTerminal { input?.hardwareKeysStopped() }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard sendsToTerminal, let input else {
            super.pressesBegan(presses, with: event)
            return
        }
        var unhandled = Set<UIPress>()
        for press in presses {
            guard let key = press.key else {
                unhandled.insert(press)
                continue
            }
            let handled = input.hardwareKey(usage: key.keyCode.rawValue,
                                            characters: key.characters,
                                            charactersIgnoringModifiers: key.charactersIgnoringModifiers,
                                            mods: Self.mods(of: key))
            if !handled { unhandled.insert(press) }
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        releaseKeys(presses)
        super.pressesEnded(presses, with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        releaseKeys(presses)
        super.pressesCancelled(presses, with: event)
    }

    // MARK: 内部

    private func releaseKeys(_ presses: Set<UIPress>) {
        for press in presses {
            guard let key = press.key else { continue }
            input?.hardwareKeyReleased(usage: key.keyCode.rawValue)
        }
    }

    /// 見直しを1回だけ頼む（もう頼んであれば重ねない）。次の回に、式を見て取る・やめる
    private func scheduleReview() {
        guard !reviewPending else { return }
        reviewPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.reviewPending = false
            self.review()
        }
    }

    private func review() {
        guard isViewLoaded, view.window != nil else { return }
        if sendsToTerminal {
            if !isFirstResponder { becomeFirstResponder() }
        } else if isFirstResponder {
            resignFirstResponder()
        }
    }

    /// UIKey の修飾キーを、KeyMods に写す（4つだけ。ほかは無視）
    private static func mods(of key: UIKey) -> KeyMods {
        var mods: KeyMods = []
        let flags = key.modifierFlags
        if flags.contains(.control) { mods.insert(.ctrl) }
        if flags.contains(.alternate) { mods.insert(.alt) }
        if flags.contains(.command) { mods.insert(.meta) }
        if flags.contains(.shift) { mods.insert(.shift) }
        return mods
    }
}
/// ScreenView が、作られた HardwareKeyController に届くための入れ物（ScreenView の @State に1つ）
@MainActor final class HardwareKeyBox {
    weak var controller: HardwareKeyController?
    init() {}
}
/// HardwareKeyController を SwiftUI に置く。make で作って box.controller に入れ、input を渡す。update で controller.update(screenOperable:presenting:) を呼ぶだけ
struct HardwareKeyHost: UIViewControllerRepresentable {
    let box: HardwareKeyBox
    let input: InputLineModel
    let screenOperable: Bool
    let presenting: Bool
    func makeUIViewController(context: Context) -> HardwareKeyController {
        let controller = HardwareKeyController()
        controller.input = input
        box.controller = controller
        return controller
    }
    func updateUIViewController(_ controller: HardwareKeyController, context: Context) {
        controller.update(screenOperable: screenOperable, presenting: presenting)
    }
}
