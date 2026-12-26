import Foundation
import zlib

/// 分かれて届く PNG（base64）を順に読み、端末が重くなる物を見つける（設計 5.2 の表3）。端末は、転送と表示のたびに PNG の中身を全部読む。
/// 見る物は2つ: 画素でない塊の量と、画素のデータをほどいた長さ（画像の大きさから決まる長さと、ちょうど同じであること）。ほどいた中身は残さない。
struct PNGChunkScan {
    struct Limits { let extras: Int, packed: Int }   // 画素でない塊の合計（塊の頭も入れる）、その中の圧縮・解析される塊（zTXt・iCCP・iTXt）の合計

    /// 通せない物が見つかった。立ったら、続きは読まない
    private(set) var refused = false
    private var ended = false            // IEND まで読めた。後ろの物は、端末も読まない

    private let limits: Limits
    private var extras = 0, packed = 0
    private var head: [UInt8] = []       // 塊の頭（長さ 4・種類 4）
    private var type = ""
    private var rest = 0                 // 今の塊の、まだ読んでいない中身
    private var body: [UInt8] = []       // 中身の始めの所（IHDR と iTXt だけ）
    private var trailer = 8              // 飛ばす物の残り（最初の印の 8 バイト・塊の終わりの検査の値の 4 バイト）
    private var pixels: InflateMeter?    // 画素のデータ。IHDR を読んだらできる

    private static let iTXtHead = 81     // キーワード（79 まで）・0・圧縮の印

    init(limits: Limits) { self.limits = limits }

    /// 次の片。正しい base64 であることは、守りが先に見ている。最後の片で IEND まで来なければ通さない（端末は、読めない画像を断り、同じ番号の前の画像を持ち続ける）
    mutating func add(base64 p: [UInt8], final: Bool) {
        defer { if final, !ended { refused = true } }
        guard !refused, let bytes = Data(base64Encoded: Data(p)) else { return }
        var i = bytes.startIndex
        while i < bytes.endIndex, !refused, !ended {
            if trailer > 0 {
                let n = min(trailer, bytes.endIndex - i)
                trailer -= n
                i += n
                ended = trailer == 0 && type == "IEND"
            } else if head.count < 8 {
                head.append(bytes[i])
                i += 1
                if head.count == 8 { startChunk() }
            } else {
                let n = min(rest, bytes.endIndex - i)
                take(bytes[i..<(i + n)])
                rest -= n
                i += n
            }
            if head.count == 8, rest == 0 { endChunk() }
        }
    }

    private mutating func startChunk() {
        rest = head[0..<4].reduce(0) { $0 << 8 | Int($1) }
        type = String(decoding: head[4...], as: UTF8.self)
        body = []
        extras += 12 + (type == "IDAT" ? 0 : rest)
        if ["zTXt", "iCCP", "iTXt"].contains(type) { packed += rest }
        // IHDR は最初の1つだけ
        if extras > limits.extras || packed > limits.packed || (type == "IHDR") != (pixels == nil) || (type == "IEND" && rest != 0) { refused = true }
    }

    private mutating func take(_ part: Data) {
        switch type {
        case "IDAT": if pixels?.add(part) != true { refused = true }
        case "IHDR", "iTXt": body.append(contentsOf: part.prefix(Self.iTXtHead - body.count))
        default: break
        }
    }

    private mutating func endChunk() {
        if type == "IHDR" {
            pixels = InflateMeter(size: Self.pixelBytes(body))
            if pixels == nil { refused = true }
        }
        // 圧縮した iTXt は通さない: XMP なら、端末はほどいて XML として読む（15 KB で 1.7 秒。実測）
        if type == "iTXt" {
            guard let end = body.firstIndex(of: 0), end + 1 < body.count, body[end + 1] == 0 else { return refused = true }
        }
        if type == "IEND", pixels?.isExact != true { refused = true }
        head = []
        trailer = 4
    }

    /// 画素のデータをほどいた長さ（IHDR の中身から）。どの行も、頭に1バイト付く。段に分けた形（Adam7）は、7段の合計。読めない形なら nil
    private static func pixelBytes(_ b: [UInt8]) -> Int? {
        guard b.count == 13, let channels = [0: 1, 2: 3, 3: 1, 4: 2, 6: 4][b[9]], [1, 2, 4, 8, 16].contains(b[8]), b[12] <= 1 else { return nil }
        let width = b[0..<4].reduce(0) { $0 << 8 | Int($1) }, height = b[4..<8].reduce(0) { $0 << 8 | Int($1) }, bits = channels * Int(b[8])
        /// 左上の位置と間隔で拾った画素の分
        func pass(_ x: Int, _ y: Int, every dx: Int, _ dy: Int) -> Int {
            let w = (width - x + dx - 1) / dx, h = (height - y + dy - 1) / dy
            return w > 0 ? h * (1 + (w * bits + 7) / 8) : 0
        }
        guard b[12] == 1 else { return pass(0, 0, every: 1, 1) }
        return pass(0, 0, every: 8, 8) + pass(4, 0, every: 8, 8) + pass(0, 4, every: 4, 8) + pass(2, 0, every: 4, 4)
            + pass(0, 2, every: 2, 4) + pass(1, 0, every: 2, 2) + pass(0, 1, every: 1, 2)
    }
}

/// zlib の圧縮をほどいて、出てくる長さと、圧縮の区切り（ブロック）の数だけを数える。ほどく時間は、この2つで決まる: 中身の無いブロックを並べると、長さが増えないまま、いくらでも重くなる。
/// 途中の状態は写せないので、`TerminalInputFilter` を写せない型にしている
private final class InflateMeter {
    private var stream = z_stream()
    private var left: Int
    private var blocks: Int   // 残りの数。ふつうの圧縮は、1つのブロックに数千バイトより多く入れる
    private var ended = false

    var isExact: Bool { ended && left == 0 }

    init?(size: Int?) {
        guard let size, inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        left = size
        blocks = size / 1_024 + 1_024 + 1   // 最後の 1 は、zlib の頭の終わり（ここも境目として戻る）
    }

    deinit { inflateEnd(&stream) }

    /// 続きを入れる。長さか数を超えた・壊れている・終わった後にまだ続きがあるなら false
    func add(_ part: Data) -> Bool {
        guard !part.isEmpty else { return true }
        guard !ended else { return false }
        var input = [UInt8](part), output = [UInt8](repeating: 0, count: 64 << 10)
        return input.withUnsafeMutableBufferPointer { source in
            output.withUnsafeMutableBufferPointer { sink in
                stream.next_in = source.baseAddress
                stream.avail_in = uInt(source.count)
                while true {
                    stream.next_out = sink.baseAddress
                    stream.avail_out = uInt(sink.count)
                    let status = inflate(&stream, Z_BLOCK)   // ブロックの境目で戻る
                    left -= sink.count - Int(stream.avail_out)
                    guard left >= 0 else { return false }
                    if status == Z_STREAM_END {
                        ended = true
                        return stream.avail_in == 0
                    }
                    if status == Z_BUF_ERROR { return true }   // 入れた分は、全部ほどいた
                    guard status == Z_OK else { return false }
                    if stream.data_type & 128 != 0 { blocks -= 1 }
                    guard blocks >= 0 else { return false }
                }
            }
        }
    }
}
