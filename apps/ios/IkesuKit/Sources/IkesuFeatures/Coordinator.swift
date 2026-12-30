import IkesuProtocol
import IkesuCore
import IkesuLink
/// ConnectionManager の出来事を、設計 7.6 の表のとおりに各クラスへ配る。作るのは AppModel だけ
/// error の sequence は3つに分けて見る: キーが無い = UnsequencedError.classify(message:)、null = later への返事など（answers.handle も openFailed も呼ばない）、文字列 = 回答への返事。3つのどれでもない型は無視する
@MainActor final class Coordinator {
    unowned let app: AppModel
    /// 直前の片付け（sweep）で、回答の送信待ちを捨てた数・再接続待ちに変わった数（E12 の文・E19 の知らせが読む）
    private(set) var lastCount = 0
    /// PC ごとに、その接続で前に見た判断の id（新しい質問の知らせに使う）。切れた・つないだ直後は消し、最初の一覧は基準を入れるだけで知らせない
    private var seen: [String: Set<String>] = [:]

    /// 書きかけを鍵の片付けで捨てた PC（登録の id の集まり。中身・質問の id・数は持たない）。その PC が操作できるようになった時に、知らせて外す
    private(set) var draftsDropped = Set<String>()
    /// 書きかけを捨てた事の知らせを出す、ただ1つの所。覆いが無い時（見えている時）だけ出し、出した PC の印を外す。
    /// 呼ぶのは2か所: `.becameOperable`、覆いが外れた時（Lifecycle.applyCover）。2台が同時でも、知らせは1回
    func announceDroppedDrafts() {
        guard !app.covered else { return }
        let ready = draftsDropped.filter { app.connections.sources[$0]?.auth == .operable }
        guard !ready.isEmpty else { return }
        draftsDropped.subtract(ready)
        app.showToast("安全のため、書きかけの回答と添付を消しました")
    }

    init(app: AppModel) { self.app = app }

    /// 出来事を1つ配る（起きた順に）
    func handle(_ event: ConnectionEvent) {
        switch event {
        case .handshakeDone(let source):
            seen[source] = nil   // つないだ直後の最初の一覧は、基準を入れるだけ（知らせない）
            let viewed = source == app.screen.source
            let suppressed = app.connections.sources[source]?.autoUnlockSuppressed ?? false
            if viewed && !suppressed {
                app.unlock.raise(.viewedMachineConnected)
            } else {
                app.unlock.check()
            }
        case .becameOperable(let source):
            app.clearBanner(source: source, kind: .auth)
            app.answers.operable(source: source)
            if source == app.screen.source { app.screen.reopen() }
            announceDroppedDrafts()   // 書きかけを捨てた PC が、また操作できた: 見えている時に1回だけ知らせる

        case .message(let source, let generation, let json):
            handleMessage(json, source: source, generation: generation)
        case .transportLost(let source):
            sweep(.transportLost(source: source))
            if lastCount > 0 { app.showToast("接続が切れました。つながって認証すると、回答を送り直します") }
        case .locked(let source, let reason):
            sweep(.machine(source: source, reason: reason))
            if reason == .revoked || reason == .machineRemoved { app.reminders.machineGone(source: source) }
            if lastCount > 0, [.revoked, .machineRemoved, .prepareFailed].contains(reason) {
                app.showBanner("送信中だった回答が PC に届いたか分かりません。PC で確かめてください", source: nil, kind: .answer)
            }
        case .decisionsChanged(let source):
            if reconcileEnded(source) > 0 { app.showToast(AnswerOutcome.endedUnknown.toast ?? "") }
            for o in app.decisionsObservers { o.decisionsOrAnswersChanged(result: nil) }
            noteArrivals(source: source)
            app.reminders.listChanged(source: source)
        }
    }

    /// 一覧が変わった時、その PC で新しく来た質問を数えて、知らせを出す。`seen` は、出す・出さないに関わらず入れ替える
    private func noteArrivals(source: String) {
        let items = app.store.items.filter { $0.source == source }
        // 待っている押せる知らせの質問に、後から鍵がかかったら、保存していた見出しを消す（基準の判定より前）
        if let a = app.ui.arrival, a.source == source, let id = a.id, !a.heading.isEmpty,
           let item = items.first(where: { $0.id == id }), app.connections.isLocked(item) {
            app.hideArrivalHeading()
        }
        let now = Set(items.map(\.id))
        let before = seen[source]
        seen[source] = now
        guard let before else { return }   // 基準が無い（つないだ直後・切れた後）: 基準を入れるだけ
        // 新着は、送信待ちが無い（idle・failed）質問だけ。鍵の片付けの後に同じ id が戻っても、送った質問を新着にしない
        let fresh = items.filter { item in
            guard !before.contains(item.id), item.notify else { return false }
            switch app.answers.status(for: item.id) {
            case .idle, .failed: return true
            default: return false
            }
        }
        guard !fresh.isEmpty, app.arrivalAllowed else { return }   // 出せない時は、覚えずに捨てる
        if fresh.count == 1, let one = fresh.first {
            // 鍵のかかった質問（見出しだけ・本文が読めない）は、見出しを出さない（空なら件数の文になる）
            let heading = app.connections.isLocked(one) ? "" : DecisionPresentation.decisionHeading(title: one.raw.string("raw_title"), body: one.raw.string("raw_body"), kind: one.raw.string("kind"))
            app.showArrival(source: source, id: one.id, count: 1, heading: heading)
        } else {
            app.showArrival(source: source, id: nil, count: fresh.count, heading: "")
        }
    }

    /// ①②③ の片付けのうち、設計 7.6 が Coordinator に割り当てた分を、決まった順に行う。①② の結果（捨てた・待ちに変わった数）は lastCount に入る
    func sweep(_ scope: SweepScope) {
        switch scope {
        case .transportLost(let source):   // ①
            seen[source] = nil   // 切れた後のつなぎ直しは、始めから基準を入れる（切れている間に増えた分を知らせない）
            lastCount = app.answers.awaitReconnect(source: source)
            app.media.transportLost(source: source)
            app.screen.sweep(scope)
            for s in app.sweepers { s.sweep(scope) }
        case .machine(let source, let reason):   // ②（②4 の順: 回答 → 取得 → 画面 → 登録された片付け）
            seen[source] = nil   // 鍵がかかった・登録を外した PC は、つなぎ直した後の最初の一覧を基準にする
            if app.ui.arrival?.source == source { app.dropArrival() }   // その PC の知らせは消す（ほかの PC の分は残す）
            switch reason {
            case .revoked, .machineRemoved:
                lastCount = app.answers.discardAll(source: source)
                draftsDropped.remove(source)   // 登録を外された PC の印は捨てる（知らせない）
            case .operateRejected, .prepareFailed:
                // 登録は残る（E27 の作り直し・断られた認証）。前からの印も、今捨てた分も持つ（復旧して操作できた時に知らせる）
                draftsDropped.formUnion(app.answers.discardDrafts(source: source))
                lastCount = app.answers.discardAll(source: source)
            default:
                draftsDropped.formUnion(app.answers.discardDrafts(source: source))
                app.answers.awaitReconnect(source: source)
                lastCount = 0
            }
            app.media.cancel(source: source)
            app.screen.sweep(scope)
            for s in app.sweepers { s.sweep(scope) }
        case .all:   // ③（Lifecycle の手順 6 と 7 の片付け）
            draftsDropped.formUnion(app.answers.discardDrafts(source: nil))
            app.answers.awaitReconnect(source: nil)
            app.media.cancel(source: nil)
            app.screen.sweep(.all)
            for s in app.sweepers { s.sweep(.all) }
            if !app.ui.addingMachine { app.setMachineListShown(false) }   // 「PC を追加」の間は残す（別のアプリで接続情報を写す・カメラを許可して、戻ってくる）
            app.closeMachinePopup()
            app.dropToast()
            app.dropArrival()
            seen = [:]   // 全部の PC の基準を消す（消した後の最初の一覧は、基準を入れるだけ）
            lastCount = 0
        }
    }

    // MARK: 中の処理

    private func handleMessage(_ json: JSONValue, source: String, generation: Int) {
        guard let type = json["type"]?.stringValue else { return }
        if type.hasPrefix("media_") {   // E16
            app.media.handle(message: json, source: source, generation: generation)
        } else if type.hasPrefix("screen_") {   // E17
            handleScreen(json, source: source, generation: generation)
        } else if type == "operate_expired" {   // E9
            app.connections.lock(source: source, reason: .operateExpired)
            toastIfViewed(source, "顔・指紋で開いた時間が切れました")
        } else if type == "answer_result" {   // E13
            answerResult(json, source: source)
        } else if type == "error" {
            handleError(json, source: source, generation: generation)
        }
    }

    private func handleScreen(_ json: JSONValue, source: String, generation: Int) {
        switch app.screen.handle(message: json, source: source, generation: generation) {
        case .opened?:
            app.clearBanner(source: source, kind: .screenOpen)
        case .closedReopening?:
            app.showToast("PC 側で画面が閉じました")
        case .closedNeedsManualReopen?:
            app.showBanner("PC 側で画面が閉じました", source: source, kind: .screenOpen)
        case .openDataOverflow?:
            app.showBanner("PC の画面を開けませんでした", source: source, kind: .screenOpen)
        case .outputOverflow?:
            app.showBanner("PC の画面の出力が多すぎるので、画面を閉じました", source: source, kind: .screenOpen)
        case nil:
            break
        }
    }

    private func handleError(_ json: JSONValue, source: String, generation: Int) {
        let message = json["message"]?.stringValue ?? ""
        let sequence = json["sequence"]
        switch sequence {
        case .string?:   // 回答への返事（E10・E13）
            if message == "operate required" {   // E10
                _ = app.answers.handle(result: json, source: source)
                app.connections.lock(source: source, reason: .operateRequired)
                app.showBanner("顔・指紋で開いた時間が切れました。開き直してから、もう一度回答してください", source: source, kind: .auth)
            } else {   // E13（operate rejected の文でも、ここ）
                answerResult(json, source: source)
            }
        case .null?:   // later への返事など（E11・E15a。answers.handle も openFailed も呼ばない）
            if UnsequencedError.classify(message: message) == .operateRequired {
                operateRequiredLocked(source)
            } else {
                app.showBanner(AppModel.pcText(message), source: source, kind: .other)
            }
        case nil:   // キーが無い（E11・E12・E14・E14a・E14b・E15）
            handleUnsequenced(message: message, source: source, generation: generation)
        default:   // 数字など: 無視する
            return
        }
    }

    private func handleUnsequenced(message: String, source: String, generation: Int) {
        switch UnsequencedError.classify(message: message) {
        case .operateRequired:   // E11
            operateRequiredLocked(source)
        case .operateRejected:   // E12
            app.connections.suppressAutoUnlock(source: source)
            app.connections.lock(source: source, reason: .operateRejected)
            var text = "この PC に登録された鍵と合いません。PC に登録し直してください"
            if lastCount > 0 { text += "。送信中だった回答は、PC に届いたか分かりません" }
            app.showBanner(text, source: source, kind: .auth)
        case .laterNotFound:   // E14a: 開く要求は見ない
            app.showToast(AppModel.pcText(message))
        case .fileSaveFailed:   // E14b
            app.screen.fileSaveFailed(source: source)
            app.showToast(AppModel.pcText(message))
        case .staleBeat, .permissionDenied:   // E15 / E14
            if app.screen.fileReplyUnclear(source: source) {   // 保存の知らせを待っていたファイルがある
                app.showToast(AppModel.pcText(message))
                app.showToast("ファイルを PC に保存できたか分かりません。PC で確かめてください")
            } else if case .staleBeat = UnsequencedError.classify(message: message) {
                app.showBanner(AppModel.pcText(message), source: source, kind: .other)
            } else if app.screen.hasOpened(source: source, generation: generation) {
                app.showBanner(AppModel.pcText(message), source: source, kind: .other)
            } else {
                openFailed(message: message, source: source, generation: generation)
            }
        case .other:   // E14 / E15
            openFailed(message: message, source: source, generation: generation)
        }
    }

    private func openFailed(message: String, source: String, generation: Int) {
        switch app.screen.openFailed(source: source, generation: generation) {
        case .failed:
            app.showBanner(AppModel.pcText(message), source: source, kind: .screenOpen)
        case .discarded:
            break
        case .notOpening:
            app.showBanner(AppModel.pcText(message), source: source, kind: .other)
        }
    }

    /// E9・E11 の共通: 操作の期限が切れた（今見ている PC のときだけ、知らせを出す）
    private func operateRequiredLocked(_ source: String) {
        app.connections.lock(source: source, reason: .operateRequired)
        toastIfViewed(source, "顔・指紋で開いた時間が切れました")
    }

    private func toastIfViewed(_ source: String, _ text: String) {
        if source == app.screen.source { app.showToast(text) }
    }

    /// 回答の結果（E13）。受け入れた時だけ、知らせと、その判断待ち1件の整理をして、observer を呼ぶ（ほかの判断待ちは、一覧が変わった時に整理してある）。
    /// outcome が unknown のときは、先に整理を行う（解かれたら整理の知らせだけ、解かれなければ PC の文）。それ以外は、結果の知らせ → 整理 → observer
    private func answerResult(_ json: JSONValue, source: String) {
        guard let id = app.answers.decisionId(ofResult: json, source: source),
              let outcome = app.answers.handle(result: json, source: source) else { return }
        let removed = app.connections.hasSnapshot(source: source) && !app.store.ids.contains(id)
        switch outcome {   // 触感の合図。成功と失敗だけ（確認待ち・取り消し・期限切れなどは鳴らさない）
        case .answered: app.ui.answerFeedback = AnswerFeedback(serial: (app.ui.answerFeedback?.serial ?? 0) + 1, success: true)
        case .failed: app.ui.answerFeedback = AnswerFeedback(serial: (app.ui.answerFeedback?.serial ?? 0) + 1, success: false)
        default: break
        }
        if case .unknown(let text) = outcome {
            app.showToast(removed && app.answers.endRemoved(id: id) ? AnswerOutcome.endedUnknown.toast ?? "" : text)
        } else {
            if let t = outcome.toast { app.showToast(t) }
            if removed { app.answers.endRemoved(id: id) }
        }
        if [AnswerOutcome.answered, .answeredElsewhere, .cancelled, .expired].contains(outcome) { app.reminders.ended(id: id) }
        for o in app.decisionsObservers { o.decisionsOrAnswersChanged(result: AnswerEvent(decisionId: id, outcome: outcome)) }
    }

    /// 今の世代の一覧を受けた PC について、一覧に無くなった判断待ちを整理する（E13a。解いた unknown の数）
    private func reconcileEnded(_ source: String) -> Int {
        guard app.connections.hasSnapshot(source: source) else { return 0 }
        return app.answers.reconcile(source: source, remaining: app.store.ids)
    }
}
