import SwiftUI

/// 端末の下の端の重ね。子は2つ: 1つ目は上の行たち（途中の文字・送っている間の文）、2つ目は知らせ（取得中を含む）。
/// 測って戻すのをやめ、1回の置き方の中で決める。知らせは下端に、いま出せる高さ（端末の高さまで）で置く。
/// 上の行たちは、その隙間の分だけ上に下端をそろえ、上限の残りを渡す。上限は普段は端末の半分、知らせだけで半分を超える時は端末の上端まで。
struct NoticeStackLayout: Layout {
    /// 上の行たちと知らせの間の隙間（知らせが出ている時だけ）
    static let gap: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 0, height: proposal.height ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let height = bounds.height
        let width = bounds.width
        // 知らせは、高さを聞かずに出したい高さ。端末の高さまでしか使わない
        let ideal = subviews[1].sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        let noticeHeight = max(0, min(ideal, height))
        let cap = noticeHeight > height / 2 ? height : height / 2
        let gap = noticeHeight > 0 ? Self.gap : 0
        subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.maxY - noticeHeight),
                          anchor: .topLeading,
                          proposal: ProposedViewSize(width: width, height: noticeHeight))
        let lowerHeight = max(0, cap - noticeHeight - gap)
        let lowerBottom = bounds.maxY - noticeHeight - gap
        subviews[0].place(at: CGPoint(x: bounds.minX, y: lowerBottom - lowerHeight),
                          anchor: .topLeading,
                          proposal: ProposedViewSize(width: width, height: lowerHeight))
    }
}
