/// 長押しのメニューの項目（順と文言は K/TerminalLongPressMenu.kt:15-47 と K/ScreenActivity.kt:968-976）
public enum LongPressItem: Equatable, Sendable {
    case openMedia(DetectedMediaLink)     // 「<印> アプリ内で開く: <名前>」。ペインの中のメディアのパスごとに1つ
    case copyPath(DetectedMediaLink)      // 「パスをコピー: <名前>」。押した所がパスのとき
    case openLink, copyLink               // 押した所が http・https の URL のとき
    case paneText                         // 「ペインの文字をコピー」。copyText が空白だけでないとき。押すと、選べる文字の画面と「すべてコピー」「元のままコピー」
    case doubleClick, click, rightClick, paste, sendPhoto, sendFile, showKeyboard
}

public enum LongPressMenu {
    /// 押した所の内容から、メニューの項目を、Kotlin と同じ順で並べる
    public static func items(for content: PressedTerminalContent) -> [LongPressItem] {
        var items: [LongPressItem] = content.paneMediaLinks.map { .openMedia($0) }
        if let link = content.mediaLink { items.append(.copyPath(link)) }
        if content.url != nil {
            items.append(.openLink)
            items.append(.copyLink)
        }
        if !KotlinText.isBlank(content.copyText) { items.append(.paneText) }
        items += [.doubleClick, .click, .rightClick, .paste, .sendPhoto, .sendFile, .showKeyboard]
        return items
    }

    /// 項目の文言（Kotlin と同じ文字）
    public static func title(_ item: LongPressItem) -> String {
        switch item {
        case .openMedia(let link):
            let icon: String
            switch link.kind {
            case "html": icon = "📄"
            case "video": icon = "🎬"
            default: icon = "🖼"
            }
            return "\(icon) アプリ内で開く: \(link.displayName)"
        case .copyPath(let link):
            return "パスをコピー: \(link.displayName)"
        case .openLink:
            return "リンクを開く"
        case .copyLink:
            return "リンクをコピー"
        case .paneText:
            return "ペインの文字をコピー"
        case .doubleClick:
            return "ダブルクリック"
        case .click:
            return "クリック（1回）"
        case .rightClick:
            return "右クリック"
        case .paste:
            return "貼り付け"
        case .sendPhoto:
            return "写真を送る（カメラロール）"
        case .sendFile:
            return "ファイルを送る（ファイラー）"
        case .showKeyboard:
            return "キーボードを出す"
        }
    }
}
