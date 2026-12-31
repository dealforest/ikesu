import SwiftUI

/// 目次の行。左から詰め、入らなければ次の行へ折り返す（行と列の間は spacing）。
/// 1つも並ばない幅（文字が大きい時）では、1つずつ縦に並ぶ。読み上げの順は、置いた順（左から、上から）と同じ。
struct OutlineFlowLayout: Layout {
    var spacing: CGFloat = 8

    /// 幅が無い（無限・NaN）提案は「決まっていない」として扱う。返す幅は、提案の幅と、実際に要る幅の大きい方（子より狭く報告しない）
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? max(0, $0) : nil }
        let placed = arrange(subviews, width: width)
        return CGSize(width: max(width ?? 0, placed.width), height: placed.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let placed = arrange(subviews, width: bounds.width)   // 置く時は必ず幅が決まっている
        for index in subviews.indices {
            let origin = placed.origins[index]
            subviews[index].place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                                  anchor: .topLeading,
                                  proposal: ProposedViewSize(placed.sizes[index]))
        }
    }

    /// 置く位置と大きさ。幅に入る分は、そのまま同じ行へ。入らない分は次の行へ（その行の高さは、一番高い物）
    /// width が nil の時は、折り返さずに横へ全部並べる（子の大きさも、幅を決めずに測る）
    private func arrange(_ subviews: Subviews, width: CGFloat?) -> (origins: [CGPoint], sizes: [CGSize], width: CGFloat, height: CGFloat) {
        var origins: [CGPoint] = []
        var sizes: [CGSize] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var used: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(width.map { ProposedViewSize(width: $0, height: nil) } ?? .unspecified)
            if let width, x > 0, x + size.width > width {
                y += rowHeight + spacing
                x = 0
                rowHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            sizes.append(size)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            used = max(used, x - spacing)
        }
        return (origins, sizes, used, y + rowHeight)
    }
}
