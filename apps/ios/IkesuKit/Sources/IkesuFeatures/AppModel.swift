import Foundation
import Observation
import IkesuProtocol
import IkesuCore
import IkesuLink

/// 画面の全部の状態の持ち主（設計 7.6 の「状態の持ち主」）。出来事は Coordinator、場面の移り変わりは Lifecycle、認証の印は UnlockCoordinator が配る
@MainActor @Observable public final class AppModel {
    @ObservationIgnored public let deps: Dependencies   // 後のモデルが、境界（pasteboard・urls・speech・qr・preferences・clock など）をここから取る
    /// sources と decisions の写しは持たない。画面は connections.sources と store.items を直接読む
    public private(set) var machines: [Machine] {   // 書き換えてから知らせる（理由は ui。0台かどうかで、出す画面が替わる）
        get { access(keyPath: \.machines); return machinesNow }
        set { machinesNow = newValue; withMutation(keyPath: \.machines) {} }
    }
    @ObservationIgnored private var machinesNow: [Machine] = []
    /// 覆いを出すか。**初めは true**。外すのは「前面にいる・収録中でないと分かっている」ときだけ（判定は Lifecycle.shouldCover の1つ）
    public private(set) var covered: Bool {   // 書き換えてから知らせる（理由は ui）
        get { access(keyPath: \.covered); return coveredNow }
        set { coveredNow = newValue; withMutation(keyPath: \.covered) {} }
    }
    @ObservationIgnored private var coveredNow: Bool = true
    /// 開いている判断待ち・ビューア・登録の途中は、ここに持たない（それぞれのモデル（詳細・ビューア・登録）が持ち、自分の sweep で片付ける）。
    /// **値を先に書き換えてから、変わった事を知らせる**（@Observable の素の形は、知らせが先）。SwiftUI は、知らせを受けたその場で、
    /// たまっていた描き直しを片付ける事がある（iPadOS 27 で実測）。知らせが先だと、書き換える前の値で描いて知らせを使い切り、閉じたパネルが
    /// 画面に残って「閉じる」も効かなくなる。画面を出し入れする値（詳細・ビューア・端末のメニュー・登録の段階・覆い）は、どれもこの形で持つ
    public var ui: UIState {
        get { access(keyPath: \.ui); return uiNow }
        set { uiNow = newValue; withMutation(keyPath: \.ui) {} }
    }
    @ObservationIgnored private var uiNow = UIState()
    public let store: DecisionStore
    /// 「10分後に知らせる」の状態（作るのは、ここだけ）
    @ObservationIgnored public private(set) lazy var reminders = ReminderModel(app: self)
    public let connections: ConnectionManager
    public let answers: AnswerTracker
    public let media: MediaFetcher
    public let screen: ScreenSession
    public let mediaStore: SecureMediaStore
    public let identity: DeviceIdentity
    public private(set) weak var terminal: (any TerminalRendering)?   // 付いている端末（長押しのメニューが snapshot を読む）

    // 以下は、この中の部品だけが使う（internal）
    @ObservationIgnored private(set) var coordinator: Coordinator!
    @ObservationIgnored private(set) var lifecycle: Lifecycle!
    @ObservationIgnored private(set) var unlock: UnlockCoordinator!
    @ObservationIgnored var sweepers: [any LockSweeping] = []
    @ObservationIgnored var selectionObservers: [any SelectionObserving] = []
    @ObservationIgnored var decisionsObservers: [any DecisionsObserving] = []
    @ObservationIgnored var detailObservers: [any DetailObserving] = []
    @ObservationIgnored var machinesUnread = false   // 一覧をまだ読めていない（load が投げた）。前面へ戻るたびに読み直す
    @ObservationIgnored var inBackground = false     // 裏にいる（.background から .active まで。戻る途中の .inactive を含む）
    @ObservationIgnored private var attachedOnce = false
    @ObservationIgnored private var started = false
    @ObservationIgnored private var lastPath: Bool?
    @ObservationIgnored private var toastLines: [String] = []   // 今出している知らせの行（同じ文かは、この配列で比べる）
    @ObservationIgnored private var pendingToasts: [String] = []   // 裏にいる間に出そうとした知らせ（前面へ戻った時に、1つにまとめて出す）
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var arrivalTask: Task<Void, Never>?   // 新しい質問の知らせの5秒
    @ObservationIgnored private var arrivalCount = 0                  // 出した数（消した後も戻さない）
    @ObservationIgnored private var sinceToast: (@Sendable () -> Duration)?   // 前の知らせからの経過（1秒以内なら、次の知らせは改行で足す。消した後は、足す相手の行が無いので、置き換えと同じになる）
    @ObservationIgnored private var hourlyPrune: Task<Void, Never>?

    public init(_ deps: Dependencies) {
        self.deps = deps
        let now = deps.now
        store = DecisionStore(nowMs: { Int64(now().timeIntervalSince1970 * 1000) })
        connections = ConnectionManager(links: deps.links, store: store, clock: deps.clock)
        answers = AnswerTracker(connections: connections)
        mediaStore = SecureMediaStore(root: deps.mediaRoot, now: deps.now)
        media = MediaFetcher(connections: connections, store: mediaStore)
        screen = ScreenSession(connections: connections, clock: deps.clock)
        identity = DeviceIdentity(secrets: deps.secrets)
        // ここまでで全部の保存されるプロパティが入ったので、self を渡せる
        coordinator = Coordinator(app: self)
        lifecycle = Lifecycle(app: self)
        unlock = UnlockCoordinator(app: self)
        connections.onEvent = { [weak self] event in self?.coordinator.handle(event) }
        screen.onScreenBytes = { [weak self] data in self?.terminal?.feed(data) }
        screen.terminalGrid = { [weak self] in
            guard let t = self?.terminal else { return (0, 0, (0, 0)) }
            return (t.gridSize.cols, t.gridSize.rows, t.cellSize)
        }
        screen.outputOverflowed = { [weak self] in self?.terminal?.outputOverflowed ?? false }
        screen.onReset = { [weak self] in self?.terminal?.reset() }
        screen.onHeldFileDropped = { [weak self] in self?.showBanner(ScreenSendBlock.fileFailureText, source: nil, kind: .fileSend) }
        screen.onFilesUnconfirmed = { [weak self] in self?.showToast("ファイルを PC に保存できたか分かりません。PC で確かめてください") }
        screen.onProgressTimedOut = { [weak self] in self?.showToast("PC の返事が無いので、画面を開き直します。映っている所を確かめてください") }
    }

    /// 場面が、裏の状態で付いた（通知の「もう10分後」などで、裏で起こされた）。**呼ぶのは RootView.attach だけ。start() より前**。
    /// start() は「裏にいる」のを見て、つながない・認証の印を立てない。起動した後に呼ばれても、何もしない
    public func launchedInBackground() {
        guard !started else { return }
        inBackground = true
    }

    /// 起動。sceneAttached の後に、RootView が呼ぶ。**2回目からは何もしない**（場面が作り直されると、もう一度呼ばれる）。一覧を読めなかった（load が投げた）ら、空の一覧で進み、帯（.machineList）に「PC の一覧を読めませんでした。…」。
    /// **読めていない間（まだ1回も保存していない間）は、前面に戻る（.active）たびに読み直す**。読めたら、その一覧で setMachines・今見ている PC を選び、帯を消す。保存できた後は読み直さない
    public func start() {
        guard !started else { return }
        started = true
        machinesUnread = true   // 起動の読み込みは、読めていない扱いから始める（読めれば下で外す）
        reloadMachinesIfUnread()   // 失敗なら空で始め、帯を出す（machinesUnread は立ったまま）
        // 起動の時にもう裏にいるなら、前面・認証の印は立てない（次の .active が両方を行う）
        if !inBackground {
            connections.setForeground(true)   // 前面（一覧の後・見る PC の後）
            unlock.raise(.foreground)         // 起動の認証の印（最初の握手を待つ）
        }
        deps.path.onChange = { [weak self] up in self?.pathChanged(up) }
        deps.path.start()
        mediaStore.prune()
        mediaStore.removeExportCopies()   // 前の起動で残った、共有用の写しを消す（ここで1回だけ。前面へ戻った時・1時間ごとの掃除では消さない）
        startHourlyPrune()
    }

    /// 窓の場面が決まった時に、中身を出す前に呼ぶ（**場面ごとに毎回。2回目からも、渡された収録の値で覆いを決め直す**）。収録の最初の値を受ける（その後の変化は captureStateChanged）。**「場面への取り付けが済んだか」は、このモデルは持たない**（場面ごとの値なので、RootView が @State で持つ。モデルは場面をまたいで1つ）
    public func sceneAttached(capture: CaptureState) { lifecycle.sceneAttached(capture: capture) }
    /// 場面の状態が変わった。覆い・門・片付けは、最初の待ちより前に終える（待つのは、裏へ回った時の、接続を閉じ終わるまでだけ）。呼ぶ側は、待たずに同期で始める（RootView.forward）
    public func scenePhaseChanged(_ phase: ScenePhase3) async { await lifecycle.phaseChanged(phase) }
    public func captureStateChanged(_ state: CaptureState) { lifecycle.captureStateChanged(state) }
    /// 「顔・指紋で開く」（自動の認証の (a)）。**呼ぶ所は、設計 7.6「自動の認証」の表の (a) の全部**。つながっていて鍵のかかった PC が無ければ何もしない。認証が出ている間は重ねない
    public func unlockTapped() { unlock.userTapped() }   // 認証を始めたら戻る（終わりを待たない）。呼ぶ側は Task も await も要らない
    /// onScreenBytes→feed、onReset→reset、onReply→terminalReply、onSize→viewSize(cols:rows:)、onCellSize→cellSizeChanged、onDisplayable→setDisplayable をつなぐ。nil なら外すだけ。
    /// 閉包は端末を弱く持つ（外した端末を、配線が生かし続けない）。**前と別の実体が付いた**（前の実体が解放済みで弱い参照が nil になっていた場合を含む。初めて付ける1回は除く）ときは、前の実体がまだ残っていれば、その4つの閉包を nil にしてから（外される前の古い端末が、後から大きさを知らせない）、新しい実体に配線し、screen.terminalReplaced() を1回
    public func attachTerminal(_ t: (any TerminalRendering)?) {
        let previous = terminal
        if t === previous { return }
        if let old = previous {
            old.onReply = nil
            old.onSize = nil
            old.onCellSize = nil
            old.onDisplayable = nil
        }
        terminal = t
        guard let t else { return }
        t.onReply = { [weak self] data in _ = self?.screen.terminalReply(data) }
        t.onSize = { [weak self] cols, rows in self?.screen.viewSize(cols: cols, rows: rows) }
        t.onCellSize = { [weak self] width, height in self?.screen.cellSizeChanged(width: width, height: height) }
        t.onDisplayable = { [weak self] on in self?.screen.setDisplayable(on) }
        if attachedOnce { screen.terminalReplaced() }   // 初めて付ける1回は、置き換えではない
        attachedOnce = true
    }
    public func setTerminalVisible(_ on: Bool) { screen.setVisible(on) }
    public func register(_ sweeper: any LockSweeping) { sweepers.append(sweeper) }   // 後のタスクのモデルのうち、片付けで消す物を持つ物が、自分の init の中で登録する（作る側・試験は呼ばない）
    /// 今見ている PC の知らせ（今見ている PC が実際に替わった時だけ。媒体の取得を止める処理の後で、登録された順に呼ぶ）
    public func register(selection observer: any SelectionObserving) { selectionObservers.append(observer) }
    public func register(decisions observer: any DecisionsObserving) { decisionsObservers.append(observer) }
    public func register(detail observer: any DetailObserving) { detailObservers.append(observer) }
    public func detailLeft(decisionId: String) { for o in detailObservers { o.detailLeft(decisionId: decisionId) } }
    public func commentClosed(decisionId: String) { for o in detailObservers { o.commentClosed(decisionId: decisionId) } }
    /// PC を登録する（forget の (1)〜(6)。置き換えで消える登録は、その時の一覧から計算する）。保存できなければ投げ、何も変えない
    public func addMachine(_ m: Machine) throws { try forget(machineIds: [], adding: m) }
    public func removeMachine(id: String) throws { try forget(machineIds: [id], adding: nil) }

    /// PC の並び順だけを替える（一覧の長押しでの移動・支援機能の「上へ／下へ」）。登録の中身は変えない（足す・消す・置き換えは forget だけ）。
    /// 一覧をまだ読めていない間は何もしない。順番が変わらない時は保存しない。保存できたら一覧と接続の一覧を替える。今見ている PC・つながり・下書き・送信待ち・判断待ちは変えない。
    /// 保存に失敗したら投げる（何も変えない）。
    public func moveMachines(fromOffsets: IndexSet, toOffset: Int) throws {
        guard !machinesUnread else { return }
        let n = machines.count
        guard !fromOffsets.isEmpty, fromOffsets.allSatisfy({ $0 >= 0 && $0 < n }), (0...n).contains(toOffset) else { return }
        // 並べ替え（SwiftUI の move と同じ決まり: 動かす行を取り出し、挿入の位置より前の行・後の行の順に並べ直す）
        let moving = fromOffsets.map { machines[$0] }
        let before = machines.indices.filter { $0 < toOffset && !fromOffsets.contains($0) }.map { machines[$0] }
        let after = machines.indices.filter { $0 >= toOffset && !fromOffsets.contains($0) }.map { machines[$0] }
        let list = before + moving + after
        guard list.map(\.id) != machines.map(\.id) else { return }
        try deps.machines.save(list)   // 投げたら、ここで終わり（何も変えていない）
        machines = list
        connections.setMachines(list)
    }

    /// internal。**登録の一覧の中身（足す・消す・置き換え）を変える、ただ1つの道**（設計 7.6「PC を消す・置き換える」）。並べ替えは moveMachines（中身は変えない）。(1) 置き換え後の一覧を作る。(2) 保存する（1回だけ。投げたら、ここで投げて何も変えない）。
    /// 一覧をまだ読めていない間: 先に load() をやり直す。読めたら、その一覧を一時の値として持ち、(1) をその一覧から作り直す。読めなければ preserveUnreadable()（投げたら失敗）の後で保存する。
    /// 保存に成功して初めて、一覧・接続・「読めていない」の印・帯を変える。(3) 消える登録ごとに connections.lock(source:reason: .machineRemoved)。(4) machines を入れ替えて connections.setMachines。(5) 消えた登録の store.remove。(6) 今見ている PC を選び直す
    func forget(machineIds: [String], adding: Machine?) throws {
        var base = machines
        if machinesUnread {
            do {
                base = try deps.machines.load()
            } catch {
                try deps.machines.preserveUnreadable()   // 投げたら、ここで失敗（何も変えない）
                base = machines
            }
        }
        var list = base.filter { m in !machineIds.contains(m.id) }
        if let adding { list = MachineList.adding(adding, to: list) }
        let kept = Set(list.map(\.id))
        let removed = base.map(\.id).filter { !kept.contains($0) }
        try deps.machines.save(list)   // (2)。投げたら、ここで終わり（何も変えていない）

        machinesUnread = false
        clearBanner(source: nil, kind: .machineList)
        if let owner = ui.banner?.source, removed.contains(owner) { ui.banner = nil }   // 消えた登録の帯は、種類によらず消す（保存の後だけ）
        for id in removed { connections.lock(source: id, reason: .machineRemoved) }   // (3)
        machines = list
        connections.setMachines(list)   // (4)
        for id in removed { store.remove(source: id) }   // (5)
        // PC ごとの知らせは、上の connections.lock(.machineRemoved) が出す .locked を Coordinator が消す（ここでは呼ばない）
        if list.isEmpty { reminders.allMachinesGone() }   // 0台になったら、対象の無い予約も消す
        if let current = screen.source, !list.contains(where: { $0.id == current }) {   // (6) 今の PC が消えた
            let sameKeyAdded = adding.flatMap { a in base.first { $0.id == current && $0.pcKey == a.pcKey } != nil ? a.id : nil }
            selectPC(sameKeyAdded ?? chooseSelection(in: list))
        } else if screen.source == nil {
            selectPC(chooseSelection(in: list))
        }
    }

    /// 知らせ・帯の文を、1件につき先頭 1,000 個の Unicode スカラーまでにする（切った時だけ「…」を付ける）
    static func clipped(_ text: String) -> String {
        let scalars = text.unicodeScalars
        guard scalars.count > 1000 else { return text }
        var head = String.UnicodeScalarView()
        head.append(contentsOf: scalars.prefix(1000))
        return String(head) + "…"
    }

    /// 1行を並びに足す。同じ文は足さない（つないだ文字ではなく、この配列で比べる）。10件を超えたら古い文から落とす
    static func appendLine(_ text: String, to lines: inout [String]) {
        guard !lines.contains(text) else { return }
        lines.append(text)
        if lines.count > 10 { lines.removeFirst(lines.count - 10) }
    }

    public func showToast(_ text: String) {
        let text = Self.clipped(text)
        if inBackground {
            Self.appendLine(text, to: &pendingToasts)   // 覚える（前面へ戻った時に、まとめて出す）
            return
        }
        // 前の文を出してから1秒以内（ちょうど1秒を含む）なら、置き換えずに行を足す。同じ文は足さない。どちらでも3秒を数え直す
        if let sinceToast, sinceToast() <= .seconds(1) {
            Self.appendLine(text, to: &toastLines)
        } else {
            toastLines = [text]
        }
        showLines()
    }

    /// 今の行を画面の文にして、3秒の時計を作り直す（前の時計は取り消す）
    private func showLines() {
        ui.toast = toastLines.joined(separator: "\n")
        toastTask?.cancel()
        sinceToast = elapsedTime(deps.clock)
        let end = deadlineSleep(deps.clock, after: .seconds(3))   // 期限は、Task を作る前に決める（Task が走り出すまでの遅れを足さない）
        pauseArrivalClock()   // 一時の知らせが出ている間は、押せる知らせの5秒を数えない（知らせが消えてから5秒）
        toastTask = Task { [weak self] in
            do { try await end() } catch { return }   // 取り消された（次の知らせ・裏へ回った）
            guard !Task.isCancelled else { return }   // 待ちが明けた後、走る前に取り消された（後の知らせを消さない）
            self?.ui.toast = nil
            self?.toastLines = []
            self?.armArrivalClock()
        }
    }

    /// 一時の知らせを消す（時計も取り消す）。裏へ回った時・片付け ③ で使う
    func dropToast() {
        toastTask?.cancel()
        toastTask = nil
        toastLines = []
        ui.toast = nil
        armArrivalClock()
    }

    /// 裏へ回った（Lifecycle が、いちばん始めに呼ぶ）: 知らせを消し、これからの知らせは覚える
    func enterBackground() {
        inBackground = true
        dropToast()
        dropArrival()   // 新しい質問の知らせは覚えない（戻っても出さない）
    }

    /// 前面へ戻った（認証の印・つなぐ の後に、Lifecycle が呼ぶ）: 覚えた知らせを1件ずつ並べて、まとめて出す。並べた後の1秒以内に同じ文が来ても、足さない
    func leaveBackground() {
        inBackground = false
        guard !pendingToasts.isEmpty else { return }
        toastLines = pendingToasts
        pendingToasts = []
        showLines()
    }

    public func dismissBanner() { ui.banner = nil }   // エラーの帯の × を押した
    /// エラーの帯を入れる（前の文は置き換える）。文は1,000 スカラーまでに切る
    func showBanner(_ text: String, source: String?, kind: BannerKind) {
        ui.banner = UIState.Banner(text: Self.clipped(text), source: source, kind: kind)
    }
    /// 今の帯が同じ種類で、帯の source が nil か同じ PC のときだけ消す
    func clearBanner(source: String?, kind: BannerKind) {
        guard let b = ui.banner, b.kind == kind, b.source == nil || b.source == source else { return }
        ui.banner = nil
    }

    /// 設定を開く、ただ1つの入口。ui の3つを同じ1回の更新で入れる（パネルと設定の入れ替わりを作らない）。パネルが出ていたら、panelShownChanged(false) を呼ぶ
    public func openSettings() {
        let wasShown = ui.showDecisions
        var next = ui
        next.showDecisions = false
        next.showMachines = false
        next.addingMachine = false
        next.machinePopupShown = false
        next.machineConfirmFor = nil
        next.showSettings = true
        ui = next
        dropArrival()   // 設定を開いた時は、新しい質問の知らせも消す
        if wasShown { for o in decisionsObservers { o.panelShownChanged(false) } }
    }
    /// 設定を閉じる、ただ1つの入口（設定のシートが閉じた知らせ・登録が終わった時 = PairingModel から呼ぶ）
    public func closeSettings() { ui.showSettings = false }
    /// ui.showDecisions を変える、ただ1つの入口。値が変わったときだけ panelShownChanged を呼ぶ。byUser = アプリの中で利用者が押した（ベル・知らせ）時だけ、unlockTapped() と同じ認証を1回始める（(a)）。**外から（通知・近道）は byUser: false。認証のきっかけを作らない**
    public func setDecisionsShown(_ on: Bool, byUser: Bool = true) {
        guard ui.showDecisions != on else { return }
        ui.showDecisions = on
        if on { ui.machinePopupShown = false }
        for o in decisionsObservers { o.panelShownChanged(on) }
        if on { dropArrival() }   // パネルを開いた時は、新しい質問の知らせも消す
        if on && byUser { unlock.userTapped() }   // 外からは認証のきっかけを作らない（byUser）
    }

    // MARK: 新しい質問の知らせ（設計 6.7。出す・押す条件は arrivalAllowed と DecisionsPanelModel.openFromArrival）

    /// 新しい質問の知らせを出す（5秒。showToast と同じ時計の作り）。出してよいかは、呼ぶ前に arrivalAllowed で見る
    public func showArrival(source: String, id: String?, count: Int, heading: String) {
        arrivalCount += 1   // 消した後も戻さない（古い番号を使い回さない）
        ui.arrival = Arrival(serial: arrivalCount, source: source, id: id, count: count, heading: heading)
        armArrivalClock()
    }

    /// 押せる知らせの5秒を、今の状態で作り直す（前の時計は取り消す）。一時の知らせが出ている間は、作らない（知らせが消えてから5秒）
    private func armArrivalClock() {
        arrivalTask?.cancel()
        arrivalTask = nil
        guard ui.arrival != nil, ui.toast == nil, !covered else { return }   // 覆いの間は数えない（外れたら、applyCovered が始め直す）
        let end = deadlineSleep(deps.clock, after: .seconds(5))
        arrivalTask = Task { [weak self] in
            do { try await end() } catch { return }   // 取り消された（次の知らせ・消した・一時の知らせが出た）
            guard !Task.isCancelled else { return }
            self?.dropArrival()
        }
    }

    /// 一時の知らせが出ている間の、押せる知らせの時計を止める（知らせが消えた時に armArrivalClock で作り直す）
    private func pauseArrivalClock() {
        arrivalTask?.cancel()
        arrivalTask = nil
    }

    /// 新しい質問の知らせを消す（時計も取り消す）。裏へ回った時・片付け ②（その PC の分）・③・パネル・設定を開いた時・押した時に使う
    func dropArrival() {
        arrivalTask?.cancel()
        arrivalTask = nil
        ui.arrival = nil
    }

    /// 新しい質問の知らせを出してよい状況か。出す時と、押した時の両方で見る（「だめ」は canOpenDecisionsFromOutside と同じ1つの条件。裏へ回った時だけ足す。覚えない）
    var arrivalAllowed: Bool { canOpenDecisionsFromOutside && !inBackground && !covered }

    /// 押せる知らせを、今、描く・読む・押せるか。描く・読む・押すは、この1つの値で決める（View は blocked だけを持つ）。覆い・選ぶ画面の間は blocked
    public func visibleArrival(blocked: Bool) -> Arrival? {
        guard arrivalAllowed, !blocked, ui.toast == nil else { return nil }
        if case .fetching = media.state { return nil }
        return ui.arrival
    }

    /// 読み上げる押せる知らせの番号。同じ番号は一度だけ（画面を作り直しても、読み直さない）
    @ObservationIgnored private var announcedSerial: Int?
    public func takeAnnouncement(_ serial: Int) -> Bool {
        guard ui.arrival?.serial == serial, announcedSerial != serial else { return false }
        announcedSerial = serial
        return true
    }

    /// 待っている押せる知らせの質問に、後から鍵がかかった: 保存していた見出しを消す（番号と時計はそのまま）
    func hideArrivalHeading() {
        guard let a = ui.arrival else { return }
        ui.arrival = Arrival(serial: a.serial, source: a.source, id: a.id, count: a.count, heading: "")
    }


    /// 外から開く要求が受けられてからの経過（時計の値を閉じ込めたもの）。**持つのは1つだけ**（新しい要求が、前の要求を置き換える）
    @ObservationIgnored private var outsideRequestAge: (@Sendable () -> Duration)?
    /// 端末の前に、何かが出ている・出しかけ・閉じかけか。IkesuApp.init の1回だけで入れる。nil は「何も出ていない」
    @ObservationIgnored public var frontBusy: (@MainActor () -> Bool)?

    /// 外から「判断待ちを開く」と言われた。呼ぶのは OutsideEntry.openDecisions だけ
    public func requestDecisionsFromOutside() {
        outsideRequestAge = elapsedTime(deps.clock)
        consumeOutsideRequest()
    }

    /// 要求を消費する、ただ1つの関数。呼ぶ所は3つ: requestDecisionsFromOutside の中・Lifecycle が .active を受けた処理の終わり・captureStateChanged の終わり
    func consumeOutsideRequest() {
        guard let age = outsideRequestAge else { return }
        guard age() <= .seconds(30) else { outsideRequestAge = nil; return }   // 古い: 捨てる
        guard started, lifecycle.isActive, !covered else { return }            // まだ: 持ったまま
        outsideRequestAge = nil                                                // そろった。判定は1回だけ。開いても開かなくても終わり
        guard canOpenDecisionsFromOutside else { return }                      // だめ: 捨てる。後から開かない
        setDecisionsShown(true, byUser: false)
    }

    /// 「だめ」でない。外からの入口と、知らせが、同じこれを使う
    public var canOpenDecisionsFromOutside: Bool {
        !ui.showDecisions && overlayHost == .root && !ui.showMachines && !ui.machinePopupShown
            && !machines.isEmpty && !(frontBusy?() ?? false)
    }
    public var overlayHost: OverlayHost {
        OverlayHost.resolve(showSettings: ui.showSettings, pickerShown: ui.pickerShown, showDecisions: ui.showDecisions,
                            compactWidth: ui.compactWidth, screenSheet: ui.screenSheet)
    }
    public func setPickerShown(_ on: Bool) {
        ui.pickerShown = on
        if on { ui.machinePopupShown = false }
    }
    public func setCommentFocused(_ on: Bool) { ui.commentFocused = on }
    /// PC 名の一覧で PC を選んだ。最初に一覧を閉じる（今と同じ PC を選んでも閉じる）
    public func selectMachine(id: String) {
        setMachineListShown(false)
        selectPC(id)
    }
    public func setMachineListShown(_ on: Bool) {
        var next = ui
        if on { next.machinePopupShown = false }   // 一覧を開いたら、小さな一覧は閉じる（同時に2つは出さない）
        if !on {
            next.machineConfirmFor = nil    // 一覧を閉じたら、残っている確かめの受け渡しも消す（次に開いた一覧へ持ち越さない）
            next.addingMachine = false
        }
        next.showMachines = on
        ui = next
    }
    /// 「PC を追加」のページを開く、ただ1つの入口（PC の一覧の行・状態の文のボタン・0台の「QR を読み取る」）。PC の一覧のシートの、次の段として出す
    public func openAddMachine() {
        let closesPanel = ui.showDecisions && ui.compactWidth   // 狭い幅のパネルはシートなので、同時に出せない。横に並ぶパネルは残す
        var next = ui
        if closesPanel { next.showDecisions = false }
        next.showSettings = false
        next.machinePopupShown = false
        next.machineConfirmFor = nil
        next.showMachines = true
        next.addingMachine = true
        ui = next
        dropArrival()   // 設定を開いた時と同じく、新しい質問の知らせも消す
        if closesPanel { for o in decisionsObservers { o.panelShownChanged(false) } }
    }
    /// 「PC を追加」から一覧へ戻る（戻るボタン・接続情報での追加が済んだ時）。一覧は開いたまま
    public func closeAddMachine() { ui.addingMachine = false }
    /// 「PC を追加」の次の段（接続情報で追加）の出し入れ。「PC を追加」を出していない時は、出さない
    public func setManualAddShown(_ on: Bool) { ui.addingManually = on && ui.addingMachine }

    /// 帯の PC 名の長押し（と、支援機能の「PC を切り替える」）。PC が2台以上で、ほかに何も出ていない時だけ小さな一覧を出す。1台・0台の時は、短く押した時と同じ（一覧を開く）
    public func openMachinePopup() {
        guard machines.count >= 2 else { return setMachineListShown(true) }
        // 横に並ぶパネルは PC の画面を隠さないので、出している時も開く。狭い幅のシートは overlayHost が .root でないので開かない
        guard overlayHost == .root, !ui.showMachines, !(frontBusy?() ?? false) else { return }
        ui.machinePopupShown = true
        dropArrival()   // 小さな一覧を出した時は、新しい質問の知らせも消す（出している間は、知らせを出さない）
    }
    /// 小さな一覧を閉じる。閉じる条件の入口（外を押した・Esc・選んだ・一覧や設定やパネルや画像などが開いた・PC が2台を切った・回転・裏へ回った）
    public func closeMachinePopup() { if ui.machinePopupShown { ui.machinePopupShown = false } }
    /// 小さな一覧で行を押した。今見ている PC なら閉じるだけ。打ちかけの文字か声が残っていれば（needsConfirm）替えずに、一覧を、その PC の確かめから開く。残っていなければそのまま替える
    public func choosePopupMachine(id: String, needsConfirm: Bool) {
        ui.machinePopupShown = false
        if id == self.screen.source { return }
        if needsConfirm {
            ui.machineConfirmFor = id
            setMachineListShown(true)
        } else {
            selectPC(id)
        }
    }
    /// 一覧が、確かめから始める PC を1度だけ受け取る（読んだら消す）
    public func takeMachineConfirm() -> String? {
        defer { ui.machineConfirmFor = nil }
        return ui.machineConfirmFor
    }

    /// 鍵を作り直す（設計 7.6 E23）。失敗は ui.keyError に入れる（投げない）。いちばん始めに、種類が .key の帯を消す。次に、一覧をまだ読めていなければ読み直す（読めなければ、鍵を変えずに終わり、帯を出す）
    public func regenerateOperateKey() {
        clearBanner(source: nil, kind: .key)
        guard reloadMachinesIfUnread() else { return }
        connections.resetForKeyChange()   // (1)〜(4)
        do {
            try deps.operateKey.reset()   // (5)
            ui.keyError = nil   // (6)
            showBanner("鍵を作り直しました。各 PC に登録し直してください", source: nil, kind: .key)
            connections.keyChangeFinished()
        } catch let failure as OperateKeyFailure {   // (7) 失敗: 接続を始めない（keyChangeFinished を呼ばない）
            ui.keyError = failure == .notEnrolled ? "設定アプリで Face ID / Touch ID を登録してください" : "鍵を作れませんでした。もう一度"
        } catch {
            ui.keyError = "鍵を作れませんでした。もう一度"
        }
    }

    // MARK: internal（この中の部品だけが使う）

    /// 覆いの変わり目。覆いの間は押せる知らせの5秒を止め、外れたら始め直す（覆いの裏で時計が進まない）
    func applyCovered(_ on: Bool) {
        guard covered != on else { return }
        covered = on
        if on { pauseArrivalClock() } else { armArrivalClock() }
    }

    /// 一覧を、まだ読めていなければ読み直す。読めたら一覧を採用し帯を消す。読めなければ帯を出す（false）
    @discardableResult func reloadMachinesIfUnread() -> Bool {
        guard machinesUnread else { return true }
        do {
            let list = try deps.machines.load()
            machinesUnread = false
            clearBanner(source: nil, kind: .machineList)
            adoptMachines(list)
            return true
        } catch {
            machinesUnread = true
            adoptMachines([])
            showBanner("PC の一覧を読めませんでした。PC を登録し直してください。", source: nil, kind: .machineList)
            return false
        }
    }

    /// 一覧を入れ、接続の一覧を入れ替え、今見ている PC を選び直す（今の PC が残っていれば、そのまま）
    private func adoptMachines(_ list: [Machine]) {
        machines = list
        connections.setMachines(list)
        if let current = screen.source, list.contains(where: { $0.id == current }) { return }
        selectPC(chooseSelection(in: list))
    }

    /// 今見ている PC を選ぶ順: つながって操作できる → つながっている（握手が済んでいる。つなぎ中は含めない = 電源の切れた PC を選んで待たせない）→ 一覧の最初
    private func chooseSelection(in list: [Machine]) -> String? {
        let ids = list.map(\.id)
        if let op = ids.first(where: { connections.sources[$0]?.auth == .operable }) { return op }
        let shaken: Set<AuthState> = [.headingsOnly, .awaitingOperateOK]
        if let conn = ids.first(where: { connections.sources[$0].map { shaken.contains($0.auth) } ?? false }) { return conn }
        return ids.first
    }

    /// 今見ている PC を替える。実際に替わった時だけ、先に取得を止め（端末から始めた分だけ）、登録された順に知らせる
    func selectPC(_ id: String?) {
        guard screen.source != id else { return }
        screen.select(source: id)
        media.cancelFromTerminal()
        for o in selectionObservers { o.selectedMachineChanged(to: id) }
    }

    /// 今見ている PC の判定の前の値（回線）。つなぐかどうかは connectDisconnected が決める
    private func pathChanged(_ up: Bool) {
        let was = lastPath
        lastPath = up
        if was == false && up { connections.connectDisconnected() }
    }

    /// 1時間ごとの掃除（待ちは start で1つだけ作る。AppModel は弱く持ち、無くなっていたら終わる）
    private func startHourlyPrune() {
        guard hourlyPrune == nil else { return }
        let clock = deps.clock
        let first = deadlineSleep(clock, after: .seconds(3600))   // 期限は、Task を作る前に決める
        hourlyPrune = Task { [weak self] in
            var wait = first
            while true {
                do { try await wait() } catch { return }
                guard let self else { return }
                self.mediaStore.prune()
                wait = deadlineSleep(clock, after: .seconds(3600))
            }
        }
    }

    func pruneMedia() { mediaStore.prune() }

    /// 「PC 側: <message>」（空の message でも、そのまま付ける）
    static func pcText(_ message: String) -> String { "PC 側: " + message }
}
