import AVFoundation
import IkesuCore
import IkesuFeatures
import os
import Speech

// Speech・AVFAudio の本物の呼び出しだけを置く。判定・順序・終わりの決め方は置かない（`TranscriptionRun.swift`・`SpeechAnalyzerAdapter.swift` にある）

/// 本物の認識の4つの段（SpeechAnalyzer を呼ぶだけ）
struct OSRecognitionSteps: RecognitionSteps {
    typealias Input = AnalyzerInput
    let analyzer: SpeechAnalyzer
    /// 認識器に渡したのと同じ実体（選んだ部品と、認識器に渡す部品を、別々に作らない）
    let module: any SpeechModule
    let format: AVAudioFormat
    /// 取り消しの印（cancelNow で立つ）。analyze・readResults の始めと、結果を渡す直前で見る（取り消しの後に、作業を始めない）
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    private func checkCancelled() throws {
        if cancelled.withLock({ $0 }) { throw CancellationError() }
    }

    /// 部品を選び、認識器を作り、形式を決め、モデルを読み込む。使える部品が無ければ nil
    static func make(locale: Locale) async throws -> OSRecognitionSteps? {
        guard let module = await Self.module(locale: locale) else { return nil }
        let analyzer = SpeechAnalyzer(modules: [module], options: .init(priority: .userInitiated, modelRetention: .lingering))
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else { return nil }
        try await analyzer.prepareToAnalyze(in: format)
        return OSRecognitionSteps(analyzer: analyzer, module: module, format: format)
    }

    /// 日本語の部品を選んで作る（OS に3つ聞き、SpeechModulePick.choose で決める）
    static func module(locale: Locale) async -> (any SpeechModule)? {
        let transcriberLocale = await SpeechTranscriber.supportedLocale(equivalentTo: locale)
        let dictationLocale = await DictationTranscriber.supportedLocale(equivalentTo: locale)
        let pick = SpeechModulePick.choose(transcriberAvailable: SpeechTranscriber.isAvailable,
                                           transcriberHasLocale: transcriberLocale != nil,
                                           dictationHasLocale: dictationLocale != nil)
        switch pick {
        case .transcriber:
            guard let transcriberLocale else { return nil }
            return SpeechTranscriber(locale: transcriberLocale, preset: .progressiveTranscription)
        case .dictation:
            guard let dictationLocale else { return nil }
            return DictationTranscriber(locale: dictationLocale, preset: .progressiveShortDictation)
        case .none:
            return nil
        }
    }

    func makeConverter() -> FrameConverter<AnalyzerInput> {
        let converter = AnalyzerInputConverter(analyzerFormat: format)
        // どちらも配列をそのまま返す。全部を流すのは TranscriptionRun
        return FrameConverter(
            convert: { frame in try converter.convert(AVAudioPCMBuffer(copying: frame.buffer), at: frame.time) },
            flush: { try converter.flush() })
    }

    func analyze(_ inputs: TrackedInputs<AnalyzerInput>) async throws {
        try checkCancelled()
        try await analyzer.start(inputSequence: inputs)
        try checkCancelled()   // 開始の最中に止められていたら、確定を進めない
        try await analyzer.finalizeAndFinishThroughEndOfInput()
    }

    func readResults(_ onPiece: @escaping @Sendable (VoicePiece) throws -> Void) async throws {
        try checkCancelled()
        // 結果の型が違うので、同じ形の輪を2つ書く
        if let transcriber = module as? SpeechTranscriber {
            for try await result in transcriber.results {
                try checkCancelled()
                try onPiece(Self.piece(result.text, result.range, result.isFinal))
            }
        } else if let dictation = module as? DictationTranscriber {
            for try await result in dictation.results {
                try checkCancelled()
                try onPiece(Self.piece(result.text, result.range, result.isFinal))
            }
        } else {
            // 知らない部品では、何も読まずに終わらない（「聞き取れなかった」と区別が付かなくなるため）
            throw SpeechFailure.failed("この端末では端末内の文字起こしが使えません")
        }
    }

    func cancelNow() async {
        cancelled.withLock { $0 = true }
        await analyzer.cancelAndFinishNow()
    }

    /// 秒が有限の数でなければ nil にする
    private static func piece(_ text: AttributedString, _ range: CMTimeRange, _ isFinal: Bool) -> VoicePiece {
        let start = range.start.seconds
        let end = range.end.seconds
        return VoicePiece(text: String(text.characters),
                          start: start.isFinite ? start : nil,
                          end: end.isFinite ? end : nil,
                          isFinal: isFinal)
    }
}

/// AssetInventory の状態を、アプリの3つの値に直す（知らない状態では録音しない）
func speechModelStatus(_ status: AssetInventory.Status) -> SpeechModelStatus {
    switch status {
    case .unsupported: return .unsupported
    case .supported, .downloading: return .missing
    case .installed: return .installed
    @unknown default: return .unsupported
    }
}

/// マイクの許可を OS に求めて返事を待つ。閉包はこの関数の中で作り、MainActor に属さない（OS の返事は別の列から来る）
nonisolated func awaitRecordPermission(_ ask: @escaping @Sendable (@escaping @Sendable (Bool) -> Void) -> Void) async -> Bool {
    await withCheckedContinuation { continuation in
        ask { granted in continuation.resume(returning: granted) }
    }
}

nonisolated func askRecordPermission() async -> Bool {
    await awaitRecordPermission { handler in
        AVAudioApplication.requestRecordPermission { granted in handler(granted) }
    }
}

/// 本物の部品（AVAudioSession・AVAudioEngine・SpeechAnalyzer）。MainActor から使う
@MainActor final class OSAnalyzerPlatform: AnalyzerPlatform {
    /// 試験が、エンジンの構成の知らせを流せるように、internal（ほかは触らない）
    let engine = AVAudioEngine()
    private let locale: Locale
    /// 録音の前の音声セッションの値（戻すため）。覚えていなければ nil
    private var priorSession: (category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions)?
    private var sessionActivated = false
    /// 観測の番号と、外すための登録の印
    /// 観測の番号ごとの登録（音声セッションの中断と、エンジンの構成の変化の2つ）
    private var observers: [Int: (session: NotificationCenter.ObservationToken, engine: NSObjectProtocol)] = [:]
    private var nextObserverId = 0
    /// エンジンを始めた後（startEngine が成功し、stopEngine の前）だけ true
    private var engineStarted = false

    init(locale: Locale = Locale(identifier: "ja-JP")) {
        self.locale = locale
    }

    /// tap を付けてよいか: ハードの側と tap の側の、どちらも使える形の時だけ（0 の側が1つでもあれば、付けない）
    static func tapFormatUsable(hardware: Double, hardwareChannels: UInt32, tap: Double, tapChannels: UInt32) -> Bool {
        micFormatUsable(sampleRate: hardware, channelCount: hardwareChannels)
            && micFormatUsable(sampleRate: tap, channelCount: tapChannels)
            && hardware == tap && hardwareChannels == tapChannels   // AVAudioIONode: output の形は input と同じでなければ、tap は動かない
    }

    /// エンジンだけが止まった知らせを出してよいか: 観測が有り、エンジンを始めた後で、今は止まっている時だけ
    static func engineStopCounts(observed: Bool, started: Bool, running: Bool) -> Bool {
        observed && started && !running
    }

    var engineIsRunning: Bool { engine.isRunning }
    /// 今の観測の数（試験が、登録と解除を読むため）
    var observationCount: Int { observers.count }

    /// 音声セッションが止まった理由が、システムによる物か（アプリが自分で止めた物は false）
    nonisolated static func bySystem(_ result: AVAudioSession.DeactivationResult) -> Bool {
        switch result {
        case .systemInterruption: return true
        case .appDeactivated: return false
        // 知らない理由は、録音を止める側に倒す（音声セッションが止まったまま、録音を続けない）
        @unknown default: return true
        }
    }

    /// 入力の形式が使えるか（サンプルの速さと、チャンネル数が、どちらも 0 より大きい）
    static func micFormatUsable(sampleRate: Double, channelCount: UInt32) -> Bool {
        sampleRate > 0 && channelCount > 0
    }

    func modelStatus() async -> SpeechModelStatus {
        guard let module = await OSRecognitionSteps.module(locale: locale) else { return .unsupported }
        return speechModelStatus(await AssetInventory.status(forModules: [module]))
    }

    func requestMicrophone() async -> Bool { await askRecordPermission() }

    func installModel() async throws {
        guard let module = await OSRecognitionSteps.module(locale: locale) else {
            throw SpeechFailure.failed("この端末では端末内の文字起こしが使えません")
        }
        try Task.checkCancellation()
        do {
            // 要らない（入っている・対象外）なら nil。入ったかは、アダプタが modelStatus() で確かめる
            guard let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) else { return }
            try Task.checkCancellation()   // 取り消されたら、通信を始めない（取り消しは、知らせの文に包まない）
            try await request.downloadAndInstall()
        } catch let error as CancellationError {
            throw error
        } catch {
            throw SpeechFailure.failed(error.localizedDescription)
        }
    }

    func makePort() async throws -> any TranscriptionPort {
        guard let steps = try await OSRecognitionSteps.make(locale: locale) else {
            throw SpeechFailure.failed("この端末では端末内の文字起こしが使えません")
        }
        return TranscriptionRun(steps: steps)
    }

    func activateSession() throws {
        let session = AVAudioSession.sharedInstance()
        priorSession = (session.category, session.mode, session.categoryOptions)
        try session.setCategory(.record, mode: .measurement, options: [])
        try session.setActive(true)   // .notifyOthersOnDeactivation は、無効にする時だけ使える（SDK の宣言）
        sessionActivated = true
    }

    func restoreSession() {
        guard let prior = priorSession else { return }
        let session = AVAudioSession.sharedInstance()
        // 片付けは投げない（片付けの途中で止まると、次の録音が始められないため）。失敗は、次の録音の開始で見える
        if sessionActivated { try? session.setActive(false, options: .notifyOthersOnDeactivation) }
        try? session.setCategory(prior.category, mode: prior.mode, options: prior.options)
        priorSession = nil
        sessionActivated = false
    }

    func installTap(_ tap: @escaping AudioTap) throws {
        let input = engine.inputNode
        let hardware = input.inputFormat(forBus: 0)   // ハードの側（機器が実際に出す形）
        let format = input.outputFormat(forBus: 0)    // tap に渡す側
        // 入力が無い（0 Hz・0 チャンネル）まま tap を付けると、throws ではなく例外で落ちるので、先に確かめる。ハードの側が無いのに、出力側に前の形が残っていることもあるので、両方を見る
        guard Self.tapFormatUsable(hardware: hardware.sampleRate, hardwareChannels: hardware.channelCount,
                                   tap: format.sampleRate, tapChannels: format.channelCount) else {
            throw SpeechFailure.failed("マイクを使えません")
        }
        try input.installAudioTap(onBus: 0, bufferSize: TapSizing.frames(sampleRate: format.sampleRate),
                                  format: format, tapProvider: tap)
    }

    func removeTap() {
        engine.inputNode.removeTap(onBus: 0)
    }

    func startEngine() throws {
        engine.prepare()
        try engine.start()
        engineStarted = true
    }

    func stopEngine() {
        engineStarted = false   // 先に外す（止める最中に来た知らせを、止めたものとして扱わない）
        engine.stop()
    }

    func observeDeactivation(_ handler: @escaping @MainActor () -> Void) -> Int {
        let session = NotificationCenter.default.addObserver(of: AVAudioSession.sharedInstance(),
                                                             for: .didBecomeInactive) { message in
            if Self.bySystem(message.deactivationResult) { handler() }
        }
        // エンジンは、構成が変わると自分で止まる（音が来なくなる）。その知らせは OS の内側の列から来て、その中で片付けると固まるので、MainActor へ移ってから見る
        nextObserverId += 1
        let id = nextObserverId
        let engineToken = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                                 object: engine, queue: nil) { [weak self] _ in
            Task { @MainActor in self?.engineConfigurationChanged(id, handler) }
        }
        observers[id] = (session, engineToken)
        return id
    }

    /// 構成の知らせ（MainActor）。エンジンだけが止まった時だけ、同じ閉包を呼ぶ
    private func engineConfigurationChanged(_ id: Int, _ handler: @MainActor () -> Void) {
        if Self.engineStopCounts(observed: observers[id] != nil, started: engineStarted, running: engine.isRunning) {
            handler()
        }
    }

    func stopObserving(_ id: Int) {
        guard let pair = observers.removeValue(forKey: id) else { return }
        NotificationCenter.default.removeObserver(pair.session)
        NotificationCenter.default.removeObserver(pair.engine)
    }
}
