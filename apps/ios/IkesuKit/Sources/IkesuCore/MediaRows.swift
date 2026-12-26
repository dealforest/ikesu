import Foundation
import IkesuProtocol
public enum MediaKind: String, Sendable { case image, video, html, other }
/// メディアの場所。置き場の鍵のもと（設計 7.7）
public enum MediaLocator: Hashable, Sendable {
    case decision(remoteId: String, key: String)   // 判断待ちの media_items から。remoteId は Decision.remoteId
    case path(String)                              // 本文・端末から見つけたパス（MediaLinkFinder.normalize を通した後）
}
public struct MediaRow: Equatable, Sendable, Identifiable {
    public let id: String                 // 行の id（key か、正規化したパス）
    public let name: String               // 表示するファイル名
    public let kind: MediaKind
    public let locator: MediaLocator
    public let remaining: String?         // 置き場にあるときの残り時間の文
    public let size: Int64?               // media_items の size（PC が入れたときだけ）。行に「 (1.2 MB)」と出す（MediaText.size。K/MainActivity.kt:540-545）。パスから足した行は nil
    public init(id: String, name: String, kind: MediaKind, locator: MediaLocator, remaining: String?, size: Int64? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.locator = locator
        self.remaining = remaining
        self.size = size
    }
}
public enum MediaRows {
    /// **media_items は全部出す（同じファイル名でも、キーが違えば別の行）**。その後に、本文・補足から MediaLinkFinder.findAll で見つけたパスの行を足す。**足すのは、ここまでに出た行と名前が重ならないものだけ**（K/MainActivity.kt:546-584 と同じ順）。
    /// cached は、その場所のものが置き場にあれば期限を返す（MediaFetcher.cachedExpiry を渡す）
    public static func rows(item: JSONValue, remoteId: String, cached: (MediaLocator) -> Date?, now: Date) -> [MediaRow] {
        var rows: [MediaRow] = []
        var shownNames = Set<[UInt16]>()   // 名前の重なりは UTF-16 の並びで比べる（正準等価の別の名前を同じと見ない。MediaLinkFinder.samePath と同じ）
        for media in item.array("media_items") {
            guard case .object = media else { continue }
            let key = media.string("key")
            if key.isEmpty { continue }   // K と同じく、キーの無い項目は名前も数えない
            let kindText = media["kind"]?.stringValue ?? "image"
            let name = media["name"]?.stringValue ?? key
            let size = media["size"]?.intValue
            shownNames.insert(Array(name.utf16))
            let locator = MediaLocator.decision(remoteId: remoteId, key: key)
            rows.append(MediaRow(
                id: rowID(key), name: name, kind: kind(of: kindText), locator: locator,
                remaining: remainingText(cached(locator), now: now),
                size: (size ?? 0) > 0 ? size : nil))
        }
        let body = item.string("body")
        let (_, rest) = DecisionPresentation.detailHeadingAndBody(title: item.string("title"), body: body, kind: item.string("kind"))
        let linkSources = [body, rest].filter { !$0.isEmpty }.joined(separator: "\n")
        for found in MediaLinkFinder.findAll(linkSources) {
            if shownNames.contains(Array(found.displayName.utf16)) { continue }
            shownNames.insert(Array(found.displayName.utf16))
            let locator = MediaLocator.path(found.normalizedPath)
            rows.append(MediaRow(
                id: rowID(found.normalizedPath), name: found.displayName, kind: kind(of: found.kind), locator: locator,
                remaining: remainingText(cached(locator), now: now), size: nil))
        }
        return rows
    }

    /// 行の id。ASCII 以外と `%` を UTF-8 の `%XX` に直す（正準等価な2つのパスが、同じ id にならない。直した後も、別の物は別の id）。
    /// ASCII だけで `%` の無い物（普通のパスと鍵）は、今と同じ文字のまま
    static func rowID(_ s: String) -> String {
        let hex = Array("0123456789ABCDEF".unicodeScalars)
        var out = String.UnicodeScalarView()
        for b in s.utf8 {
            if b < 0x80 && b != 0x25 {
                out.append(Unicode.Scalar(b))
            } else {
                out.append("%")
                out.append(hex[Int(b >> 4)])
                out.append(hex[Int(b & 0x0F)])
            }
        }
        return String(out)
    }

    private static func kind(of text: String) -> MediaKind {
        switch text {
        case "image": return .image
        case "video": return .video
        case "html": return .html
        default: return .other
        }
    }

    private static func remainingText(_ expires: Date?, now: Date) -> String? {
        guard let expires else { return nil }
        return MediaText.remaining(until: expires, now: now)
    }
}
