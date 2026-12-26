import Foundation
public enum UrlFinder {
    /// Kotlin の UrlFinder.find（K/VolumeNav.kt:119-138）。http・https だけ。末尾の句読点と、対にならない閉じ括弧を除く
    public static func find(_ text: String) -> [Range<String.Index>] {
        // PANIC: 定数の正規表現（書き間違いは試験 UrlFinderTests で必ず落ちる）
        let candidate = try! NSRegularExpression(pattern: #"https?://[A-Za-z0-9][A-Za-z0-9\-._~:/?#\[\]@!$&'()*+,;=%]*"#)
        let schemeCheck = try! NSRegularExpression(pattern: "^https?://[A-Za-z0-9]")
        let ns = text as NSString
        var out: [Range<String.Index>] = []
        for match in candidate.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            // 括弧は最初に1回だけ数え、外すたびに1つ引く（外すたびに数え直すと、記号が1万個続く本文で画面が固まる）
            var units = Array(ns.substring(with: match.range).utf16)
            var round = units.reduce(0) { $0 + ($1 == 0x29 ? 1 : $1 == 0x28 ? -1 : 0) }    // 閉じ − 開き
            var square = units.reduce(0) { $0 + ($1 == 0x5D ? 1 : $1 == 0x5B ? -1 : 0) }
            strip: while let last = units.last {
                switch last {
                case 0x2E, 0x2C, 0x27, 0x22, 0x21, 0x3F, 0x3A, 0x3B, 0x2A: break    // . , ' " ! ? : ; *
                case 0x29 where round > 0: round -= 1
                case 0x5D where square > 0: square -= 1
                default: break strip
                }
                units.removeLast()
            }
            let range = NSRange(location: match.range.location, length: units.count)
            let url = ns.substring(with: range)
            if schemeCheck.firstMatch(in: url, range: NSRange(location: 0, length: (url as NSString).length)) != nil,
               let converted = Range(range, in: text) {
                out.append(converted)
            }
        }
        return out
    }
}
