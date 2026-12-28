import AVFoundation
import IkesuFeatures
import os
import Speech
import XCTest
@testable import Ikesu

/// 偽の部品の呼び出しの記録（音声のスレッドからも書けるように、ロックで守る）
final class SpeechCallLog: Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [String]())
    func add(_ entry: String) { lock.withLock { $0.append(entry) } }
    func clear() { lock.withLock { $0 = [] } }
    var all: [String] { lock.withLock { $0 } }
}

struct FakeSpeechError: Error {}

/// 試験の失敗（上限までに戻らなかった）
struct DeadlineExceeded: Error {}

/// 本体の結果を上限つきで待つ。上限を過ぎたら DeadlineExceeded を投げる（壊れた作りで、試験が永久に止まらないように）
@MainActor func valueWithin<T: Sendable>(_ task: Task<T, Error>, seconds: Double = 5) async throws -> T {
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
        let once = OSAllocatedUnfairLock(initialState: false)
        let finish: @Sendable (Result<T, Error>) -> Void = { result in
            let first = once.withLock { done -> Bool in
                if done { return false }
                done = true
                return true
            }
            if first { c.resume(with: result) }
        }
        Task { finish(await task.result) }
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            finish(.failure(DeadlineExceeded()))
        }
    }
}

/// 試験の中で、状態が変わるまで待つ（決まった時間は待たない。上限の回数まで譲る）
@MainActor func waitUntil(maxTurns: Int = 10_000, _ condition: () -> Bool) async -> Bool {
    for _ in 0..<maxTurns {
        if condition() { return true }
        await Task.yield()
    }
    return condition()
}

/// 本物の部品の試験（シミュレータで動く範囲）。音声は送らず、モデルの取得もしない（通信と大きな取得が起きるため）
@MainActor final class SFSpeechAdapterTests: XCTestCase {
    func testMicFormatIsUsableOnlyWhenRateAndChannelsAreAboveZero() {
        let cases: [(rate: Double, channels: UInt32, expected: Bool)] = [
            (16000, 1, true), (0, 1, false), (16000, 0, false), (0, 0, false),
        ]
        for c in cases {
            XCTAssertEqual(OSAnalyzerPlatform.micFormatUsable(sampleRate: c.rate, channelCount: c.channels), c.expected,
                           "速さ \(c.rate)・チャンネル \(c.channels)")
        }
    }

    func testRecordPermissionAnswerFromAnotherQueueIsReturned() async {
        for granted in [true, false] {
            let answer = await awaitRecordPermission { handler in
                DispatchQueue.global().async { handler(granted) }
            }
            XCTAssertEqual(answer, granted)
        }
    }

    /// tap は、ハードの側と tap の側の両方が使える形の時だけ付ける（片方が 0 なら付けない）
    func testTapFormatNeedsBothSides() {
        let cases: [(hw: Double, hwCh: UInt32, tap: Double, tapCh: UInt32, expected: Bool)] = [
            (16000, 1, 16000, 1, true),
            (0, 0, 16000, 1, false),   // ハードの側が無い（入力が無い・出力側に前の形が残っている）
            (0, 1, 16000, 1, false),
            (16000, 1, 0, 0, false),   // tap の側が無い
            (48000, 2, 16000, 1, false),   // 速さも数も違う
            (48000, 1, 16000, 1, false),   // 速さだけ違う
            (16000, 2, 16000, 1, false),   // 数だけ違う
            (48000, 2, 48000, 2, true),    // 同じ形なら使える
        ]
        for c in cases {
            XCTAssertEqual(OSAnalyzerPlatform.tapFormatUsable(hardware: c.hw, hardwareChannels: c.hwCh, tap: c.tap, tapChannels: c.tapCh),
                           c.expected, "ハード \(c.hw)/\(c.hwCh)・tap \(c.tap)/\(c.tapCh)")
        }
    }

    /// 状態の3つの値への写し方（知らない状態は、録音しない側の .unsupported）
    func testModelStatusMapping() {
        XCTAssertEqual(speechModelStatus(.unsupported), .unsupported)
        XCTAssertEqual(speechModelStatus(.supported), .missing)
        XCTAssertEqual(speechModelStatus(.downloading), .missing)
        XCTAssertEqual(speechModelStatus(.installed), .installed)
    }

    /// 本物の状態の問い合わせは、どれも投げずに、3つの値のどれかを返す（通信も、許可も、しない）
    func testRealModelStatusAnswersWithoutCrash() async {
        let status = await OSAnalyzerPlatform().modelStatus()
        // 返った値と SpeechTranscriber.isAvailable は、DESIGN.md 1章の記録に使う
        print("試験の記録: modelStatus=\(status) SpeechTranscriber.isAvailable=\(SpeechTranscriber.isAvailable)")
        XCTAssertTrue([SpeechModelStatus.unsupported, .missing, .installed].contains(status))
        // 部品が選べる端末では、使えない（.unsupported）と答えない
        if await OSRecognitionSteps.module(locale: Locale(identifier: "ja-JP")) != nil {
            XCTAssertNotEqual(status, .unsupported, "部品が選べるのに、使えないと答えた")
        }
    }

    /// 日本語の部品を選べない言語（zz-ZZ）は、.unsupported を返す（部品が無い時の答え）
    func testRealPlatformWithUnsupportedLocaleIsUnsupported() async {
        let status = await OSAnalyzerPlatform(locale: Locale(identifier: "zz-ZZ")).modelStatus()
        XCTAssertEqual(status, .unsupported)
    }

    /// 部品が無い言語では、読み込みの前に投げる（録音装置・許可には触らない）
    func testRealMakePortThrowsForUnsupportedLocale() async {
        do {
            _ = try await OSAnalyzerPlatform(locale: Locale(identifier: "zz-ZZ")).makePort()
            XCTFail("部品の無い言語は投げるはず")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed("この端末では端末内の文字起こしが使えません"))
        }
    }

    /// 部品の選びは、文字起こし（SpeechTranscriber）・口述（DictationTranscriber）・無し（nil）のどれか
    func testRealModuleIsOnDeviceTranscriberOrNil() async {
        let module = await OSRecognitionSteps.module(locale: Locale(identifier: "ja-JP"))
        XCTAssertTrue(module == nil || module is SpeechTranscriber || module is DictationTranscriber)
    }

    /// 選んだ部品と、状態・製作の答えが一致する: 部品が無いことと .unsupported が同じ。部品があれば、選んだ型が一致する。
    /// 入っている時だけ、製作を試す（入っていない時に読み込ませない）
    func testRealMakeUsesTheChosenModule() async throws {
        let ja = Locale(identifier: "ja-JP")
        let module = await OSRecognitionSteps.module(locale: ja)
        let status = await OSAnalyzerPlatform(locale: ja).modelStatus()
        XCTAssertEqual(status == .unsupported, module == nil, "部品が無いことと、.unsupported が同じ")
        let transcriberLocale = await SpeechTranscriber.supportedLocale(equivalentTo: ja)
        let dictationLocale = await DictationTranscriber.supportedLocale(equivalentTo: ja)
        let pick = SpeechModulePick.choose(transcriberAvailable: SpeechTranscriber.isAvailable,
                                           transcriberHasLocale: transcriberLocale != nil,
                                           dictationHasLocale: dictationLocale != nil)
        switch pick {
        case .transcriber: XCTAssertTrue(module is SpeechTranscriber, "文字起こしを選んだはず")
        case .dictation: XCTAssertTrue(module is DictationTranscriber, "口述を選んだはず")
        case .none: XCTAssertNil(module, "部品を選べないはず")
        }
        guard status == .installed else { return }
        let steps = try await OSRecognitionSteps.make(locale: ja)
        // シミュレータの OS は「入っている」と答えても、使える音の形を返さない（形を決め打ちして準備しても Model not available と断る。測って確かめた）。
        // その時は、作れたことにせず nil を返す。形がある時は、必ず作れる
        guard let module, await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) != nil else {
            XCTAssertNil(steps, "使える音の形が無いのに、認識器を作れたことにした")
            return
        }
        let made = try XCTUnwrap(steps, "入っている部品は、認識器まで作れるはず")
        // 認識器が持つ部品は1件だけで、製作に選んだ部品と同じ実体（同じ物）
        let modules = await made.analyzer.modules
        XCTAssertEqual(modules.count, 1, "認識器が持つ部品の数が1件ではない")
        XCTAssertTrue(modules.first.map { ($0 as AnyObject) === (made.module as AnyObject) } == true,
                      "認識器が持つ部品が、製作に選んだ部品と同じ実体ではない")
        // 製作した部品は、選んだ部品と同じ型（別の部品を選んで製作していないこと）
        switch pick {
        case .transcriber: XCTAssertTrue(made.module is SpeechTranscriber, "製作の部品が文字起こしではない")
        case .dictation: XCTAssertTrue(made.module is DictationTranscriber, "製作の部品が口述ではない")
        case .none: XCTFail("部品が無いのに製作できた")
        }
    }

    /// 音声セッションは、シミュレータでも録音用に切り替わり、片付けで元の値に戻る（エンジンは動かさない）
    func testRealSessionBecomesRecordAndIsRestored() throws {
        let platform = OSAnalyzerPlatform()
        let session = AVAudioSession.sharedInstance()
        let original = (session.category, session.mode, session.categoryOptions)
        defer { try? session.setCategory(original.0, mode: original.1, options: original.2) }   // 試験の後に、元の形へ戻す
        // 既定でない形を先に入れてから比べる（カテゴリ・モード・オプションの3つとも、戻ることを見る）
        try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        let before = (session.category, session.mode, session.categoryOptions)
        XCTAssertEqual(before.0, .playback, "前提: 既定でない形を入れた")
        XCTAssertNoThrow(try platform.activateSession())
        XCTAssertEqual(session.category, .record)
        platform.restoreSession()
        XCTAssertEqual(session.category, before.0, "カテゴリが戻らない")
        XCTAssertEqual(session.mode, before.1, "モードが戻らない")
        XCTAssertEqual(session.categoryOptions, before.2, "オプションが戻らない")
    }

    /// システムが止めた理由だけを、中断として扱う（アプリが自分で止めた物は、中断ではない）
    func testAppDeactivationIsNotBySystem() {
        XCTAssertFalse(OSAnalyzerPlatform.bySystem(.appDeactivated))
    }

    /// エンジンだけが止まった知らせを出す条件: 観測が有り・エンジンを始めた後で・今は止まっている時だけ
    func testEngineStopCountsOnlyWhenObservedStartedAndStopped() {
        let cases: [(observed: Bool, started: Bool, running: Bool, expected: Bool)] = [
            (true, true, false, true),
            (false, true, false, false),   // 外した後
            (true, false, false, false),   // 始める前
            (true, true, true, false),     // 動いている
        ]
        for c in cases {
            XCTAssertEqual(OSAnalyzerPlatform.engineStopCounts(observed: c.observed, started: c.started, running: c.running),
                           c.expected, "観測 \(c.observed)・始めた \(c.started)・動いている \(c.running)")
        }
    }

    /// 始める前にエンジンの構成が変わっても、知らせない（エンジンは止まっていないので）。外した後の知らせも届かない
    func testEngineConfigurationChangeBeforeStartIsIgnored() async {
        let platform = OSAnalyzerPlatform()
        var calls = 0
        let id = platform.observeDeactivation { calls += 1 }
        XCTAssertEqual(platform.observationCount, 1, "観測が1つ付いている")
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: platform.engine)
        for _ in 0..<100 { await Task.yield() }   // 移ってからの見張りが動くのを待つ（決まった時間ではなく、譲る回数）
        XCTAssertEqual(calls, 0, "始める前の構成の変化で、知らせた")
        platform.stopObserving(id)
        XCTAssertEqual(platform.observationCount, 0, "外すと、観測が残らない")
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: platform.engine)
        for _ in 0..<100 { await Task.yield() }
        XCTAssertEqual(calls, 0, "外した後の構成の変化で、知らせた")
    }

    /// 観測は、足せて、外せる（番号が重ならず、外した後の番号を外しても壊れない）
    func testRealObservationCanBeAddedAndRemoved() {
        let platform = OSAnalyzerPlatform()
        let first = platform.observeDeactivation {}
        let second = platform.observeDeactivation {}
        XCTAssertNotEqual(first, second, "番号が重ならない")
        platform.stopObserving(first)
        platform.stopObserving(second)
        platform.stopObserving(first)   // 外し済みの番号は何もしない
    }

    /// 文字起こしでも口述でもない部品は、何も読まずに正常に終わらず、投げる（「聞き取れなかった」と区別する）
    func testReadResultsThrowsForAnUnknownModule() async throws {
        let module = UnknownSpeechModule()
        let analyzer = SpeechAnalyzer(modules: [module])
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let steps = OSRecognitionSteps(analyzer: analyzer, module: module, format: format)
        let delivered = OSAllocatedUnfairLock(initialState: 0)
        do {
            try await steps.readResults { _ in delivered.withLock { $0 += 1 } }
            XCTFail("知らない部品は投げるはず")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed("この端末では端末内の文字起こしが使えません"))
        }
        XCTAssertEqual(delivered.withLock { $0 }, 0, "何も渡さない")
    }

    /// 取り消された段は、作業を始めずに CancellationError で投げる（包まない）。読み役も、結果を渡さない
    func testCancelledStepsThrowCancellationWithoutReading() async throws {
        let module = UnknownSpeechModule()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let steps = OSRecognitionSteps(analyzer: SpeechAnalyzer(modules: [module]), module: module, format: format)
        await steps.cancelNow()
        let delivered = OSAllocatedUnfairLock(initialState: 0)
        do {
            try await steps.readResults { _ in delivered.withLock { $0 += 1 } }
            XCTFail("取り消した後の読み取りは投げるはず")
        } catch {
            XCTAssertTrue(error is CancellationError, "取り消しが、知らせの文に包まれた: \(error)")
        }
        XCTAssertEqual(delivered.withLock { $0 }, 0, "取り消した後に結果を渡した")
    }

    /// 取得の要求を作る前に取り消されたら、通信を始めず、取り消しとして投げる（包まない）。試験の Task は、取り消されてから始まる
    func testInstallModelStopsWhenCancelledBeforeTheRequest() async {
        let platform = OSAnalyzerPlatform()
        let task = Task { try await platform.installModel() }
        task.cancel()   // 試験の Task は、この関数が待つまで始まらない（取り消しは、通信より前に届く）
        do {
            try await task.value
            XCTFail("取り消した取得が戻った")
        } catch {
            XCTAssertTrue(error is CancellationError, "取り消しが、知らせの文に包まれた: \(error)")
        }
    }

}

/// 文字起こしでも口述でもない、知らない部品（readResults の知らない部品の分岐を試す。結果は無い）
final class UnknownSpeechModule: SpeechModule, Sendable {
    struct Piece: SpeechModuleResult, Sendable {
        let range: CMTimeRange
        let resultsFinalizationTime: CMTime
        let text: AttributedString
    }
    typealias Results = AsyncThrowingStream<Piece, any Error>
    typealias Result = Piece
    let results: AsyncThrowingStream<Piece, any Error> = AsyncThrowingStream { $0.finish() }
    var availableCompatibleAudioFormats: [AVAudioFormat] { get async { [] } }
}
