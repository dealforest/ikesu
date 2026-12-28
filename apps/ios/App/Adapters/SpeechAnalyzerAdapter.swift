import AVFoundation
import IkesuFeatures

// 新しい認識の口（OS の録音・文字起こしの部品の上に作る）。古いアダプタ（SFSpeechAdapter）と並べて置き、切り替えは V8 で行う。
// 録音装置（エンジン・tap・音声セッション・中断の観測）を片付ける順は1か所に決めてある。OS を呼ぶ所は AnalyzerPlatform の向こうに出してあり、試験は偽物に替える。

/// 端末の中のモデルの状態（通信しない・許可も聞かない）
enum SpeechModelStatus: Equatable, Sendable { case unsupported, missing, installed }

/// 入力の tap（音声のスレッドから呼ばれる。MainActor に属さない）
typealias AudioTap = @Sendable (AVReadOnlyAudioPCMBuffer, AVAudioTime) -> Void

/// 端末の中で文字にする部品の選び方（判定だけ）。文字起こし（transcriber）を先に、無ければ口述（dictation）、どちらも無ければ none
enum SpeechModulePick: Equatable, Sendable {
    case transcriber, dictation, none

    static func choose(transcriberAvailable: Bool, transcriberHasLocale: Bool, dictationHasLocale: Bool) -> SpeechModulePick {
        if transcriberAvailable && transcriberHasLocale { return .transcriber }
        if dictationHasLocale { return .dictation }
        return .none
    }
}

/// OS の録音・認識の部品の口（本物は OSAnalyzerPlatform。試験は偽物に替える）
@MainActor protocol AnalyzerPlatform: AnyObject {
    func modelStatus() async -> SpeechModelStatus          // 通信しない・許可も聞かない
    func requestMicrophone() async -> Bool
    func installModel() async throws                       // 通信する。音声は送らない
    func makePort() async throws -> any TranscriptionPort  // モデルを読み込む。録音装置には触らない
    func activateSession() throws
    func restoreSession()
    func installTap(_ tap: @escaping AudioTap) throws
    func removeTap()
    func startEngine() throws
    func stopEngine()
    /// エンジンが今動いているか（録音の途中で、システムや機器の変化で止まったかを見る）
    var engineIsRunning: Bool { get }
    /// 音声セッションをシステムが止めた知らせを受け始める（自分で止めた時は呼ばれない）。返すのは、外す時の番号
    func observeDeactivation(_ handler: @escaping @MainActor () -> Void) -> Int
    func stopObserving(_ id: Int)
}

/// 録音装置を今持っている録音の登録先（SpeechAnalyzerAdapter が持つ）
@MainActor protocol AudioOwnerRegistry: AnyObject {
    /// 前の持ち主が残っていれば取り消してから、前の持ち分を片付けて、この録音の持ち分を登録する。
    /// 前の持ち主が始めている最中、または登録中の持ち分を片付けている最中なら、断る（何も触らない）
    func claimAudio(_ recording: Recording, lease: AudioLease) throws
    /// 登録されているのが同じ持ち分の時だけ、外す（持ち分の実体で照合する）
    func releaseAudio(_ lease: AudioLease)
}

/// 始めている最中に来た止める依頼（段の間で確かめる。片付けは start の1か所だけ）
enum StopWhileStarting: Equatable { case cancelled, interrupted }

/// 録音の終わり方。決まるのは1回
enum RecordingEnd: Equatable {
    case cancelled
    case failed(SpeechFailure)
    case succeeded(String)

    var succeeded: Bool {
        if case .succeeded = self { return true }
        return false
    }
}

@MainActor final class SpeechAnalyzerAdapter: SpeechRecognizing, AudioOwnerRegistry {
    let platform: any AnalyzerPlatform
    /// 録音装置を今持っている録音（止めた・取り消した録音は外れる）。準備済みの部品・止めている最中の録音の一覧は持たない
    private weak var active: Recording?
    /// 録音装置の持ち分（録音が消えても、次の録音が始まるまで持つ。片付けは1回だけなので、何度解除しても安全）
    private var activeLease: AudioLease?

    init(platform: any AnalyzerPlatform) {
        self.platform = platform
    }

    /// 準備: 許可より先に、モデルの状態を見る。使えない端末では、許可を聞かない。録音装置・アダプタの持ち物には触らない
    func prepare() async -> SpeechReadiness {
        guard !Task.isCancelled else { return .failed("") }
        let status = await platform.modelStatus()
        guard !Task.isCancelled else { return .failed("") }   // 待っている間にやめた: 許可は聞かない
        if status == .unsupported { return .unsupported }
        let granted = await platform.requestMicrophone()
        guard !Task.isCancelled else { return .failed("") }   // 許可を待っている間にやめた: モデルは読まない
        guard granted else { return .denied }
        if status == .missing { return .modelMissing }
        let port: any TranscriptionPort
        do {
            port = try await platform.makePort()
        } catch {
            return .failed(Self.text(of: error))
        }
        guard !Task.isCancelled else {
            port.cancel()   // 作った認識器だけを止める（録音装置には触らない）
            return .failed("")
        }
        return .ready(Recording(platform: platform, port: port, registry: self))
    }

    /// モデルを取り込む（通信するのは、ここだけ）。入った事を確かめてから返る
    func installModel() async throws {
        try await platform.installModel()
        guard await platform.modelStatus() == .installed else { throw SpeechFailure.failed("") }
    }

    func claimAudio(_ recording: Recording, lease: AudioLease) throws {
        // 片付け中の持ち分がある間は、何にも触らずに断る（録音の弱い参照が消えていても、持ち分の状態で効く）
        if activeLease?.isReleasing == true { throw SpeechFailure.failed("音声認識の準備ができていません") }
        if let old = active, old !== recording {
            // 始めている最中の持ち主には触らない。断られた録音は、装置にも前の録音にも触れない
            if old.phase == .starting { throw SpeechFailure.failed("音声認識の準備ができていません") }
            old.cancel()   // 前の持ち主を先に片付ける
        }
        activeLease?.release(endAudio: false)                      // 前の持ち分（もう片付いていれば何もしない）
        activeLease = lease
        active = recording
    }

    func releaseAudio(_ lease: AudioLease) {
        guard activeLease === lease else { return }   // 登録されているのが別の持ち分なら、外さない
        activeLease = nil
        active = nil
    }

    /// 投げた物から、認識の失敗の文を取り出す（SpeechFailure ならその文、ほかは OS の文）
    static func failure(of error: any Error) -> SpeechFailure {
        if let failure = error as? SpeechFailure { return failure }
        return .failed(error.localizedDescription)
    }

    static func text(of error: any Error) -> String {
        switch failure(of: error) {
        case .noAudio: return ""
        case .failed(let text): return text
        }
    }
}

/// 録音装置1組（エンジン・tap・音声セッション・中断の観測・認識器）の持ち分。片付けは1回だけ行う。録音と登録の両方が強く持つ
@MainActor final class AudioLease {
    /// 使用中・片付け中・片付け済み（片付け中は、ほかの録音の登録を断る）
    enum State { case inUse, releasing, released }
    private let platform: any AnalyzerPlatform
    private let port: any TranscriptionPort
    /// 中断の観測の番号（観測を始めた後に入る）
    var observer: Int?
    private(set) var state: State = .inUse
    var isReleasing: Bool { state == .releasing }

    init(platform: any AnalyzerPlatform, port: any TranscriptionPort) {
        self.platform = platform
        self.port = port
    }

    /// 片付ける。2回目からは何もしない。順は、観測 → tap → エンジン → 認識器 → 音声セッション
    func release(endAudio: Bool) {
        guard state == .inUse else { return }
        state = .releasing
        if let observer {
            platform.stopObserving(observer)
            self.observer = nil
        }
        platform.removeTap()
        platform.stopEngine()
        if endAudio { port.endAudio() } else { port.cancel() }
        platform.restoreSession()
        state = .released
    }
}

/// 録音1回分。券でもあり、取っ手でもある（1つの実体）
@MainActor final class Recording: PreparedSpeech, SpeechRecording {
    enum Phase { case prepared, starting, recording, stopped }

    private let platform: any AnalyzerPlatform
    private let port: any TranscriptionPort
    /// 録音装置を持つ録音の登録先（弱い参照。アダプタが先に消えても、片付けは動く）
    private weak var registry: (any AudioOwnerRegistry)?
    private(set) var phase: Phase = .prepared
    /// 録音装置の持ち分。持っている間だけ、ここにある（片付けると空になる）
    private var lease: AudioLease?
    private var holdsAudio: Bool { lease != nil }
    /// 始めている最中に来た、止める依頼（取り消し・中断）。来たら、次の段へ進まずに、start の中で片付けて投げる
    private(set) var stopWhileStarting: StopWhileStarting?
    /// 中断の文（画面に出す。電話などで止められた時）
    static let interruptedText = "電話などで音声が止められました"
    /// 終わりは、ここに1回だけ入る
    private(set) var end: RecordingEnd?
    /// 結果を待つ Task（port.result() を読むのは、ここだけ）。録音は弱く持つ（録音を生かすのは、取っ手と、result を待つ人）
    private var waiter: Task<Void, Never>?
    /// 途中の文字を読む Task（終わったら取り消す）
    private var partialTask: Task<Void, Never>?
    private var onEvent: (@MainActor (SpeechEvent) -> Void)?

    init(platform: any AnalyzerPlatform, port: any TranscriptionPort, registry: any AudioOwnerRegistry) {
        self.platform = platform
        self.port = port
        self.registry = registry
    }

    /// 録音を始める。1枚の券で1回。段が1つでも投げたら、その1か所で片付けてから投げ直す
    func start(onEvent: @escaping @MainActor (SpeechEvent) -> Void) throws -> any SpeechRecording {
        guard phase == .prepared else { throw SpeechFailure.failed("音声認識の準備ができていません") }
        self.onEvent = onEvent
        phase = .starting   // 登録の前に、始めている最中にする（登録の途中の取り消しは、印として残る）
        let lease = AudioLease(platform: platform, port: port)
        do {
            try registry?.claimAudio(self, lease: lease)
        } catch {
            // 断られた券は使い切り。認識器を1回だけ止め、知らせは出さない（start が投げる）。装置には触らない
            finish(.failed(SpeechAnalyzerAdapter.failure(of: error)))
            throw error
        }
        self.lease = lease
        do {
            try checkStop()   // 登録から戻った時に、取り消されていたら、次の段へ進まずに片付けて投げる
            lease.observer = platform.observeDeactivation { [weak self] in self?.deactivated() }
            try checkStop()
            try platform.activateSession()
            try checkStop()
            port.begin()
            let port = self.port
            try platform.installTap { buffer, time in
                port.append(TapFrame(buffer: buffer, time: time))
            }
            try checkStop()
            try platform.startEngine()
            try checkStop()
        } catch {
            // 片付けは、ここの1か所。取り消しなら .cancelled、中断なら中断の文、ほかは段の失敗の文
            switch stopWhileStarting {
            case .cancelled?:
                finish(.cancelled)
                throw SpeechFailure.failed("")
            case .interrupted?:
                finish(.failed(.failed(Self.interruptedText)))
                throw SpeechFailure.failed(Self.interruptedText)
            case nil:
                let failure = SpeechAnalyzerAdapter.failure(of: error)
                finish(.failed(failure))
                throw failure
            }
        }
        phase = .recording
        let partials = port.partials
        partialTask = Task { [weak self] in
            for await text in partials {
                guard let self else { return }
                self.partialArrived(text)
            }
        }
        // 結果を待つ Task は、録音を弱く持つ（取っ手を全部手放した録音は、ここで解放される）。結果を待つ人（result の呼び出し）は、録音を保つ
        waiter = Task { [port = self.port, weak self] in
            let run = await port.result()
            self?.resultArrived(run)
        }
        return self
    }

    /// 途中の文字。録音中だけ知らせる（止めた後・終わった後は、捨てる）
    private func partialArrived(_ text: String) {
        guard end == nil, phase == .recording else { return }
        onEvent?(.partial(text))
    }

    /// 録音を止める（同期）。録音装置を片付け、音の受け付けを閉じる。止めた後も、結果は待ち続ける
    func stopAudio() {
        guard end == nil, phase == .recording else { return }
        // 録音中にエンジンだけ止まっていたら、途中までの文字を成功として採らず、中断として知らせる（止めるボタンと、エンジンの知らせの競り合いも、ここで決まる）
        // 知らせは出さない: 止めるボタンが番号を進めた後で、知らせは捨てられる。中断の文は、result() で1回だけ届く
        guard platform.engineIsRunning else { finish(.failed(.failed(Self.interruptedText))); return }
        phase = .stopped   // 先に止めた状態にする（片付けの途中で届いた中断は、録音中ではないので知らせない）
        releaseAudio(endAudio: true)
        if port.acceptedFrames == 0 { finish(.failed(.noAudio)) }
    }

    /// 取っ手を全部手放した（録音を解放する）。録音中なら、録音装置を片付けて認識器を止める。止めた後で結果を待つ人がいない録音は、認識器だけ止める
    isolated deinit {
        partialTask?.cancel()   // 途中の文字を読む Task も止める（録音が消えた後に、流れを読み続けない）
        if holdsAudio {
            releaseAudio(endAudio: false)
        } else if end == nil, phase == .stopped {
            port.cancel()
        }
    }

    func result() async throws -> String {
        guard let waiter else { throw SpeechFailure.failed("") }   // 始めていない券: 待つものが無い
        await waiter.value
        switch end {
        case .succeeded(let text): return text
        case .failed(let failure): throw failure
        case .cancelled, nil: throw SpeechFailure.failed("")
        }
    }

    /// 取り消す（同期）。始めている最中は、印を付けるだけ（片付けは、段から戻った所の確かめが行う）。終わりが決まった後は何もしない
    func cancel() {
        if phase == .starting {
            stopWhileStarting = stopWhileStarting ?? .cancelled
            return
        }
        finish(.cancelled)
    }

    /// 使わずに捨てる（同期）。認識器を止める。録音装置には触らない。取り消しと同じ扱い
    func discard() {
        cancel()
    }

    /// システムが音声を止めた（同期）。始めている最中は印だけ。録音中は、片付けて知らせる。止めた後・終わった後は何もしない
    private func deactivated() {
        switch phase {
        case .starting:
            stopWhileStarting = stopWhileStarting ?? .interrupted
        case .recording:
            finish(.cancelled, notify: .interrupted)
        case .prepared, .stopped:
            break
        }
    }

    /// 段の間で、止める依頼が来ていないかを確かめる（来ていれば、次の段へ進まずに投げる）
    private func checkStop() throws {
        switch stopWhileStarting {
        case nil: return
        case .cancelled?: throw SpeechFailure.failed("")
        case .interrupted?: throw SpeechFailure.failed(Self.interruptedText)
        }
    }

    /// 認識の結果が返った（MainActor で採る）。止めた後の成功だけを、成功として採る。録音中に決まった失敗は、知らせる（止める前の成功は、失敗の文 ""）
    private func resultArrived(_ run: RunEnd) {
        guard end == nil else { return }
        let wasRecording = phase == .recording
        switch run {
        case .finished(let text) where phase == .stopped:
            finish(.succeeded(text))
        case .failed(let message):
            finish(.failed(.failed(message)), notify: wasRecording ? .failed(message) : nil)
        default:
            finish(.failed(.failed("")), notify: wasRecording ? .failed("") : nil)   // 止める前に終わった・取り消された
        }
    }

    /// 終わりを決める、ただ1つの入口。2回目からは何もしない。知らせ（notify）は、終わりが決まった後に、1回だけ、同じ onEvent へ渡す（finish → onEvent の順）。渡し終えたら、onEvent を手放す
    private func finish(_ end: RecordingEnd, notify event: SpeechEvent? = nil) {
        guard self.end == nil else { return }
        let handler = onEvent
        self.end = end
        partialTask?.cancel()
        partialTask = nil
        let wasHolding = holdsAudio
        releaseAudio(endAudio: false)   // 録音装置を持っていれば、認識器もここで止める
        // 録音装置を持っていなかった時も、認識器は止める（成功の時は、結果が来ているので止めない）
        if !wasHolding, !end.succeeded { port.cancel() }
        phase = .stopped
        onEvent = nil
        if let event { handler?(event) }
    }

    /// 録音装置を片付ける。持ち分を手放してから片付ける（1回だけ）。登録からも外す
    private func releaseAudio(endAudio: Bool) {
        guard let lease else { return }
        self.lease = nil
        lease.release(endAudio: endAudio)
        registry?.releaseAudio(lease)
    }
}
