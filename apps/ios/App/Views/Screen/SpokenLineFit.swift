import SwiftUI
import UIKit

/// 声で足した文字の全文を、欄に入り切るかを決める（値だけで決まる。試験は表で見る）。
/// 欄の文字は body（欄が描く大きさ）。欄の幅から、欄の中の余白（左右）を引いて比べる
enum SpokenLineFit {
    /// 欄の中の余白（左右の合計）。実測は左右合わせて14（標準・accessibility1 とも）。文が切れているのに重ねが出ない事が無いよう、2 の余裕を足す（カーソルの幅もある）
    static let fieldInset: CGFloat = 16

    /// text が1行で欄の中に全部入るか。文字の幅は、今の文字の大きさ（category）で測る
    static func fits(_ text: String, fieldWidth: CGFloat, category: UIContentSizeCategory) -> Bool {
        let font = UIFont.preferredFont(forTextStyle: .body,
                                        compatibleWith: UITraitCollection(preferredContentSizeCategory: category))
        let width = (text as NSString).size(withAttributes: [.font: font]).width
        return width <= max(0, fieldWidth - fieldInset)
    }

    /// SwiftUI の文字の大きさを、UIKit の段階へ（欄の文字と同じ段階で測るため）
    static func category(_ size: DynamicTypeSize) -> UIContentSizeCategory {
        switch size {
        case .xSmall: .extraSmall
        case .small: .small
        case .medium: .medium
        case .large: .large
        case .xLarge: .extraLarge
        case .xxLarge: .extraExtraLarge
        case .xxxLarge: .extraExtraExtraLarge
        case .accessibility1: .accessibilityMedium
        case .accessibility2: .accessibilityLarge
        case .accessibility3: .accessibilityExtraLarge
        case .accessibility4: .accessibilityExtraExtraLarge
        case .accessibility5: .accessibilityExtraExtraExtraLarge
        @unknown default: .large
        }
    }
}
