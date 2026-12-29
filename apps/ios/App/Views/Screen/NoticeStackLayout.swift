import SwiftUI

/// 端末の下の端の重ね。子は上の行たち（途中の文字・送っている間の文）と、知らせ（取得中を含む）。知らせが何も出ていない時は、子は上の行たちだけ。
/// 測って戻すのをやめ、1回の置き方の中で決める。知らせは下端の中央に、いま出せる高さ（端末の高さまで）で置く。
/// 上の行たちは、その隙間の分だけ上に下端をそろえ、上限の残りを渡す。上限は普段は端末の半分、知らせだけで半分を超える時は端末の上端まで。
struct NoticeStackLayout: Layout {
    /// 上の行たちと知らせの間の隙間（知らせが出ている時だけ）
    static let gap: CGFloat = 6
    /// 知らせの縁（端末の縁から）
    static let inset: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: Self.finite(proposal.width), height: Self.finite(proposal.height))
    }

    /// 提案の寸法: 無い・無限・負は 0 にする（無限を返すと、端末の枠の外へ広がる）
    static func finite(_ value: CGFloat?) -> CGFloat {
        guard let value, value.isFinite else { return 0 }
        return max(0, value)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let lower = subviews.first else { return }
        let height = bounds.height
        let width = bounds.width
        let contentWidth = max(0, width - 2 * Self.inset)
        // 知らせの高さ（縁を含む）。何も出ていない時は 0
        var noticeTotal: CGFloat = 0
        // 知らせの上下の縁。普段は 8。端末が低くて入らない時は、入る分だけ（0 まで）縮める
        var vInset = Self.inset
        let notice: LayoutSubview? = subviews.count == 2 ? subviews[1] : nil
        if let notice {
            let ideal = notice.sizeThatFits(ProposedViewSize(width: contentWidth, height: nil)).height
            // いちばん小さい形（知らせは1行）が入るかで縁を決める。全文で決めると、長い知らせの時に縁が 0 になり、下の段にくっつく
            let least = notice.sizeThatFits(ProposedViewSize(width: contentWidth, height: 0)).height
            if ideal > 0 {
                vInset = max(0, min(Self.inset, (height - least) / 2))
                noticeTotal = min(ideal + 2 * vInset, height)
            }
        }
        let cap = noticeTotal > height / 2 ? height : height / 2
        let gap = noticeTotal > 0 ? Self.gap : 0
        if let notice, noticeTotal > 0 {
            notice.place(at: CGPoint(x: bounds.midX, y: bounds.maxY - vInset),
                         anchor: .bottom,
                         proposal: ProposedViewSize(width: contentWidth, height: max(0, noticeTotal - 2 * vInset)))
        }
        let lowerHeight = max(0, cap - noticeTotal - gap)
        let lowerBottom = bounds.maxY - noticeTotal - gap
        lower.place(at: CGPoint(x: bounds.minX, y: lowerBottom - lowerHeight),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: width, height: lowerHeight))
    }
}
