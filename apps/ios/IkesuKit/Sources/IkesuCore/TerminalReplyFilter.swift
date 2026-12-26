import Foundation
/// 端末（SwiftTerm）が自分で返す応答のうち、PC へ送ってよい形だけを残す。ほかは捨てる。
/// 通すものの決まり（Go の `isAllowedTerminalReply` の許可の表と同じ）:
/// - CSI: `0n`、`4;数;数t`・`6;数;数t`（大きさ）、`数;数R`（カーソル）、`?…c`・`>…c`（DA）。数は1〜5桁。
/// - OSC: `10;` か `11;` で始まり、制御文字を含まないもの（色の応答）。
/// - APC: `G` で始まり、制御文字を含まないもの（Kitty の応答）。
/// 終わりは BEL か ST（ESC \）。DECRQM やクリップボード（OSC 52）など、ほかは全部捨てる。
/// 列の中の通らない部分だけを捨て、通る応答は残す（Go は列全部を断るが、ここは Kotlin の filter と同じ）。
public enum TerminalReplyFilter {
    public static func filter(_ bytes: Data) -> Data {
        let b = Array(bytes)
        var out: [UInt8] = []
        var i = 0
        while i < b.count {
            guard b[i] == 0x1B, i + 1 < b.count else {
                i += 1
                continue
            }
            switch b[i + 1] {
            case UInt8(ascii: "["):
                // CSI: 途中の字（0x20〜0x3F）の後に、終わりの字（0x40〜0x7E）が来るまで読む。
                var j = i + 2
                var final = -1
                while j < b.count {
                    let c = b[j]
                    if (0x40...0x7E).contains(c) {
                        final = j
                        break
                    }
                    if !(0x20...0x3F).contains(c) { break }
                    j += 1
                }
                guard final >= 0 else {
                    i += 1
                    continue
                }
                if allowedCSI(Array(b[(i + 2)...final])) {
                    out += b[i...final]
                }
                i = final + 1
            case UInt8(ascii: "]"), UInt8(ascii: "_"):
                guard let end = stringTerminator(b, from: i + 2) else {
                    i += 1
                    continue
                }
                let body = Array(b[(i + 2)..<end.content])
                let allowed: Bool
                if b[i + 1] == UInt8(ascii: "]") {
                    allowed = (body.starts(with: Array("10;".utf8)) || body.starts(with: Array("11;".utf8))) && noControls(body)
                } else {
                    allowed = body.first == UInt8(ascii: "G") && noControls(body)
                }
                if allowed { out += b[i..<end.next] }
                i = end.next
            default:
                i += 1
            }
        }
        return Data(out)
    }

    /// 応答の body（終わりの字を含む）が、許す形か。
    private static func allowedCSI(_ body: [UInt8]) -> Bool {
        if body == Array("0n".utf8) { return true }
        guard let last = body.last else { return false }
        let inner = Array(body.dropLast())
        switch last {
        case UInt8(ascii: "t"):
            let parts = inner.split(separator: UInt8(ascii: ";"), omittingEmptySubsequences: false)
            return parts.count == 3 && (parts[0] == [UInt8(ascii: "4")] || parts[0] == [UInt8(ascii: "6")])
                && isDecimal(parts[1]) && isDecimal(parts[2])
        case UInt8(ascii: "R"):
            let parts = inner.split(separator: UInt8(ascii: ";"), omittingEmptySubsequences: false)
            return parts.count == 2 && isDecimal(parts[0]) && isDecimal(parts[1])
        case UInt8(ascii: "c"):
            guard let first = inner.first, first == UInt8(ascii: "?") || first == UInt8(ascii: ">") else { return false }
            return inner.dropFirst().allSatisfy { $0 == UInt8(ascii: ";") || (0x30...0x39).contains($0) }
        default:
            return false
        }
    }

    /// 1〜5桁の数字だけか。
    private static func isDecimal(_ part: ArraySlice<UInt8>) -> Bool {
        (1...5).contains(part.count) && part.allSatisfy { (0x30...0x39).contains($0) }
    }

    /// 文字列の終わり（BEL、または ESC \）を探す。content は終わりの前、next は終わりの後。
    private static func stringTerminator(_ b: [UInt8], from: Int) -> (content: Int, next: Int)? {
        var j = from
        while j < b.count {
            if b[j] == 0x07 { return (j, j + 1) }
            if b[j] == 0x1B, j + 1 < b.count, b[j + 1] == UInt8(ascii: "\\") { return (j, j + 2) }
            j += 1
        }
        return nil
    }

    /// 制御文字（0x00〜0x1F・0x7F）を含まないか。
    private static func noControls(_ body: [UInt8]) -> Bool {
        body.allSatisfy { $0 >= 0x20 && $0 != 0x7F }
    }
}
