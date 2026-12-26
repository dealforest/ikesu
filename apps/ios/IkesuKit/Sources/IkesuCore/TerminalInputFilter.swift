import Foundation

/// 端末（SwiftTerm）に渡すバイト列を、設計 5.2 の表1〜3 に当たるものだけに絞る。
/// 通すものを決めて、ほかは全部捨てる。書き換えはしない。
/// 判定が済むまで端末に1バイトも出さないので、端末へ渡る列は、いつも完結したものだけになる。
public struct TerminalInputFilter: ~Copyable {
    public struct Limits: Sendable {   // 既定の値は設計 5.2 の表1・表3 の上限
        public var cellScalars: Int, cellKinds: Int   // 1マスに重なる文字の数（元の字を含む）、端末の字の表に入る字の種類
        public var csiBytes: Int, csiParams: Int, csiMaxValue: Int
        public var oscBytes: Int
        public var kittyChunkBytes: Int, kittyImageBytes: Int, kittyTotalBytes: Int, kittyPixels: Int, kittyPNGExtras: Int, kittyPNGPacked: Int, kittyImages: Int   // PNG の、画素でない塊の合計と、その中の圧縮・解析される塊（zTXt・iCCP・iTXt）の合計。kittyImages は、置いている画像の数（番号の数）の上限
        public var kittyDisplayFactor: Int, kittyDisplayMax: Int, kittyDisplayCells: Int   // 表示の c・r の上限（列数・行数の何倍か、絶対の上限、面積）
        public var kittyPlacedScreens: Int, kittyPlacements: Int   // 置いている表示の面積の合計（画面の何枚分か）と、数の上限
        public init() {
            cellScalars = 16; cellKinds = 100_000
            csiBytes = 512; csiParams = 64; csiMaxValue = 65_535
            oscBytes = 4_096
            kittyChunkBytes = 4_096; kittyImageBytes = 64 << 20; kittyTotalBytes = 128 << 20; kittyPixels = 16_000_000; kittyPNGExtras = 1 << 20; kittyPNGPacked = 64 << 10; kittyImages = 10_000
            kittyDisplayFactor = 4; kittyDisplayMax = 1_000; kittyDisplayCells = 100_000
            kittyPlacedScreens = 8; kittyPlacements = 10_000
        }
    }

    /// 状態。1バイトずつ読み、列の途中では何も出さない。
    private enum Mode {
        case ground, esc, escGroup, escDiscard
        case csi, csiDiscard
        case osc, oscEsc, apc, kitty, kittyEsc
        case discardStr, discardBody, discardEsc
    }

    /// 転送の途中の Kitty の画像（同時に1つ）。
    private struct Transfer {
        let id: Int
        var base64: Int      // ここまでに受けた base64 の長さ（端末へ渡した分）
        let expected: Int?   // 復号した長さの上限（PNG は nil）
        let pixels: Pixels
        var chunks: PNGChunkScan?   // PNG の中身を追う（PNG だけ）
    }

    private struct Pixels { var width: Int, height: Int }

    private enum KittyForm { case start, continuation, display, imageDelete, placementDelete }

    private struct KittyCommand {
        let form: KittyForm
        let keys: [String: [UInt8]]   // キーの1文字 → 値のバイト
        let payload: [UInt8]          // `;` の後（無ければ空）
        let body: [UInt8]             // `ESC _ G` と `ESC \` の間の全部（端末へ渡すときにそのまま使う）
    }

    private static let kittyControlBytes = 256
    private static let plainFinals: Set<UInt8> = Set("ABCDEFGHfdJKLMP@XSTrm".utf8)
    private static let plainEscapes: Set<UInt8> = [0x37, 0x38, 0x3D, 0x3E, 0x4D, 0x44, 0x45, 0x48]   // ESC 7 8 = > M D E H
    private static let privateModes: Set<Int> = [25, 1000, 1002, 1003, 1004, 1006, 1016, 1049, 2004, 2026, 2031]
    private static let anyNumber = -Int.max...Int.max

    private let limits: Limits
    private var cols = 80
    private var rows = 24
    private var mode = Mode.ground
    private var buffer: [UInt8] = []      // CSI・OSC・Kitty の途中の列（種類は mode で決まる）
    private var introducer: UInt8 = 0     // ESC ( の ( か )
    private var utf8: [UInt8] = []        // 途中の UTF-8 の文字
    private var utf8Need = 0
    private var transfer: Transfer?
    private var stored: [Int: Int] = [:]  // 端末に置いた画像の番号 → 数えた長さ
    private var pixels: [Int: Pixels] = [:]   // 端末に置いた画像の番号 → 画素の幅と高さ（送り直しは、幅も高さも大きい方）
    private var cell = Pixels(width: 0, height: 0)   // 1マスの大きさ（0 は、まだ分からない）
    private var totalBytes = 0            // 数えた長さの合計（転送の途中の分を含む）
    private var placed: [Int: [Int: Int]] = [:]   // 端末に置いている表示。画像の番号 → 配置の番号 → 面積（c × r。仮想の配置は 0）
    private var placedCells = 0           // 面積の合計
    private var placedCount = 0           // 置いている表示の数
    private var unnumbered = 0            // 番号の無い仮想の配置を覚えるための番号（負の数）
    private var cells: TerminalCellGuard

    public init(limits: Limits = Limits()) {
        self.limits = limits
        cells = TerminalCellGuard(maxScalars: limits.cellScalars, maxKinds: limits.cellKinds)
    }

    /// 端末へ渡してよいバイトを返す。呼び出しの切れ目をまたいで状態を持つ。
    public mutating func filter(_ bytes: Data) -> Data {
        var out: [UInt8] = []
        for b in bytes {
            while !consume(b, &out) {}
        }
        return Data(out)
    }

    /// 端末の大きさ。Kitty の表示の上限（列数・行数）に使う。
    public mutating func setTerminalSize(cols: Int, rows: Int) {
        self.cols = cols
        self.rows = rows
    }

    /// 1マスの大きさ。元の大きさのまま置く画像が、何マスになるかの計算に使う。
    public mutating func setCellSize(width: Int, height: Int) {
        cell = Pixels(width: width, height: height)
    }

    /// 端末を作り直したとき。ためた分・転送の途中・合計を全部消す（端末とマスの大きさは残す）。
    public mutating func reset() {
        mode = .ground
        buffer = []
        utf8 = []
        utf8Need = 0
        transfer = nil
        stored = [:]
        pixels = [:]
        totalBytes = 0
        placed = [:]
        placedCells = 0
        placedCount = 0
        unnumbered = 0
        cells = TerminalCellGuard(maxScalars: limits.cellScalars, maxKinds: limits.cellKinds)
    }

    /// 試験用。ためている量。
    public var bufferedBytes: Int { buffer.count + utf8.count }

    // MARK: - 1バイトの処理

    /// 1バイトを処理する。false のときは、同じバイトを新しい状態で読み直す。
    private mutating func consume(_ b: UInt8, _ out: inout [UInt8]) -> Bool {
        switch mode {
        case .ground: return ground(b, &out)
        case .esc: return escape(b, &out)
        case .escGroup:
            switch b {
            case 0x1B: mode = .esc
            case 0x20...0x2F: mode = .escDiscard
            case 0x30...0x7E:
                if b == 0x42 || b == 0x30 { out.append(contentsOf: [0x1B, introducer, b]) }   // ESC ( B・ESC ( 0 など
                mode = .ground
            default: mode = .ground; return false
            }
            return true
        case .escDiscard:
            switch b {
            case 0x20...0x2F: break
            case 0x1B: mode = .esc
            case 0x30...0x7E: mode = .ground
            default: mode = .ground; return false
            }
            return true
        case .csi: return csi(b, &out)
        case .csiDiscard:
            switch b {
            case 0x1B: mode = .esc
            case 0x20...0x3F: break
            case 0x40...0x7E: mode = .ground
            default: mode = .ground; return false
            }
            return true
        case .osc: return osc(b, &out)
        case .oscEsc:
            if b == 0x5C { finishOSC([0x1B, 0x5C], &out); return true }
            buffer = []
            mode = .esc
            return false
        case .apc:
            if b == 0x47 {   // ESC _ G は Kitty の画像
                buffer = []
                mode = .kitty
            } else {
                mode = .discardStr
                return false
            }
            return true
        case .kitty:
            switch b {
            case 0x07:   // BEL で終わった Kitty の列は、形によらず捨てる
                let body = buffer
                buffer = []
                mode = .ground
                handleKitty(body, terminatedByST: false, &out)
            case 0x1B: mode = .kittyEsc
            default:
                if buffer.count + 1 > limits.kittyChunkBytes + Self.kittyControlBytes {
                    buffer = []
                    interrupt(&out)
                    mode = .discardBody
                } else {
                    buffer.append(b)
                }
            }
            return true
        case .kittyEsc:
            let body = buffer
            buffer = []
            if b == 0x5C {
                mode = .ground
                handleKitty(body, terminatedByST: true, &out)
                return true
            }
            interrupt(&out)   // ESC で切られた Kitty の列
            mode = .esc
            return false
        case .discardStr:
            switch b {
            case 0x07: mode = .ground
            case 0x1B: mode = .discardEsc
            case 0x18, 0x1A: mode = .ground   // CAN・SUB で打ち切る
            default: break
            }
            return true
        case .discardBody:
            switch b {
            case 0x07: mode = .ground
            case 0x1B: mode = .discardEsc
            default: break
            }
            return true
        case .discardEsc:
            if b == 0x5C { mode = .ground; return true }
            mode = .esc
            return false
        }
    }

    // MARK: - 地の文（UTF-8 と C0・C1）

    private mutating func ground(_ b: UInt8, _ out: inout [UInt8]) -> Bool {
        if !utf8.isEmpty {
            if Self.continuation(b, lead: utf8[0], position: utf8.count) {
                utf8.append(b)
                if utf8.count == utf8Need { finishUTF8(&out) }
                return true
            }
            cells.write("\u{FFFD}", &out)   // 途中で終わった文字は U+FFFD を1つ
            utf8 = []
        }
        switch b {
        case 0x1B:
            cells.close()
            mode = .esc
        case 0x07...0x0F:   // BEL BS HT LF VT FF CR SO SI
            cells.close()
            out.append(b)
        case 0x00...0x1F, 0x7F: break
        case 0x80...0xFF: startUTF8(b, &out)
        default: cells.write(Unicode.Scalar(b), &out)
        }
        return true
    }

    private mutating func startUTF8(_ b: UInt8, _ out: inout [UInt8]) {
        switch b {
        case 0xC2...0xDF: utf8Need = 2
        case 0xE0...0xEF: utf8Need = 3
        case 0xF0...0xF4: utf8Need = 4
        default:
            cells.write("\u{FFFD}", &out)
            return
        }
        utf8 = [b]
    }

    private mutating func finishUTF8(_ out: inout [UInt8]) {
        // C1（U+0080〜U+009F）は捨てる。ほかの文字は、マスに重なる数を見て、受けたバイトのまま通す。
        if let s = Unicode.Scalar(Self.scalarValue(utf8)), !(0x80...0x9F).contains(s.value) { cells.write(s, &out) }
        utf8 = []
    }

    // MARK: - ESC の列

    private mutating func escape(_ b: UInt8, _ out: inout [UInt8]) -> Bool {
        switch b {
        case 0x5B: mode = .csi; buffer = [0x1B, 0x5B]      // ESC [
        case 0x5D: mode = .osc; buffer = []                 // ESC ]
        case 0x5F: mode = .apc                              // ESC _
        case 0x50, 0x58, 0x5E: mode = .discardStr           // ESC P・X・^（DCS・SOS・PM）
        case 0x28, 0x29: mode = .escGroup; introducer = b   // ESC ( ・ESC )
        case 0x20...0x2F: mode = .escDiscard
        case 0x1B: break                                    // ESC ESC: 前の ESC は捨てる
        case 0x30...0x7E:
            if Self.plainEscapes.contains(b) { out.append(contentsOf: [0x1B, b]) }
            if b == 0x38 { Self.keepWrapping(&out) }
            mode = .ground
        default:
            mode = .ground
            return false
        }
        return true
    }

    // MARK: - CSI

    private mutating func csi(_ b: UInt8, _ out: inout [UInt8]) -> Bool {
        switch b {
        case 0x1B:
            buffer = []
            mode = .esc
        case 0x20...0x3F:
            if buffer.count + 1 > limits.csiBytes {
                buffer = []
                mode = .csiDiscard   // 長すぎる列は、終わりの文字まで読み捨てる
            } else {
                buffer.append(b)
            }
        case 0x40...0x7E:
            let seq = buffer + [b]
            buffer = []
            mode = .ground
            if seq.count <= limits.csiBytes && csiAllowed(seq) {
                out.append(contentsOf: seq)
                if b == 0x6C, seq[2] == 0x3F, csiFields(Array(seq[3..<(seq.count - 1)]))?.contains(1049) == true { Self.keepWrapping(&out) }
            }
        default:
            buffer = []
            mode = .ground
            return false
        }
        return true
    }

    /// カーソルの位置を戻す列（ESC 8・`?1049l`）の後に、「行の端で折り返す」を付け直す。
    /// SwiftTerm は、保存していなくても折り返しの設定まで戻し、その初めの値が「折り返さない」（Buffer.swift:147、Terminal.swift:2462-2474）。
    /// 折り返さない端末は、右の端に入らない幅 2 の字を書かずに捨て、後の幅の無い文字を前のマスに足し続けるので、1マスの上限が効かなくなる。ikesu は、折り返しを切る列を出さない
    private static func keepWrapping(_ out: inout [UInt8]) { out.append(contentsOf: Array("\u{1B}[?7h".utf8)) }

    /// 表2 に当たる CSI か。seq は `ESC [` から終わりの文字まで。
    private func csiAllowed(_ seq: [UInt8]) -> Bool {
        let inner = Array(seq[2..<(seq.count - 1)])
        let final = seq[seq.count - 1]
        var prefix: UInt8?
        var i = 0
        if let first = inner.first, (0x3C...0x3F).contains(first) {
            prefix = first
            i = 1
        }
        var j = i
        while j < inner.count, (0x30...0x3B).contains(inner[j]) { j += 1 }
        let inter = Array(inner[j...])
        guard inter.allSatisfy({ (0x20...0x2F).contains($0) }),
              let fields = csiFields(Array(inner[i..<j])),
              fields.count <= limits.csiParams else { return false }
        if inner[i..<j].contains(0x3A), prefix != nil || !inter.isEmpty || final != 0x6D { return false }   // `:` で分けた形は SGR だけ

        if prefix == nil && inter.isEmpty {
            if Self.plainFinals.contains(final) { return editFits(final, fields) }
            if final == 0x74 { return only(fields, 14) || only(fields, 16) }   // t
            if final == 0x6E { return only(fields, 5) }                        // n
            return false
        }
        if prefix == 0x3F && inter.isEmpty {   // ?
            if final == 0x68 || final == 0x6C {   // h l
                return !fields.isEmpty && fields.allSatisfy { field in
                    guard let v = field else { return false }
                    return Self.privateModes.contains(v)
                }
            }
            if final == 0x6E { return only(fields, 996) }
            return false
        }
        if prefix == 0x3F && inter == [0x24] { return final == 0x70 && only(fields, 1016) }   // ?$p
        if prefix == 0x3E && inter.isEmpty {   // >
            if final == 0x75 { return !fields.isEmpty && fields.allSatisfy { $0 != nil } }   // >u
            if final == 0x6D { return fields.first.flatMap { $0 } == 4 }                    // >m
            return false
        }
        if prefix == 0x3C && inter.isEmpty && final == 0x75 { return only(fields, 1) }     // <u
        return false
    }

    /// 行・文字の挿入・削除とスクロールは、画面の行数・列数まで（SwiftTerm は、履歴の行を数だけくり返し動かす。Terminal.swift:2310-2355）
    private func editFits(_ final: UInt8, _ fields: [Int?]) -> Bool {
        let limit: Int
        switch final {
        case 0x4C, 0x4D, 0x53, 0x54: limit = rows   // L M S T
        case 0x40, 0x50, 0x58: limit = cols         // @ P X
        default: return true
        }
        return fields.allSatisfy { ($0 ?? 0) <= limit }
    }

    private func only(_ fields: [Int?], _ v: Int) -> Bool { fields.count == 1 && fields[0] == v }

    /// 引数を数の列にする。空の引数は nil。桁は頭の 0 を含めて5桁まで、値は csiMaxValue まで。
    private func csiFields(_ b: [UInt8]) -> [Int?]? {
        if b.isEmpty { return [] }
        var result: [Int?] = []
        var digits: [UInt8] = []
        for c in b + [0x3B] {
            if c == 0x3A || c == 0x3B {
                if digits.isEmpty {
                    result.append(nil)
                } else {
                    guard digits.count <= 5 else { return nil }
                    var v = 0
                    for d in digits { v = v * 10 + Int(d - 0x30) }
                    guard v <= limits.csiMaxValue else { return nil }
                    result.append(v)
                }
                digits = []
            } else {
                digits.append(c)
            }
        }
        return result
    }

    // MARK: - OSC

    private mutating func osc(_ b: UInt8, _ out: inout [UInt8]) -> Bool {
        switch b {
        case 0x07: finishOSC([0x07], &out)
        case 0x1B: mode = .oscEsc
        default:
            // 終わりの印（BEL の1バイト）まで入れて上限を超えるなら、ためずに読み捨てる。
            if buffer.count + 4 > limits.oscBytes {
                buffer = []
                mode = .discardBody
            } else {
                buffer.append(b)
            }
        }
        return true
    }

    private mutating func finishOSC(_ term: [UInt8], _ out: inout [UInt8]) {
        let body = buffer
        buffer = []
        mode = .ground
        guard 2 + body.count + term.count <= limits.oscBytes, Self.oscAllowed(body) else { return }
        out.append(contentsOf: [0x1B, 0x5D])
        out.append(contentsOf: body)
        out.append(contentsOf: term)
    }

    /// 番号 11 の `?`（背景色の問い合わせ）だけ。題名（番号 0）は、アプリが使わないので通さない（文字を持つ列は、端末が途中で打ち切ると、残りが画面の字や命令になる）
    private static func oscAllowed(_ body: [UInt8]) -> Bool { body == Array("11;?".utf8) }

    // MARK: - Kitty の画像

    private mutating func handleKitty(_ body: [UInt8], terminatedByST: Bool, _ out: inout [UInt8]) {
        guard terminatedByST, let cmd = Self.parseKitty(body) else {
            interrupt(&out)   // 形に合わない・BEL で終わった列は、転送の途中なら異常
            return
        }
        if cmd.form == .continuation {
            if transfer != nil { continueTransfer(cmd, &out) }   // 転送の途中でなければ捨てる
            return
        }
        if transfer != nil {   // 転送の途中に、続きの片でない列が来た
            interrupt(&out)
            return
        }
        switch cmd.form {
        case .start: startTransfer(cmd, &out)
        case .display: showImage(cmd, &out)
        case .imageDelete: deleteImage(cmd, &out)
        case .placementDelete: deletePlacement(cmd, &out)
        case .continuation: break
        }
    }

    /// 列を、キーと値に分け、形（転送の始め・続き・表示・消す）を決める。値の中身は見ない。
    private static func parseKitty(_ body: [UInt8]) -> KittyCommand? {
        let semi = body.firstIndex(of: 0x3B)
        let control = Array(body[..<(semi ?? body.endIndex)])
        let payload = semi.map { Array(body[($0 + 1)...]) } ?? []
        guard !control.isEmpty, control.count <= kittyControlBytes else { return nil }
        var keys: [String: [UInt8]] = [:]
        for token in control.split(separator: 0x2C, omittingEmptySubsequences: false) {
            let t = Array(token)
            guard t.count >= 3, t[1] == 0x3D, isASCIILetter(t[0]) else { return nil }
            let key = String(decoding: [t[0]], as: UTF8.self)
            guard keys[key] == nil else { return nil }
            keys[key] = Array(t[2...])
        }
        let form: KittyForm
        if keys.count == 1, keys["m"] != nil {
            form = .continuation
        } else if keys["a"] == [0x74] {        // a=t
            form = .start
        } else if keys["a"] == [0x70] {        // a=p
            form = .display
        } else if keys["a"] == [0x64] {        // a=d
            if keys["d"] == [0x49] {           // d=I
                form = .imageDelete
            } else if keys["d"] == [0x69] {    // d=i
                form = .placementDelete
            } else {
                return nil
            }
        } else {
            return nil
        }
        return KittyCommand(form: form, keys: keys, payload: payload, body: body)
    }

    private static func isASCIILetter(_ b: UInt8) -> Bool { (0x41...0x5A).contains(b) || (0x61...0x7A).contains(b) }

    /// 数として正しいか（頭の 0 と、10桁を超えるものは不可）。空は nil。
    private static func number(_ v: [UInt8], negative: Bool = false) -> Int? {
        var d = v[...]
        var sign = 1
        if negative, d.first == 0x2D {
            sign = -1
            d = d.dropFirst()
        }
        guard !d.isEmpty, d.count <= 10, d.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        if d.count > 1, d.first == 0x30 { return nil }
        var n = 0
        for c in d { n = n * 10 + Int(c - 0x30) }
        return sign * n
    }

    /// 省いた値は通す。ある値は、数として正しく、範囲の中であること。
    private static func fits(_ v: [UInt8]?, _ range: ClosedRange<Int>, negative: Bool = false) -> Bool {
        guard let v else { return true }
        guard let n = number(v, negative: negative) else { return false }
        return range.contains(n)
    }

    /// キーが許されたものだけで、必ず要るものが全部あること。
    private static func only(_ keys: [String: [UInt8]], _ allowed: Set<String>, requires: Set<String>) -> Bool {
        Set(keys.keys).isSubset(of: allowed) && requires.allSatisfy { keys[$0] != nil }
    }

    /// base64 の文字だけか。`=` は末尾の詰め物として、最後の片にだけ許す。
    private func validPayload(_ p: [UInt8], final: Bool, prior: Int) -> Bool {
        guard p.count <= limits.kittyChunkBytes else { return false }
        let pad = Self.trailingPad(p)
        guard pad <= 2 else { return false }
        guard p.dropLast(pad).allSatisfy({ Self.base64Value($0) != nil }) else { return false }
        if final { return (prior + p.count) % 4 == 0 }
        return p.count % 4 == 0 && pad == 0
    }

    private static func trailingPad(_ p: [UInt8]) -> Int { p.reversed().prefix(while: { $0 == 0x3D }).count }

    private static func decodedLength(base64: Int, pad: Int) -> Int { base64 / 4 * 3 - pad }

    private mutating func startTransfer(_ c: KittyCommand, _ out: inout [UInt8]) {
        let k = c.keys
        guard Self.only(k, ["a", "t", "f", "i", "m", "s", "v", "q"], requires: ["a", "t", "f", "i", "m"]),
              k["t"] == [0x64],
              let id = Self.number(k["i"] ?? []), (1...4_294_967_295).contains(id),
              let format = Self.number(k["f"] ?? []), [24, 32, 100].contains(format),
              let more = Self.number(k["m"] ?? []), more <= 1,
              ["s", "v", "q"].allSatisfy({ Self.fits(k[$0], Self.anyNumber) }) else { return }   // PNG の s・v も数だけ（制御文字を端末へ渡さない）
        var expected: Int?
        let size: Pixels
        if format != 100 {
            guard let s = Self.number(k["s"] ?? []), let v = Self.number(k["v"] ?? []),
                  s >= 1, v >= 1, s <= limits.kittyPixels / v else { return }
            expected = s * v * (format == 24 ? 3 : 4)
            size = Pixels(width: s, height: v)
        } else {   // PNG は、最初の片の IHDR の大きさを見る（s・v は端末も使わない）
            guard let png = Self.pngSize(c.payload), png.width >= 1, png.height >= 1,
                  png.width <= limits.kittyPixels / png.height else { return }
            size = png
        }
        let p = c.payload
        // 1片で終わる空の転送は、置いた画像として数えない（始めから通さない）。分割の始めが空でも、続きで合計が要る
        guard !p.isEmpty || more == 1 else { return }
        guard validPayload(p, final: more == 0, prior: 0), p.count <= limits.kittyImageBytes else { return }
        var chunks: PNGChunkScan?
        if format == 100 {
            var scan = PNGChunkScan(limits: .init(extras: limits.kittyPNGExtras, packed: limits.kittyPNGPacked))
            scan.add(base64: p, final: more == 0)
            guard !scan.refused else { return }
            chunks = scan
        }
        if let expected, !Self.sizeFits(Self.decodedLength(base64: p.count, pad: more == 0 ? Self.trailingPad(p) : 0), expected, final: more == 0) {
            return
        }
        guard totalBytes + p.count <= limits.kittyTotalBytes else { return }
        // 新しい番号は、置いている数が上限に当たったら通さない（同じ番号の置き換えは、数が増えないので通す）
        guard stored[id] != nil || stored.count < limits.kittyImages else { return }
        Self.emit(c.body, &out)
        totalBytes += p.count
        if more == 1 {
            transfer = Transfer(id: id, base64: p.count, expected: expected, pixels: size, chunks: chunks)
        } else {
            complete(id, p.count, size)
        }
    }

    /// 復号した長さが、画素数から決まる長さに合うか。途中は超えないこと、最後はちょうど（足りないと、端末は新しい画像を断り、前の画像を持ち続ける。KittyGraphics.swift:663-666, 681-684）
    private static func sizeFits(_ decoded: Int, _ expected: Int, final: Bool) -> Bool {
        final ? decoded == expected : decoded <= expected
    }

    private mutating func continueTransfer(_ c: KittyCommand, _ out: inout [UInt8]) {
        guard var t = transfer, c.keys.count == 1,
              let more = Self.number(c.keys["m"] ?? []), more <= 1 else {
            interrupt(&out)
            return
        }
        let final = more == 0
        let n = c.payload.count
        guard validPayload(c.payload, final: final, prior: t.base64),
              t.base64 + n <= limits.kittyImageBytes,
              totalBytes + n <= limits.kittyTotalBytes else {
            interrupt(&out)
            return
        }
        t.chunks?.add(base64: c.payload, final: final)
        if t.chunks?.refused == true {
            interrupt(&out)
            return
        }
        let length = t.base64 + n
        if final && length == 0 {   // 合計 0 のまま終わる分割は、途中の異常と同じ
            interrupt(&out)
            return
        }
        let decoded = Self.decodedLength(base64: length, pad: final ? Self.trailingPad(c.payload) : 0)
        if let expected = t.expected, !Self.sizeFits(decoded, expected, final: final) {
            interrupt(&out)
            return
        }
        Self.emit(c.body, &out)
        totalBytes += n
        t.base64 = length
        if final {
            transfer = nil
            complete(t.id, length, t.pixels)
        } else {
            transfer = t
        }
    }

    /// 転送が終わった画像を、置いたものとして数える。同じ番号の送り直しは、**大きい方**で数える
    /// （中身の壊れた PNG は端末が断り、前の画像が残る。どちらが残ったかは、ここからは分からない）。
    private mutating func complete(_ id: Int, _ count: Int, _ size: Pixels) {
        let old = stored[id] ?? 0
        totalBytes -= min(old, count)
        stored[id] = max(old, count)
        pixels[id] = Pixels(width: max(pixels[id]?.width ?? 0, size.width), height: max(pixels[id]?.height ?? 0, size.height))
    }

    /// 転送の途中の異常。端末に、ためた分を捨てさせる列を1つ渡す（m=0 の片は渡さない）。
    private mutating func interrupt(_ out: inout [UInt8]) {
        guard let t = transfer else { return }
        totalBytes -= t.base64
        if let old = stored.removeValue(forKey: t.id) { totalBytes -= old }   // 同じ番号の前の画像も、この d=I で消える
        transfer = nil
        pixels[t.id] = nil
        forgetPlacements(image: t.id)
        out.append(contentsOf: Array("\u{1B}_Ga=d,d=I,i=\(t.id),q=2;\u{1B}\\".utf8))
    }

    private mutating func showImage(_ c: KittyCommand, _ out: inout [UInt8]) {
        let k = c.keys
        let virtual = k["U"] != nil
        guard Self.only(k, ["a", "i", "p", "c", "r", "z", "C", "U", "x", "y", "w", "h", "X", "Y", "q"],
                        requires: ["a", "i", "p", "c", "r"]),
              c.payload.isEmpty,
              let image = Self.number(k["i"] ?? []), (1...4_294_967_295).contains(image),
              k["U"] == nil || k["U"] == [0x31],
              let placement = Self.number(k["p"] ?? []), ((virtual ? 0 : 1)...4_294_967_295).contains(placement),
              Self.fits(k["z"], Self.anyNumber, negative: true),
              ["C", "x", "y", "w", "h", "X", "Y", "q"].allSatisfy({ Self.fits(k[$0], Self.anyNumber) }),
              let (dc, dr) = shownCells(k, image: image, virtual: virtual),
              dc <= min(cols * limits.kittyDisplayFactor, limits.kittyDisplayMax),
              dr <= min(rows * limits.kittyDisplayFactor, limits.kittyDisplayMax),
              dc * dr <= limits.kittyDisplayCells,
              place(image: image, placement: placement, area: virtual ? 0 : dc * dr, &out) else { return }
        Self.emit(c.body, &out)
    }

    /// 表示の大きさ（マス）。`c`・`r` が両方 0 の表示は、元の大きさのまま置く形（鯉の絵。`internal/render/koi_encode.go:177-184`）で、画素の大きさから、端末と同じ計算で出す
    /// （AppleTerminalView.swift:1749, 1811-1812）。切り抜きは、始まりの位置を見ずに多めに数える。片方だけ 0 の物と、大きさの分からない物は通さない
    private func shownCells(_ k: [String: [UInt8]], image: Int, virtual: Bool) -> (Int, Int)? {
        guard let c = Self.number(k["c"] ?? []), let r = Self.number(k["r"] ?? []) else { return nil }
        if c >= 1, r >= 1 { return (c, r) }
        guard c == 0, r == 0, !virtual, let whole = pixels[image], cell.width > 0, cell.height > 0 else { return nil }
        func cells(_ whole: Int, crop: [UInt8]?, _ one: Int) -> Int {
            let crop = Self.number(crop ?? []) ?? 0
            return ((crop > 0 ? min(crop, whole) : whole) + one - 1) / one
        }
        return (cells(whole.width, crop: k["w"], cell.width), cells(whole.height, crop: k["h"], cell.height))
    }

    /// 置いている表示として数える。合計が上限を超えるなら、数えずに false。同じ番号の組は置き換え（小さくなる置き換えは、画面が狭くなって上限を超えている間も通す）。
    /// **小さくなる置き換えの前には、前の表示を消す列を端末へ渡す**: SwiftTerm は、切り抜きの範囲や画像の中身が悪いと、前の表示を消さずに戻る（KittyGraphics.swift:1061-1094, 1129-1131）。消さないと、大きな表示を残したまま、小さい方で数えることになる。
    /// 番号の無い仮想の配置（p=0）は、SwiftTerm が毎回新しい番号で覚えて置き換えない（1014, 1201-1209）ので、1回ごとに1つと数える
    private mutating func place(image: Int, placement: Int, area: Int, _ out: inout [UInt8]) -> Bool {
        if placement == 0 { unnumbered -= 1 }
        let key = placement == 0 ? unnumbered : placement
        let old = placed[image]?[key]
        guard old != nil || placedCount < limits.kittyPlacements else { return false }
        guard area <= old ?? 0 || placedCells - (old ?? 0) + area <= limits.kittyPlacedScreens * cols * rows else { return false }
        if let old, area < old {
            Self.emit(Array("a=d,d=i,i=\(image),p=\(placement),q=2;".utf8), &out)
        }
        placedCells += area - (old ?? 0)
        if old == nil { placedCount += 1 }
        placed[image, default: [:]][key] = area
        return true
    }

    /// 画像ごと消えた（d=I）。その画像の表示も、全部消えている
    private mutating func forgetPlacements(image: Int) {
        guard let gone = placed.removeValue(forKey: image) else { return }
        placedCells -= gone.values.reduce(0, +)
        placedCount -= gone.count
    }

    private mutating func deleteImage(_ c: KittyCommand, _ out: inout [UInt8]) {
        let k = c.keys
        guard Self.only(k, ["a", "d", "i", "q"], requires: ["a", "d", "i"]),
              c.payload.isEmpty,
              let id = Self.number(k["i"] ?? []), (1...4_294_967_295).contains(id),
              Self.fits(k["q"], Self.anyNumber) else { return }
        Self.emit(c.body, &out)
        if let old = stored.removeValue(forKey: id) { totalBytes -= old }
        pixels[id] = nil
        forgetPlacements(image: id)
    }

    private mutating func deletePlacement(_ c: KittyCommand, _ out: inout [UInt8]) {
        let k = c.keys
        guard Self.only(k, ["a", "d", "i", "p", "q"], requires: ["a", "d", "i", "p"]),
              c.payload.isEmpty,
              Self.fits(k["i"], 1...4_294_967_295),
              Self.fits(k["p"], 1...4_294_967_295),
              Self.fits(k["q"], Self.anyNumber) else { return }
        Self.emit(c.body, &out)
        guard let image = Self.number(k["i"] ?? []), let placement = Self.number(k["p"] ?? []),
              let area = placed[image]?.removeValue(forKey: placement) else { return }
        placedCells -= area
        placedCount -= 1
        if placed[image]?.isEmpty == true { placed[image] = nil }
    }

    private static func emit(_ body: [UInt8], _ out: inout [UInt8]) {
        out.append(contentsOf: [0x1B, 0x5F, 0x47])   // ESC _ G
        out.append(contentsOf: body)
        out.append(contentsOf: [0x1B, 0x5C])         // ESC \
    }

    /// 最初の片（32 文字 = 24 バイト）の PNG の印と IHDR から、幅と高さを読む。
    private static func pngSize(_ p: [UInt8]) -> Pixels? {
        guard p.count >= 32 else { return nil }
        var head: [UInt8] = []
        for g in stride(from: 0, to: 32, by: 4) {
            var v: [Int] = []
            for j in 0..<4 {
                guard let x = base64Value(p[g + j]) else { return nil }
                v.append(x)
            }
            head.append(UInt8((v[0] << 2) | (v[1] >> 4)))
            head.append(UInt8(((v[1] & 15) << 4) | (v[2] >> 2)))
            head.append(UInt8(((v[2] & 3) << 6) | v[3]))
        }
        guard Array(head[0..<8]) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A],
              Array(head[12..<16]) == Array("IHDR".utf8) else { return nil }
        func be32(_ i: Int) -> Int { (Int(head[i]) << 24) | (Int(head[i + 1]) << 16) | (Int(head[i + 2]) << 8) | Int(head[i + 3]) }
        return Pixels(width: be32(16), height: be32(20))
    }

    private static func base64Value(_ c: UInt8) -> Int? {
        switch c {
        case 0x41...0x5A: return Int(c) - 0x41
        case 0x61...0x7A: return Int(c) - 0x61 + 26
        case 0x30...0x39: return Int(c) - 0x30 + 52
        case 0x2B: return 62
        case 0x2F: return 63
        default: return nil
        }
    }

    // MARK: - UTF-8 の部品

    /// 続きのバイトとして正しいか。position は文字の中の位置（最初の続きは 1）。
    private static func continuation(_ b: UInt8, lead: UInt8, position: Int) -> Bool {
        var lo: UInt8 = 0x80
        var hi: UInt8 = 0xBF
        if position == 1 {
            switch lead {
            case 0xE0: lo = 0xA0
            case 0xED: hi = 0x9F
            case 0xF0: lo = 0x90
            case 0xF4: hi = 0x8F
            default: break
            }
        }
        return (lo...hi).contains(b)
    }

    private static func sequenceLength(_ lead: UInt8) -> Int? {
        switch lead {
        case 0xC2...0xDF: return 2
        case 0xE0...0xEF: return 3
        case 0xF0...0xF4: return 4
        default: return nil
        }
    }

    private static func scalarValue(_ s: [UInt8]) -> UInt32 {
        var v = UInt32(s[0]) & (s.count == 2 ? 0x1F : (s.count == 3 ? 0x0F : 0x07))
        for b in s.dropFirst() { v = (v << 6) | UInt32(b & 0x3F) }
        return v
    }
}
