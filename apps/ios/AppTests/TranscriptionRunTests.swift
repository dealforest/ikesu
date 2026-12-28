import AVFoundation
import XCTest
import IkesuCore
import IkesuFeatures
import os
@testable import Ikesu

// 認識の1回分（TranscriptionRun）の試験。偽物の4つの段で、止める・返す・投げさせる・待たせる。
// 待つ所は TestGate（開けるまで戻らない）。「起きない事」は、letOthersRun で他の Task に順を譲った後で見る。

/// 段の後の結果（投げる・返す）
private enum FakeOutcome: Sendable {
    case ok
    case speech(String)
    case ns(String)
    case cancellation

    func throwIfFailed() throws {
        switch self {
        case .ok: return
        case .speech(let text): throw SpeechFailure.failed(text)
        case .ns(let text): throw NSError(domain: "FakeSteps", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
        case .cancellation: throw CancellationError()
        }
    }
}

/// analyze の偽物の振る舞い
private struct FakeAnalyze: Sendable {
    enum Reading: Sendable { case all, firstOnly, none, childCancelled }
    var reading: Reading = .all
    var gated = false
    var waitForReadStart = false     // 読み役が始まる（counts.read == 1）まで待ってから、結果を投げる・返す
    var waitForSenderStart = false   // 送り役が始まる（変換器を作る）まで待ってから、結果を投げる・返す（待たないと、送り役が1度も動かずに終わる事がある）
    var outcome: FakeOutcome = .ok
    var hopBeforeWork = false        // 入口の後で、取り消し（cancelNow）が来るまで待つ（認識の作業を始める前に、取り消しが来る順）
    var holdExit = false             // 戻る（投げる）直前に、exit の門で止まる（取り消された後にも止まる）
}

/// readResults の偽物の振る舞い
private struct FakeRead: Sendable {
    var pieces: [VoicePiece] = []
    var gated = false
    var waitForAnalyzeStart = false   // 進め役が始まった（門を通った）まで待ってから、結果を投げる・返す
    var outcome: FakeOutcome = .ok
    var hopBeforeWork = false        // 入口の後で、取り消し（cancelNow）が来るまで待つ
    var waitForInputsClosed = false  // 入力が閉じた合図（inputsClosed）の後に、結果を投げる・返す
    var lateAfterCancel: [VoicePiece] = []   // 取り消し（cancelNow）の後に、遅れて届く結果（取り消しと競合した順）
    var holdExit = false             // 戻る（投げる）直前に、exit の門で止まる（取り消された後にも止まる）
}

/// 変換の偽物の振る舞い（1つの音ごとに出す入力・終わりに出す入力・失敗させるか）
private struct FakeConvert: Sendable {
    var perFrame: [Int] = [1]
    var flush: [Int] = []
    var fails = false
    var flushFails = false           // 終わり（flush）で失敗する（入力を閉じた後の、送り役の後の失敗）
}

private final class FakeSteps: RecognitionSteps, Sendable {
    typealias Input = Int

    struct Counts: Sendable, Equatable { var converter = 0, analyze = 0, read = 0, cancelNow = 0 }

    private struct State: Sendable {
        var counts = Counts()
        var closedBeforeCancel: Bool?      // 読み取りの子を取り消す前に、入力が閉じていたか（childCancelled の時だけ）
        var received: [Int] = []
        var sawCancelled: [Bool] = []      // 門で待っていた子が戻った時に、その子が取り消されていたか
        var analyzeFinished = false
        var readFinished = false
        var cancelNowCalled = false        // cancelNow が呼ばれた（以後の analyze・readResults は、作業を始めずに投げる = 契約）
        var startedAnalyze = 0             // 作業を始めた analyze の数（取り消し後は増えない）
        var startedRead = 0                // 作業を始めた readResults の数
        var analyzeExited = false          // analyze の Task が戻った（どの戻り方でも残らない事を見る）
        var readExited = false
        var flushes = 0                    // 変換の終わり（flush）を呼んだ回数。送り役が、閉じる前まで済ませた事を見る
        var childEnded = false             // 取り消された読み手が、入力の終わりまで読み終えた（childCancelled の時だけ）
        var childReadToEnd: Bool?          // その時の readToEnd（childCancelled の時だけ）
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    /// 待たせる門。open() は、試験の指示（開ける）と、cancelNow（取り消し）の両方から
    private let release = TestGate()
    /// 読み役が始まった事を知らせる門
    private let readStarted = TestGate()
    /// 進め役が始まった事を知らせる門
    private let analyzeStarted = TestGate()
    /// 送り役が始まった（変換器を作った）事を知らせる門
    private let senderStarted = TestGate()
    /// 子が戻る直前の門（試験が、取り消しの後も子を止める。試験の最後に開ける）
    let exitGate = TestGate()
    /// 送り役が入力を閉じた（finish の後）事を知らせる門。試験は、TranscriptionRun の afterInputsClosed から開ける
    let inputsClosed = TestGate()
    private let analyzePlan: FakeAnalyze
    private let readPlan: FakeRead
    private let convertPlan: FakeConvert

    init(analyze: FakeAnalyze = FakeAnalyze(), read: FakeRead = FakeRead(), convert: FakeConvert = FakeConvert()) {
        analyzePlan = analyze
        readPlan = read
        convertPlan = convert
    }

    var counts: Counts { state.withLock { $0.counts } }
    var received: [Int] { state.withLock { $0.received } }
    var sawCancelled: [Bool] { state.withLock { $0.sawCancelled } }
    var analyzeFinished: Bool { state.withLock { $0.analyzeFinished } }
    var readFinished: Bool { state.withLock { $0.readFinished } }
    var startedAnalyze: Int { state.withLock { $0.startedAnalyze } }
    var startedRead: Int { state.withLock { $0.startedRead } }
    var analyzeExited: Bool { state.withLock { $0.analyzeExited } }
    var readExited: Bool { state.withLock { $0.readExited } }
    var flushes: Int { state.withLock { $0.flushes } }
    var closedBeforeCancel: Bool? { state.withLock { $0.closedBeforeCancel } }
    var childEnded: Bool { state.withLock { $0.childEnded } }
    var childReadToEnd: Bool? { state.withLock { $0.childReadToEnd } }

    /// 門で待っている子を、開ける（以後の待ちも通る）
    func open() { release.open() }

    /// 門で待つ。戻った時に、この子が取り消されていたかを残す
    private func hold() async {
        await release.wait()
        let cancelled = Task.isCancelled
        state.withLock { $0.sawCancelled.append(cancelled) }
    }

    func makeConverter() -> FrameConverter<Int> {
        state.withLock { $0.counts.converter += 1 }
        senderStarted.open()
        let plan = convertPlan
        return FrameConverter(
            convert: { _ in
                if plan.fails { throw SpeechFailure.failed("変換の失敗") }
                return plan.perFrame
            },
            flush: {
                self.state.withLock { $0.flushes += 1 }
                if plan.flushFails { throw SpeechFailure.failed("後の失敗") }
                return plan.flush
            })
    }

    /// 取り消された後の呼び出し・取り消しとの競合は、作業を始めずに投げる（契約。OS の段も同じに守る）
    private func refuseIfCancelled() throws {
        if state.withLock({ $0.cancelNowCalled }) { throw CancellationError() }
    }

    /// 作業を始める。取り消されていなければ数えて始める（確かめと数えるのは、同じロックの中。確かめの後に取り消しが割り込まない）
    private func beginWork(_ count: @Sendable (inout State) -> Void) throws {
        try state.withLock { s in
            if s.cancelNowCalled { throw CancellationError() }
            count(&s)
        }
    }

    func analyze(_ inputs: TrackedInputs<Int>) async throws {
        defer { state.withLock { $0.analyzeExited = true } }
        state.withLock { $0.counts.analyze += 1 }
        analyzeStarted.open()
        try refuseIfCancelled()
        if analyzePlan.hopBeforeWork { await release.wait() }
        try beginWork { $0.startedAnalyze += 1 }   // 待っている間に取り消されていたら、作業は始めない（確かめと数えるのは1つのロック）
        switch analyzePlan.reading {
        case .all:
            for await input in inputs { state.withLock { $0.received.append(input) } }
        case .firstOnly:
            for await input in inputs {
                state.withLock { $0.received.append(input) }
                break
            }
        case .none:
            break
        case .childCancelled:
            // 読み取りだけを子の Task に任せ、その子を取り消して、analyze は何事もなく返る（OS の段が、読みを途中で止めた形）
            await release.wait()   // 試験が開けるまで待つ
            // 送り役が入力を閉じた（finish の後）の合図を待ってから、子を取り消す。合図は試験の門（時間では待たない）
            await inputsClosed.wait()
            state.withLock { $0.closedBeforeCancel = inputs.isClosed() }
            let go = TestGate()   // 子は、取り消しを済ませてから読み始める（取り消しの前に読まない）
            let child = Task {
                await go.wait()
                for await input in inputs {
                    // 取り消された読み手が受け取った入力も、無条件に記録する（何が届いたかを、そのまま見る）
                    state.withLock { $0.received.append(input) }
                }
                let read = inputs.readToEnd.withLock { $0 }
                state.withLock { $0.childEnded = true; $0.childReadToEnd = read }   // 入力の終わりまで、子が読み切った（readToEnd は、その時の値）
            }
            child.cancel()
            go.open()
            await child.value
        }
        if analyzePlan.gated { await hold() }
        if analyzePlan.waitForReadStart { await readStarted.wait() }
        if analyzePlan.waitForSenderStart { await senderStarted.wait() }
        state.withLock { $0.analyzeFinished = true }
        if analyzePlan.holdExit { await exitGate.wait() }
        try analyzePlan.outcome.throwIfFailed()
    }

    func readResults(_ onPiece: @escaping @Sendable (VoicePiece) throws -> Void) async throws {
        defer { state.withLock { $0.readExited = true } }
        state.withLock { $0.counts.read += 1 }
        readStarted.open()
        try refuseIfCancelled()
        if readPlan.hopBeforeWork { await release.wait() }
        try beginWork { $0.startedRead += 1 }
        for piece in readPlan.pieces { try onPiece(piece) }
        if !readPlan.lateAfterCancel.isEmpty {
            await release.wait()   // 取り消されるまで待ってから、遅れた結果を渡す
            for piece in readPlan.lateAfterCancel { try onPiece(piece) }
        }
        if readPlan.waitForAnalyzeStart { await analyzeStarted.wait() }
        if readPlan.gated { await hold() }
        if readPlan.waitForInputsClosed { await inputsClosed.wait() }
        state.withLock { $0.readFinished = true }
        if readPlan.holdExit { await exitGate.wait() }
        try readPlan.outcome.throwIfFailed()
    }

    func cancelNow() async {
        state.withLock { $0.counts.cancelNow += 1; $0.cancelNowCalled = true }
        release.open()
    }
}

/// 音を1つ作る（16kHz・1ch・0.1秒）
private func frame() -> TapFrame {
    let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600)!
    pcm.frameLength = 1_600
    return TapFrame(buffer: AVReadOnlyAudioPCMBuffer(copying: pcm), time: AVAudioTime(sampleTime: 0, atRate: 16_000))
}

/// 確定の区間（時刻つき）
private func final(_ text: String, _ start: Double, _ end: Double) -> VoicePiece {
    VoicePiece(text: text, start: start, end: end, isFinal: true)
}

/// まだ変わる区間
private func volatile(_ text: String) -> VoicePiece {
    VoicePiece(text: text, start: nil, end: nil, isFinal: false)
}

/// 結果を別の Task で受けて、箱に入れる（まだ返っていない事を、箱の中身で見る）
private func collect<S: RecognitionSteps>(_ run: TranscriptionRun<S>) -> (box: OSAllocatedUnfairLock<RunEnd?>, task: Task<Void, Never>) {
    let box = OSAllocatedUnfairLock<RunEnd?>(initialState: nil)
    let task = Task { let end = await run.result(); box.withLock { $0 = end } }
    return (box, task)
}

@MainActor final class TranscriptionRunTests: XCTestCase {

    // MARK: 音の受け付けの列（上限・あふれ・閉じた）

    /// 8k・16k・44.1k・48k・96k で、1つ分は 0.1〜0.4秒。48k は 9600 フレーム
    func testTapSizingStaysInsideTheSupportedRange() {
        for rate in [8_000.0, 16_000.0, 44_100.0, 48_000.0, 96_000.0] {
            let seconds = Double(TapSizing.frames(sampleRate: rate)) / rate
            XCTAssertTrue((0.1...0.4).contains(seconds), "\(rate) Hz: \(seconds) 秒")
        }
        XCTAssertEqual(TapSizing.frames(sampleRate: 48_000), 9_600)
    }

    /// 受け付けた数だけを数える。閉じた後は、積めない（数えない）
    func testGateCountsOnlyAcceptedAndRefusesAfterClose() {
        let gate = FrameGate<Int>(limit: 2)
        XCTAssertEqual(gate.offer(1), .accepted)
        XCTAssertEqual(gate.offer(2), .accepted)
        XCTAssertEqual(gate.offer(3), .dropped)
        XCTAssertEqual(gate.accepted, 2)
        gate.close()
        XCTAssertEqual(gate.offer(4), .closed)
        XCTAssertEqual(gate.accepted, 2)
    }

    /// 上限を超えて落とした時は、欠けた、を覚える
    func testGateOverflowIsRememberedAsLost() {
        let gate = FrameGate<Int>(limit: 1)
        XCTAssertEqual(gate.offer(1), .accepted)
        XCTAssertEqual(gate.offer(2), .dropped)
        XCTAssertTrue(gate.lost)
        XCTAssertEqual(gate.accepted, 1)
    }

    /// 4本のスレッドから積みながら閉じても、数えた数と、読めた数が一致する
    func testGateAcceptedEqualsWhatCanBeRead() async {
        let gate = FrameGate<Int>(limit: 50)
        DispatchQueue.concurrentPerform(iterations: 4) { t in
            for i in 0..<100 { gate.offer(t * 100 + i) }
        }
        gate.close()
        var read = 0
        for await _ in gate.stream { read += 1 }
        XCTAssertEqual(read, gate.accepted)
        XCTAssertEqual(gate.accepted, 50)
    }

    /// 受け付けと閉鎖を同時に走らせても、数えた数と、読めた数が一致する（上限を超えた分は、受け付けた数に入れない）
    func testGateAcceptedEqualsReadWhenCloseRacesOffers() async {
        for _ in 0..<20 {
            let gate = FrameGate<Int>(limit: 100)
            DispatchQueue.concurrentPerform(iterations: 5) { t in
                if t == 4 {
                    for i in 0..<50 { gate.offer(t * 1000 + i) }
                    gate.close()   // 受け付けが続いている最中に、閉じる
                } else {
                    for i in 0..<200 { gate.offer(t * 1000 + i) }
                }
            }
            var read = 0
            for await _ in gate.stream { read += 1 }
            XCTAssertGreaterThan(gate.accepted, 0)
            XCTAssertEqual(read, gate.accepted, "受け付けた数と、読めた数が違う")
        }
    }

    // MARK: 終わりは、3つの子がそろって初めて決まる

    /// 読み役が最後に終わる。進め役と送り役が終わっても、読み役が終わるまで結果は返らない
    func testFinishedWaitsForTheReaderWhenItIsLast() async {
        let fake = FakeSteps(read: FakeRead(pieces: [final("確定", 0, 1)], gated: true))
        let run = TranscriptionRun(steps: fake)
        run.begin()
        run.endAudio()
        let awaited1 = await settle { fake.analyzeFinished && fake.counts.read == 1 }
        XCTAssertTrue(awaited1, "送り役と進め役は終わり、読み役は待っている")
        let (box, task) = collect(run)
        await letOthersRun()
        XCTAssertFalse(fake.readFinished)
        XCTAssertNil(box.withLock { $0 }, "読み役が終わるまで、結果は返らない")
        fake.open()
        await task.value
        XCTAssertEqual(box.withLock { $0 }, .finished("確定"))
    }

    /// 進め役が最後に終わる（読み役は、先に全部読んで終わる）。進め役が終わるまで結果は返らない
    func testFinishedWaitsForTheAnalyzeWhenItIsLast() async {
        let fake = FakeSteps(analyze: FakeAnalyze(reading: .all, gated: true), read: FakeRead(pieces: [final("確定", 0, 1)]))
        let run = TranscriptionRun(steps: fake)
        run.begin()
        run.endAudio()
        let awaited2 = await settle { fake.readFinished && fake.counts.analyze == 1 }
        XCTAssertTrue(awaited2, "読み役は終わり、進め役は待っている")
        let (box, task) = collect(run)
        await letOthersRun()
        XCTAssertFalse(fake.analyzeFinished)
        XCTAssertNil(box.withLock { $0 }, "進め役が終わるまで、結果は返らない")
        fake.open()
        await task.value
        XCTAssertEqual(box.withLock { $0 }, .finished("確定"))
    }

    /// 送り役が最後に終わる（入力は、まだ閉じていない）。endAudio の後まで結果は返らない
    func testFinishedWaitsForTheSenderWhenItIsLast() async {
        let fake = FakeSteps(read: FakeRead(pieces: [final("確定", 0, 1)]))
        let run = TranscriptionRun(steps: fake)
        run.begin()
        let awaited3 = await settle { fake.readFinished }
        XCTAssertTrue(awaited3, "読み役は終わっている")
        let (box, task) = collect(run)
        await letOthersRun()
        XCTAssertFalse(fake.analyzeFinished, "入力がまだ閉じていないので、進め役は終わらない")
        XCTAssertNil(box.withLock { $0 }, "送り役が終わるまで、結果は返らない")
        run.endAudio()
        await task.value
        XCTAssertEqual(box.withLock { $0 }, .finished("確定"))
    }

    /// 読み役が先に終わり、進め役が後で失敗したら、失敗になる
    func testReaderEndsFirstThenAnalyzeFailsIsFailed() async {
        let fake = FakeSteps(analyze: FakeAnalyze(reading: .none, gated: true, outcome: .speech("認識の失敗")),
                             read: FakeRead(pieces: [final("確定", 0, 1)]))
        let run = TranscriptionRun(steps: fake)
        run.begin()
        run.endAudio()
        let awaited4 = await settle { fake.readFinished }
        XCTAssertTrue(awaited4)
        fake.open()
        let end = await run.result()
        XCTAssertEqual(end, .failed("認識の失敗"))
    }

    /// 進め役が先に終わり（音を最後まで読んだ）、読み役が後で失敗したら、失敗になる
    func testAnalyzeEndsFirstThenReaderFailsIsFailed() async {
        let fake = FakeSteps(read: FakeRead(gated: true, outcome: .speech("読み取りの失敗")))
        let run = TranscriptionRun(steps: fake)
        run.begin()
        run.endAudio()
        let awaited5 = await settle { fake.analyzeFinished }
        XCTAssertTrue(awaited5)
        fake.open()
        let end = await run.result()
        XCTAssertEqual(end, .failed("読み取りの失敗"))
    }

    // MARK: 失敗・取り消しは、子を待たずに、認識器を1回だけ止める

    /// 待っている子の数が、そろって戻った後に、cancelNow が1回のままかを見る
    private func expectStoppedOnce(_ fake: FakeSteps, waitingChildren: Int, _ label: String) async {
        let awaited6 = await settle { fake.counts.cancelNow == 1 }
        XCTAssertTrue(awaited6, "\(label): cancelNow が1回")
        let awaited7 = await settle { fake.sawCancelled.count == waitingChildren }
        XCTAssertTrue(awaited7, "\(label): 待っていた子が全部戻った")
        XCTAssertEqual(fake.sawCancelled, Array(repeating: true, count: waitingChildren), "\(label): 待っていた子は、取り消されて戻った")
        await letOthersRun()
        XCTAssertEqual(fake.counts.cancelNow, 1, "\(label): 戻った後も、cancelNow は1回のまま")
    }

    /// 変換が失敗し、入力を閉じた後で送り役を止めたままでも、認識の段がどう戻っても、結果は変換の失敗の文
    func testConversionFailureWinsWhileSenderIsHeldAfterClose() async throws {
        let cases: [(name: String, analyze: FakeAnalyze, read: FakeRead)] = [
            ("段が正常に戻る", FakeAnalyze(reading: .all), FakeRead()),
            ("段が取り消しの例外を投げる", FakeAnalyze(reading: .all, outcome: .cancellation), FakeRead()),
            ("段が別の文で投げる", FakeAnalyze(reading: .all, outcome: .speech("別の文")), FakeRead()),
            ("読み役が空の失敗を投げる", FakeAnalyze(reading: .all), FakeRead(outcome: .speech(""), waitForInputsClosed: true)),
        ]
        for c in cases {
            let gate = TestGate()
            defer { gate.open() }   // 門は、この1回の分の最後に必ず開く（途中で試験が落ちても、送り役は残らない）
            let fake = FakeSteps(analyze: c.analyze, read: c.read, convert: FakeConvert(fails: true))
            // 送り役は、閉じた後（inputs.close の後）に門で止まる。閉じたら、待っている読み役も合図で進める
            let run = TranscriptionRun(steps: fake, afterInputsClosed: { fake.inputsClosed.open(); await gate.wait() })
            run.begin()
            let started = await settle { fake.startedAnalyze == 1 && fake.startedRead == 1 }
            XCTAssertTrue(started, "\(c.name): 両方の段が、音を渡す前に作業を始めていない")
            run.append(frame())
            let waiting = Task<RunEnd, Error> { await run.result() }
            let end = try await valueWithin(waiting)   // 送り役は、閉じた所で門に止まっている
            XCTAssertEqual(end, .failed("変換の失敗"), "\(c.name): 理由が空の文に隠れた")
            gate.open()
            // 門を開けた後、段が設定した終わりまで進み、戻った事を状態で見る（待ち時間ではなく状態）
            let done = await settle { fake.analyzeFinished && fake.readFinished && fake.analyzeExited && fake.readExited }
            XCTAssertTrue(done, "\(c.name): 門を開けても、段が設定した終わりまで進まない")
        }
    }

    /// 結果が期限内に返るかを、子の門を閉じたまま見る（返らなければ nil）
    private func resultWhileHeld<S: RecognitionSteps>(_ run: TranscriptionRun<S>) async -> RunEnd? {
        let (box, _) = collect(run)
        _ = await settle { box.withLock { $0 } != nil }
        return box.withLock { $0 }
    }

    /// 段の失敗・取り消しは、子が戻る前（戻る直前の門で止まっている時）でも、その場で結果になる（V4 指摘1・8）
    func testConversionFailureSettlesWhileChildrenAreHeld() async {
        let fake = FakeSteps(analyze: FakeAnalyze(holdExit: true), read: FakeRead(holdExit: true), convert: FakeConvert(fails: true))
        let run = TranscriptionRun(steps: fake, afterInputsClosed: { fake.inputsClosed.open() })
        defer { fake.exitGate.open() }
        run.begin()
        let started = await settle { fake.counts.analyze == 1 && fake.counts.read == 1 }
        XCTAssertTrue(started, "両方の段が、作業を始めていない")
        run.append(frame())
        let end = await resultWhileHeld(run)
        XCTAssertEqual(end, .failed("変換の失敗"), "子が戻る前に、変換の失敗が結果にならなかった")
        fake.exitGate.open()
        let exited = await settle { fake.analyzeExited && fake.readExited }
        XCTAssertTrue(exited, "門を開けても、子が戻らない")
    }

    func testRecognitionFailureSettlesWhileChildrenAreHeld() async {
        // 認識の段が失敗する（戻る時に、その場で結果）。読み役は、戻る直前の門で止めておく（ほかの子が終わるのを待たないことを見る）
        let fake = FakeSteps(analyze: FakeAnalyze(outcome: .speech("認識の失敗")), read: FakeRead(holdExit: true))
        let run = TranscriptionRun(steps: fake, afterInputsClosed: { fake.inputsClosed.open() })
        defer { fake.exitGate.open() }
        run.begin()
        let started = await settle { fake.counts.analyze == 1 && fake.counts.read == 1 }
        XCTAssertTrue(started, "両方の段が、作業を始めていない")
        run.append(frame())
        run.endAudio()   // 入力を閉じて、認識の段を最後まで進ませる
        let end = await resultWhileHeld(run)
        XCTAssertEqual(end, .failed("認識の失敗"), "子が戻る前に、認識の失敗が結果にならなかった")
        fake.exitGate.open()
        let exited = await settle { fake.analyzeExited && fake.readExited }
        XCTAssertTrue(exited, "門を開けても、子が戻らない")
    }

    func testReadFailureSettlesWhileChildrenAreHeld() async {
        // 読み取りの段が、入力が閉じた後に失敗する（その場で結果）。解析の段は、戻る直前の門で止めておく
        let fake = FakeSteps(analyze: FakeAnalyze(holdExit: true), read: FakeRead(outcome: .speech("読み取りの失敗"), waitForInputsClosed: true))
        let run = TranscriptionRun(steps: fake, afterInputsClosed: { fake.inputsClosed.open() })
        defer { fake.exitGate.open() }
        run.begin()
        let started = await settle { fake.counts.analyze == 1 && fake.counts.read == 1 }
        XCTAssertTrue(started, "両方の段が、作業を始めていない")
        run.append(frame())
        run.endAudio()   // 入力が閉じた合図の後に、読み取りが失敗する
        let end = await resultWhileHeld(run)
        XCTAssertEqual(end, .failed("読み取りの失敗"), "子が戻る前に、読み取りの失敗が結果にならなかった")
        fake.exitGate.open()
        let exited = await settle { fake.analyzeExited && fake.readExited }
        XCTAssertTrue(exited, "門を開けても、子が戻らない")
    }

    func testCancelSettlesWhileChildrenAreHeld() async {
        let fake = FakeSteps(analyze: FakeAnalyze(holdExit: true), read: FakeRead(holdExit: true))
        let run = TranscriptionRun(steps: fake)
        defer { fake.exitGate.open() }
        run.begin()
        let started = await settle { fake.counts.analyze == 1 && fake.counts.read == 1 }
        XCTAssertTrue(started, "両方の段が、作業を始めていない")
        run.cancel()
        let end = await resultWhileHeld(run)
        XCTAssertEqual(end, .cancelled, "子が戻る前に、取り消しが結果にならなかった")
        fake.exitGate.open()
        let exited = await settle { fake.analyzeExited && fake.readExited }
        XCTAssertTrue(exited, "門を開けても、子が戻らない")
    }

    /// 認識の段が先に失敗すると、その失敗が結果。送り役が後で（入力を閉じた後に）終わっても、結果は変わらない（V4 指摘1）
    func testRecognitionFailureFirstWinsOverLaterSenderEnd() async {
        // 認識の段は、読まずに先に失敗する。送り役は後で入力を閉じ、終わり（flush）で別の失敗を投げる
        let fake = FakeSteps(analyze: FakeAnalyze(reading: .none, waitForSenderStart: true, outcome: .speech("先の失敗")), read: FakeRead(), convert: FakeConvert(flushFails: true))
        let run = TranscriptionRun(steps: fake, afterInputsClosed: { fake.inputsClosed.open() })
        run.begin()
        let (box, _) = collect(run)
        let decided = await settle { box.withLock { $0 } != nil }
        XCTAssertTrue(decided, "認識の失敗が、結果にならなかった")
        XCTAssertEqual(box.withLock { $0 }, .failed("先の失敗"))
        run.append(frame())
        run.endAudio()   // 送り役が、後で終わる（入力を閉じ、終わりの処理へ進む）
        let closed = await settle { fake.inputsClosed.isOpen }
        XCTAssertTrue(closed, "送り役が、入力を閉じていない")
        XCTAssertEqual(fake.flushes, 1, "送り役が、終わりの処理（flush）まで進んでいない")
        XCTAssertEqual(box.withLock { $0 }, .failed("先の失敗"), "後から失敗した送り役が、結果を変えた")
    }

    /// 取り消した後に、読み役の結果が1つ遅れて届いても（取り消しと競合した順）、途中の文字も結果も変わらない（V4 指摘5）
    func testLatePieceAfterCancelChangesNeitherPartialsNorResult() async {
        let fake = FakeSteps(analyze: FakeAnalyze(), read: FakeRead(pieces: [volatile("途中")], lateAfterCancel: [final("後", 0, 1)]))
        let run = TranscriptionRun(steps: fake)
        let seen = OSAllocatedUnfairLock<[String]>(initialState: [])
        let reader = Task { for await text in run.partials { seen.withLock { $0.append(text) } } }
        run.begin()
        run.endAudio()   // 入力を閉じる（認識の段は、入力を最後まで読んで戻る）
        let (box, _) = collect(run)
        let shown = await settle { seen.withLock { $0 } == ["途中"] }
        XCTAssertTrue(shown, "取り消す前の途中の文字が、流れなかった")
        run.cancel()
        let decided = await settle { box.withLock { $0 } != nil }
        XCTAssertTrue(decided)
        let late = await settle { fake.readFinished }
        XCTAssertTrue(late, "遅れた結果が、まだ渡されていない（試験の前提が崩れた）")
        XCTAssertEqual(box.withLock { $0 }, .cancelled, "遅れた結果で、取り消しの結果が変わった")
        _ = await reader.value
        XCTAssertEqual(seen.withLock { $0 }, ["途中"], "取り消した後に届いた結果が、途中の文字に出た")
    }

    /// 変換・認識・読み取りの失敗と、外からの取り消し、のどれでも、結果は返り、認識器は1回だけ止まる（子は、待ったまま）
    func testFailureStopsTheRecognizerWithoutWaitingForChildren() async {
        // 変換が失敗する（子は、送り役の後も、両方が門で待つ）
        do {
            let fake = FakeSteps(analyze: FakeAnalyze(reading: .none, gated: true), read: FakeRead(gated: true),
                                 convert: FakeConvert(fails: true))
            let run = TranscriptionRun(steps: fake)
            run.begin()
            let entered = await settle { fake.counts.analyze == 1 && fake.counts.read == 1 }
            XCTAssertTrue(entered, "両方の子が門の前まで来た")
            run.append(frame())   // 子が待ってから音を渡し、変換を失敗させる
            let awaited8 = await run.result()
            XCTAssertEqual(awaited8, .failed("変換の失敗"))
            await expectStoppedOnce(fake, waitingChildren: 2, "変換の失敗")
        }
        // 認識が失敗する（読み役だけが門で待つ）
        do {
            let fake = FakeSteps(analyze: FakeAnalyze(reading: .none, waitForReadStart: true, outcome: .speech("認識の失敗")), read: FakeRead(gated: true))
            let run = TranscriptionRun(steps: fake)
            run.begin()
            let awaited9 = await run.result()
            XCTAssertEqual(awaited9, .failed("認識の失敗"))
            await expectStoppedOnce(fake, waitingChildren: 1, "認識の失敗")
        }
        // 読み取りが失敗する（進め役だけが門で待つ）
        do {
            let fake = FakeSteps(analyze: FakeAnalyze(reading: .none, gated: true), read: FakeRead(waitForAnalyzeStart: true, outcome: .speech("読み取りの失敗")))
            let run = TranscriptionRun(steps: fake)
            run.begin()
            let awaited10 = await run.result()
            XCTAssertEqual(awaited10, .failed("読み取りの失敗"))
            await expectStoppedOnce(fake, waitingChildren: 1, "読み取りの失敗")
        }
        // 外から取り消す（両方が門で待つ）
        do {
            let fake = FakeSteps(analyze: FakeAnalyze(reading: .none, gated: true), read: FakeRead(gated: true))
            let run = TranscriptionRun(steps: fake)
            run.begin()
            let entered = await settle { fake.counts.analyze == 1 && fake.counts.read == 1 }
            XCTAssertTrue(entered, "両方の子が門の前まで来てから、取り消す")
            run.cancel()
            let awaited11 = await run.result()
            XCTAssertEqual(awaited11, .cancelled)
            await expectStoppedOnce(fake, waitingChildren: 2, "取り消し")
        }
    }

    /// 認識の段が、取り消しでなく CancellationError を投げたら、取り消しではなく失敗（空の文）
    func testForeignCancellationErrorIsFailedNotCancelled() async {
        let fake = FakeSteps(analyze: FakeAnalyze(outcome: .cancellation))
        let run = TranscriptionRun(steps: fake)
        run.begin()
        run.endAudio()
        let end = await run.result()
        XCTAssertEqual(end, .failed(""))
    }

    /// begin の前に取り消しても、認識器は止まる（1回）。結果は取り消し
    func testCancelBeforeBeginStopsTheRecognizer() async {
        let fake = FakeSteps()
        let run = TranscriptionRun(steps: fake)
        run.cancel()
        let awaited12 = await run.result()
        XCTAssertEqual(awaited12, .cancelled)
        let awaited13 = await settle { fake.counts.cancelNow == 1 }
        XCTAssertTrue(awaited13)
    }

    /// 段の前（run の最初）で待たせ、その間に取り消す。開けた後も、段は1つも呼ばれない
    func testCancelRightAfterBeginNeverRunsTheSteps() async {
        let fake = FakeSteps()
        let gate = TestGate()
        let run = TranscriptionRun(steps: fake, beforeSteps: { await gate.wait() })
        run.begin()
        let awaited14 = await settle { gate.arrivals == 1 }
        XCTAssertTrue(awaited14, "run は、段の前で待っている")
        run.cancel()
        let awaited15 = await run.result()
        XCTAssertEqual(awaited15, .cancelled)
        let awaited16 = await settle { fake.counts.cancelNow == 1 }
        XCTAssertTrue(awaited16)
        gate.open()
        await letOthersRun()
        XCTAssertEqual(fake.counts, FakeSteps.Counts(converter: 0, analyze: 0, read: 0, cancelNow: 1))
    }

    /// 取り消した後の begin は、何もしない（段も、認識器を止める依頼も、2回目は出ない）
    func testBeginAfterEndedDoesNothing() async {
        let fake = FakeSteps()
        let run = TranscriptionRun(steps: fake)
        run.cancel()
        run.begin()
        run.begin()
        let awaited17 = await run.result()
        XCTAssertEqual(awaited17, .cancelled)
        let awaited18 = await settle { fake.counts.cancelNow == 1 }
        XCTAssertTrue(awaited18)
        await letOthersRun()
        XCTAssertEqual(fake.counts, FakeSteps.Counts(converter: 0, analyze: 0, read: 0, cancelNow: 1))
    }

    /// begin を2回呼んでも、段は1回分だけ（結果が返った時点で、3つの子は終わっている）
    func testBeginTwiceRunsStepsOnce() async {
        let fake = FakeSteps(read: FakeRead(pieces: [final("確定", 0, 1)]))
        let run = TranscriptionRun(steps: fake)
        run.begin()
        run.begin()
        run.endAudio()
        let end = await run.result()
        XCTAssertEqual(end, .finished("確定"))
        XCTAssertEqual(fake.counts, FakeSteps.Counts(converter: 1, analyze: 1, read: 1, cancelNow: 0))
    }

    /// 進め役が、読み役が始まった後に投げると、待っている読み役は取り消されて戻る（読み役が始まる前に投げると、何もせず戻るので、この試験は使わない）
    func testChildFailingImmediatelyIsStillCancelled() async {
        let fake = FakeSteps(analyze: FakeAnalyze(reading: .none, waitForReadStart: true, outcome: .speech("認識の失敗")),
                             read: FakeRead(gated: true))
        let run = TranscriptionRun(steps: fake)
        run.begin()
        let awaited19 = await run.result()
        XCTAssertEqual(awaited19, .failed("認識の失敗"))
        let awaited20 = await settle { fake.sawCancelled.count == 1 }
        XCTAssertTrue(awaited20, "待っていた読み役が、cancelNow で戻る")
        XCTAssertEqual(fake.sawCancelled, [true], "待っていた読み役は、取り消されている")
    }

    /// OS のエラーの文は、そのまま結果に残る（進め役・読み役の両方）
    func testOSErrorTextSurvives() async {
        do {
            let fake = FakeSteps(analyze: FakeAnalyze(reading: .none, outcome: .ns("認識エラー")))
            let run = TranscriptionRun(steps: fake)
            run.begin()
            run.endAudio()
            let end = await run.result()
            XCTAssertEqual(end, .failed("認識エラー"), "進め役")
        }
        do {
            let fake = FakeSteps(read: FakeRead(outcome: .ns("認識エラー")))
            let run = TranscriptionRun(steps: fake)
            run.begin()
            run.endAudio()
            let end = await run.result()
            XCTAssertEqual(end, .failed("認識エラー"), "読み役")
        }
    }

    /// 終わりは1回だけ。取り消しより先に成功が決まり、そのあとの取り消しは何もしない（認識器も止めない）
    func testFirstSettledEndWins() async {
        // 読み役を門で止め、その間に取り消す → 取り消しが勝つ
        do {
            let fake = FakeSteps(read: FakeRead(pieces: [final("確定", 0, 1)], gated: true))
            let run = TranscriptionRun(steps: fake)
            run.begin()
            run.endAudio()
            let awaited21 = await settle { fake.analyzeFinished && fake.counts.read == 1 }
            XCTAssertTrue(awaited21)
            run.cancel()
            let awaited22 = await run.result()
            XCTAssertEqual(awaited22, .cancelled)
        }
        // 3つとも終わった後の取り消しは、成功の結果を変えず、認識器も止めない
        do {
            let fake = FakeSteps(read: FakeRead(pieces: [final("確定", 0, 1)]))
            let run = TranscriptionRun(steps: fake)
            run.begin()
            run.endAudio()
            let awaited23 = await run.result()
            XCTAssertEqual(awaited23, .finished("確定"))
            run.cancel()
            await letOthersRun()
            XCTAssertEqual(fake.counts.cancelNow, 0, "成功の後の取り消しは、認識器を止めない")
        }
    }

    // MARK: 区間の並び・入力の数・途中の文字

    /// 確定の順が戻ったら（1〜2秒の後に 0〜1秒）、失敗になる
    func testContradictingFinalizedSegmentsFail() async {
        let fake = FakeSteps(read: FakeRead(pieces: [final("二", 1, 2), final("一", 0, 1)]))
        let run = TranscriptionRun(steps: fake)
        run.begin()
        run.endAudio()
        let end = await run.result()
        XCTAssertEqual(end, .failed(""))
    }

    /// 変換・終わりの配列の入力は、全部が認識の段に届く（順も保つ）
    func testEveryConvertedAndFlushedInputIsDelivered() async {
        let fake = FakeSteps(read: FakeRead(pieces: [final("確定", 0, 1)]),
                             convert: FakeConvert(perFrame: [1, 2], flush: [3]))
        let run = TranscriptionRun(steps: fake)
        run.append(frame())
        run.append(frame())
        run.begin()
        run.endAudio()
        let end = await run.result()
        XCTAssertEqual(end, .finished("確定"))
        XCTAssertEqual(fake.received, [1, 2, 1, 2, 3])
    }

    /// 音が欠けたら（上限を超えて落とした）、その録音は失敗
    func testLostFrameFailsTheRun() async {
        let fake = FakeSteps(analyze: FakeAnalyze(reading: .none, gated: true))
        let run = TranscriptionRun(steps: fake)
        for _ in 0..<26 { run.append(frame()) }   // 上限（25）を1つ超える
        run.begin()
        run.endAudio()
        let end = await run.result()
        XCTAssertEqual(end, .failed(TranscriptionRun<FakeSteps>.lostText))
    }

    /// 変換の出力が入力の上限（200）を超えたら、その録音は失敗
    func testInputOverflowFailsTheRun() async {
        let fake = FakeSteps(analyze: FakeAnalyze(reading: .none, gated: true),
                             convert: FakeConvert(perFrame: Array(repeating: 1, count: 201)))
        let run = TranscriptionRun(steps: fake)
        run.append(frame())
        run.begin()
        run.endAudio()
        let end = await run.result()
        XCTAssertEqual(end, .failed(TranscriptionRun<FakeSteps>.lostText))
    }

    /// 途中の文字は、最後に届いた1つだけが残る（古い物は捨てる）
    func testPartialsKeepOnlyTheLatest() async {
        let fake = FakeSteps(read: FakeRead(pieces: [volatile("一"), volatile("二"), volatile("三")]))
        let run = TranscriptionRun(steps: fake)
        run.begin()
        run.endAudio()
        let awaited24 = await run.result()
        XCTAssertEqual(awaited24, .finished(""))
        var got: [String] = []
        for await text in run.partials { got.append(text) }
        XCTAssertEqual(got, ["三"])
    }

    /// 録音の場とは別のスレッドから音を積んでも、落ちず、積めた分だけを数える
    func testAppendFromAnotherThreadDoesNotCrashAndIsCounted() async {
        let fake = FakeSteps()
        let run = TranscriptionRun(steps: fake)
        DispatchQueue.concurrentPerform(iterations: 4) { _ in
            for _ in 0..<10 { run.append(frame()) }
        }
        XCTAssertEqual(run.acceptedFrames, 25, "上限までが数えられる")
        run.cancel()
    }

    // MARK: 入力を読み終えたかの確かめ

    /// 進め役が、最初の入力だけ読んで、ふつうに返ったら、失敗（読み残しを成功にしない）
    func testAnalyzeReturningBeforeInputEndsIsFailed() async {
        let fake = FakeSteps(analyze: FakeAnalyze(reading: .firstOnly), read: FakeRead(pieces: [final("確定", 0, 1)]))
        let run = TranscriptionRun(steps: fake)
        run.append(frame())
        run.begin()
        let awaited25 = await settle { fake.analyzeFinished }
        XCTAssertTrue(awaited25, "進め役が、最初の入力を読んで返る")
        run.append(frame())
        run.endAudio()
        let end = await run.result()
        XCTAssertEqual(end, .failed(""), "入力を閉じる前に返ったので、成功にしない")
    }

    /// 読み手の Task だけが取り消され、analyze が何事もなく返った時は、終わりまで読んだとは数えず、失敗（送り役は、ふつうに終わって入力を閉じている）
    func testReaderCancelledAfterSenderFinishedIsNotReadToEnd() async {
        let fake = FakeSteps(analyze: FakeAnalyze(reading: .childCancelled), read: FakeRead(pieces: [final("確定", 0, 1)]))
        // 入力を閉じた直後（finish の後）に、門を開ける。読み手の取り消しは、その後に行う
        let run = TranscriptionRun(steps: fake, afterInputsClosed: { fake.inputsClosed.open() })
        run.append(frame())
        run.begin()
        run.endAudio()
        fake.open()
        let end = await run.result()
        XCTAssertEqual(end, .failed(""), "読み手が取り消されて戻った。終わりまで読んだ、とは数えない")
        XCTAssertEqual(fake.closedBeforeCancel, true, "入力が閉じる前に、読み手を取り消した")
        XCTAssertTrue(fake.childEnded, "取り消された読み手が、入力の終わりまで読み切っていない（試験の前提が崩れた）")
        XCTAssertEqual(fake.childReadToEnd, false, "読み切っていないのに、readToEnd が立った")
        XCTAssertEqual(fake.received, [1], "取り消された読み手が受け取った入力を、記録していない（実際に届いた値を見る）")
    }

    /// 契約: 認識器の入口に入った後で取り消しが来ても、作業は始めず、子の Task は残らない（OS の段の、待ちの途中の取り消し）
    func testCancelBetweenEntryAndWorkNeverStartsSteps() async {
        let fake = FakeSteps(analyze: FakeAnalyze(reading: .all, hopBeforeWork: true),
                             read: FakeRead(pieces: [final("確定", 0, 1)], hopBeforeWork: true))
        let run = TranscriptionRun(steps: fake)
        run.append(frame())
        run.begin()
        let entered = await settle { fake.counts.analyze == 1 && fake.counts.read == 1 }
        XCTAssertTrue(entered, "両方の子が、入口に入っていない")
        run.cancel()
        let end = await run.result()
        XCTAssertEqual(end, .cancelled)
        let exited = await settle { fake.analyzeExited && fake.readExited }
        XCTAssertTrue(exited, "取り消された子の Task が、戻らずに残っている")
        XCTAssertEqual(fake.startedAnalyze, 0, "取り消しの後に、解析の作業を始めた")
        XCTAssertEqual(fake.startedRead, 0, "取り消しの後に、読み取りの作業を始めた")
    }

    /// 契約（直接）: cancelNow の後に呼ばれた analyze・readResults は、始めずに投げる
    func testCallsAfterCancelNowNeverStart() async {
        let fake = FakeSteps()
        await fake.cancelNow()
        let inputs = TrackedInputs(base: AsyncStream<Int> { $0.finish() }, senderFinished: OSAllocatedUnfairLock(initialState: true), isClosed: { true })
        do {
            try await fake.analyze(inputs)
            XCTFail("取り消しの後の analyze が、戻った")
        } catch {}
        do {
            try await fake.readResults { _ in }
            XCTFail("取り消しの後の readResults が、戻った")
        } catch {}
        XCTAssertEqual(fake.startedAnalyze, 0)
        XCTAssertEqual(fake.startedRead, 0)
    }

    /// 入力を閉じた後も、進め役が残りを読まずに返ったら、失敗。対照: 終わりまで読んで返ると成功
    func testAnalyzeLeavingUnreadInputsIsFailed() async {
        do {
            let fake = FakeSteps(analyze: FakeAnalyze(reading: .none, gated: true), read: FakeRead(pieces: [final("確定", 0, 1)]))
            let run = TranscriptionRun(steps: fake)
            run.append(frame())
            run.append(frame())
            run.begin()
            run.endAudio()
            let awaited26 = await settle { fake.counts.analyze == 1 }
            XCTAssertTrue(awaited26)
            fake.open()
            let end = await run.result()
            XCTAssertEqual(end, .failed(""), "残りを読まずに返った")
        }
        do {
            let fake = FakeSteps(analyze: FakeAnalyze(reading: .all), read: FakeRead(pieces: [final("確定", 0, 1)]))
            let run = TranscriptionRun(steps: fake)
            run.append(frame())
            run.append(frame())
            run.begin()
            run.endAudio()
            let end = await run.result()
            XCTAssertEqual(end, .finished("確定"), "対照: 終わりまで読んで返ると成功")
        }
    }
}
