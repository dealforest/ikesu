import Foundation

/// 長い質問の目次（U11）。見出しの下に並べ、押すとそこへ飛ぶ（飛ぶだけ。折りたたまない・省かない・順を変えない）。
/// 数える物と飛ぶ先は、`DecisionPresentation.parts` の並びから決める。画面は、返された並びを出すだけ。
public enum DecisionOutline {
    public enum Kind: Equatable, Sendable { case warning, command, media, options, comment }
    /// 飛ぶ先。`.part` は parts の添字、`.options` は選択肢の先頭、`.comment` はコメントの欄の見出し
    public enum Target: Equatable, Sendable { case part(Int), options, comment }
    public struct Entry: Equatable, Sendable {
        public let kind: Kind
        public let count: Int?   // 選択肢・コメントは数を出さない（nil）
        public let target: Target
        public init(kind: Kind, count: Int?, target: Target) {
            self.kind = kind
            self.count = count
            self.target = target
        }
    }

    /// 目次を出す条件: 鍵でない・出す項目が3種類以上・部品が8つ以上。満たさなければ空。
    /// 項目（順）: 注意（警告・警告の権限・危険なコマンドの数）→ コマンド（承認の単位・単独のコマンドの数）→ 資料（0件なら出さない）→ 選択肢 → コメント
    public static func entries(parts: [DecisionPart], mediaCount: Int, optionCount: Int, allowText: Bool, locked: Bool) -> [Entry] {
        guard !locked, parts.count >= 8 else { return [] }
        var out: [Entry] = []

        // 注意: .warning・.permission(label: "警告")・赤い .unit
        let warningIndexes = parts.indices.filter { i in
            switch parts[i] {
            case .warning: return true
            case .permission(let label, _): return label == "警告"
            case .unit(let u): return u.flagged
            default: return false
            }
        }
        if let first = warningIndexes.first {
            out.append(Entry(kind: .warning, count: warningIndexes.count, target: .part(first)))
        }

        // コマンド: .unit（赤も含む）と、単独の .permission(label: "コマンド")
        let commandIndexes = parts.indices.filter { i in
            switch parts[i] {
            case .unit: return true
            case .permission(let label, _): return label == "コマンド"
            default: return false
            }
        }
        if let first = commandIndexes.first {
            let heading = parts.firstIndex { if case .unitsHeading = $0 { return true } else { return false } }
            out.append(Entry(kind: .command, count: commandIndexes.count, target: .part(heading ?? first)))
        }

        if mediaCount > 0, let media = parts.firstIndex(where: { if case .media = $0 { return true } else { return false } }) {
            out.append(Entry(kind: .media, count: mediaCount, target: .part(media)))
        }
        if optionCount > 0 {
            out.append(Entry(kind: .options, count: nil, target: .options))
        }
        if allowText {
            out.append(Entry(kind: .comment, count: nil, target: .comment))
        }

        return out.count >= 3 ? out : []
    }
}
