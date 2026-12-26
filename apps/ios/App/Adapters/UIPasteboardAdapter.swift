import UIKit
import IkesuFeatures

/// クリップボード（UIPasteboard.general の文字だけ。判断を入れない）
@MainActor struct UIPasteboardAdapter: PasteboardAccessing {
    var string: String? { UIPasteboard.general.string }
    func setString(_ s: String) { UIPasteboard.general.string = s }
}
