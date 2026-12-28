#if IKESU_TEST_HOOKS && targetEnvironment(simulator)
import XCTest
import os
@testable import Ikesu
import IkesuFeatures

/// 試験用の QR の準備・読み取りと、文字起こし（UITest 構成のシミュレータだけ。設計 9.4）
@MainActor final class HookInputTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = try makeTempFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func write(_ name: String, _ text: String) throws {
        try Data(text.utf8).write(to: folder.appendingPathComponent(name))
    }

    /// ファイルが無ければ ready。ready・unsupported・denied は、その値を返す
    func testReadinessDefaultsToReadyAndReturnsEachValue() async throws {
        let scanner = HookQRScanner(directory: folder)
        let none = await scanner.prepare()
        XCTAssertEqual(none, .ready)
        try write("qr-readiness", "unsupported")
        let unsupported = await scanner.prepare()
        XCTAssertEqual(unsupported, .unsupported)
        try write("qr-readiness", "denied")
        let denied = await scanner.prepare()
        XCTAssertEqual(denied, .denied)
    }

    /// wait の間は返らず、別の値に替わったら、その値を返す
    func testReadinessWaitReturnsOnlyAfterValueChanges() async throws {
        let scanner = HookQRScanner(directory: folder)
        try write("qr-readiness", "wait")
        let task = Task { await scanner.prepare() }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(task.isCancelled)
        try write("qr-readiness", "denied")
        let value = await task.value
        XCTAssertEqual(value, .denied)
    }

    /// 読み取り: ファイルができたら、その中身を1回渡す（start の後）
    func testQRStartDeliversFileContentOnce() async throws {
        let scanner = HookQRScanner(directory: folder)
        var texts: [String] = []
        scanner.start(onText: { texts.append($0) }, onFailure: {})
        try write("qr", "ikesu-link-test")
        let delivered = await waitUntilCount(1) { texts.count }
        XCTAssertTrue(delivered)
        XCTAssertEqual(texts, ["ikesu-link-test"])
        scanner.stop()
    }

    /// 文字起こし: ファイルの中身を結果として返す。ファイルが無いときは投げる（空で聞き取れなかったことにしない）。本物の SpeechAnalyzerAdapter を通る
    func testSpeechReturnsFileContentAndThrowsWhenMissing() async throws {
        let speech = SpeechAnalyzerAdapter(platform: HookAnalyzerPlatform(directory: folder))
        guard case .ready(let first) = await speech.prepare() else { return XCTFail("試験用の券が出るはず") }
        let missing = try first.start(onEvent: { _ in })
        missing.stopAudio()
        do {
            _ = try await missing.result()
            XCTFail("ファイルが無いときは投げる")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed("試験用の文字起こしの値が無い"))
        }
        try write("speech", "こんにちは")
        guard case .ready(let second) = await speech.prepare() else { return XCTFail("試験用の券が出るはず") }
        let recording = try second.start(onEvent: { _ in })
        recording.stopAudio()
        let text = try await recording.result()
        XCTAssertEqual(text, "こんにちは")
    }

    /// 確定の区間は、行の順につながる（speech.segments が speech より優先）
    func testSpeechHookSegmentsJoinInOrder() async throws {
        try write("speech.segments", "一\n二\n三\n")
        try write("speech", "無視される")
        let speech = SpeechAnalyzerAdapter(platform: HookAnalyzerPlatform(directory: folder))
        guard case .ready(let ticket) = await speech.prepare() else { return XCTFail("試験用の券が出るはず") }
        let recording = try ticket.start(onEvent: { _ in })
        recording.stopAudio()
        let text = try await recording.result()
        XCTAssertEqual(text, "一二三")
    }

    /// speech.silent があると、音が1つも来ず、結果は「音が無かった」（聞き取れなかったの文字にはしない）
    func testSpeechHookSilentThrowsNoAudio() async throws {
        try write("speech.silent", "")
        try write("speech", "無視される")
        let speech = SpeechAnalyzerAdapter(platform: HookAnalyzerPlatform(directory: folder))
        guard case .ready(let ticket) = await speech.prepare() else { return XCTFail("試験用の券が出るはず") }
        let recording = try ticket.start(onEvent: { _ in })
        recording.stopAudio()
        do {
            _ = try await recording.result()
            XCTFail("音が無ければ投げる")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .noAudio)
        }
    }

    /// 音が1つも来なければ、途中の文字は止めるまで1つも出ない（結果は .noAudio）
    func testSilentRecordingNeverShowsPartials() async throws {
        try write("speech.silent", "")
        try write("speech.partials", "途中")
        try write("speech", "無視される")
        let speech = SpeechAnalyzerAdapter(platform: HookAnalyzerPlatform(directory: folder))
        guard case .ready(let ticket) = await speech.prepare() else { return XCTFail("試験用の券が出るはず") }
        var partials = 0
        let recording = try ticket.start(onEvent: { event in
            if case .partial = event { partials += 1 }
        })
        let stayed = await staysFalse { partials > 0 }
        XCTAssertTrue(stayed, "音が無いのに途中の文字が出た")
        recording.stopAudio()
        do {
            _ = try await recording.result()
            XCTFail("音が無ければ投げる")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .noAudio)
        }
        XCTAssertEqual(partials, 0, "途中の文字が止めるまでに出た")
    }

    /// 取得が要る間は、installModel が待つ。ファイルが installed になると、戻る（状態を見て待つ）
    func testSpeechHookModelMissingWaitsUntilFileChanges() async throws {
        try write("speech.model", "missing")
        let speech = SpeechAnalyzerAdapter(platform: HookAnalyzerPlatform(directory: folder))
        let readiness = await speech.prepare()
        guard case .modelMissing = readiness else { return XCTFail("取得が要るはず") }
        var finished = false
        let install = Task { try await speech.installModel(); finished = true }
        let early = await staysFalse { finished }
        XCTAssertTrue(early, "installed になるまでは戻らない")
        try write("speech.model", "installed")
        let done = await waitUntilCount(1) { finished ? 1 : 0 }
        XCTAssertTrue(done, "installed になったら戻る")
        try await install.value
    }

    /// 取得を待っている間に、ファイルが fail に変わったら、直ちに投げる（待ち続けない）
    func testSpeechHookModelFailAfterWaitingThrows() async throws {
        try write("speech.model", "missing")
        let speech = SpeechAnalyzerAdapter(platform: HookAnalyzerPlatform(directory: folder))
        let readiness = await speech.prepare()
        guard case .modelMissing = readiness else { return XCTFail("取得が要るはず") }
        var thrown: Error?
        var finished = false
        let install = Task {
            do { try await speech.installModel() } catch { thrown = error }
            finished = true
        }
        let early = await staysFalse { finished }
        XCTAssertTrue(early, "前提: missing の間は、まだ戻らない")
        try write("speech.model", "fail")
        let done = await waitUntilCount(1) { finished ? 1 : 0 }
        XCTAssertTrue(done, "fail に変わったら、直ちに戻る（投げる）")
        XCTAssertEqual(thrown as? SpeechFailure, .failed("試験用のモデルの取得が失敗した"))
        install.cancel()
    }

    /// fail は、待ち続けずに直ちに投げる（始めからでも、途中で変わっても）
    func testSpeechHookModelFailThrowsImmediately() async throws {
        try write("speech.model", "fail")
        let speech = SpeechAnalyzerAdapter(platform: HookAnalyzerPlatform(directory: folder))
        let readiness = await speech.prepare()
        guard case .modelMissing = readiness else { return XCTFail("取得が要るはず") }
        var thrown: Error?
        var finished = false
        let install = Task {
            do { try await speech.installModel() } catch { thrown = error }
            finished = true
        }
        let done = await waitUntilCount(1) { finished ? 1 : 0 }
        XCTAssertTrue(done, "fail は、待たずに直ちに戻る（投げる）")
        XCTAssertEqual(thrown as? SpeechFailure, .failed("試験用のモデルの取得が失敗した"))
        install.cancel()
    }

    /// speech.interrupt のファイルができると、観測の閉包が呼ばれ、ファイルは消える
    func testSpeechHookInterruptFileCallsTheObserver() async throws {
        let platform = HookAnalyzerPlatform(directory: folder)
        var fired = 0
        let id = platform.observeDeactivation { fired += 1 }
        try write("speech.interrupt", "")
        let called = await waitUntilCount(1) { fired }
        XCTAssertTrue(called, "中断のファイルで、観測の閉包が呼ばれる")
        let gone = !FileManager.default.fileExists(atPath: folder.appendingPathComponent("speech.interrupt").path)
        XCTAssertTrue(gone, "呼ぶ前に、ファイルは消えている")
        platform.stopObserving(id)
    }

    /// 取り消すと、結果を待っている読み役が戻る（cancelNow が入力の印を閉じる）。戻らなければ試験が落ちる
    func testSpeechHookCancelEndsAWaitingReadResults() async throws {
        try write("speech.partials", "途中")
        let steps = HookRecognitionSteps(directory: folder)
        // 最初の音を入力として渡す（途中の文字は、音を受けてから出る）。入力は閉じないまま
        let (stream, sound) = AsyncStream.makeStream(of: Int.self)
        let inputs = TrackedInputs<Int>(base: stream, senderFinished: OSAllocatedUnfairLock(initialState: false), isClosed: { false })
        let analyzing = Task { try? await steps.analyze(inputs) }
        sound.yield(1)
        let sawPartial = OSAllocatedUnfairLock(initialState: false)
        var ended = false
        let read = Task {
            try? await steps.readResults { _ in sawPartial.withLock { $0 = true } }
            ended = true
        }
        // 途中の文字を渡した後は、入力の終わりを待って止まっている（ここで取り消すと、待っている読み役を戻せるかを見る）
        let waiting = await waitUntilCount(1) { sawPartial.withLock { $0 } ? 1 : 0 }
        XCTAssertTrue(waiting, "前提: 読み役が、入力の終わりを待っている")
        await steps.cancelNow()
        let done = await waitUntilCount(1) { ended ? 1 : 0 }
        XCTAssertTrue(done, "取り消しで、待っている読み役が戻る")
        read.cancel()
        analyzing.cancel()
        sound.finish()
    }

    /// 音が一度も来ないまま入力が閉じたら、読み取りは途中の文字を一つも渡さない（音のゲートを、録音の側の判定とは別に見る）。ゲートを外すと、この試験が落ちる
    func testSpeechHookSilentInputYieldsNoPartialPieces() async throws {
        try write("speech.partials", "途中\n途中の文")
        try write("speech", "最後")   // 確定の文（音が無くても、確定は届く）
        let steps = HookRecognitionSteps(directory: folder)
        let (stream, sound) = AsyncStream.makeStream(of: Int.self)
        let inputs = TrackedInputs<Int>(base: stream, senderFinished: OSAllocatedUnfairLock(initialState: false), isClosed: { false })
        sound.finish()   // 音を一つも渡さず、入力を閉じる
        try await steps.analyze(inputs)
        let partials = OSAllocatedUnfairLock(initialState: 0)
        try await steps.readResults { piece in if !piece.isFinal { partials.withLock { $0 += 1 } } }
        XCTAssertEqual(partials.withLock { $0 }, 0, "音が無いのに途中の文字を渡した")
    }

    /// 途中の文字（speech.partials）は、確定の前に、行の順に届く
    func testSpeechHookPartialsReachTheEvents() async throws {
        try write("speech.partials", "途中\n途中の文")
        try write("speech", "最後")
        let speech = SpeechAnalyzerAdapter(platform: HookAnalyzerPlatform(directory: folder))
        guard case .ready(let ticket) = await speech.prepare() else { return XCTFail("試験用の券が出るはず") }
        var partials: [String] = []
        let recording = try ticket.start(onEvent: { event in
            if case .partial(let text) = event { partials.append(text) }
        })
        // 途中の文字は、録音の最中にだけ届く（止めた後の文字は、録音の画面へ出さない）。届くのを状態で待ってから止める（上限5秒。端末が混んでいる時に、1秒では足りなかった）
        let arrived = await waitUntilCount(1, limit: 5) { partials.contains("途中の文") ? 1 : 0 }
        XCTAssertTrue(arrived, "途中の文字が、録音の最中に届いた")
        recording.stopAudio()
        let text = try await recording.result()
        XCTAssertEqual(text, "最後")
    }

    /// 状態を見て待つ（上限は limit 秒、既定1秒。決まった時間の sleep ではない）
    private func waitUntilCount(_ n: Int, limit: Int = 1, _ count: () -> Int) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(limit)
        while count() < n {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }
}
#endif
