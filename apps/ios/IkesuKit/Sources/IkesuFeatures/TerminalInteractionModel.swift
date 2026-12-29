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
        case idle
        case live(target: SendTarget, col: Int, row: Int)
        case ended
    }
    @ObservationIgnored private var drag: Drag = .idle
    @ObservationIgnored private var scroll = TerminalGestures.Scroll()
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
    /// 端末の大きさを変えるのを止めている（閉じた後に端末が広がるのを、指の操作が終わるまで待つ）。ホストが読み、解けた時に再配置する
    @ObservationIgnored public private(set) var layoutHeld = false
    /// 大きさを止めるのを解いた（ホストが入れる。ここで再配置させる）
    @ObservationIgnored public var onLayoutHoldEnded: (() -> Void)?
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

    /// 新しいスクロールの操作の始まり（ただ1つの入口）。慣性を止め、端数・マス・固めた送り先を捨てる。指の touchesBegan と、パンの .began の両方から呼ばれる
    public func dragBegan() {
        stopInertia()
        scroll = TerminalGestures.Scroll()
        drag = .idle
        releaseHolds()
    }

    /// なぞり・ピンチが始まった（パンの .began と、ピンチの .began）。大きさの送りは、キーボードの有無に関係なく、操作が終わるまで止める（操作の途中で PC の並びを変えない）。キーボードが画面に出ている時だけ、閉じて、端末の配置も止める
    public func gestureScrollBegan() {
        app.screen.setSizeHeld(true)
        guard keyboardShown?() == true else { return }
        layoutHeld = true
        onCloseKeyboard?()
    }

    /// 画面を開き直して、端末を作り直した（ホストの reset が呼ぶ）。前の画面へのなぞりは続けない: 慣性を止め、操作を終え、止めを両方解く。覚えたタップとメニューには触らない
    public func terminalReset() {
        stopInertia()
        drag = .ended
        releaseHolds()
    }

    /// なぞりが途中で取り消された（認識器の .cancelled・.failed、押した所が無かった）。送りは終わりにして、大きさの止めを解く
    public func dragCancelled() {
        drag = .ended
        releaseHolds()
    }

    /// 引きずった。送り先とマスは、dragBegan の後の最初の dragged で固める。送り先が取れない・input が .sent でない（.held を含む）なら、その操作は終わり
    public func dragged(rows: Double, col: Int, row: Int) {
        switch drag {
        case .ended:
            return
        case .idle:
            guard let t = app.screen.currentTarget() else {
                drag = .ended
                return
            }
            drag = .live(target: t, col: col, row: row)
        case .live:
            break
        }
        guard case .live(let target, let c, let r) = drag else { return }
        let notches = TerminalGestures.wheelSteps(dragRows: rows, state: &scroll)
        guard notches != 0 else { return }
        _ = sendWheel(notches, target: target, col: c, row: r)
    }

    /// 離した。速さが残っていれば、固めた送り先とマスで慣性を始める（送り先が無い・終わった操作なら何もしない）
    public func dragEnded(velocityRows: Double, col: Int, row: Int) {
        guard case .live(let target, let c, let r) = drag else {
            releaseHolds()   // 送っていない操作（送り先が無い等）は、慣性が無いので、ここで解く
            return
        }
        startInertia(velocity: velocityRows, target: target, col: c, row: r)
    }

    public func pinchChanged(scale: Double) { pinchScale = scale }
    /// 離したら、倍率を文字の大きさに確定する（差が 0.25 未満なら変えない）。確定した値は端末へ入れ、PreferencesStoring に保存する。大きさの止めも、ここで解く
    public func pinchEnded() {
        releaseHolds()
        let next = TerminalGestures.fontSize(base: textSize, scale: pinchScale)
        pinchScale = 1
        guard !app.ui.showSettings else { return }   // 設定を出している間は、設定で選んだ大きさを上書きしない
        guard abs(next - textSize) >= 0.25 else { return }
        app.deps.preferences.set(next, Self.fontKey)
        apply(next)
    }

    /// 端末が付いた（TerminalContainer の configure が呼ぶ）。設定を出している間は、最後に当てた大きさを入れる。そうでなければ保存値（7〜28・無ければ 13）
    public func terminalAttached() {
        releaseHolds()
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
        stopInertia()
        drag = .ended
        releaseHolds()
    }

    /// 設計 7.6 の片付けの表の、このクラスの行。今見ている PC のものだけを対象にする（③ は全部）。
    /// ① は、メニューとペインの文字を閉じない。② と ③ は閉じる
    public func sweep(_ scope: SweepScope) {
        let current = app.screen.source
        switch scope {
        case .transportLost(let source):
            guard source == current else { return }
            tapped = nil
            stopInertia()
            drag = .ended
            releaseHolds()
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
        stopInertia()
        drag = .ended
        releaseHolds()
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

    /// ホイールを数ぶん、1通にまとめて送る。送れなければ、操作を終えて慣性も止める
    private func sendWheel(_ notches: Int, target: SendTarget, col: Int, row: Int) -> Bool {
        var data = Data()
        let up = notches > 0
        for _ in 0..<abs(notches) { data.append(KeyBytes.wheel(up: up, col: col, row: row)) }
        guard app.screen.input(data, target: target) == .sent else {
            drag = .ended
            stopInertia()
            return false
        }
        return true
    }

    private func startInertia(velocity: Double, target: SendTarget, col: Int, row: Int) {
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
                if abs(delta) < 1e-9 {   // 減り切った
                    self.releaseHolds()
                    return
                }
                let notches = TerminalGestures.wheelSteps(dragRows: delta, state: &self.scroll)
                if notches != 0, !self.sendWheel(notches, target: target, col: col, row: row) {
                    self.releaseHolds()
                    return
                }
            }
        }
    }

    private func stopInertia() {
        inertiaTask?.cancel()
        inertiaTask = nil
    }

    /// なぞり・ピンチの止め（大きさの送り・配置）を両方解く。大きさの送りは、止めていなくても解く（解いた時に、今の大きさで判定し直す）。配置は、止めていた時だけ解き、ホストに配り直させる
    private func releaseHolds() {
        app.screen.setSizeHeld(false)
        guard layoutHeld else { return }
        layoutHeld = false
        onLayoutHoldEnded?()
    }

    /// 端末が外された（片付け）。していることは、止めを解くだけ（キーボードは閉じない・呼び出しも切らない）
    public func terminalDetached() {
        releaseHolds()
    }

    private static func seconds(_ d: Duration) -> Double {
        let c = d.components
        return Double(c.seconds) + Double(c.attoseconds) / 1e18
    }
}
