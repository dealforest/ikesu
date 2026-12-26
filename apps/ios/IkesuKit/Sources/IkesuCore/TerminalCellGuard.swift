import Foundation

/// 端末の1マスに重なる文字の数と、端末の「字の表」に入る字の種類を絞る（設計 5.2「1マスに重なる文字」）。TerminalInputFilter が地の文を1文字ずつ通す。
///
/// SwiftTerm 1.11.2 は、幅の無い文字が1つ来るたびに、最後に書いたマスの字とつないだ新しい字を作り、2つの表に足す（表からは消さない。Terminal.swift:1185-1262, 1279-1297）。
/// 1マスに n 個重ねると、時間もメモリも n の2乗で増える。しかも「最後に書いたマス」は位置で覚えているので、行の削除や画面の入れ替えの後は、別の字が入っている。
/// だから、**重ねてよいのは、新しいマスに書いた字のすぐ後（間に列も制御文字も無い時）だけ**にする。
struct TerminalCellGuard {
    private let maxScalars: Int
    private let maxKinds: Int
    private var cell: [Unicode.Scalar] = []   // 最後に書いたマスの字。空は「重ねてよいマスが無い」
    private var joinerHeld = false            // ZWJ を、次の文字が来るまで持っている
    private var kinds: Set<Int> = []          // 端末の表に入った字（1文字で UTF-16 が2つ以上になる物）のハッシュ

    init(maxScalars: Int, maxKinds: Int) {
        self.maxScalars = maxScalars
        self.maxKinds = maxKinds
    }

    /// 列・制御文字を端末へ渡す前に呼ぶ。この後に来た幅の無い文字は、新しいマスの字が来るまで捨てる
    mutating func close() {
        cell.removeAll(keepingCapacity: true)
        joinerHeld = false
    }

    /// 1文字を判定し、通す物を out へ足す。C0・C1・DEL は渡さない（呼ぶ側が先に分ける）
    mutating func write(_ s: Unicode.Scalar, _ out: inout [UInt8]) {
        if s.value < 0x7F {   // 速い道。ASCII は、前の字とつながらない
            cell.removeAll(keepingCapacity: true)
            cell.append(s)
            joinerHeld = false
            out.append(UInt8(s.value))
            return
        }
        if s.value == 0x200D {   // ZWJ で終わったマスを残さない（残すと、後から来た絵文字が、離れたマスにつながる）
            joinerHeld = stackable
            return
        }
        if Self.attaches(s) {
            joinerHeld = false
            guard stackable, cell.count < maxScalars, register(cell + [s]) else { return }
            cell.append(s)
            Self.emit(s, &out)
            return
        }
        if joinerHeld, cell.count + 2 <= maxScalars {
            let joiner: Unicode.Scalar = "\u{200D}"
            let joined = cell + [joiner, s]
            if Self.isOneCharacter(joined), register(cell + [joiner]), register(joined) {
                cell = joined
                joinerHeld = false
                Self.emit(joiner, &out)
                Self.emit(s, &out)
                return
            }
        }
        joinerHeld = false
        let shown: Unicode.Scalar = s.value > 0xFFFF && !register([s]) ? "\u{FFFD}" : s
        cell.removeAll(keepingCapacity: true)
        cell.append(shown)
        Self.emit(shown, &out)
    }

    /// 今のマスに重ねてよいか。**国旗の文字には、何も重ねない**: SwiftTerm は2つ続いた国旗の文字を1マスにまとめ、しかも前のマスを位置で見る（間に列があってもまとめる。Terminal.swift:1201-1207）。
    /// 端末に入る字が、ここで覚えている字と変わり、種類を数えられなくなる（国旗だけなら、種類は 26 + 26 × 26 で終わる）
    private var stackable: Bool {
        guard let first = cell.first else { return false }
        return !(0x1F1E6...0x1F1FF).contains(first.value)
    }

    /// 端末の表に入る字として数える。もう数えた字か、上限の内なら true
    private mutating func register(_ scalars: [Unicode.Scalar]) -> Bool {
        var hasher = Hasher()
        for s in scalars { hasher.combine(s.value) }
        let key = hasher.finalize()
        if kinds.contains(key) { return true }
        guard kinds.count < maxKinds else { return false }
        kinds.insert(key)
        return true
    }

    /// 新しいマスを取らない文字か。SwiftTerm が幅 0 とする物の全部（Utilities.swift の columnWidth）と、前の字とつなごうとする物（Terminal.swift:1181-1185）
    static func attaches(_ s: Unicode.Scalar) -> Bool {
        let p = s.properties
        switch p.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark, .lineSeparator, .paragraphSeparator: return true
        case .format: return s.value != 0xAD   // 幅 1 の書式文字は、U+00AD だけ
        default: break
        }
        return p.isEmojiModifier || p.canonicalCombiningClass != .notReordered || p.isVariationSelector
            || (0x1160...0x11FF).contains(s.value) || (0xD7B0...0xD7FF).contains(s.value)   // ハングルの中声・終声
    }

    private static func isOneCharacter(_ scalars: [Unicode.Scalar]) -> Bool {
        var text = String.UnicodeScalarView()
        text.append(contentsOf: scalars)
        return String(text).count == 1
    }

    private static func emit(_ s: Unicode.Scalar, _ out: inout [UInt8]) {
        out.append(contentsOf: UTF8.encode(s)!)   // Unicode.Scalar は、いつも UTF-8 で書ける
    }
}
