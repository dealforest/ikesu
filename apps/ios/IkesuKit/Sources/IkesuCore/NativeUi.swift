import Foundation
import IkesuProtocol
/// PC の画面の、ikesu のメニューとダイアログの合図（OSC 7767）を、画面のバイト列から切り出す。
/// 合図は ESC ] 7767 ; ikesu-ui ; <base64 の JSON> BEL。途中で切れた列は次の呼び出しまで持つ。
/// 合図の中身は画面に出さない（長すぎると端末の OSC の上限を超えて、文字として描かれてしまう）。
public struct NativeUiScanner {
    /// 合図1回分の上限（base64 の文字数）。ちょうどは通し、1超えは捨てる（捨てた分は画面にも出さない）。
    public static let max = 1024 * 1024
    private static let prefix: [UInt8] = Array("\u{1B}]7767;ikesu-ui;".utf8)

    private var inside = false          // 合図の中（BEL を待っている）
    private var dropping = false        // 上限を超えたので、BEL まで捨てる
    private var matched = 0             // 合図の入口の途中まで合った数（次の呼び出しへ持ち越す）
    private var pending: [UInt8] = []   // 合図の base64 の部分

    public init() {}

    /// バイト列を読み、見つかった合図（JSON オブジェクトのもの）と、画面に出すバイト列を返す。
    public mutating func scan(_ bytes: Data) -> (signals: [JSONValue], screen: Data) {
        var found: [JSONValue] = []
        var screen: [UInt8] = []
        screen.reserveCapacity(bytes.count)
        for b in bytes {
            if inside {
                if b == 0x07 {
                    inside = false
                    if !dropping, let signal = Self.signalObject(pending) { found.append(signal) }
                    dropping = false
                    pending.removeAll(keepingCapacity: true)
                } else if !dropping {
                    if pending.count < Self.max {
                        pending.append(b)
                    } else {
                        dropping = true
                        pending.removeAll(keepingCapacity: true)
                    }
                }
                continue
            }
            if b == Self.prefix[matched] {
                matched += 1
                if matched == Self.prefix.count {
                    inside = true
                    matched = 0
                    pending.removeAll(keepingCapacity: true)
                }
                continue
            }
            if matched > 0 {
                // 入口の途中で外れたら、持っていた分を画面へ戻す。外れた字が ESC なら、新しい入口の始まり。
                screen.append(contentsOf: Self.prefix[0..<matched])
                matched = 0
                if b == Self.prefix[0] {
                    matched = 1
                    continue
                }
            }
            screen.append(b)
        }
        return (found, Data(screen))
    }

    /// base64 を読み、JSON のオブジェクトにする。読めなければ nil（合図は捨てる）。
    /// base64 の中の、標準の文字以外（空白・改行・`=`）は読まず、詰め（`=`）が無くても読む（Java の MIME 復号と同じ）。
    private static func signalObject(_ bytes: [UInt8]) -> JSONValue? {
        guard let data = decodeBase64(bytes) else { return nil }
        // 不正な UTF-8 は置き換え文字にする（Kotlin の String(bytes, UTF_8) と同じ）。
        let text = String(decoding: data, as: UTF8.self)
        guard let value = try? JSONValue(parsing: Data(text.utf8)), case .object = value else { return nil }
        return value
    }

    private static func decodeBase64(_ bytes: [UInt8]) -> Data? {
        var clean: [UInt8] = []
        clean.reserveCapacity(bytes.count + 3)
        for b in bytes where isBase64Character(b) { clean.append(b) }
        guard clean.count % 4 != 1 else { return nil }   // 文字が1つ余る列は、どう詰めても読めない
        while clean.count % 4 != 0 { clean.append(UInt8(ascii: "=")) }
        return B64.stdDecode(String(decoding: clean, as: UTF8.self))
    }

    private static func isBase64Character(_ b: UInt8) -> Bool {
        switch b {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "+"), UInt8(ascii: "/"):
            return true
        default:
            return false
        }
    }
}
public struct TerminalPaneRect: Equatable, Sendable {
    public let left, top, right, bottom: Int
    public init(left: Int, top: Int, right: Int, bottom: Int) {
        self.left = left
        self.top = top
        self.right = right
        self.bottom = bottom
    }
    /// 端のセルは含まない（右と下は外）。
    public func contains(x: Int, y: Int) -> Bool {
        x >= left && x < right && y >= top && y < bottom
    }
}
/// ペインの中の1点（PC の付けた番号と、その中のどの辺りか）。画面の大きさが変わっても、同じペインの同じ辺りを指す
public struct TerminalPanePlace: Equatable, Sendable {
    fileprivate let id: Int64
    fileprivate let x, y: Double   // 0 より大きく 1 より小さい割合（マスの真ん中）
}
public struct TerminalPaneLayout: Equatable, Sendable {
    private struct Pane: Equatable {
        let id: Int64   // PC が付けた番号。無ければ -1（位置だけは使える）
        let rect: TerminalPaneRect
    }
    private let cols: Int
    private let rows: Int
    private let panes: [Pane]
    private let spaceName: String?
    /// PC が、スペースの一覧を見せているか。幅の狭い画面では、全面に出る一覧が開いている時。広い画面では、左に並ぶ一覧がある時も true
    public let spacesVisible: Bool
    /// PC が、スマホ用の形で描いた配置か。左下と右下の角のペインが、画面の下の端まで届いているかで見分ける（枠のあるペインは、端から1つ内側）。
    /// 広い画面用は、いちばん下の1行が操作の行なので、どんな分け方でも届かない（余白の合計では見分けられない: 小さなペインには枠が付かず、同じ余白になる分け方がある）。範囲の無い配置は false（分からない）
    public var isPhoneShaped: Bool {
        guard rows > 3 else { return false }   // 広い画面用でも、3行以下なら操作の行が無い
        func reaches(_ side: (TerminalPaneRect) -> Int) -> Bool {
            func has(_ inset: Int, _ bottom: Int) -> Bool { panes.contains { side($0.rect) == inset && $0.rect.bottom == bottom } }
            // 枠のあるペインは (1, 下から1)。広い画面用で、幅1の枠の無いペインの隣が同じ位置に来る時は、(0, 下から1) も一緒にある
            return has(0, rows) || (has(1, rows - 1) && !has(0, rows - 1))
        }
        return reaches { $0.left } && reaches { cols - $0.right }
    }
    /// PC から届く大きさと、ペインの範囲。cols・rows が Int32 の範囲の外、0 以下、ペインの数が cols×rows を超える、のどれかなら、空の配置。
    /// 範囲の外のペインは1つずつ捨てる（ほかは残す）。
    public static func decode(_ signal: JSONValue) -> TerminalPaneLayout {
        let cols = dimension(signal, "cols")
        let rows = dimension(signal, "rows")
        var panes: [Pane] = []
        if cols > 0, rows > 0, let raw = signal["panes"]?.arrayValue, raw.count <= cols * rows {
            for item in raw {
                guard case .object = item else { continue }
                let x = item.int("x", -1)
                let y = item.int("y", -1)
                let w = item.int("w", 0)
                let h = item.int("h", 0)
                guard x >= 0, x < Int64(cols), y >= 0, y < Int64(rows),
                      w >= 1, w <= Int64(cols) - x, h >= 1, h <= Int64(rows) - y else { continue }
                panes.append(Pane(id: item.int("id", -1), rect: TerminalPaneRect(left: Int(x), top: Int(y), right: Int(x + w), bottom: Int(y + h))))
            }
        }
        let space = signal["space"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        return TerminalPaneLayout(cols: cols, rows: rows, panes: panes, spaceName: space?.isEmpty == false ? space : nil,
                                  spacesVisible: signal["spaces"]?.boolValue ?? false)
    }

    /// Int32 の範囲に入る数だけ通す。外や無い物は -1（その配置は空になる）。
    private static func dimension(_ signal: JSONValue, _ key: String) -> Int {
        let n = signal.int(key, -1)
        guard n >= Int64(Int32.min), n <= Int64(Int32.max) else { return -1 }
        return Int(n)
    }

    /// 端末の大きさが合うときだけ、その位置のペインを返す（1つに決まるときだけ）。
    public func paneAt(cols: Int, rows: Int, x: Int, y: Int) -> TerminalPaneRect? {
        guard self.cols == cols, self.rows == rows else { return nil }
        return paneAt(x: x, y: y)?.rect
    }

    /// PC がこの配置で描いた画面の大きさ
    public var size: (cols: Int, rows: Int) { (cols, rows) }
    /// ペインの範囲が無い（PC の画面に、通知やメニューなどが重なっている）
    public var isEmpty: Bool { panes.isEmpty }

    /// 前の配置から、並べ直した物か。PC は大きさが変わると、並べ直す前に1度、新しい大きさと前の範囲（はみ出す物は除く）を知らせる。その知らせと、範囲の無い知らせは false
    public func moved(from old: TerminalPaneLayout?) -> Bool {
        !panes.allSatisfy { old?.panes.contains($0) == true }
    }

    /// そのマス（1 から数える）が、どのペインのどの辺りか。ペインの外・番号の無いペインは nil
    public func place(col: Int, row: Int) -> TerminalPanePlace? {
        guard let p = paneAt(x: col - 1, y: row - 1), p.id >= 0 else { return nil }
        return TerminalPanePlace(id: p.id,
                                 x: (Double(col - 1 - p.rect.left) + 0.5) / Double(p.rect.right - p.rect.left),
                                 y: (Double(row - 1 - p.rect.top) + 0.5) / Double(p.rect.bottom - p.rect.top))
    }

    /// 同じ番号のペインの、同じ辺りのマス（1 から数える）。そのペインが無ければ nil
    public func cell(of place: TerminalPanePlace) -> (col: Int, row: Int)? {
        let same = panes.filter { $0.id == place.id }
        guard same.count == 1 else { return nil }
        let r = same[0].rect
        return (r.left + Int(place.x * Double(r.right - r.left)) + 1, r.top + Int(place.y * Double(r.bottom - r.top)) + 1)
    }

    /// その位置のペイン（1つに決まるときだけ）
    private func paneAt(x: Int, y: Int) -> Pane? {
        let hits = panes.filter { $0.rect.contains(x: x, y: y) }
        return hits.count == 1 ? hits[0] : nil
    }

    /// スペース名（PC が送らなければ nil）。
    public var space: String? { spaceName }
}

/// PC が、どの幅（列）までスマホ用の形で描くか。境目は PC の設定（mobile_width_threshold）で替わるので、決め打ちせず、届いた配置で覚える
public struct PhoneLayoutWidth: Equatable, Sendable {
    /// PC の設定の、既定の境目
    public static let usual = 64
    private var phone: Int?   // スマホ用で描いた、いちばん広い幅
    private var wide: Int?    // 広い画面用で描いた、いちばん狭い幅
    public init() {}

    /// 並べ直した後の配置で覚える（範囲の無い配置では、何も分からない）。食い違ったら（PC の設定が替わった）、新しい方を取る
    public mutating func learn(_ drawn: TerminalPaneLayout) {
        guard !drawn.isEmpty else { return }
        let cols = drawn.size.cols
        if drawn.isPhoneShaped {
            phone = max(phone ?? 0, cols)
            if let known = wide, known <= cols { wide = nil }
        } else {
            wide = min(wide ?? .max, cols)
            if let known = phone, known >= cols { phone = nil }
        }
    }

    /// この幅を、PC がスマホ用の形で描くと言えるか。スマホ用を1度も見ていなければ false。
    /// 見た幅より広くても、既定の境目までは、広い形を見ていない限り true（一覧を開いたまま文字を小さくすると、範囲の無いまま幅だけが広がる）
    public func covers(_ cols: Int) -> Bool {
        guard cols > 0, let phone else { return false }
        return cols <= phone || (cols <= Self.usual && cols < wide ?? .max)
    }
}
public struct NativeMenuItem: Equatable, Sendable {
    /// **title は、合図の一覧の `title`（メニューの題。行の JSON には無いので、decode が全部の行に同じ値を入れる）**。題だけが違う別の一覧の行には、row(for:from:) が当たらない（K/ScreenActivity.kt:862, 909）。status は2行目に、detail の後ろへ空白2つで続けて出す（K/ScreenActivity.kt:902）。行の照合（NativeMenu.row）には使わない
    public let title, label, detail, status: String
    /// 一覧の中の番号（0 から。decode が入れる）。**同じ文字の行が2つあっても、押した行が分かる**
    public let index: Int
    public let separator, disabled: Bool
    public init(title: String, label: String, detail: String, status: String = "", separator: Bool, disabled: Bool, index: Int) {
        self.title = title
        self.label = label
        self.detail = detail
        self.status = status
        self.separator = separator
        self.disabled = disabled
        self.index = index
    }
}
public struct NativeMenu: Equatable, Sendable {
    public let title: String
    public let items: [NativeMenuItem]
    public let selected: Int
    public let filterable: Bool
    public init(title: String, items: [NativeMenuItem], selected: Int, filterable: Bool) {
        self.title = title
        self.items = items
        self.selected = selected
        self.filterable = filterable
    }
    /// 同じか。自動で作られる == は、行ごとに同じ題名を比べ直す（長い題名 × 行の数になる。@Observable も、値を入れるたびに == を呼ぶ）ので、題名を1回だけ比べる関数を通す
    public static func == (a: NativeMenu, b: NativeMenu) -> Bool {
        a.selected == b.selected && a.sameExceptSelection(as: b)
    }
    /// kind が "menu" の合図だけ読む。行が JSON のオブジェクトでなければ、空の行として数える（Kotlin の JSONObject() と同じ）。
    public static func decode(_ signal: JSONValue) -> NativeMenu? {
        guard sameText(signal.string("kind"), "menu") else { return nil }
        let title = signal.string("title")
        let items = signal.array("items").enumerated().map { index, row in
            NativeMenuItem(title: title,
                           label: row.string("label"),
                           detail: row.string("detail"),
                           status: row.string("status"),
                           separator: row.bool("separator"),
                           disabled: row.bool("disabled"),
                           index: index)
        }
        return NativeMenu(title: title,
                          items: items,
                          selected: Int(clamping: signal.int("sel", -1)),
                          filterable: signal.bool("filterable"))
    }
    /// **行の対応づけの、ただ1つの関数**: old（前の一覧）の行 item が、この一覧の何番目か。**この一覧の並び（全部の行の、題名・ラベル・詳細・区切り・無効）が old と全部同じなら、番号で**（item.index。同じ文字の行が並んでいても、押した行・選んでいた行が分かる）。
    /// **違えば、中身で**（題名・ラベル・詳細が同じで、区切りでも無効でもない行。K/ScreenActivity.kt:891-935）: ちょうど1つならその番号。**0・2つ以上なら nil**（呼ぶ側は「目当ての行が無くなった」と同じ扱い）
    public func row(for item: NativeMenuItem, from old: NativeMenu) -> Int? {
        if sameRows(as: old) {
            return items.indices.contains(item.index) ? item.index : nil
        }
        // 題名はメニューごとに1回だけ比べる（行ごとには比べない。decode の行は、いつもメニューの題名と同じ）
        let titleOfItem = sameText(title, item.title)
        let sharesTitle = rowsShareMenuTitle
        let hits = items.indices.filter { i in
            let row = items[i]
            let titleSame = sharesTitle ? titleOfItem : sameText(row.title, item.title)
            return !row.separator && !row.disabled && titleSame && sameText(row.label, item.label) && sameText(row.detail, item.detail)
        }
        return hits.count == 1 ? hits[0] : nil
    }
    /// 選んでいる行（selected）以外が全部同じか（出し直しかどうかの判定に使う）。題名はメニューごとに1回だけ比べる
    /// （行が題名と同じ時だけ。行ごとには比べない）。行の題・ラベル・詳細・状態・番号・区切り・無効と、絞り込みの印を比べる。
    /// 文字は sameText で比べる（自動の == と違い、正準等価だけの違いも違うと見る）
    public func sameExceptSelection(as old: NativeMenu) -> Bool {
        guard filterable == old.filterable, items.count == old.items.count, sameText(title, old.title) else { return false }
        let titlesSame: Bool? = rowsShareMenuTitle && old.rowsShareMenuTitle ? true : nil   // 題名は上で比べた。行の題も同じ（両方とも題名と同じ）
        return zip(items, old.items).allSatisfy { a, b in
            (titlesSame ?? sameText(a.title, b.title)) && sameText(a.label, b.label) && sameText(a.detail, b.detail)
                && sameText(a.status, b.status) && a.index == b.index && a.separator == b.separator && a.disabled == b.disabled
        }
    }
    /// 行の並びが同じか（status と selected は見ない）。題名は、両方の一覧で行が題名と同じ時だけ、メニューごとに1回比べる。
    private func sameRows(as old: NativeMenu) -> Bool {
        guard items.count == old.items.count else { return false }
        let titlesSame: Bool? = rowsShareMenuTitle && old.rowsShareMenuTitle ? sameText(title, old.title) : nil
        return zip(items, old.items).allSatisfy { a, b in
            (titlesSame ?? sameText(a.title, b.title)) && sameText(a.label, b.label) && sameText(a.detail, b.detail) && a.separator == b.separator && a.disabled == b.disabled
        }
    }
    /// 全部の行の題名が、メニューの題名と同じか（decode の行は、いつもそう。同じ文字の保存は、比べるのが速く済む）
    private var rowsShareMenuTitle: Bool {
        items.allSatisfy { sameText($0.title, title) }
    }
    /// filterable の手元の絞り込み。**ラベルか詳細の部分一致、大文字と小文字を区別しない**（K/ScreenActivity.kt:918-931）。query が空なら全部。**返す行は、元の行そのまま（index は、元の一覧の番号のまま。行を作り直さない）** = 絞り込んで押した行が、row(for:from:) で正しい番号になる。区切りの行は、絞り込み中は出さない。
    /// 検索語は1回だけ小文字にして印の列にし、部分一致は KMP（行の長さ＋検索語の長さに比例する）で探す。
    public func filtered(_ query: String) -> [NativeMenuItem] {
        if query.isEmpty { return items }
        let needle = FoldedNeedle(query)
        return items.filter { row in
            !row.separator && (needle.occurs(in: row.label) || needle.occurs(in: row.detail))
        }
    }
}
public struct NativeDialog: Equatable, Sendable {
    public let title, message: String
    public let input: String?
    public let noButtons, continueOnly: Bool
    public let confirm, cancel: String   // 合図の confirm・cancel（PC が付けたボタンの名前。空のこともある）
    public let detail: String   // 合図の detail（message は、detail と lines をつないだ物）。sameQuestion が使う
    /// **決定のボタンの文字。confirm が空なら nil = 決定のボタンを出さない**（「OK」「続ける」で埋めない。Android は埋める = K/ScreenActivity.kt:947。PC の側で、confirm が空のダイアログは Enter が効かない: 削除中の進み具合・暴走検知。押せると、合図が来ずに3秒で画面が開き直り、削除が途中で止まる）
    public var confirmLabel: String? { confirm.isEmpty ? nil : confirm }
    /// **「同じ問い」か: 題・confirm・cancel・noButtons・continueOnly・input の有る無しが、全部同じ。入力欄（input）のあるダイアログだけ、detail も比べる**（断られた時に detail が変わるのは、入力欄のある物だけ。入力欄の無い物の detail は、PC が画面の幅に合わせて切り詰めるので、同じ問いでも変わる。input の文字と lines は見ない）。ScreenSession が、答えた・取り消した後の合図を「打ち込みの途中」と「新しい物」に分けるのに使う
    public func sameQuestion(as other: NativeDialog) -> Bool {
        guard sameText(title, other.title), sameText(confirm, other.confirm), sameText(cancel, other.cancel),
              noButtons == other.noButtons, continueOnly == other.continueOnly,
              (input == nil) == (other.input == nil) else { return false }
        return input == nil || sameText(detail, other.detail)
    }
    public enum Action: Equatable, Sendable { case confirm, cancel }
    /// **「閉じる操作」か（判定は、ここ1つ）**: .cancel → cancel の文字が back でなければ true（空 = 「やめる」も true）。.confirm → confirm の文字が close か cancel なら true。**文字は、PC の付けたまま比べる**（小文字。前後の空白は無い）。使うのは ScreenSession の confirmDialog・cancelDialog だけ
    public func closes(_ action: Action) -> Bool {
        switch action {
        case .cancel: return !sameText(cancel, "back")
        case .confirm: return sameText(confirm, "close") || sameText(confirm, "cancel")
        }
    }
    public var cancelLabel: String { cancel.isEmpty ? "やめる" : cancel }    // cancel が空でなければそれ。空なら「やめる」（K/ScreenActivity.kt:956）
    public init(title: String, message: String, input: String?, noButtons: Bool, continueOnly: Bool, confirm: String = "", cancel: String = "", detail: String = "") {
        self.title = title
        self.message = message
        self.input = input
        self.noButtons = noButtons
        self.continueOnly = continueOnly
        self.confirm = confirm
        self.cancel = cancel
        self.detail = detail
    }
    /// kind が "dialog" の合図だけ読む。lines の文字でない行は空として捨てる。input は、無い・null なら nil（入力欄なし）。
    public static func decode(_ signal: JSONValue) -> NativeDialog? {
        guard sameText(signal.string("kind"), "dialog") else { return nil }
        let detail = signal.string("detail")
        let lines = signal.array("lines").map { $0.stringValue ?? "" }
        let message = ([detail] + lines).filter { !$0.isEmpty }.joined(separator: "\n")
        let rawInput = signal["input"]
        let input: String? = rawInput == nil || rawInput == .null ? nil : (rawInput?.stringValue ?? "")
        return NativeDialog(title: signal.string("title"),
                            message: message,
                            input: input,
                            noButtons: signal.bool("no_buttons"),
                            continueOnly: signal.bool("continue_only"),
                            confirm: signal.string("confirm"),
                            cancel: signal.string("cancel"),
                            detail: detail)
    }
    /// **改行（CR・LF）は、続いた分をまとめて空白1つに替え**、その後で、ほかの制御文字（C0・DEL・C1）を除く（K/ScreenActivity.kt:951）
    public static func sanitizeInput(_ text: String) -> String {
        var joined = String.UnicodeScalarView()
        var inNewlines = false
        for scalar in text.unicodeScalars {
            if scalar == "\r" || scalar == "\n" {
                if !inNewlines {
                    joined.append(" ")
                    inNewlines = true
                }
                continue
            }
            inNewlines = false
            joined.append(scalar)
        }
        var out = String.UnicodeScalarView()
        for scalar in joined where !isControl(scalar.value) {
            out.append(scalar)
        }
        return String(out)
    }

    private static func isControl(_ v: UInt32) -> Bool {
        v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v)
    }
}
/// Kotlin と同じ（K/NativeUi.kt:93-102）。ふつうの行は (false, false)。区切りの行と無効な行は飛ばして数える
public enum MenuKeys {
    /// 1歩の鍵。to が区切りか無効な行、または範囲の外なら nil。from と to が同じなら Enter（13）、違えば下（to が後ろ）か上の矢印。
    public static func step(items: [(separator: Bool, disabled: Bool)], from: Int, to: Int) -> Data? {
        guard items.indices.contains(to), !items[to].separator, !items[to].disabled else { return nil }
        if from == to { return Data([13]) }
        return Data((to > from ? "\u{1B}[B" : "\u{1B}[A").utf8)
    }
}

/// 文字の同じかどうか。Swift の == は、結合文字の付き方が違う同じ見た目を同じと見るので、印（スカラー）の列で比べる（PC 側の文字列と同じ単位）。
/// 同じ記憶の場所・同じ長さの文字は、同じ印の列なので、比べずに同じと返す（同じ題名を行ごとに比べても、速く済む）。
fileprivate func sameText(_ a: String, _ b: String) -> Bool {
    if a.utf8.count == b.utf8.count, sharesStorage(a, b) { return true }
    return a.unicodeScalars.elementsEqual(b.unicodeScalars)
}

/// 2つの文字の中身が、同じ記憶の場所にあるか。両方の中身を同時に開いて比べる（短い文字は、開くたびに別の一時の場所に写されるので、開いた後の番地は比べない）
fileprivate func sharesStorage(_ a: String, _ b: String) -> Bool {
    var same = false
    _ = a.utf8.withContiguousStorageIfAvailable { pa in
        _ = b.utf8.withContiguousStorageIfAvailable { pb in
            same = pa.baseAddress != nil && pa.baseAddress == pb.baseAddress
        }
    }
    return same
}

/// 検索語（小文字にして印の列にしたもの）と、その部分一致の表（KMP）。一覧の絞り込みで、検索語は1回だけ作る。
/// 部分一致は、大文字と小文字を区別せず、結合文字で見落とさないよう、小文字にした印の列で探す（Kotlin の contains と同じ単位）。
fileprivate struct FoldedNeedle {
    private let pattern: [Unicode.Scalar]
    private let failure: [Int]

    init(_ query: String) {
        pattern = Array(query.lowercased().unicodeScalars)
        var table = [Int](repeating: 0, count: pattern.count)
        var k = 0
        if pattern.count > 1 {
            for i in 1..<pattern.count {
                while k > 0 && pattern[i] != pattern[k] { k = table[k - 1] }
                if pattern[i] == pattern[k] { k += 1 }
                table[i] = k
            }
        }
        failure = table
    }

    /// text（小文字にして見る）の中に、検索語が出てくるか。検索語が空なら、いつも true
    func occurs(in text: String) -> Bool {
        guard !pattern.isEmpty else { return true }
        var k = 0
        for c in text.lowercased().unicodeScalars {
            while k > 0 && c != pattern[k] { k = failure[k - 1] }
            if c == pattern[k] { k += 1 }
            if k == pattern.count { return true }
        }
        return false
    }
}
