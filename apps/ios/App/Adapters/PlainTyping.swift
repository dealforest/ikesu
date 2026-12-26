import UIKit

/// **打った文字を、iOS に書き換えさせない**（設計 6.3）。SwiftUI の TextField は、何も指定しないと、-- を — に、" と ' を曲がった引用符に替える。
/// .autocorrectionDisabled() と .textInputAutocapitalization(.never)（RootView に1回付ける）では止まらないので、欄が編集を始めた知らせで、その欄の設定を替える。
/// start(): UITextField.textDidBeginEditingNotification と UITextView.textDidBeginEditingNotification を受け始める（2回目からは何もしない）。
/// 受けたら: 知らせの object（UITextField か UITextView）の smartQuotesType・smartDashesType・smartInsertDeleteType のどれかが .no でなければ、3つとも .no にして reloadInputViews()。3つとも .no なら何もしない。
/// **UITextField.appearance() で入れる形は使わない**（アプリが落ちる。親が iOS 27.0 で測った）
@MainActor final class PlainTyping: NSObject {
    static let shared = PlainTyping()
    private var started = false
    private var tasks: [Task<Void, Never>] = []

    func start() {
        guard !started else { return }
        started = true
        for name in [UITextField.textDidBeginEditingNotification, UITextView.textDidBeginEditingNotification] {
            // 知らせは MainActor の Task で受ける（起動のあいだ生き続ける。止めない）
            let task = Task { @MainActor in
                for await note in NotificationCenter.default.notifications(named: name) {
                    PlainTyping.handle(note.object)
                }
            }
            tasks.append(task)
        }
    }

    private static func handle(_ object: Any?) {
        if let field = object as? UITextField {
            plain(field)
        } else if let view = object as? UITextView {
            plain(view)
        }
    }

    private static func plain(_ field: UITextField) {
        guard field.smartQuotesType != .no || field.smartDashesType != .no || field.smartInsertDeleteType != .no else { return }
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.smartInsertDeleteType = .no
        field.reloadInputViews()
    }

    private static func plain(_ view: UITextView) {
        guard view.smartQuotesType != .no || view.smartDashesType != .no || view.smartInsertDeleteType != .no else { return }
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.reloadInputViews()
    }
}
