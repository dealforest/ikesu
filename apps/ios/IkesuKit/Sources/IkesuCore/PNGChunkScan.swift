/// 分かれて届く PNG（base64）の、塊の頭（長さと種類の 8 バイト）だけを順に拾い、圧縮した付け足しの塊の長さを数える。
/// 中身は復号しない。端末は表示のたびに塊を全部ほどくので、よく縮む文字の塊を並べると、小さい画像でも1つの列で何秒も止まる（7.7 MB で 7 秒。実測）。
struct PNGChunkScan: Sendable {
    /// zTXt・iTXt・iCCP の長さの合計
    private(set) var packedText = 0
    private var received = 0    // ここまでに届いた、復号後の長さ
    private var next = 8        // 次の塊の頭の位置（最初は、印の 8 バイトの後）
    private var head: [UInt8] = []

    private static let packed = [Array("zTXt".utf8), Array("iTXt".utf8), Array("iCCP".utf8)]

    /// 次の片。長さは4の倍数で、`=` は最後の片の末尾だけ（守りが先に見ている）
    mutating func add(base64 p: [UInt8]) {
        let end = received + p.count / 4 * 3
        while next + head.count < end, let byte = Self.byte(p, at: next + head.count - received) {
            head.append(byte)
            guard head.count == 8 else { continue }
            let length = head[0..<4].reduce(0) { $0 << 8 | Int($1) }
            if Self.packed.contains(Array(head[4...])) { packedText += length }
            next += 12 + length   // 頭 8 バイト・中身・検査の値 4 バイト
            head = []
        }
        received = end
    }

    /// 復号した i 番目のバイト。詰め物（`=`）の所は nil
    private static func byte(_ p: [UInt8], at i: Int) -> UInt8? {
        let g = i / 3 * 4, k = i % 3
        guard g + k + 1 < p.count, let a = TerminalInputFilter.base64Value(p[g + k]), let b = TerminalInputFilter.base64Value(p[g + k + 1]) else { return nil }
        return UInt8((a << (2 + 2 * k) | b >> (4 - 2 * k)) & 0xFF)
    }
}
