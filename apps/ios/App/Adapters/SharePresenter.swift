import UIKit

/// 共有（UIActivityViewController）。iPad では出どころの部品が要るので、必ず source を渡す（popoverPresentationController の sourceView・sourceRect）。
/// 閉じた知らせ（completionWithItemsHandler）は受けない。写しを消すのは ViewerModel（次に共有する時・ビューアを閉じる時）
@MainActor enum SharePresenter {
    static func present(url: URL, from source: UIView, on vc: UIViewController) {
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = activity.popoverPresentationController {
            popover.sourceView = source
            popover.sourceRect = source.bounds
        }
        vc.present(activity, animated: true)
    }
}
