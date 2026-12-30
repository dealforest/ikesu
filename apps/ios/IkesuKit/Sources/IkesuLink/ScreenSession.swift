import Foundation
import Observation
import IkesuProtocol
import IkesuCore

/// 今見ている PC の画面（設計 7.6）。画面の番号・開く応答待ち・送り先の番号・合図（メニュー・ダイアログ）・預かったファイルを持つ。
/// 画面が読む値は @Observable の中に置き、関数を入れる項目には @ObservationIgnored を付ける。
@MainActor @Observable public final class ScreenSession {
    @ObservationIgnored private let connections: ConnectionManager
    @ObservationIgnored private let clock: any Clock<Duration>
    /// 時計の始まりからの経過（5秒以内の判定に使う。待ちは作らない）
    @ObservationIgnored private let elapsed: @Sendable () -> Duration

    public init(connections: ConnectionManager, clock: any Clock<Duration> = ContinuousClock()) {
        self.connections = connections
        self.clock = clock
        self.elapsed = Self.elapsedFunction(clock)
    }

    public private(set) var source: String?   // 今見ている PC（登録の UUID）
    public private(set) var screenId: Int?
    public func isOpening(source: String) -> Bool { opening[source] != nil }   // その PC が「開く応答待ち」か（登録 ID ごと）
    public private(set) var displayable: Bool = true   // 表示できる大きさか（初めは true）
    public private(set) var hasLastScreen: Bool = false   // 端末に、今見ている PC の最後の画面が残っている
    public private(set) var manualReopenRequired: Bool = false   // 「利用者が押すまで自動で開かない」印
    public private(set) var terminalReplyAllowed: Bool = false
    public private(set) var menu: NativeMenu?   // 進めている最中は nil
    /// メニュー・ダイアログを出した回の番号（2つで1つ）。中身が替わって出た時に進む
    public private(set) var nativeShownID: Int?
    public private(set) var dialog: NativeDialog?   // 進めている最中は nil
    /// 「進めている最中」。PC のメニュー・ダイアログへキーを送り、PC の合図を待っている
    public private(set) var progressing: Bool = false
    @ObservationIgnored public var onProgressTimedOut: (() -> Void)?
    public private(set) var panes: TerminalPaneLayout?   // ペインの範囲。最後の画面と一緒に残し、端末を作り直すとき（onReset）に捨てる
    /// PC の画面の全面に、スペースの一覧が開いている（スマホ用の形の画面だけ。左に並ぶ一覧は数えない）。
    /// 一覧の間はペインの範囲が空で届くが、左に一覧が並ぶ画面でも、小窓や通知が重なると同じ形で届く。そこで、スマホ用の形だと分かっている幅の時だけ数える。
    /// **分からない時は false**（数え違えると、打てるのに入力欄が隠れる）
    public private(set) var spacesOpen: Bool = false
    /// PC がスマホ用の形で描いた幅（列）の、いちばん広い物。境目の幅は PC の設定（mobile_width_threshold）で替わるので、決め打ちせず、届いた配置で覚える
    private var phoneCols: Int?
    /// 今の画面を、PC がスマホ用の形で描いているか（一覧が重なっている間も、前に見た配置で分かる）
    public var isPhoneLayout: Bool {
        guard let cols = panes?.size.cols, cols > 0, let phoneCols else { return false }
        return cols <= phoneCols
    }
    @ObservationIgnored public var onScreenBytes: ((Data) -> Void)?   // 合図を除き、守りを通した後。端末へ feed する
    /// 今の端末の列・行と、1マスの大きさ（点）。守りが、画像の大きさの上限と、元の大きさのまま置く画像のマスの数に使う。**PC に知らせる大きさ（viewSize）とは別**: 狭すぎて知らせない間（E24）も、届いた物は端末に出る
    @ObservationIgnored public var terminalGrid: (() -> (cols: Int, rows: Int, cell: (width: Double, height: Double)))?
    @ObservationIgnored public var outputOverflowed: (() -> Bool)?   // onScreenBytes の後に見る。端末に出し切れない量が溜まった
    @ObservationIgnored public var onReset: (() -> Void)?   // 端末を作り直す（呼ぶのはこのクラスだけ）
    @ObservationIgnored public var onFileSaved: ((String) -> Void)?   // 今の画面の screen_file_saved を受けた時だけ
    /// 開く応答待ちの間に預かったファイルを、送れずに手放した時に、1回呼ぶ（理由の全部は、ここで手放す1か所に並べる）
    @ObservationIgnored public var onHeldFileDropped: (() -> Void)?
    /// 保存の知らせが来ていないファイルの数（増やす・減らす・0 にする所は、ここ1か所に並べる）:
    ///   増やす（1）= screen_file を送る列に積めた。
    ///   減らす（1）= 今の画面の screen_file_saved・fileSaveFailed（どちらも、fileRepliesUnclear が立っていない時だけ）。
    ///   0 にする = fileReplyUnclear が true を返した時、画面の番号が消えた時（0 でなければ onFilesUnconfirmed を1回）。
    public private(set) var unconfirmedFiles: Int = 0
    public enum FileProgress: Equatable, Sendable { case waitingOpen(name: String), sending(name: String) }
    public private(set) var fileProgress: FileProgress?
    /// input の戻り値。sent = 1通でも積めた、held = 判定で止めた（何も送らない）、failed = 送り先が無い・1通も積めない
    public enum InputResult: Equatable, Sendable { case sent, held, failed }
    /// openFailed の戻り値。failed = 捨てる印の無い応答待ちを解いた（手動で開く印を立てる）、discarded = 捨てる印つきを解いた、notOpening = 応答待ちでなかった
    public enum OpenFailure: Equatable, Sendable { case failed, discarded, notOpening }
    /// handle の戻り値（呼ぶ側が帯・一時の知らせを出す）
    public enum Notice: Equatable, Sendable { case opened, closedReopening, closedNeedsManualReopen, openDataOverflow, outputOverflow }
    /// 保存の知らせが来ていないファイルがあるまま画面の番号が消えた時に、1回呼ぶ（数は 0 に戻す。送り直さない）
    @ObservationIgnored public var onFilesUnconfirmed: (() -> Void)?
    /// 「返事の対応が分からない」印（画面の番号が消える時まで下りない）
    public private(set) var fileRepliesUnclear: Bool = false

    // MARK: 内部の状態（画面が読まない物）

    /// PC ごとの開く応答待ち
    private struct Opening {
        let generation: Int
        var discard = false   // 「捨てる」の印
        var early: [(screen: Int, bytes: Data)] = []   // 先に届いた screen_data
        var earlyBytes = 0
        var earlyClosed: [Int] = []   // 先に閉じた番号（4つまで）

        /// 先に届いた片を足す。空の片は持たない（量も数も増やさない）
        mutating func appendEarly(screen n: Int, bytes: Data) {
            guard !bytes.isEmpty else { return }
            early.append((n, bytes))
            earlyBytes += bytes.count
        }
    }
    private var opening: [String: Opening] = [:]
    /// 試験用（internal）: 応答より先に届いて、取っておいている片の数
    func earlyPieceCountForTest(source: String) -> Int { opening[source]?.early.count ?? 0 }
    @ObservationIgnored private var openToken = 0   // 送り先の番号
    @ObservationIgnored private var visible = true
    @ObservationIgnored private var current: (cols: Int, rows: Int)?   // 今の大きさ（分からない時は nil）
    @ObservationIgnored private var lastSent: (cols: Int, rows: Int)?
    @ObservationIgnored private var sizeWait: Task<Void, Never>?
    /// 大きさを替える知らせを送ってからの時間。PC が並べ直したのを確かめたら nil
    @ObservationIgnored private var sinceResize: (@Sendable () -> Duration)?
    /// 大きさを替える知らせを送った時の、ペインの範囲
    @ObservationIgnored private var panesBeforeResize: TerminalPaneLayout?
    /// 大きさを替える知らせを送った回数（操作の途中で変わったかを見る）
    @ObservationIgnored public private(set) var resizeCount = 0
    /// PC が、送った大きさでペインを並べ直したか。pending = 知らせ（panes）を待っている。
    /// unknown = 1秒待っても来ない（PC の画面に何か重なっている間は来ない）・範囲を知らせない PC
    public enum Redraw: Equatable, Sendable { case done, pending, unknown }
    public var redraw: Redraw {
        guard let sinceResize else { return .done }
        return panes != nil && sinceResize() < .seconds(1) ? .pending : .unknown
    }
    @ObservationIgnored private var progressTimer: Task<Void, Never>?
    @ObservationIgnored private var scanner = NativeUiScanner()
    @ObservationIgnored private var filter = TerminalInputFilter()
    @ObservationIgnored private var held: (name: String, data: Data)?
    @ObservationIgnored private var acceptedAt: Duration?
    @ObservationIgnored private var openedGenerations: [String: Int] = [:]
    @ObservationIgnored private var progress: Progress?   // progressing と一緒に、begin・endProgress の2つだけが変える
    @ObservationIgnored private var shownCounter = 0
    /// 進めている最中の中身。送り先は、始めた時の物を使い続ける（番号が進んだら、続きは送らない）
    private struct Progress {
        enum Step {
            /// item = 押した行、sent = 最後のキーを送った時の一覧（item は、いつも sent の中の行）、enter = Enter を試みた後
            case menu(item: NativeMenuItem, sent: NativeMenu, enter: Bool)
            /// 閉じない決定・取り消し。typed = 入力欄に答えた後だけ、最後に見た合図の input（ほかは nil）
            case dialog(sent: NativeDialog, typed: String?)
            /// 閉じる操作（Esc を送った）。空の合図か、3秒でだけ終わる
            case closing
        }
        let target: SendTarget
        var step: Step
        var refused: Bool   // 続きを列に積めなかった
    }
    private static let esc = Data([0x1B])

    private static let sendLimit = 65_536
    private static let unbrokenLimit = 2 * 1024 * 1024
    private static let earlyClosedLimit = 4

    private static func elapsedFunction<C: Clock>(_ clock: C) -> @Sendable () -> Duration where C.Duration == Duration {
        let origin = clock.now
        return { origin.duration(to: clock.now) }
    }

    // MARK: 送り先

    public func currentTarget() -> SendTarget? {
        guard let src = source, displayable, connections.sources[src]?.auth == .operable,
              let gen = connections.sources[src]?.generation else { return nil }
        return SendTarget(source: src, generation: gen, screenId: screenId, openToken: openToken)
    }

    public func isCurrent(_ t: SendTarget) -> Bool {
        guard let src = source, t.source == src, let gen = connections.sources[src]?.generation,
              t.generation == gen, t.openToken == openToken else { return false }
        guard let sid = t.screenId else { return true }   // 画面の番号が無い送り先は、同じ番号で開いた画面にだけ通用する
        return sid == screenId
    }

    // MARK: 状態の判定

    public var acceptsUserInput: Bool { menu == nil && dialog == nil && !progressing }

    /// 利用者から始まる入力の、ただ1つの入口。判定が先（menu・dialog・progressing → .held）、送り先が後（無い・無効・1通も積めない → .failed）。
    @discardableResult public func input(_ data: Data, target: SendTarget? = nil) -> InputResult {
        if !acceptsUserInput { return .held }
        guard let t = target ?? currentTarget() else { return .failed }
        return sendInput(data, target: t).sent > 0 ? .sent : .failed
    }

    public func terminalReply(_ data: Data) -> Bool {
        guard terminalReplyAllowed, let t = currentTarget(), let sid = t.screenId else { return false }
        let kept = TerminalReplyFilter.filter(data)
        guard !kept.isEmpty else { return false }
        return sendChunked(kept, to: t.source) { Outgoing.screenReply(screen: sid, data: $0, beat: $1) }.sent > 0
    }

    public func cellSizeChanged(width: Int, height: Int) {
        _ = terminalReply(Data("\u{1B}[6;\(height);\(width)t".utf8))
    }

    public func sendFile(name: String, data: Data, target: SendTarget) -> Bool {
        guard acceptsUserInput, isCurrent(target), data.count <= Attachment.maxBytes,
              let src = source else { return false }
        if screenId != nil { return sendFileNow(name: name, data: data) }
        // 開く応答待ちの間は、1件だけ預かる（印つきの応答待ちでは預からない）
        guard opening[src] != nil, !manualReopenRequired, held == nil else { return false }
        held = (name, data)
        fileProgress = .waitingOpen(name: name)
        return true
    }

    /// 開いている画面へ、ファイルを1つ送る。積めた時だけ、保存を待つ数を増やす
    private func sendFileNow(name: String, data: Data) -> Bool {
        guard let src = source, let sid = screenId,
              send(Outgoing.screenFile(screen: sid, name: name, data: data, beat: beat(of: src)), to: src) else { return false }
        unconfirmedFiles += 1
        fileProgress = .sending(name: name)
        return true
    }

    public func closingMessage() -> (source: String, message: JSONValue)? {
        guard let src = source, let sid = screenId else { return nil }
        return (src, Outgoing.screenClose(screen: sid))
    }

    // MARK: 大きさ

    public func viewSize(cols: Int, rows: Int) {
        guard displayable else { return }   // 表示できない間は覚えない
        let c = min(max(cols, 20), 300), r = min(max(rows, 10), 200)
        let wasUnknown = current == nil
        if let cur = current, cur.cols == c, cur.rows == r { return }
        current = (c, r)
        if wasUnknown { openIfNeeded() }
        cancelSizeWait()   // 今の大きさが替わった時だけ、200ms を始め直す
        settleSizeWait()
    }

    public func setVisible(_ on: Bool) {
        guard visible != on else { return }
        visible = on
        if on { openIfNeeded() }
        settleSizeWait()
    }

    public func setDisplayable(_ on: Bool) {
        guard displayable != on else { return }
        displayable = on
        if on {
            settleSizeWait()   // 大きさは「まだ分からない」ので、ここでは何も始まらない
            return
        }
        forgetSize()
        dropHeld()
        openToken += 1
    }

    /// 端末の大きさを「まだ分からない」に戻す（E24・端末の付け替えの2つだけ）
    private func forgetSize() {
        current = nil
        lastSent = nil
        cancelSizeWait()
    }

    // MARK: 選ぶ・答える

    public func chooseMenu(item: NativeMenuItem) {
        // 押した行が、今の一覧のその場所に無ければ（描いた後に一覧が替わった）、何も送らない
        guard let m = menu, m.items.indices.contains(item.index), m.items[item.index] == item,
              let key = Self.step(in: m, to: item.index) else { return }
        begin(.menu(item: item, sent: m, enter: Self.selectedRow(m) == item.index), keys: key)
    }

    public func confirmDialog(text: String?) {
        guard let d = dialog, !d.noButtons else { return }
        if d.closes(.confirm) {
            begin(.closing, keys: Self.esc)
        } else if d.input != nil {
            begin(.dialog(sent: d, typed: d.input), keys: Data([0x15]) + Data(NativeDialog.sanitizeInput(text ?? "").utf8) + Data([0x0D]))
        } else {
            begin(.dialog(sent: d, typed: nil), keys: Data([0x0D]))
        }
    }

    public func cancelDialog() {
        guard let d = dialog, !d.noButtons, !d.continueOnly else { return }
        begin(d.closes(.cancel) ? .closing : .dialog(sent: d, typed: nil), keys: Self.esc)
    }

    public func dismissMenu() {
        guard menu != nil else { return }
        begin(.closing, keys: Self.esc)
    }

    // MARK: 開く・開き直す・選び替え・片付け

    public func select(source newSource: String?) {
        guard newSource != source else { return }
        if let old = source { discardOpening(of: old) }
        dropHeld()   // 見ている PC を替える前に手放す
        closeScreen()
        manualReopenRequired = false
        source = newSource
        resetTerminal()
        openIfNeeded()
    }

    public func openFailed(source srcID: String, generation: Int) -> OpenFailure {
        guard let o = opening[srcID], o.generation == generation else { return .notOpening }
        opening[srcID] = nil
        if o.discard {
            if srcID == source { openIfNeeded() }
            return .discarded
        }
        if srcID == source {
            dropHeld()
            manualReopenRequired = true
            cancelSizeWait()
        }
        return .failed
    }

    public func hasOpened(source srcID: String, generation: Int) -> Bool {
        openedGenerations[srcID] == generation
    }

    public func terminalReplaced() {
        if let src = source { discardOpening(of: src) }
        dropHeld()
        closeScreen()
        forgetSize()
        forgetTerminal()
    }

    public func reopen() {
        manualReopenRequired = false
        openToken += 1
        openIfNeeded()
    }

    public func sweep(_ scope: SweepScope) {
        switch scope {
        case .transportLost(let srcID):
            opening[srcID] = nil
            if srcID == source {
                dropHeld()
                screenNumberGone()
            }
        case .machine(let srcID, let reason):
            opening[srcID] = nil
            if reason == .machineRemoved { openedGenerations[srcID] = nil }   // 消した登録の記録を残さない（鍵がかかっただけなら、同じ接続の記録なので残す）
            if srcID == source {
                dropHeld()
                screenNumberGone()
                resetTerminal()
            }
        case .all:
            opening.removeAll()
            dropHeld()
            screenNumberGone()
            resetTerminal()
        }
    }

    // MARK: 返事の照合

    public func fileSaveFailed(source srcID: String) {
        guard srcID == source, screenId != nil else { return }
        countFileReply()
    }

    /// 保存の返事（成功・失敗）を1つ数える。返事の対応が分からない間は、表示だけを消して、数は減らさない
    private func countFileReply() {
        if !fileRepliesUnclear, unconfirmedFiles > 0 { unconfirmedFiles -= 1 }
        refreshFileProgress()
    }

    @discardableResult public func fileReplyUnclear(source srcID: String) -> Bool {
        guard srcID == source, screenId != nil, unconfirmedFiles >= 1 else { return false }
        unconfirmedFiles = 0
        fileRepliesUnclear = true
        refreshFileProgress()
        return true
    }

    public func handle(message: JSONValue, source srcID: String, generation gen: Int) -> Notice? {
        guard connections.sources[srcID]?.generation == gen, let v = ScreenRouting.screenNumber(message) else { return nil }
        let n = Int(clamping: v)
        switch message.string("type") {
        case "screen_opened":
            openedGenerations[srcID] = gen
            return handleOpened(screen: n, source: srcID, generation: gen, message: message)
        case "screen_data":
            return handleData(screen: n, source: srcID, text: message["data"]?.stringValue ?? "")
        case "screen_closed":
            return handleClosed(screen: n, source: srcID, generation: gen)
        case "screen_file_saved":
            if srcID == source, screenId == n {
                countFileReply()
                onFileSaved?(message.string("path"))
            }
            return nil
        default:
            return nil
        }
    }

    // MARK: 内部

    private func handleOpened(screen n: Int, source srcID: String, generation gen: Int, message: JSONValue) -> Notice? {
        guard let o = opening[srcID] else {
            _ = send(Outgoing.screenClose(screen: n), to: srcID)
            return nil
        }
        if o.discard || srcID != source {
            opening[srcID] = nil
            _ = send(Outgoing.screenClose(screen: n), to: srcID)
            if srcID == source { openIfNeeded() }
            return nil
        }
        if o.earlyClosed.contains(n) {
            opening[srcID] = nil
            dropHeld()
            cancelSizeWait()
            manualReopenRequired = true
            return .closedNeedsManualReopen
        }
        // 採用: 応答待ちを解き、今の画面をこの番号に替え終えてから、端末を作り直す（作り直しの中で、端末が大きさを知らせることがある。先に作り直すと、もう1つ開く・前の画面の許可で応答する）
        opening[srcID] = nil
        cancelSizeWait()
        screenId = n
        acceptedAt = elapsed()
        terminalReplyAllowed = message.bool("terminal_reply")
        resetTerminal()
        for part in o.early where part.screen == n {
            guard processScreenBytes(part.bytes) else { return closeOverflowed() }
        }
        if ScreenSizing.shouldSend(hasScreen: true, displayable: displayable, visible: visible, current: current, lastSent: lastSent) {
            sendSizeNow()
        }
        if let h = held {   // 送る直前に、利用者から始まる物の判定をもう一度見る
            if acceptsUserInput, sendFileNow(name: h.name, data: h.data) { held = nil } else { dropHeld() }
        }
        return .opened
    }

    private func handleData(screen n: Int, source srcID: String, text: String) -> Notice? {
        guard srcID == source else { return nil }
        let isOpen = screenId == n
        // 辞書の中の値を直接変える。ここで Opening の写しを持つと、配列の全体を毎回写すので、写しは作らない（量だけ読む）
        let early = opening[srcID].flatMap { $0.discard ? nil : $0.earlyBytes }
        guard isOpen || early != nil else { return nil }
        // 長さだけで上限を超えると分かる物は、復号しない（通信の1通の上限は 128 MB）
        let room = Self.unbrokenLimit - (isOpen ? 0 : early ?? 0)
        let tooLong = text.utf8.count > (room + 2) / 3 * 4
        guard let bytes = tooLong ? Data() : B64.stdDecode(text) else { return nil }
        let fits = !tooLong && bytes.count <= room
        if isOpen { return fits && processScreenBytes(bytes) ? nil : closeOverflowed() }
        guard fits else {
            discardOpening(of: srcID)   // 応答待ちは解かない（解くと次の screen_open が重なる）
            dropHeld()
            manualReopenRequired = true
            return .openDataOverflow
        }
        opening[srcID]?.appendEarly(screen: n, bytes: bytes)
        return nil
    }

    private func handleClosed(screen n: Int, source srcID: String, generation gen: Int) -> Notice? {
        if srcID == source, let sid = screenId, sid == n {
            let age = elapsed() - (acceptedAt ?? elapsed())
            screenNumberGone()   // 最後の画面（hasLastScreen・panes）は残す
            if age <= .seconds(5) {
                dropHeld()
                cancelSizeWait()
                manualReopenRequired = true
                return .closedNeedsManualReopen
            }
            openIfNeeded()
            return .closedReopening
        }
        if var o = opening[srcID] {
            o.earlyClosed.append(n)
            if o.earlyClosed.count > Self.earlyClosedLimit { o.earlyClosed.removeFirst(o.earlyClosed.count - Self.earlyClosedLimit) }
            opening[srcID] = o
        }
        return nil
    }

    /// 1通が大きすぎる・端末に出し切れない量が溜まった: 画面を閉じ、溜まった物と解析の途中を一緒に捨てる（途中だけを捨てると、後の列の意味が変わる）。
    /// 自動では開き直さない（開けば、また同じ量が届く）
    private func closeOverflowed() -> Notice {
        dropHeld()
        closeScreen()
        manualReopenRequired = true   // 作り直しより先（作り直した端末が大きさを知らせても、開かない）
        resetTerminal()
        return .outputOverflow
    }

    /// screen_data の中身。画面のバイトが先、合図が後。端末に出し切れない量が溜まったら false（合図は見ない）
    private func processScreenBytes(_ bytes: Data) -> Bool {
        let (signals, screenBytes) = scanner.scan(bytes)
        if let grid = terminalGrid?() {
            filter.setTerminalSize(cols: grid.cols, rows: grid.rows)
            filter.setCellSize(width: Int(grid.cell.width), height: Int(grid.cell.height))   // 端末は「画素 ÷ 画面の倍率 ÷ 点」で置く。倍率は 1 以上なので、倍率を掛けずに切り捨てれば、少なく数えることは無い
        }
        let shown = filter.filter(screenBytes)
        if !shown.isEmpty {
            hasLastScreen = true
            onScreenBytes?(shown)
            if outputOverflowed?() == true { return false }
        }
        for s in signals { applySignal(s) }
        return true
    }

    private func applySignal(_ s: JSONValue) {
        switch s.string("kind") {
        case "none":
            endProgress()
            clearNative()
        case "menu":
            guard let m = NativeMenu.decode(s) else { return }
            receiveMenu(m)
        case "dialog":
            guard let d = NativeDialog.decode(s) else { return }
            receiveDialog(d)
        case "panes":
            let drawn = TerminalPaneLayout.decode(s)
            if drawn.moved(from: panes) {   // 並べ直す前の、新しい大きさと古い範囲の知らせでは、形を決めない
                if drawn.isPhoneShaped { phoneCols = max(phoneCols ?? 0, drawn.size.cols) }
                else if let known = phoneCols, drawn.size.cols <= known { phoneCols = nil }
            }
            panes = drawn
            spacesOpen = drawn.isEmpty && drawn.spacesVisible && (isPhoneLayout || spacesOpen)   // 一覧の間に幅が広がった時（設定で文字を小さくした）は、続いているとみなす
            if let sent = lastSent, drawn.size == sent, drawn.moved(from: panesBeforeResize) { sinceResize = nil }
        default:
            return
        }
    }

    /// 一覧の合図。進めている最中なら、「行があるか」→「まだ送れるか」の順で決める（決まりは progressing のコメントの表）
    private func receiveMenu(_ m: NativeMenu) {
        guard let p = progress else { return showMenu(m) }
        switch p.step {
        case .closing:
            return
        case .dialog:
            endProgress()
            showMenu(m)
        case .menu(let item, let sent, let enter):
            guard let goal = m.row(for: item, from: sent) else {
                endProgress()
                return showMenu(m)
            }
            if enter { return }   // まだ同じメニュー。合図が替わるのを待つ
            var before: Int?      // 送った時に選んでいた行の、この一覧での番号（何も選んでいなかったなら nil）
            if let old = Self.selectedRow(sent) {
                guard let row = m.row(for: sent.items[old], from: sent) else {
                    endProgress()
                    return showMenu(m)
                }
                before = row
            }
            guard Self.selectedRow(m) != before, canContinue(p) else { return }   // まだ動いていない・もう送れない
            guard let key = Self.step(in: m, to: goal) else {
                endProgress()
                return showMenu(m)
            }
            restartProgressTimer()   // 自分が送った物で進んだ。続きを積めなくても、ここから3秒
            let r = sendInput(key, target: p.target)
            progress?.step = .menu(item: m.items[goal], sent: m, enter: Self.selectedRow(m) == goal)
            progress?.refused = r.sent < r.total
        }
    }

    private func receiveDialog(_ d: NativeDialog) {
        guard let p = progress else { return showDialog(d) }
        switch p.step {
        case .closing:
            return
        case .menu:
            endProgress()
            showDialog(d)
        case .dialog(let sent, let typed):
            guard d.sameQuestion(as: sent) else {
                endProgress()
                return showDialog(d)
            }
            // 同じ問い: 待つ。入力欄の文字が進んだ時だけ、時計を始め直す
            guard let typed, let now = d.input, !typed.unicodeScalars.elementsEqual(now.unicodeScalars) else { return }
            progress?.step = .dialog(sent: sent, typed: now)
            if canContinue(p) { restartProgressTimer() }
        }
    }

    /// まだ続きを送れるか（送り先が始めた時のままで、断られていない）
    private func canContinue(_ p: Progress) -> Bool { !p.refused && isCurrent(p.target) }

    /// 選んでいる行（範囲の外・-1 は、何も選んでいない）
    private static func selectedRow(_ m: NativeMenu) -> Int? { m.items.indices.contains(m.selected) ? m.selected : nil }

    /// 選んでいる行から to へ、1歩ぶんの鍵
    private static func step(in m: NativeMenu, to: Int) -> Data? {
        MenuKeys.step(items: m.items.map { (separator: $0.separator, disabled: $0.disabled) }, from: selectedRow(m) ?? -1, to: to)
    }

    private func showMenu(_ m: NativeMenu) {
        if dialog == nil, let old = menu, m.sameExceptSelection(as: old) {
            menu = m   // 選んでいる行だけが違う: 出し直しではない
            return
        }
        shownCounter += 1
        nativeShownID = shownCounter
        dialog = nil
        menu = m
    }

    private func showDialog(_ d: NativeDialog) {
        if dialog == d { return }
        shownCounter += 1
        nativeShownID = shownCounter
        menu = nil
        dialog = d
    }

    /// 進めている最中を始める（立てるのは、ここ1か所）。1通も積めなければ、何も変えない
    private func begin(_ step: Progress.Step, keys: Data) {
        guard let t = currentTarget() else { return }
        let r = sendInput(keys, target: t)
        guard r.sent > 0 else { return }
        progress = Progress(target: t, step: step, refused: r.sent < r.total)
        progressing = true
        clearNative()
        restartProgressTimer()
    }

    /// 進めている最中を終える（下ろすのは、ここ1か所。時計も止める）
    private func endProgress() {
        progress = nil
        progressing = false
        cancelProgressTimer()
    }

    private func clearNative() {
        menu = nil
        dialog = nil
        nativeShownID = nil
    }

    // MARK: 送る

    private func beat(of src: String) -> Int { connections.sources[src]?.beat ?? 0 }

    /// 今の接続へ1通送る（受け付けたら true）
    private func send(_ message: JSONValue, to src: String) -> Bool {
        guard let gen = connections.sources[src]?.generation else { return false }
        return connections.send(message, to: src, generation: gen)
    }

    /// 端末への入力（利用者の入口と、自分で送るキーの両方が通る）。送り先が今も同じ時だけ送る。返すのは、積めた通の数と、全部の通の数
    private func sendInput(_ data: Data, target t: SendTarget) -> (sent: Int, total: Int) {
        guard isCurrent(t), let sid = screenId else { return (0, 0) }
        return sendChunked(data, to: t.source) { Outgoing.screenInput(screen: sid, data: $0, beat: $1) }
    }

    /// 64 KB（65,536 バイト）ごとに分けて送る。積めなくなったら、続きは送らない
    private func sendChunked(_ data: Data, to src: String, _ make: (Data, Int) -> JSONValue) -> (sent: Int, total: Int) {
        let parts = Self.chunks(data)
        let sent = parts.prefix { send(make($0, beat(of: src)), to: src) }.count
        return (sent, parts.count)
    }

    /// 切る所は UTF-8 の文字の切れ目（続きのバイトなら手前へ、3バイトまで）
    static func chunks(_ data: Data) -> [Data] {
        if data.isEmpty { return [Data()] }
        let bytes = Array(data)
        var out: [Data] = []
        var start = 0
        while start < bytes.count {
            var end = min(start + sendLimit, bytes.count)
            if end < bytes.count {
                var k = end
                var steps = 0
                while k > start, (bytes[k] & 0xC0) == 0x80, steps < 3 {
                    k -= 1
                    steps += 1
                }
                if k > start, (bytes[k] & 0xC0) != 0x80 { end = k }
            }
            out.append(Data(bytes[start..<end]))
            start = end
        }
        return out
    }

    private func openIfNeeded() {
        guard let src = source, displayable, visible, let cur = current, screenId == nil, opening[src] == nil,
              !manualReopenRequired, connections.sources[src]?.auth == .operable,
              let gen = connections.sources[src]?.generation else { return }
        guard connections.send(Outgoing.screenOpen(cols: cur.cols, rows: cur.rows), to: src, generation: gen) else { return }
        opening[src] = Opening(generation: gen)
        lastSent = cur
    }

    private func settleSizeWait() {
        let want = ScreenSizing.shouldSend(hasScreen: screenId != nil, displayable: displayable, visible: visible, current: current, lastSent: lastSent)
        if !want {
            cancelSizeWait()
        } else if sizeWait == nil {
            let wait = deadlineSleep(clock, after: .milliseconds(200))
            sizeWait = Task { [weak self] in
                do { try await wait() } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.sizeWait = nil
                // 待ちの後で、もう一度同じ関数で決める
                if ScreenSizing.shouldSend(hasScreen: self.screenId != nil, displayable: self.displayable, visible: self.visible, current: self.current, lastSent: self.lastSent) {
                    self.sendSizeNow()
                }
            }
        }
    }

    private func sendSizeNow() {
        guard let src = source, let sid = screenId, let cur = current else { return }
        guard send(Outgoing.screenResize(screen: sid, cols: cur.cols, rows: cur.rows), to: src) else { return }
        lastSent = cur
        sinceResize = elapsedTime(clock)
        panesBeforeResize = panes
        resizeCount += 1
    }

    private func cancelSizeWait() {
        sizeWait?.cancel()
        sizeWait = nil
    }

    private func restartProgressTimer() {
        cancelProgressTimer()
        let wait = deadlineSleep(clock, after: .seconds(3))
        progressTimer = Task { [weak self] in
            do { try await wait() } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.progressTimer = nil
            self.progressTimedOut()
        }
    }

    private func cancelProgressTimer() {
        progressTimer?.cancel()
        progressTimer = nil
    }

    /// 3秒進まなかった: 画面を閉じて、開き直す（onProgressTimedOut は1回）
    private func progressTimedOut() {
        guard progressing else { return }
        closeScreen()
        reopen()
        onProgressTimedOut?()
    }

    // MARK: 片付け

    /// 応答待ちに「捨てる」の印を付ける（取っておいたデータは、もう使わない）
    private func discardOpening(of src: String) {
        guard var o = opening[src] else { return }
        o.discard = true
        o.early = []
        o.earlyBytes = 0
        opening[src] = o
    }

    /// 画面があれば screen_close を送って、閉じた扱いにする（送れなくても、閉じた扱い）
    private func closeScreen() {
        if let src = source, let sid = screenId { _ = send(Outgoing.screenClose(screen: sid), to: src) }
        screenNumberGone()
    }

    /// 画面の番号が消える時の1つの処理（合図・送り先・大きさを送る予定・保存の印を片付ける。panes と最後の画面は残す）
    private func screenNumberGone() {
        screenId = nil
        endProgress()
        clearNative()
        cancelSizeWait()
        sinceResize = nil
        openToken += 1
        fileRepliesUnclear = false
        let unconfirmed = unconfirmedFiles > 0
        unconfirmedFiles = 0
        refreshFileProgress()
        if unconfirmed { onFilesUnconfirmed?() }
    }

    /// 最後の画面と、解析の途中を忘れる（守りの覚えている端末の大きさは残る）
    private func forgetTerminal() {
        hasLastScreen = false
        panes = nil
        spacesOpen = false
        phoneCols = nil
        scanner = NativeUiScanner()
        filter.reset()
    }

    /// 端末を作り直す（onReset を呼ぶのは、ここ1か所）
    private func resetTerminal() {
        forgetTerminal()
        onReset?()
    }

    /// 預かったファイルを、送れずに手放す（onHeldFileDropped を呼ぶのは、ここ1か所）
    private func dropHeld() {
        guard held != nil else { return }
        held = nil
        refreshFileProgress()
        onHeldFileDropped?()
    }

    /// 表示のもとを、今の状態から直す。預かっている = waitingOpen。保存を待つ数が 0・返事の対応が分からない = nil。ほかは今のまま
    private func refreshFileProgress() {
        if let h = held {
            fileProgress = .waitingOpen(name: h.name)
        } else if unconfirmedFiles == 0 || fileRepliesUnclear {
            fileProgress = nil
        }
    }
}
