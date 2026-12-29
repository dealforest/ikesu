/// 判断待ちの詳細の、回答のバーの決まり
public enum AnswerBar {
    /// これ以上の高さ（pt）が見えている時に、固定する
    public static let pinHeight: Double = 400
    /// 回答のバーを下に固定するか。文字がアクセシビリティの大きさなら、固定しない
    public static func pinned(visibleHeight: Double, accessibilitySize: Bool) -> Bool {
        !accessibilitySize && visibleHeight >= pinHeight
    }
    /// 選んだ内容の1行。出す物が無ければ nil。
    /// labels = 送る選択肢のラベル（送る順）、unlisted = 送るが、今の一覧に無い選択の数、hasOptions = 今の一覧に選択肢があるか
    public static func summary(labels: [String], unlisted: Int, hasOptions: Bool, hasComment: Bool, images: Int) -> String? {
        var parts: [String] = []
        var chosen = labels
        if unlisted > 0 { chosen.append("一覧に無い選択\(unlisted)件") }
        if !chosen.isEmpty {
            parts.append("選択: " + chosen.joined(separator: "、"))
        } else if hasOptions {
            parts.append("まだ選んでいません")
        }
        if hasComment { parts.append("コメントあり") }
        if images > 0 { parts.append("写真\(images)枚") }
        return parts.isEmpty ? nil : parts.joined(separator: " ・ ")
    }
}
