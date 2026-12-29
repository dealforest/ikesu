import UIKit

/// 今の場面の窓に、何かが出ているか（出ている間・閉じかけの間のシート・全画面・共有・選ぶ画面・確認の箱を、iOS が答える）。覆いの窓と、隠れている窓は数えない
@MainActor enum FrontSurface {
    static func presenting(besides cover: UIWindow?) -> Bool {
        guard let scene = cover?.windowScene else { return false }
        return scene.windows.contains { $0 !== cover && !$0.isHidden && $0.rootViewController?.presentedViewController != nil }   // 隠れた窓に残った画面は、見えていないので数えない
    }
}
