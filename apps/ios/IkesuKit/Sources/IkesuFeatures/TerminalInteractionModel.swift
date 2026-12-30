import Foundation
import Observation
import IkesuCore
import IkesuLink

/// PC の端末の指・ポインタの操作（設計 3.3 の C6〜C9・6.5・7.0 の送り先の固定）。
/// 送り先は、時間のかかる操作（引きずり・慣性）を始めた時に固め、取り直さない。
@MainActor @Observable public final class TerminalInteractionModel: LockSweeping, SelectionObserving {
    public struct Menu: Equatable, Sendable { public let col: Int; public let row: Int; public let items: [LongPressItem]; public let content: PressedTerminalContent }
    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private let clock: any Clock<Duration>
    /// メニューを出した時の送り先と、今見ている PC（メニューを出した時の値。PC を替えると menu は nil になる）
    @ObservationIgnored private var menuTarget: SendTarget?
    @ObservationIgnored private var menuSource: String?

    public init(app: AppModel) {
        self.app = app
        clock = app.deps.clock
        // 全部の保存されるプロパティが入ってから、自分を登録する（作る側・試験は呼ばない）
        app.register(self)
        app.register(selection: self)
    }

    public private(set) var menu: Menu? {   // 書き換えてから知らせる（理由は AppModel.ui）
        get { access(keyPath: \.menu); return menuNow }
        set { menuNow = newValue; withMutation(keyPath: \.menu) {} }
    }
    @ObservationIgnored private var menuNow: Menu?
    public struct PaneText: Equatable, Sendable { public let joined: String; public let raw: String }   // joined = 折り返しを戻した文字（選べる文字と「すべてコピー」）。raw = 元の行（「元のままコピー」）
    public private(set) var paneText: PaneText? {   // 書き換えてから知らせる（理由は AppModel.ui）
        get { access(keyPath: \.paneText); return paneTextNow }
        set { paneTextNow = newValue; withMutation(keyPath: \.paneText) {} }
    }
    @ObservationIgnored private var paneTextNow: PaneText?
    /// pasteboard へ。閉じない
    public func copyPaneText(raw: Bool) {
        guard let p = paneText else { return }
        app.deps.pasteboard.setString(raw ? p.raw : p.joined)
    }
    /// ペインの文字のシートを閉じる、ただ1つの入口（シートを払った知らせ・閉じるボタン）。paneText を nil にする。dismissMenu() は長押しのメニューだけを消し、paneText には触らない
    public func closePaneText() { paneText = nil }
    @ObservationIgnored public var onPickPhoto: (() -> Void)?    // 「写真を送る」。画面の側が入れる
    @ObservationIgnored public var onPickFile: (() -> Void)?     // 「ファイルを送る」。画面の側が入れる
    @ObservationIgnored public var onShowKeyboard: (() -> Void)?
    /// 利用者が、端末を短く押した（tap の最初に、送り先があってもなくても、余白（nil）でも、1回呼ぶ）。画面の側が入れ、外付けキーを端末へ戻す（HardwareKeyController.takeKeys）
    @ObservationIgnored public var onTerminalTapped: (() -> Void)?

    // 1回のタップの覚え（マスと、その時の送り先の組）。PC を替えた・片付け（今の PC）・tap(nil) で消す
    @ObservationIgnored private var tapped: (col: Int, row: Int, target: SendTarget?)?

    /// 引きずりの操作の状態。dragBegan で idle に戻る。最初の dragged で送り先を固めて live になる。送れなかった・送らなかった（.held を含む）で ended
    private enum Drag {
        case idle(Seen)
        case live(Grip)
        case ended
    }
    /// 操作を始めた時に、見えていた画面
    private struct Seen {
        let panes: TerminalPaneLayout?
        let resizes: Int
        /// PC が並べ直すのを待っている途中だったか（見えているマスのまま送ると、別のペインへ行くかもしれない）
        let pending: Bool
    }
    /// 固めた送り先と、ホイールを送るマス
    private struct Grip {
        let target: SendTarget
        /// 見えていたペインの中の場所（ペインの外・範囲を知らせない PC・何か重なっていた時は nil）
        let place: TerminalPanePlace?
        /// 送るマスと、それを確かめた時の、大きさを送った回数。ペインを追えた時に新しくする
        let at: (col: Int, row: Int)
        let resizes: Int
        /// at を、そのまま送ってよいか
        let sure: Bool
    }
    @ObservationIgnored private var drag: Drag = .ended
    @ObservationIgnored private var scroll = TerminalGestures.Scroll()
    /// まだ送っていないホイール（PC が新しい大きさで並べ直すのを待っている分。向きが変わるごとに分け、動かした順のまま送る）
    @ObservationIgnored private var waiting: [Int] = []
    @ObservationIgnored private var inertiaTask: Task<Void, Never>?

    /// 最後に端末へ当てた大きさ（まだ1度も当てていなければ nil）。設定を出している間の端末の付け直しは、これを使う（設定で変えた値は、閉じた後に当てる）
    @ObservationIgnored private var appliedTextSize: Double?
    /// 文字の大きさ（pt）。最後に当てた値で、まだ当てていなければ 13。ピンチの確定の基準にする
    private var textSize: Double { appliedTextSize ?? 13 }
    @ObservationIgnored private var pinchScale: Double = 1

    /// キーボードが画面に出ているか（画面の側が入れる。出ていれば、端末のなぞり・ピンチの始まりで閉じる）。入力欄・コメントの欄の別はない
    @ObservationIgnored public var keyboardShown: (() -> Bool)?
    /// キーボードを閉じる（画面の側が入れる。欄の文字は残す。閉じ方は「キーボードを閉じる」ボタンと同じ。端末を選ぶ道を通るので、どの欄が編集中でも編集をやめる）
    @ObservationIgnored public var onCloseKeyboard: (() -> Void)?
    /// 保存の鍵（文字の大きさ）。設定の節とこのモデルが、この1か所を使う
    public static let fontKey = "terminalFontSize"
    /// 保存された文字の大きさ（7〜28 に丸める。無ければ 13）
    public static func savedTextSize(_ preferences: PreferencesStoring) -> Double {
        preferences.double(fontKey).map(TerminalGeometry.clampFont) ?? 13
    }

    /// 1回のタップ。cell は、TerminalGeometry.cellAt の結果そのまま（余白なら nil）。マスがあれば、その時の送り先でクリックを1つ送り、マスと送り先を1組で覚える（送れなくても覚える）。nil なら覚えを消し、何も送らない。知らせは出さない（設計 6.7）
    public func tap(_ cell: (col: Int, row: Int)?) {
        onTerminalTapped?()
        guard let cell else {
            tapped = nil
            return
        }
        let target = app.screen.currentTarget()
        tapped = (cell.col, cell.row, target)
        guard let target else { return }
        _ = app.screen.input(KeyBytes.click(col: cell.col, row: cell.row), target: target)
    }

    /// 続けて2回押した時の、2回目。覚えているマスへ、覚えている送り先で、クリックをもう1つ送る（送り先を取り直さない）。覚えが無い・送り先が無いなら何もしない
    public func doubleTap() {
        guard let t = tapped, let target = t.target else { return }
        _ = app.screen.input(KeyBytes.click(col: t.col, row: t.row), target: target)
    }

    /// 副ボタン: 長押しのメニューと同じメニューを出すだけ。PC へは何も送らない
    public func secondaryTap(col: Int, row: Int) { openMenu(col: col, row: row) }

    /// 新しいスクロールの操作の始まり（ただ1つの入口）。慣性を止め、端数・マス・固めた送り先・まだ送っていないホイールを捨てる（指を置いたら止まる）。指の touchesBegan と、パンの .began の両方から呼ばれる
    public func dragBegan() {
        endDrag()
        scroll = TerminalGestures.Scroll()
        drag = .idle(Seen(panes: app.screen.panes, resizes: app.screen.resizeCount, pending: app.screen.redraw == .pending))
    }

    /// なぞり・ピンチが始まった（パンの .began と、ピンチの .began）。キーボードが画面に出ている時だけ、閉じる。
    /// 端末は、「キーボードを閉じる」ボタンと同じく、その場で広がる（指の操作や余韻が終わるのを待たない。待つと、読み進める間ずっと、キーボードのあった所が空く）。続きのホイールは roll が、同じペインへ送る
    public func gestureScrollBegan() {
        guard keyboardShown?() == true else { return }
        onCloseKeyboard?()
    }

    /// 画面を開き直して、端末を作り直した（ホストの reset が呼ぶ）。前の画面へのなぞりは続けない: 慣性を止め、操作を終える。覚えたタップとメニューには触らない
    public func terminalReset() { endDrag() }

    /// なぞりが途中で取り消された（認識器の .cancelled・.failed）。送りは終わり
    public func dragCancelled() { endDrag() }

    /// 引きずった。送り先とマスは、dragBegan の後の最初の dragged で固める（マスがどのペインの物かは、dragBegan の時に見えていた画面で決める）。送り先が取れない・input が .sent でない（.held を含む）なら、その操作は終わり
    public func dragged(rows: Double, col: Int, row: Int) {
        switch drag {
        case .ended:
            return
        case .idle(let seen):
            guard let t = app.screen.currentTarget() else {
                drag = .ended
                return
            }
            drag = .live(Grip(target: t, place: seen.panes?.place(col: col, row: row), at: (col, row), resizes: seen.resizes, sure: !seen.pending))
        case .live:
            break
        }
        _ = roll(rows: rows)
    }

    /// 離した。速さが残っていれば、固めた送り先とマスで慣性を始める（送り先が無い・終わった操作なら何もしない）
    public func dragEnded(velocityRows: Double, col: Int, row: Int) {
        guard case .live = drag else { return }
        startInertia(velocity: velocityRows)
    }

    public func pinchChanged(scale: Double) { pinchScale = scale }
    /// 離したら、倍率を文字の大きさに確定する（差が 0.25 未満なら変えない）。確定した値は端末へ入れ、PreferencesStoring に保存する
    public func pinchEnded() {
        let next = TerminalGestures.fontSize(base: textSize, scale: pinchScale)
        pinchScale = 1
        guard !app.ui.showSettings else { return }   // 設定を出している間は、設定で選んだ大きさを上書きしない
        guard abs(next - textSize) >= 0.25 else { return }
        app.deps.preferences.set(next, Self.fontKey)
        apply(next)
    }

    /// 端末が付いた（TerminalContainer の configure が呼ぶ）。設定を出している間は、最後に当てた大きさを入れる。そうでなければ保存値（7〜28・無ければ 13）
    public func terminalAttached() {
        let size = (app.ui.showSettings ? appliedTextSize : nil) ?? Self.savedTextSize(app.deps.preferences)
        apply(size)
    }
    /// 設定を閉じた時に、保存値を端末へ当てる（設定の画面が閉じる所から呼ぶ）
    public func applySavedTextSize() {
        apply(Self.savedTextSize(app.deps.preferences))
    }
    /// 端末へ大きさを入れて、覚える
    private func apply(_ size: Double) {
        appliedTextSize = size
        app.terminal?.fontSize = size
    }

    /// 長押し。切れて閲覧のみの間も、端末の最後の画面の文字からメニューを出す。送り先が無いときは、PC へ送る項目を出さない
    public func longPress(col: Int, row: Int) { openMenu(col: col, row: row) }

    /// 長押しのメニューの項目を選んだ。要る物を取り出してから、最初に menu を nil にする（送り先が無効で何も送らない時も、手元だけの項目の時も消す）
    public func choose(_ item: LongPressItem) {
        guard let current = menu else { return }
        let target = menuTarget
        let source = menuSource
        let content = current.content
        let col = current.col, row = current.row
        menu = nil
        switch item {
        case .paneText:
            paneText = PaneText(joined: content.copyText, raw: content.rawText)
        case .copyPath(let link):
            app.deps.pasteboard.setString(link.normalizedPath)
        case .copyLink:
            if let url = content.url { app.deps.pasteboard.setString(url) }
        case .openLink:
            guard let text = content.url, let url = URL(string: text),
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  let host = url.host, !host.isEmpty else { return }
            app.deps.urls.open(url)
        case .openMedia(let link):
            openMedia(link, source: source)
        case .showKeyboard:
            onShowKeyboard?()
        case .doubleClick:
            sendToPC(KeyBytes.click(col: col, row: row) + KeyBytes.click(col: col, row: row), target: target)
        case .click:
            sendToPC(KeyBytes.click(col: col, row: row), target: target)
        case .rightClick:
            sendToPC(KeyBytes.click(col: col, row: row, button: 2), target: target)
        case .paste:
            guard let text = app.deps.pasteboard.string, !text.isEmpty else {
                app.showToast("クリップボードが空です")   // 追加のキーの「貼付」と同じ（K/ScreenActivity.kt:983-985）
                return
            }
            sendToPC(KeyBytes.paste(text), target: target)
        case .sendPhoto:
            guard let target, app.screen.isCurrent(target) else { return }
            onPickPhoto?()
        case .sendFile:
            guard let target, app.screen.isCurrent(target) else { return }
            onPickFile?()
        }
    }

    /// 長押しのメニューを閉じる（選ばずに閉じた）。paneText には触らない
    public func dismissMenu() { menu = nil }

    /// 今見ている PC が替わった: 長押しのメニューとペインの文字を消し、慣性を止め、覚えたタップを消す
    public func selectedMachineChanged(to source: String?) {
        menu = nil
        paneText = nil
        tapped = nil
        endDrag()
    }

    /// 設計 7.6 の片付けの表の、このクラスの行。今見ている PC のものだけを対象にする（③ は全部）。
    /// ① は、メニューとペインの文字を閉じない。② と ③ は閉じる
    public func sweep(_ scope: SweepScope) {
        let current = app.screen.source
        switch scope {
        case .transportLost(let source):
            guard source == current else { return }
            tapped = nil
            endDrag()
        case .machine(let source, _):
            guard source == current else { return }
            closeAll()
        case .all:
            closeAll()
        }
    }

    // MARK: 内部

    private func closeAll() {
        menu = nil
        paneText = nil
        tapped = nil
        endDrag()
    }

    /// メニューを出す。送り先が無ければ PC へ送る項目を外す。出した時点の送り先と PC を覚える
    private func openMenu(col: Int, row: Int) {
        // 出していない物が残っている間は、文字を読まない（ペインの範囲だけが新しく、別のペインの文字やリンクを出してしまう）
        let settled = app.terminal.flatMap { $0.hasWaitingOutput ? nil : $0.snapshot() }
        let screen = settled ?? TerminalScreenData.fromText("", cols: 80, rows: 24)
        let content = TerminalPress.read(screen, col: col, row: row, layout: app.screen.panes)
        let target = app.screen.currentTarget()
        var items = LongPressMenu.items(for: content)
        if target == nil { items = items.filter { !Self.sendsToPC($0) } }
        if app.screen.spacesOpen { items.removeAll { $0 == .showKeyboard } }   // スペースの一覧の間は、打つ所（入力欄）を出していない
        menu = Menu(col: col, row: row, items: items, content: content)
        menuTarget = target
        menuSource = app.screen.source
    }

    /// PC へ送る項目（送り先が無い時は出さない）
    private static func sendsToPC(_ item: LongPressItem) -> Bool {
        switch item {
        case .doubleClick, .click, .rightClick, .paste, .sendPhoto, .sendFile: return true
        case .openMedia, .copyPath, .openLink, .copyLink, .paneText, .showKeyboard: return false
        }
    }

    /// PC へ送る項目。送り先が無効なら何もしない（知らせも出さない）
    private func sendToPC(_ data: Data, target: SendTarget?) {
        guard let target else { return }
        _ = app.screen.input(data, target: target)
    }

    /// メディアを開く。PC へ送る項目ではないので、送り先は見ない。開けなければ知らせる（条件は MediaFetcher.open の1か所）
    private func openMedia(_ link: DetectedMediaLink, source: String?) {
        let kind = MediaKind(rawValue: link.kind) ?? .other
        let opened = app.media.open(source: source ?? "", locator: .path(link.normalizedPath), kind: kind,
                                    name: link.displayName, decisionId: nil)
        if !opened { app.showToast("顔・指紋で開いて接続中にすると取得できます") }
    }

    /// 動いた行の分のホイールを送る（引きずりと慣性の、ただ1つの道）。false = 送れない・送る所が分からないので、操作を終えた。
    /// PC が新しい大きさで並べ直すのを待っている間は、溜める（前の並びのマスのまま送ると、別のペインへ行くため）
    private func roll(rows: Double) -> Bool {
        guard case .live(let grip) = drag else { return false }
        let notches = TerminalGestures.wheelSteps(dragRows: rows, state: &scroll)
        if notches != 0 {
            if let last = waiting.last, (last > 0) == (notches > 0) {
                waiting[waiting.count - 1] += notches
            } else {
                waiting.append(notches)
            }
        }
        guard !waiting.isEmpty else { return true }
        if app.screen.redraw == .pending, app.screen.acceptsUserInput, app.screen.isCurrent(grip.target) { return true }
        guard let at = wheelCell(grip) else {
            endDrag()
            return false
        }
        var data = Data()
        for n in waiting {
            for _ in 0..<abs(n) { data.append(KeyBytes.wheel(up: n > 0, col: at.col, row: at.row)) }
        }
        waiting = []
        guard app.screen.input(data, target: grip.target) == .sent else {
            endDrag()
            return false
        }
        return true
    }

    /// ホイールを送るマス: 見えていたペインの、今の場所。何か重なっていて範囲が無い間は、最後に確かめたマス。
    /// ペインが消えた（閉じた・タブが替わった）・確かめた後に大きさが変わった、なら nil（別の所へ送らない）
    private func wheelCell(_ grip: Grip) -> (col: Int, row: Int)? {
        if let place = grip.place, app.screen.redraw == .done, let panes = app.screen.panes, !panes.isEmpty {
            guard let at = panes.cell(of: place) else { return nil }
            drag = .live(Grip(target: grip.target, place: place, at: at, resizes: app.screen.resizeCount, sure: true))
            return at
        }
        return grip.sure && grip.resizes == app.screen.resizeCount ? grip.at : nil
    }

    /// 引きずりと慣性を終える（まだ送っていないホイールも捨てる）
    private func endDrag() {
        stopInertia()
        drag = .ended
        waiting = []
    }

    private func startInertia(velocity: Double) {
        stopInertia()
        let elapsed = elapsedTime(clock)
        let clock = self.clock
        inertiaTask = Task { [weak self] in
            var sent = 0.0
            while true {
                let wait = deadlineSleep(clock, after: .milliseconds(16))   // 1こま（約60回/秒）
                do { try await wait() } catch { return }
                guard !Task.isCancelled, let self else { return }
                let total = TerminalGestures.inertia(velocity: velocity, elapsed: Self.seconds(elapsed()))
                let delta = total - sent
                sent = total
                if abs(delta) < 1e-9, self.waiting.isEmpty { return }   // 減り切って、溜めた分も無い
                guard self.roll(rows: delta) else { return }
            }
        }
    }

    private func stopInertia() {
        inertiaTask?.cancel()
        inertiaTask = nil
    }

    private static func seconds(_ d: Duration) -> Double {
        let c = d.components
        return Double(c.seconds) + Double(c.attoseconds) / 1e18
    }
}
