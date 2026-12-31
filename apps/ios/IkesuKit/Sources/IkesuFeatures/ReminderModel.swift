import Foundation
import Observation
import IkesuCore

/// 「10分後に知らせる」。状態は3つ: 無し／聞いている間／予約あり。作るのは AppModel だけ（lazy var reminders）
@MainActor @Observable public final class ReminderModel {
    public static let delay: Duration = .seconds(600)
    public struct Target: Equatable, Sendable {
        public let id: String
        public let source: String
        public init(id: String, source: String) { self.id = id; self.source = source }
    }
    public enum State: Equatable, Sendable {
        case none
        case asking(Target?, drop: Bool)             // OS の返事を待っている。drop = 待っている間に対象が片付いた
        case set(Target?, due: Date, rung: Bool)     // 予約がある。due は表示だけ。rung = 10分たった（もう鳴った）。Target が nil = 対象の無い予約
    }
    public private(set) var state: State = .none
    @ObservationIgnored unowned let app: AppModel
    @ObservationIgnored private var sinceAdd: (@Sendable () -> Duration)?   // OS に足す直前からの経過。「10分たったか」は、これだけで決める
    @ObservationIgnored private var expiry: Task<Void, Never>?

    init(app: AppModel) { self.app = app }

    public func isSet(for id: String) -> Bool {
        if case .set(let t, _, false) = state { return t?.id == id }
        return false
    }
    public var asking: Bool { if case .asking = state { return true }; return false }
    public func title(for id: String) -> String {
        if case .set(let t, let due, false) = state, t?.id == id { return due.formatted(date: .omitted, time: .shortened) }
        return "10分後"
    }
    public func spoken(for id: String) -> String {
        if case .set(let t, let due, false) = state, t?.id == id { return "\(due.formatted(date: .omitted, time: .shortened)) の知らせを取り消す" }
        return "10分後に、この端末で知らせる"
    }

    /// ボタン。呼ぶのは（番号 7 で入る）DecisionDetailModel.remindTapped だけ
    public func toggle(_ target: Target) {
        fired()                                                  // 10分たっていたら、先に「鳴った」にする
        switch state {
        case .asking: return                                     // 1度に1つ
        case .set(let t, _, false) where t == target:
            leave(to: .none)
            app.showToast("知らせを取り消しました")
        default:
            enter(target)
            Task { [weak self] in await self?.complete(quiet: false) }
        }
    }
    /// 通知の「もう10分後」。OS に足し終えて、状態を替えてから戻る（戻ると、iOS はアプリを止めてよい）
    public func snoozed() async {
        fired()
        switch state {
        case .asking, .set(_, _, false): return                  // 聞いている間・まだ鳴っていない予約がある間は、何もしない
        case .set(let t, _, true): enter(t)                      // 鳴った予約の対象を引き継ぐ
        case .none: enter(nil)                                   // 対象を知らない: 対象の無い予約
        }
        await complete(quiet: true)
    }
    /// 通知が出た・押された。10分たった予約だけを「鳴った」にする
    public func fired() {
        guard case .set(let t, let due, false) = state, let since = sinceAdd, since() >= Self.delay else { return }
        leave(to: .set(t, due: due, rung: true))
    }
    public func ended(id: String) { drop { $0?.id == id } }                   // 答えた・ほかで答えた・取り消し・期限切れ
    public func machineGone(source: String) { drop { $0?.source == source } } // 外した・取り消された
    public func allMachinesGone() {                                           // 0台（保存できた後だけ）。対象の無い予約も消す
        if case .none = state {                                               // 再起動の後は、モデルが知らない予約が OS に残っている: それも消す
            app.deps.reminders.cancelPending()
            app.deps.reminders.clearDelivered()
            return
        }
        drop { _ in true }
    }
    public func listChanged(source: String) {                                 // その PC の snapshot を、今の接続で受けている時だけ
        guard app.connections.hasSnapshot(source: source) else { return }
        drop { t in t.map { $0.source == source && !self.app.store.ids.contains($0.id) } ?? false }
    }

    /// 聞き始める。前の予約は、ここで OS の側からも消す（まだ鳴っていなければ予約を、鳴った後なら通知センターの知らせを）
    private func enter(_ target: Target?) {
        expiry?.cancel(); expiry = nil
        switch state {
        case .set(_, _, false): app.deps.reminders.cancelPending()
        case .set(_, _, true): app.deps.reminders.clearDelivered()
        case .none:                                              // 再起動の後は、モデルが知らない予約が OS に残っていることがある。新しく聞く前に消す
            app.deps.reminders.cancelPending()
            app.deps.reminders.clearDelivered()
        case .asking: break
        }
        state = .asking(target, drop: false)
    }
    /// 聞いている間を抜ける、ただ1つの関数。許可 → 片付いていないかを見る → OS に足す → 片付いていないかを見る
    private func complete(quiet: Bool) async {
        let permission = await app.deps.reminders.prepare()
        guard case .asking(_, let droppedEarly) = state else { return }
        if droppedEarly { leave(to: .none); return }             // 待っている間に片付いた: OS に足さない
        switch permission {
        case .denied:
            leave(to: .none)
            app.showToast("通知が許可されていません。設定アプリの「通知」→「ikesu」で許可してください")
            return
        case .failed:
            leave(to: .none)
            app.showToast("知らせを予約できませんでした")
            return
        case .allowed(let summaryOn):
            let since = elapsedTime(app.deps.clock)              // 足す直前から測る（OS の10分より、少し早く始まる）
            let due = app.deps.now().addingTimeInterval(600)
            let added = await app.deps.reminders.add(after: Self.delay)
            guard case .asking(let target, let dropped) = state else { return }
            if !added {
                leave(to: .none)
                if !dropped { app.showToast("知らせを予約できませんでした") }
            } else if dropped {
                leave(to: .none)                                 // 足している間に片付いた: 足された予約を消す
            } else {
                sinceAdd = since
                leave(to: .set(target, due: due, rung: since() >= Self.delay))
                if !quiet && !app.inBackground && since() < Self.delay {   // 裏で成った予約の文は、前面へ戻った後に出さない（鳴った後に「知らせます」と読めるため）
                    let time = due.formatted(date: .omitted, time: .shortened)
                    app.showToast("10分後（\(time)）に、この端末で知らせます。時刻を押すと取り消せます" + (summaryOn ? "\n通知の要約がオンなので、遅れる事があります" : ""))
                }
            }
        }
    }
    private func drop(_ matches: (Target?) -> Bool) {
        switch state {
        case .none: return
        case .asking(let t, _): if matches(t) { state = .asking(t, drop: true) }   // 抜けるのは complete だけ
        case .set(let t, _, _):
            guard matches(t) else { return }
            leave(to: .none)
            app.deps.reminders.clearDelivered()
        }
    }
    /// 状態を替える、ただ1つの所（聞き始める enter を除く）。「無し」にする時は、OS の側の予約も必ず消す
    private func leave(to next: State) {
        expiry?.cancel(); expiry = nil
        state = next
        switch next {
        case .none:
            sinceAdd = nil
            app.deps.reminders.cancelPending()
        case .set(let t, let due, false):
            guard let since = sinceAdd else { return }
            let end = deadlineSleep(app.deps.clock, after: max(.zero, Self.delay - since()))
            expiry = Task { [weak self] in
                do { try await end() } catch { return }
                guard !Task.isCancelled, let self, case .set(let t2, let d2, false) = self.state, t2 == t, d2 == due else { return }
                self.leave(to: .set(t, due: due, rung: true))
            }
        case .set, .asking:
            break                                                // 鳴った後: iOS の側の予約は、鳴った時に消えている。触らない
        }
    }
}
