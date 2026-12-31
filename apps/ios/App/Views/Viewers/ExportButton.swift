import SwiftUI
import UIKit
import IkesuFeatures

/// 共有のボタン。押すと、整えた元の名前の写し（viewer.shareURL()）を共有シートに渡す。シートは、ビューアの上（今いちばん前の画面）から出す
struct ExportButton: UIViewRepresentable {
    let viewer: ViewerModel
    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(configuration: .plain())
        button.setImage(UIImage(systemName: "square.and.arrow.up"), for: .normal)
        button.accessibilityIdentifier = "viewer.share"   // UIKit の側に付ける（SwiftUI 側の識別子は帯の中で UIKit の木に届かない）
        button.addAction(UIAction { [weak button] _ in
            guard let button, let url = viewer.shareURL() else { return }
            guard let top = Self.topViewController(from: button) else { return }
            SharePresenter.present(url: url, from: button, on: top)
        }, for: .primaryActionTriggered)
        return button
    }
    func updateUIView(_ view: UIButton, context: Context) {
        // 何もしない。押したときに、そのとき今の写しを作る
    }
    /// 今いちばん前に出ている画面（出している途中のものの上に重ねて出すため）
    @MainActor private static func topViewController(from view: UIView) -> UIViewController? {
        var top = view.window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}
