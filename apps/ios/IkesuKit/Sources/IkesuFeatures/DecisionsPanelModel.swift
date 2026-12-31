import Foundation
import Observation
import IkesuProtocol
import IkesuCore
import IkesuLink
@MainActor @Observable public final class DecisionsPanelModel: LockSweeping, DecisionsObserving {
    /// 一覧の1行。heading は「<番号>. 」+ decisionHeading(raw_title, raw_body, kind)（**一覧は raw_title・raw_body、詳細は title・body**。K/MainActivity.kt:384, 425）。questionLabel は一覧の行の補足。locked・空白だけなら nil。**locked は app.connections.isLocked(その項目)**（詳細と同じ1つの関数）。createdMs は PC が送った作成時刻（無ければ nil）。note は「書きかけ」（下書きがある行。鍵の行は必ず nil）
    public struct Row: Equatable, Identifiable, Sendable { public let id: String; public let heading: String; public let place: String; public let questionLabel: String?; public let locked: Bool; public let createdMs: Int64?; public let note: String? }
    // 強い参照でよい: AppModel と、このモデルは、どちらもアプリの終わりまで生きる（register で互いに持ち合うので、試験の中でも解放されない）
    @ObservationIgnored let app: AppModel

    public init(app: AppModel) {
        self.app = app
        // 全部の保存されるプロパティが入ってから、自分を登録する（作る側・試験は呼ばない）
        app.register(self)
        app.register(decisions: self)
    }

    public var rows: [Row] {
        app.store.items.enumerated().map { index, d in
            let item = d.raw
            let question = item.string("question_label")
            let locked = app.connections.isLocked(d)
            let blank = question.unicodeScalars.allSatisfy { CharacterSet.whitespacesAndNewlines.contains($0) }
            return Row(
                id: d.id,
                heading: "\(index + 1). " + DecisionPresentation.decisionHeading(title: item.string("raw_title"), body: locked ? "" : item.string("raw_body"), kind: locked ? "agent_prompt" : item.string("kind")),
                place: item.string("location"),
                questionLabel: locked || blank ? nil : question,
                locked: locked,
                createdMs: app.store.createdMs(for: d),
                note: rowNote(d.id, locked: locked))
        }
    }
    /// 下書きが残っている行の印（鉛筆の絵を付けるのは、この印だけ。送信の状態の印には絵を付けない）
    public static let draftNote = "書きかけ"
    /// 行の印。鍵がかかった行には出さない。送信の状態（送信中・送信待ち・確認待ち・回答しました）が優先し、ほかは下書きが残っている時だけ「書きかけ」
    private func rowNote(_ id: String, locked: Bool) -> String? {
        if locked { return nil }
        switch app.answers.status(for: id) {
        case .sending: return "送信中"
        case .awaitingReconnect: return "送信待ち"
        case .unknown: return "確認待ち"
        case .answered: return "回答しました"
        case .idle, .failed: return app.answers.hasUnsentDraft(for: id) ? DecisionsPanelModel.draftNote : nil
        }
    }
    /// 今の時刻（ms）。行の「経った時間」を描く時に使う（時計は依存の now を通す。試験では差し替えられる）
    public func nowMs() -> Int64 { let now = app.deps.now; return Int64(now().timeIntervalSince1970 * 1000) }
    public var count: Int { app.store.items.count }
    /// つながっていない PC（切れている・つなぎ中）。一覧の順。「未接続」の文と、0件の文が同じ判定を使う
    private var unconnectedMachines: [Machine] {
        app.machines.filter { m in
            let auth = app.connections.sources[m.id]?.auth ?? .disconnected
            return auth == .disconnected || auth == .connecting
        }
    }
    public var disconnectedNote: String? {   // 一覧の上に出す「未接続: <名前>、<名前>」（つながっていない PC の名前を、一覧の順に）。全部つながっていれば nil（K/MainActivity.kt:216, 233, 362）
        let names = unconnectedMachines.map(\.name)
        guard !names.isEmpty else { return nil }
        return "未接続: " + names.joined(separator: "、")
    }
    /// 判断待ちが0件の時の文。全部つながっている・0台は「判断待ちはありません」、一部だけつながっていない・1台もつながっていないは、つながりに合わせて言い分ける
    public var emptyNote: String {
        let total = app.machines.count
        let unconnected = unconnectedMachines.count
        if total == 0 || unconnected == 0 { return "判断待ちはありません" }
        if unconnected == total { return "まだ判断待ちを確認できません" }
        return "接続済みの PC に\n判断待ちはありません"   // 途中で折れないよう、切れ目を決めて置く
    }
    public private(set) var detail: DecisionDetailModel? {   // 書き換えてから知らせる（理由は AppModel.ui）
        get { access(keyPath: \.detail); return detailNow }
        set { detailNow = newValue; withMutation(keyPath: \.detail) {} }
    }
    @ObservationIgnored private var detailNow: DecisionDetailModel?
    /// 巡回（U2）。始めた時の候補を、その時の一覧の順で持つ。後から足さない。index は今の位置。running は、巡回中か（戻るで false になり、続きで true に戻る）
    public struct Tour: Equatable, Sendable { public var ids: [String]; public var index: Int; public var running: Bool }
    /// 一覧の上のボタン: 始める（候補が2件以上）・中断中の続き（残りの候補が1件以上）
    public enum TourButton: Equatable, Sendable { case start(count: Int), resume(count: Int) }
    public private(set) var tour: Tour?
    /// 自動で閉じるのを止めている。最初は false。パネルを閉じた時だけ false に戻す
    public private(set) var closeHeld = false
    /// ほかで片付いた結果（answeredElsewhere・cancelled・expired）を受けたのに、まだ古い一覧に残っている id。一覧からその id が消えた時に外す
    public private(set) var ended: Set<String> = []
    /// 声の持ち主を読む入口（App の組み立てで入れる。初めは何も持たない）
    public var voiceOwner: () -> VoiceModel.Owner? = { nil }
    /// ベルを押した時の入口（1つだけ）。出ていれば閉じる。出ていなければ、判断待ちがちょうど1件の時は、その詳細を直に開く（id は押した時に1回だけ読む。出した後に読み直さない）。0件・2件以上は、一覧が出る
    public func bellTapped() {
        if app.ui.showDecisions { app.setDecisionsShown(false); return }
        let only: String? = app.store.items.count == 1 ? app.store.items[0].id : nil
        app.setDecisionsShown(true)
        if let only { open(id: only) }
    }
    /// 一覧に無い id は、何もしない（詳細を開かず、前の詳細も閉じない）。今の詳細と同じ id も、何もしない（一覧が変わっても、開いている詳細を作り直さない）。前の詳細は、別の id に替える所で離す（取得の停止と detailLeft）
    public func open(id: String) {
        guard app.store.ids.contains(id) else { return }
        if detail?.decisionId == id { return }
        leaveDetail(notify: true)
        let opened = DecisionDetailModel(app: app, panel: self, decisionId: id)
        // 自分が答えた行を開き直した時も、答えた後の詳細として扱う（消えた時に閉じる判定の入口。手順 4）
        if app.answers.status(for: id) == .answered { opened.ownAnswered = true }
        detail = opened
    }
    /// **利用者が閉じた・替えた・判断待ちが一覧から消えた**とき。開いている詳細が無ければ何もしない。**詳細を閉じる道（ここ・open(id:) で前の詳細を替える・片付け sweep）は、どれも同じ1つの内部の手順を通り、そこで app.media.cancel(decisionId: 前の詳細の id) を1回呼ぶ**（その詳細から始めた取得だけが止まる。ほかの判断待ち・端末から始めた取得には触らない）。**app.detailLeft(decisionId:)（録音を止める）は、ここと open(id:) だけ**で、片付けからは呼ばない（録音は VoiceModel の sweep が片付ける）
    public func closeDetail() { leaveDetail(notify: true) }
    /// 渡された詳細が、今の詳細の時だけ閉じる（替わった後に届いた、前の詳細の「閉じた」では何もしない）
    public func closeDetail(_ shown: DecisionDetailModel) {
        guard detail === shown else { return }
        closeDetail()
    }
    /// パネルから設定を開く: closeDetail() → app.openSettings()
    /// 新しい質問の知らせの行を押した。押した時の知らせが今のものと同じで、今も出してよく、画面が塞がっていない時だけ開く（ベルの道は通らない）
    public func openFromArrival(serial: Int, blocked: Bool) {
        // 押しかけた間に別の知らせに替わった・出せなくなった（一時の知らせ・取得の準備・覆い）時は、何もしない
        guard let arrival = app.visibleArrival(blocked: blocked), arrival.serial == serial else { return }
        app.dropArrival()
        app.setDecisionsShown(true)   // 1回だけ
        if let id = arrival.id { open(id: id) }   // 消えていれば、一覧のまま（open(id:) が何もしない）
    }

    public func openSettings() {
        closeDetail()
        endTour()
        app.openSettings()
    }
    /// 戻る操作の行き先（状態は変えない。呼ぶ側が、設定を閉じる・詳細を閉じる・パネルを閉じる、を行う）
    public func back() -> BackTarget {
        BackNav.target(showingSettings: app.ui.showSettings, showingDetail: detail != nil)
    }
    /// このパネルを開いている間に、この端末の回答が answered になった（K/MainActivity.kt:191）。閉じた時に false に戻す。閉じている間の結果では立てない（だから、開いた時は、いつも false）
    public private(set) var answeredHere: Bool = false
    /// **閉じる判定は、ここ1つ**。(1) answered で、パネルが開いていれば（ui.showDecisions）answeredHere = true。(2) **開いている詳細に、出す中身が無ければ closeDetail()**（判断待ちが store.items に無く、app.answers.submittedDecision も無い。**回答の状態は見ない** = 送信待ちが残っていても、中身が片付けで消えていれば閉じる。別の判断待ちの詳細は閉じない）。
    /// (3) PanelClose.afterAnswer(answeredHere:remaining:sending:settingsVisible:) が true なら app.setDecisionsShown(false)
    public func decisionsOrAnswersChanged(result: AnswerEvent?) {
        if result?.outcome == .answered && app.ui.showDecisions { answeredHere = true }
        if let r = result { tourResultHead(r) }   // 手順 1・2（今の詳細の成功・ほかでの終わり）
        // 手順 3: 巡回で次へ。今の位置の質問の、自分の成功だけ
        if let r = result, r.outcome == .answered, let t = tour, t.running, t.ids[t.index] == r.decisionId,
           detail?.decisionId == r.decisionId {
            advanceTour()
        }
        // 手順 4: 出す中身が無ければ閉じる。自分の成功で無い時は、閉じるのを止める（一覧に留まる）
        if let d = detail, !app.store.ids.contains(d.decisionId),
           app.answers.submittedDecision(for: d.decisionId) == nil {
            if !d.ownAnswered {
                closeHeld = true
                if var t = tour, t.running, t.ids[t.index] == d.decisionId { t.running = false; tour = t }
            }
            closeDetail()
        }
        // 質問ごとの鍵が掛かった: 取り消し用の1枚を残さない（鍵を解いても戻せないように。下書きは今のまま）
        if let d = detail, d.locked { d.discardTransient() }
        // コメントを書けない物になった: 🎤 が消えて止められないので、録音を止める（詳細は開いたまま）
        if let d = detail, d.locked || !d.allowText { app.commentClosed(decisionId: d.decisionId) }
        discardExhaustedTour()
        // 手順 6: 一覧から消えた id を外す
        ended = ended.filter { app.store.ids.contains($0) }
        // 手順 7: 今の式。閉じるのを止めている時は閉じない
        if PanelClose.afterAnswer(answeredHere: answeredHere, remaining: app.store.items.count,
                                  sending: app.answers.pendingCount, settingsVisible: app.ui.showSettings), !closeHeld {
            app.setDecisionsShown(false)
        }
    }
    /// **閉じた時だけ**: answeredHere = false と closeDetail()。開いた時は、何もしない
    public func panelShownChanged(_ shown: Bool) {
        guard !shown else { return }
        answeredHere = false
        closeHeld = false
        endTour()
        closeDetail()
    }
    /// 設計 7.6 の片付けの表の、このクラスの行。① は何もしない（詳細も読み込みも続ける）。② は、開いている詳細がその PC のときだけ閉じる。③ は詳細を閉じる（パネルは開いたまま）。片付けでは app.detailLeft を呼ばない
    public func sweep(_ scope: SweepScope) {
        switch scope {
        case .transportLost(let source):   // ①: 下書きと読み込みは残す。取り消しの1枚だけ、その PC の詳細から消す
            if detail?.source == source { detail?.discardTransient() }
        case .machine(let source, _):   // 巡回と ended は、どの PC の②でも消す（閉じるのは、この詳細の PC の時だけ）
            endTour()
            if detail?.source == source { leaveDetail(notify: false) }
        case .all:
            endTour()
            leaveDetail(notify: false)
        }
    }

    // MARK: 巡回（U2）

    /// 巡回に入る質問（計画 2.7）。始める・再開・件数・次へ、の全部で、この1つの関数を使う。鍵のかかった質問も入る
    func isTourCandidate(_ id: String) -> Bool {
        guard app.store.ids.contains(id), !ended.contains(id) else { return false }
        switch app.answers.status(for: id) {
        case .idle, .failed: break
        default: return false   // 送信中・送信待ち・確認待ち・回答しました
        }
        guard app.answers.draft(for: id).isBlank else { return false }   // 書きかけは開かない
        return voiceOwner() != .comment(decisionId: id)   // 文字にしている最中の質問は、自動では開かない
    }

    /// 巡回中で、開いている詳細が巡回の今の質問（ids[index]）の時の位置（1始まりの今の数, 始めた時の数）。それ以外は nil
    private var tourPosition: (now: Int, total: Int)? {
        guard let t = tour, t.running, let d = detail, t.index < t.ids.count, t.ids[t.index] == d.decisionId else { return nil }
        return (t.index + 1, t.ids.count)
    }
    /// 巡回中の詳細の帯に出す「今の位置 / 始めた時の数」（例: 2 / 5）
    public var tourPositionText: String? {
        tourPosition.map { "\($0.now) / \($0.total)" }
    }
    /// 同じ位置を、読み上げ用の言い方で（「5分の2」「2月5日」と読まれないように）
    public var tourPositionSpoken: String? {
        tourPosition.map { "\($0.total)件中 \($0.now)件目" }
    }
    /// 一覧の上のボタン。巡回中は出さない。中断中は残りの候補の数（今の位置を含む）。残りが0なら、新しく始める判定へ戻る
    public var tourButton: TourButton? {
        if let t = tour {
            if t.running { return nil }
            let rest = t.ids[t.index...].filter(isTourCandidate).count
            if rest > 0 { return .resume(count: rest) }
        }
        let n = app.store.items.map(\.id).filter(isTourCandidate).count
        return n >= 2 ? .start(count: n) : nil
    }

    /// 一覧の順で候補を集めて、最初の質問を開く（候補が2件より少なければ何もしない）
    public func startTour() {
        let ids = app.store.items.map(\.id).filter(isTourCandidate)
        guard ids.count >= 2 else { return }
        tour = Tour(ids: ids, index: 0, running: true)
        open(id: ids[0])
    }

    /// 中断した巡回の続き。今の位置からの残りの候補の最初を開く。無ければ巡回を終える
    public func resumeTour() {
        guard let t = tour else { return }
        guard let at = t.ids[t.index...].firstIndex(where: isTourCandidate) else { tour = nil; return }
        tour = Tour(ids: t.ids, index: at, running: true)
        open(id: t.ids[at])
    }

    /// 次へ進む（自分の成功・「あとで」が受け入れられた後）。今の位置より後ろの最初の候補。無ければ巡回を終えて、詳細を閉じる
    private func advanceTour() {
        guard let t = tour else { return }
        if let next = ((t.index + 1)..<t.ids.count).first(where: { isTourCandidate(t.ids[$0]) }) {
            tour = Tour(ids: t.ids, index: next, running: true)
            open(id: t.ids[next])
        } else {
            tour = nil
            closeDetail()
        }
    }

    /// 利用者が、今の詳細を「戻る」で閉じた時の入口（閉じる道は、この1つと、ほかの閉じる道）。巡回中で、この質問が今の位置なら中断する。古い詳細では何もしない
    public func backTapped(_ shown: DecisionDetailModel) {
        guard detail === shown else { return }
        if var t = tour, t.running, t.ids[t.index] == shown.decisionId { t.running = false; tour = t }
        closeDetail()
        discardExhaustedTour()
    }

    /// 中断している巡回で、今の位置より後ろ（今の質問を含む）に候補が無くなったら、巡回を消す。「続きを見る」は出ず、次に一覧から始める時は新しく数え直す。tourButton の getter では状態を変えない（ここで消す）
    private func discardExhaustedTour() {
        guard let t = tour, !t.running else { return }
        if !t.ids[t.index...].contains(where: isTourCandidate) { tour = nil }
    }

    /// 「あとで」が受け入れられた時。今の詳細でなければ何もしない。巡回中でこの質問が今の位置なら次へ。そうでなければ今と同じく閉じる
    public func laterAccepted(_ shown: DecisionDetailModel) {
        guard detail === shown else { return }
        if let t = tour, t.running, t.ids[t.index] == shown.decisionId {
            advanceTour()
        } else {
            closeDetail()
            discardExhaustedTour()   // 中断した巡回の、残りが0件の時の片付け（行から開いて「あとで」で閉じた時も）
        }
    }

    /// 巡回と ended を消す（パネルを閉じた・設定を開いた・② ③）。closeHeld は、パネルを閉じた時だけ戻すので、ここでは触らない
    private func endTour() {
        tour = nil
        ended = []
    }

    /// 結果の手順 1・2（計画 2.7）。成功は、今見ている質問の成功なら、その詳細が自分の成功を持ち、閉じるのを止めない。ほかでの終わりは、一覧に残っていれば ended に入れ、今の質問なら閉じて止める
    private func tourResultHead(_ r: AnswerEvent) {
        switch r.outcome {
        case .answered:
            if let d = detail, d.decisionId == r.decisionId {
                d.ownAnswered = true
                closeHeld = false
            }
        case .answeredElsewhere, .cancelled, .expired:
            if app.store.ids.contains(r.decisionId) { ended.insert(r.decisionId) }
            if let d = detail, d.decisionId == r.decisionId {
                closeHeld = true
                if var t = tour, t.running, t.ids[t.index] == r.decisionId { t.running = false; tour = t }
                closeDetail()
            }
        default:
            break   // 失敗・再認証・確認待ちでは、巡回は動かない
        }
    }

    /// 詳細を離れる、ただ1つの手順。取得を止める（その詳細から始めた分だけ）→ 通知（利用者の操作だけ）→ 外す
    private func leaveDetail(notify: Bool) {
        guard let old = detail else { return }
        old.discardTransient()
        detail = nil
        app.media.cancel(decisionId: old.decisionId)
        if notify { app.detailLeft(decisionId: old.decisionId) }
    }
}
