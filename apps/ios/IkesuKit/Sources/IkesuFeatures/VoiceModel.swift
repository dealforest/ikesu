import Foundation
import Observation
import IkesuCore
import IkesuLink
@MainActor @Observable public final class VoiceModel: LockSweeping, SelectionObserving, DetailObserving {
    public enum State: Equatable, Sendable { case idle, preparing, recording, transcribing }   // preparing = SpeechRecognizing.prepare() を待っている（許可・モデルの確かめ・部品の用意）。持ち主は、この時点で決まる
    public enum Owner: Equatable, Sendable { case screen(source: String), comment(decisionId: String) }

    // AppModel と、このモデルは、どちらもアプリの終わりまで生きる（register で互いに持ち合う）ので、弱くしない
    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private let speech: any SpeechRecognizing
    @ObservationIgnored private let clock: any Clock<Duration>
    /// 番号（録音の番号の1つ）。始める・取り消す・止める・結果を渡し終える・失敗で終えるたびに進む。待ちから戻った時は、始めた時の値と比べる
    @ObservationIgnored private var number = 0
    /// 今の録音（state が .idle なら nil）。始めた時の値を持つ。待ちから戻った後は、ここを読み直すのではなく、戻る前に受け取った値を使う
    @ObservationIgnored private var session: Session?
    /// 準備を待っている Task（やめたら取り消す）
    @ObservationIgnored private var preparing: Task<Void, Never>?
    /// モデルの取得の番号。取得を始めるたびに進む。取得の結果は、番号が同じ時だけ効く
    @ObservationIgnored private var modelNumber = 0
    /// 取得の Task（片付けで取り消す）
    @ObservationIgnored private var modelInstall: Task<Void, Never>?
    /// 試験だけが入れる口（本番は nil）。取得の Task が動き出した直後、番号と取り消しを見る前に1回呼ぶ（動き出す前の片付けを、試験が決めるため）
    @ObservationIgnored var installStartHook: (@MainActor () async -> Void)?

    /// 1回の録音の、始めた時の値（持ち主・PC・送り先・入力欄へ戻す関数）と、自分が始めた録音の取っ手（準備中は nil）
    private struct Session {
        let number: Int
        let owner: Owner
        let source: String?   // 持ち主の PC（PC の画面の分は、始めた時に見ていた PC。無ければ nil。コメントの分は、判断待ちの PC）
        let target: SendTarget?   // PC の画面の分だけ。始めた時の送り先（無ければ nil）
        let restore: ((String) -> Void)?   // PC の画面の分だけ。打てなかった文字を入力欄へ戻す
        var recording: (any SpeechRecording)? = nil   // 自分が始めた録音の取っ手（準備中は nil）
        var confirmFirst = false   // 止めるのを受け付けた時の「確かめてから送る」の値（PC の画面の分だけ使う。始めた時は切のまま）
    }

    public init(app: AppModel) {
        self.app = app
        speech = app.deps.speech
        clock = app.deps.clock
        // 全部の保存されるプロパティが入ってから、自分を登録する（作る側・試験は呼ばない）
        app.register(self)
        app.register(selection: self)
        app.register(detail: self)
    }
    public private(set) var state: State = .idle
    /// 今の準備・録音・文字起こしの持ち主（state が .idle なら nil）。🎤 は、自分の録音中だけ「止める」。準備中・ほかの持ち主の録音中・文字起こし中は、どの 🎤 も押せない（K/MainActivity.kt:688-695）
    public private(set) var owner: Owner?
    /// 🎤 を押せるか（**判定はここ1つ**。画面はこれだけを見る）: 自分の録音中 → true（**止めるのは、いつでも押せる**。canStart を見ない。通信が切れて閲覧のみになった後も止められる）。.idle → canStart（始められるか。詳細は DecisionDetailModel.canStartVoice、PC の画面は true を渡す）。準備中・ほかの持ち主の録音中・文字起こし中 → false
    public func buttonEnabled(for owner: Owner, canStart: Bool) -> Bool {
        switch state {
        case .idle: return canStart
        case .recording: return self.owner == owner
        case .preparing, .transcribing: return false
        }
    }
    public private(set) var message: String?
    /// 話している途中の文字（今の録音の持ち主の画面にだけ出す）。**PC へ送らない・下書きへ書かない・入力欄へ戻さない**
    public private(set) var partial: String?
    /// モデルを取得している最中か（録音の状態とは別。待機と重なる）。取得の間は、🎤 を押すと知らせだけ出し、準備も録音も始めない
    public private(set) var modelInstalling = false
    /// 取得の最中に 🎤 を押した時の知らせ
    static let modelInstallingText = "日本語の音声認識を準備しています。終わったら、もう一度 🎤 を押してください"
    /// **番号の決まり（このクラスの、待ちの全部に同じ1文）: 待ちから戻るたびに（speech.prepare() の返り・rec.result() の返りと投げ・5秒の時計）、番号を見て、違えば何もしない**（state にも message にも触らず、知らせも出さず、録音の取っ手にも触らない。後から始まった別の録音・文字起こしを壊さない）。
    /// 番号が進む時の全部は 設計 7.6「番号と実体の表」。**持ち主・行き先（判断待ちの id・PC）・送り先（target）・restoreToInputLine は、始めた時の値を、その処理の手元に持つ**（待ちから戻った後に owner を読み直さない）。
    /// **始める手順（startForScreen・startForComment で同じ）**: 取得の最中なら知らせだけ出して戻る（同期）。state が .idle でなければ何もしない。**state = .preparing と owner は、押した時に、その場で（同期で）入れる**（呼ぶ側が Task を作ると、動き出すまでの間に来た鍵・詳細を閉じた、の片付けをすり抜けて、後から始まる）。番号を進めてから、speech.prepare() を待つ。戻って番号が同じなら、**券を受け取った時にその場で（await をはさまずに）start する**。`.denied`・`.unsupported`・`.failed`・`.modelMissing` は、それぞれの知らせで .idle に戻す（`.modelMissing` は取得を始める）。成功なら .recording。
    /// **準備中（.preparing）は、止まる条件も知らせも、録音中と全部同じ**（例外は無い。準備中に詳細を離れたら、止めて「画面を移ったので、録音を止めました」）
    /// PC の画面へ打つ。**始めた時の送り先（app.screen.currentTarget()。無ければ nil）を覚える**。文字になったら: 始めた時の PC を見ていない → 捨てる。見ていて、覚えた送り先で screen.input(_:target:) が .sent → 打てた。**それ以外（.sent でない全部。送り先が無い・無効になった = 切れた・鍵・画面が閉じた・開き直された、で input を呼ばない時も）→ 送らずに、restoreToInputLine に渡す**（切れてつなぎ直した後の別の画面へは打たない。K/ScreenActivity.kt:1066-1078）。**送る先としては、今の送り先を取り直さない**。理由の文は、今の sendBlock の failureText（渡す画面の番号は、ScreenRouting.sendBlock のコメントのとおり、今の物。今は送れる状態 = .none でも、送り先が無効なら .none の文）。知らせと認証は、設計 6.7 の「送れなかった時の知らせと認証」の表の、声の文字の行
    /// 返すのは、録音が始まるまで（または、やめるまで）の Task（始めなかった時は nil）。画面は待たない。試験が待つ
    @discardableResult public func startForScreen(restoreToInputLine: @escaping (String) -> Void) -> Task<Void, Never>? {
        message = nil
        if modelInstalling { app.showToast(Self.modelInstallingText); return nil }
        guard state == .idle else { return nil }
        let source = app.screen.source
        return begin(.screen(source: source ?? ""), source: source, target: app.screen.currentTarget(), restore: restoreToInputLine)
    }
    /// コメントへ足す。文字になったら、**その判断待ちの下書き（app.answers）に VoiceText.append で足す**（詳細を離れていても足す）。**足すのは、その判断待ちが store.items にあり、その PC の本文を読めて（canReadBody。切れて閲覧のみ、を含む）、status が .idle・.failed の時だけ。ほかは、黙って捨てる**（知らせを出さない。文字にしている間は answer(voiceBusy:) が送らせないので、「送った後に終わる」は、画面の操作からは起きない）
    /// **始められるのは、今開いている詳細からだけ**（detail.canStartVoice を、押した時にここで見る。閲覧のみ・閉じた詳細・コメントの無い判断待ちからは、始めない。画面の 🎤 が押せるかと同じ1つの条件）。判断待ちと PC は、その詳細から引く。始めた後に閲覧のみになった時は、続ける
    @discardableResult public func startForComment(_ detail: DecisionDetailModel) -> Task<Void, Never>? {
        message = nil
        if modelInstalling { app.showToast(Self.modelInstallingText); return nil }
        guard state == .idle, detail.canStartVoice else { return nil }
        return begin(.comment(decisionId: detail.decisionId), source: detail.source, target: nil, restore: nil)
    }
    /// 録音を止めて、結果を行き先へ。空 =「声を聞き取れませんでした」、SpeechFailure.noAudio =「録音できませんでした」、.failed = その文（無ければ「文字起こしに失敗しました」）。5秒で返らなければ取っ手を取り消して「文字起こしに失敗しました」。**result() の返り・投げ・5秒の時計のどれも、上の番号の決まりを通す**（文字にしている間に取り消し・片付けで止まり、その後に別の録音が始まっていれば、遅れた結果も時計も、何もしない）
    /// 停止を受け付ける（同期）。録音中でなければ nil。順は: 番号を進める → .transcribing → 期限（5秒）を決める → 時計の Task → **録音装置を止める** → 結果を待つ Task を返す。画面は待たない（試験は返った Task を待つ）
    @discardableResult public func stopTapped() -> Task<Void, Never>? {
        guard state == .recording, let current = session, let rec = current.recording else { return nil }
        number += 1
        let n = number
        state = .transcribing
        session = Session(number: n, owner: current.owner, source: current.source, target: current.target, restore: current.restore, recording: rec,
                          confirmFirst: SettingsModel.savedVoiceConfirmFirst(app.deps.preferences))   // 止めた時の設定を、この録音に固定する（結果を待つ間に設定を変えても効かない）
        let elapsed = elapsedTime(clock)   // 止めた時刻からの経過。結果が返った時、時計の Task が先に動いたかに頼らず、この値で見る
        let wait = deadlineSleep(clock, after: .seconds(5))   // 期限は、Task を作る前に決める（張った時から数える）
        let timer = Task { [weak self] in   // 5秒の時計。返らなければ、取り消して終わる
            do { try await wait() } catch { return }
            self?.timedOut(number: n)
        }
        rec.stopAudio()   // 期限を決めた後に、録音装置を止める
        return Task { [weak self] in
            let outcome: Result<String, Error>
            do {
                outcome = .success(try await rec.result())
            } catch {
                outcome = .failure(error)
            }
            timer.cancel()
            self?.finishStop(number: n, outcome, elapsed: elapsed)
        }
    }
    /// 試験と、今の口（`stopTapped()` の返した Task を待つ）
    public func stop() async {
        await stopTapped()?.value
    }
    /// 結果が返った。番号が違えば、5秒の時計か取り消しが先に片付けた（または後から別の録音が始まった）。何もしない。5秒以上たって返った結果は採らず、「文字起こしに失敗しました」
    private func finishStop(number n: Int, _ outcome: Result<String, Error>, elapsed: @Sendable () -> Duration) {
        guard number == n, let finished = session, finished.number == n else { return }
        endSession()   // 録音はもう終わっている。取っ手の cancel() は呼ばない
        if elapsed() >= .seconds(5) {
            app.showToast("文字起こしに失敗しました")
            return
        }
        switch outcome {
        case .success(let text): deliver(text, finished)
        case .failure(let error): app.showToast(Self.failureText(error))
        }
    }
    /// 取り消す（今の録音・文字起こしを止めて捨てる。文は出さない）。準備中は、番号だけ進める（許可が後で返っても、録音を始めない）
    public func cancel() {
        message = nil
        guard state != .idle else { return }
        abandon()
    }
    /// 利用者が詳細を離れた: **その判断待ちの準備中・録音中なら**、止めて捨て、「画面を移ったので、録音を止めました」。文字にしている間なら何もしない（続ける）
    public func detailLeft(decisionId: String) {
        dropComment(decisionId: decisionId, reason: "画面を移ったので、録音を止めました")
    }
    /// 開いている詳細が、コメントを書けない物になった: その判断待ちの準備中・録音中なら、止めて捨て、「コメントを書けなくなったので、録音を止めました」。文字にしている間なら何もしない（終わった時に、書けなければ黙って捨てる）
    public func commentClosed(decisionId: String) {
        dropComment(decisionId: decisionId, reason: "コメントを書けなくなったので、録音を止めました")
    }
    /// 設計 7.6 の片付けの表の、このクラスの行。③ で準備中・録音中・文字起こし中のものは止めて捨て、モデルの取得も止める。app.showToast（「アプリから離れたので、録音を止めました」。裏にいる間の showToast は、戻った時に出る = AppModel.showToast の決まり）
    public func sweep(_ scope: SweepScope) {
        message = nil
        if case .all = scope { dropModelInstall() }   // ③: モデルの取得も止める（録音とは別に、待機と重なる）
        guard let current = session else { return }
        switch scope {
        case .transportLost:   // ①: 続ける（PC の画面へ打つ分は、文字になった時に送れなければ入力欄へ足す）
            return
        case .machine(let source, _):   // ②: コメントの分だけ、その PC のものを止めて捨てる。PC の画面の分は続ける
            guard case .comment = current.owner, current.source == source else { return }
            abandon()
        case .all:   // ③
            abandon()
            app.showToast("アプリから離れたので、録音を止めました")
        }
    }
    /// 今見ている PC が替わった: PC の画面へ打つ分だけ止めて捨てる（コメントへ足す分は続ける）
    public func selectedMachineChanged(to source: String?) {
        guard let current = session, case .screen = current.owner else { return }
        abandon()
    }

    // MARK: 内部

    /// その判断待ちの準備中・録音中なら、止めて捨てて、理由を知らせる
    private func dropComment(decisionId: String, reason: String) {
        guard let current = session, current.owner == .comment(decisionId: decisionId) else { return }
        guard state == .preparing || state == .recording else { return }
        abandon()
        app.showToast(reason)
    }

    /// 録音を始める手順（startForScreen・startForComment の共通）。使えるかは、準備の結果で決まる（ここでは見ない）
    private func begin(_ owner: Owner, source: String?, target: SendTarget?, restore: ((String) -> Void)?) -> Task<Void, Never>? {
        number += 1
        let n = number
        session = Session(number: n, owner: owner, source: source, target: target, restore: restore)
        self.owner = owner
        state = .preparing
        let task = Task { [weak self] in if let self { await self.prepare(number: n) } }
        preparing = task
        return task
    }

    /// 準備の結果を待ち、返ったら、その場で録音を始める（または、知らせて .idle に戻す）
    private func prepare(number n: Int) async {
        guard number == n else { return }   // 動き出す前に、取り消し・片付けがあった（許可も聞かない）
        let readiness = await speech.prepare()
        guard number == n else {   // 準備の間に、取り消し・詳細を離れた・画面の出来事が起きた。券は使わずに捨てる
            if case .ready(let ticket) = readiness { ticket.discard() }
            return
        }
        switch readiness {
        case .ready(let ticket):
            let rec: any SpeechRecording
            do {
                rec = try ticket.start(onEvent: { [weak self] event in self?.speechEvent(event, number: n) })   // 投げる前に、券の側が片付けてある
            } catch {
                // 始める最中に取り消し・片付けが来ていたら、もう片付いている。何も出さない
                guard number == n else { return }
                endSession()
                message = "録音を始められませんでした: " + Self.failureText(error)
                return
            }
            // 始める最中に取り消し・片付けが来ていたら、できた録音は止めて、何も出さずに戻る（取っ手を入れない）
            guard number == n else { rec.cancel(); return }
            session?.recording = rec
            preparing = nil
            state = .recording
        case .denied:
            endSession()
            message = "録音を始められませんでした: マイクが許可されていません"
        case .unsupported:
            endSession()
            message = "この端末では端末内の文字起こしが使えません"
        case .failed(let text):
            endSession()
            message = "録音を始められませんでした: " + (text.isEmpty ? "音声認識を準備できませんでした" : text)
        case .modelMissing:
            endSession()
            startModelInstall()
        }
    }

    /// モデルを取得する（通信するのは、ここだけ）。取得の最中は、🎤 の知らせだけ。録音は始めない。
    /// **取得を始めるかの判断は、この1か所**: 既定は、案内を出してすぐ始める。モバイル回線で確かめを出すかは、依頼者の返事待ち（返事が来たら、ここに足す）
    private func startModelInstall() {
        modelInstalling = true
        modelNumber += 1
        let m = modelNumber
        app.showToast(Self.modelInstallingText)
        modelInstall = Task { [weak self] in
            guard let self else { return }
            await self.installStartHook?()
            // 動き出す前に片付け（番号が進んだ・取り消された）が来ていたら、通信を始めない。知らせも出さない（片付けが済ませている）
            guard self.modelNumber == m, !Task.isCancelled else { return }
            let result: Result<Void, any Error>
            do {
                try await self.speech.installModel()
                result = .success(())
            } catch {   // 片付けによる取り消しは、番号が進んでいるので modelInstallFinished が捨てる（ここでは区別しない）
                result = .failure(error)
            }
            self.modelInstallFinished(number: m, result)
        }
    }

    /// 取得が終わった（番号が同じ時だけ効く）。成功・失敗の知らせを出す。録音は始めない
    private func modelInstallFinished(number m: Int, _ result: Result<Void, any Error>) {
        guard modelNumber == m else { return }
        modelInstalling = false
        modelInstall = nil
        switch result {
        case .success:
            app.showToast("日本語の音声認識の準備ができました。🎤 を押すと録音できます")
        case .failure:
            app.showToast("日本語の音声認識を準備できませんでした。通信できる所で、もう一度 🎤 を押してください")
        }
    }

    /// 取得を止めて捨てる（番号を進め、Task を取り消す）。取得の最中でなければ、何もしない
    private func dropModelInstall() {
        modelNumber += 1
        modelInstall?.cancel()
        modelInstall = nil
        modelInstalling = false
    }

    /// 結果を行き先へ渡す。空 = 聞き取れなかった。PC の画面の分は、見ている PC が始めた時と同じで、送り先で打てればそこで終わり、打てなければ入力欄へ戻して知らせる
    private func deliver(_ text: String, _ finished: Session) {
        switch finished.owner {
        case .screen:
            guard let source = finished.source, source == app.screen.source else { return }   // PC を替えた・消した: 捨てる（入力欄へも戻さない）
            let spoken = VoiceText.forTyping(text)
            guard !Self.isBlank(spoken) else {   // 空白と制御文字だけの結果は、聞き取れなかった扱い（空白 1 つを PC へ打たない）
                app.showToast("声を聞き取れませんでした")
                return
            }
            if finished.confirmFirst {   // 確かめてから送る（止めた時の設定が入）: PC へは打たず、入力欄の末尾へ足す。知らせは出さない（認証も出さない。PC へ打っていないので）
                finished.restore?(spoken)
                return
            }
            if app.screen.spacesOpen, currentBlock(source: source) == .none {   // スペースの一覧の間は、PC が文字を受け取らずに捨てる: 打たずに入力欄へ入れ、知らせる（送れない時は、下のいつもの知らせ）
                finished.restore?(spoken)
                app.showToast("スペースの一覧が開いているので、声の文字を入力欄に入れました")
                return
            }
            if let target = finished.target, app.screen.input(Data(spoken.utf8), target: target) == .sent { return }   // 打てた（入力欄は変えない。Enter は押さない）
            finished.restore?(spoken)
            let block = currentBlock(source: source)
            app.showToast(block.failureText)
            if block == .locked { app.unlockTapped() }   // 鍵がかかっている: 認証を1回出す（(a) の ③）
        case .comment(let decisionId):
            guard let item = app.store.items.first(where: { $0.id == decisionId }) else { return }   // 判断待ちが無くなった: 黙って捨てる
            guard app.connections.canReadBody(source: item.source) else { return }   // 鍵がかかった PC の下書きへは入れない（切れて閲覧のみなら、読めるので入れる）
            guard item.raw.bool("allow_text") else { return }   // 文字にしている間に、コメントを書けない物になった: 黙って捨てる
            switch app.answers.status(for: decisionId) {
            case .idle, .failed: break
            default: return   // 送った後・送信中: 黙って捨てる
            }
            guard !Self.isBlank(VoiceText.forTyping(text)) else {
                app.showToast("声を聞き取れませんでした")
                return
            }
            var draft = app.answers.draft(for: decisionId)
            draft.text = VoiceText.append(existing: draft.text, spoken: text)
            app.answers.setDraft(draft, for: decisionId)
        }
    }

    /// 今の送れない理由（ScreenRouting.sendBlock の入口。送り先の画面の番号は、今の物を使う）
    private func currentBlock(source: String) -> ScreenSendBlock {
        let auth = app.connections.sources[source]?.auth
        let connected = auth != nil && auth != .disconnected && auth != .connecting
        return ScreenRouting.sendBlock(connected: connected, operable: auth == .operable, screenId: app.screen.currentTarget()?.screenId)
    }

    /// 録音中の知らせ（券が出す）。**最初に、番号と state == .recording の両方を見る**（止めた後・取り消した後・別の録音の知らせは、何もしない）
    private func speechEvent(_ event: SpeechEvent, number n: Int) {
        guard number == n, state == .recording else { return }
        switch event {
        case .partial(let text):
            partial = text.isEmpty ? nil : text
        case .interrupted:
            abandon()
            app.showToast("電話などで音声が止められたので、録音を止めました")
        case .failed(let text):
            abandon()
            app.showToast(text.isEmpty ? "文字起こしに失敗しました" : text)
        }
    }

    /// 5秒の時計が返った（番号が同じ時だけ効く）
    private func timedOut(number n: Int) {
        guard number == n, state == .transcribing else { return }
        abandon()
        app.showToast("文字起こしに失敗しました")
    }

    /// 今の録音・準備・文字起こしを止めて捨てる（番号を進める）。取っ手は、番号を進める前に手元へ取る。取っ手が無い（準備中）なら、何も呼ばない
    private func abandon() {
        let rec = session?.recording
        endSession()
        rec?.cancel()
    }

    /// 録音を終える（番号を進め、持ち主と状態を戻す）
    private func endSession() {
        number += 1
        preparing?.cancel()   // 準備を待っている間にやめたら、続きの部品の用意をしない
        preparing = nil
        session = nil
        owner = nil
        partial = nil
        state = .idle
    }

    /// 見える字が1つも無い（空白・改行だけ）
    private static func isBlank(_ s: String) -> Bool {
        s.unicodeScalars.allSatisfy { $0.properties.isWhitespace }
    }

    /// 投げられた・止められなかった理由の文
    private static func failureText(_ error: Error) -> String {
        switch error as? SpeechFailure {
        case .some(.failed(let text)): return text.isEmpty ? "文字起こしに失敗しました" : text
        case .some(.noAudio): return "録音できませんでした"
        case .none: return "文字起こしに失敗しました"
        }
    }
}
