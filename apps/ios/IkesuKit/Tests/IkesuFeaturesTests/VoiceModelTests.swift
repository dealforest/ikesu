import XCTest
import IkesuProtocol
import IkesuCore
import IkesuLink
@testable import IkesuFeatures

// 音声入力（設計 7.3 と、7.6 の片付けの表・組み合わせの表の録音の行）の試験。
// 偽の音声認識（VoiceSpeech）は、許可と文字起こしを試験が止めたり返したり投げたりできる。
// 道具は、この試験ファイルの中の private（Fakes.swift・AppModelTests.swift の startedApp 系・waitFor・settle・jmsg は共用）。

/// 偽の音声認識。requestAccess と stop は、試験が答えるまで止められる（止めた順に、答えを選べる）。start・stop が投げる物と、stop が返す文字を選べる。呼ばれた回数を数える
@MainActor private final class VoiceSpeech: SpeechRecognizing {
    var isAvailable = true
    var holdAccess = false
    var accessAnswer = true
    var holdStop = false
    var stopText = ""
    var stopFailure: SpeechFailure?
    var startFailure: SpeechFailure?
    /// stop が呼ばれた時、結果を返す前に1回呼ぶ（期限を張った直後に、時計を進めるため）
    var onStop: (() -> Void)?
    private(set) var accessCalls = 0
    private(set) var startCalls = 0
    private(set) var stopCalls = 0
    private(set) var cancelCalls = 0
    private var accessWaiters: [CheckedContinuation<Bool, Never>] = []
    private var stopWaiters: [CheckedContinuation<String, any Error>] = []

    var pendingAccess: Int { accessWaiters.count }
    var pendingStop: Int { stopWaiters.count }

    func requestAccess() async -> Bool {
        accessCalls += 1
        guard holdAccess else { return accessAnswer }
        let granted = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in accessWaiters.append(c) }
        cancelledAtAnswer.append(Task.isCancelled)
        return granted
    }
    /// 止めていた requestAccess に答えた時、その準備の Task が取り消されていたか（答えた順）
    private(set) var cancelledAtAnswer: [Bool] = []
    /// 止めている requestAccess の、呼ばれた順で index 番目に答える
    func answerAccess(_ granted: Bool, at index: Int = 0) {
        accessWaiters.remove(at: index).resume(returning: granted)
    }
    func start() throws {
        startCalls += 1
        if let startFailure { throw startFailure }
    }
    func stop() async throws -> String {
        stopCalls += 1
        onStop?()
        guard holdStop else {
            if let stopFailure { throw stopFailure }
            return stopText
        }
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<String, any Error>) in stopWaiters.append(c) }
    }
    /// 止めている stop のうち最も古いものに、文字を返す
    func releaseStop(_ text: String) { stopWaiters.removeFirst().resume(returning: text) }
    /// 止めている stop のうち最も古いものに、投げる
    func releaseStop(throwing failure: SpeechFailure) { stopWaiters.removeFirst().resume(throwing: failure) }
    func cancel() { cancelCalls += 1 }
    /// 止めている物を全部、既定の答えで返す（試験の後片付け）
    func drain() {
        while !accessWaiters.isEmpty { accessWaiters.removeFirst().resume(returning: false) }
        while !stopWaiters.isEmpty { stopWaiters.removeFirst().resume(returning: "") }
    }
}

/// 送り先への入力欄へ戻された文字を、戻された順に残す
@MainActor private final class VoiceRestores {
    var texts: [String] = []
    func closure() -> (String) -> Void { { [self] text in texts.append(text) } }
}

/// 偽の音声を入れた AppModel（鍵あり・起動済み・PC は無い）
@MainActor private func voiceApp() -> (AppModel, World, VoiceSpeech) {
    let w = World()
    var deps = w.deps()
    let speech = VoiceSpeech()
    deps.speech = speech
    let app = AppModel(deps)
    try? w.key.reset()
    w.key.signing.setOutcome(.signed(Data([1])))
    app.start()
    return (app, w, speech)
}

/// 判断待ち d1・d2 を入れた一覧（コメントの試験が使う。どちらも文字を書ける）
private func voiceSnapshot() -> JSONValue {
    jmsg("snapshot", ["decisions": .array(["d1", "d2"].map { .object(["id": .string($0), "title": .string("題"), "notify": .bool(true), "allow_text": .bool(true)]) })])
}

/// PC の1台に、判断待ち x を1つ入れる（ほかの PC の判断待ちの録音を始める試験が使う）
@MainActor private func voiceAddDecision(_ app: AppModel, _ link: FakeLink, id: String) async throws {
    let remote = String(id.drop(while: { $0 != "~" }).dropFirst())
    link.emit(.message(jmsg("snapshot", ["decisions": .array([.object(["id": .string(remote), "title": .string("題"), "notify": .bool(true), "allow_text": .bool(true)])])])))
    try await waitFor { app.store.items.contains { $0.id == id } }
}

/// その判断待ちの詳細を開く（コメントの録音は、今開いている詳細からだけ始められる）。パネルは app が持つ
@MainActor private func detailOf(_ app: AppModel, _ id: String) throws -> DecisionDetailModel {
    let panel = DecisionsPanelModel(app: app)
    panel.open(id: id)
    return try XCTUnwrap(panel.detail)
}

/// 判断待ち d1・d2 を持ち、操作できる PC が A だけある AppModel（コメントの録音を始められる、いちばん小さい形）
@MainActor private func voiceCommentApp() async throws -> (AppModel, World, VoiceSpeech) {
    let (app, w, sp) = voiceApp()
    let a = try await addOperable(app, w, machineOf("A"))
    a.emit(.message(voiceSnapshot()))
    try await waitFor { app.store.items.count == 2 }
    return (app, w, sp)
}

private func voiceSent(_ link: FakeLink, _ type: String) -> [JSONValue] {
    link.sent.filter { $0["type"]?.stringValue == type }
}

/// その PC の画面へ送った文字（送った順。送れなかった試みも、FakeLink は記録する）
private func voiceTyped(_ link: FakeLink) -> [String] {
    voiceSent(link, "screen_input").map { String(decoding: Data(base64Encoded: $0["data"]?.stringValue ?? "") ?? Data(), as: UTF8.self) }
}

private func voiceSignal(_ json: String) -> Data {
    Data([0x1B]) + Data("]7767;ikesu-ui;".utf8) + Data(Data(json.utf8).base64EncodedString().utf8) + Data([0x07])
}

/// 画面に一覧（メニュー）を出す合図。入力は、この一覧が出ている間は受けない
private func voiceMenu() -> JSONValue {
    let obj: [String: Any] = ["kind": "menu", "title": "pick", "sel": 0, "filterable": false,
                              "items": [["label": "a", "detail": "", "separator": false, "disabled": false, "status": ""] as [String: Any]]]
    let json = String(decoding: (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
    return jmsg("screen_data", ["screen": .int(5), "data": .string(voiceSignal(json).base64EncodedString())])
}

/// 切れた接続を、つなぎ直す（retry の時計を進めて、新しい接続を1本待つ）。握手まで進める
@MainActor private func voiceReconnect(_ app: AppModel, _ w: World, _ id: String) async throws -> FakeLink {
    let before = w.links.made.count
    for _ in 0..<50 {
        if w.links.made.count > before { break }
        w.clock.advance(by: .seconds(3600))
        await w.clock.settle()
    }
    try await waitFor { w.links.made.count > before }
    let link = w.links.made[before]
    link.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
    try await waitFor { app.connections.sources[id]?.auth == .headingsOnly || app.connections.sources[id]?.auth == .awaitingOperateOK }
    return link
}

/// 認証を通して、操作できる状態まで進める（止めていない署名）
@MainActor private func voiceOperateOK(_ app: AppModel, _ w: World, _ link: FakeLink, _ id: String) async throws {
    try await waitFor { voiceSent(link, "operate").count >= 1 }
    link.emit(.message(jmsg("operate_ok")))
    try await waitFor { app.connections.sources[id]?.auth == .operable }
}

/// 試験1つぶんの組。A は操作できて（画面 5 を開いて、または開いていない）、B も操作できる。今見ているのは A。
@MainActor private struct VoiceRig {
    let app: AppModel
    let w: World
    let sp: VoiceSpeech
    let a: FakeLink
    let b: FakeLink
    let restores: VoiceRestores
    let voice: VoiceModel
    let terminal: FakeTerminal?   // 弱く持たれる端末を、試験の中で生かしておく
}

@MainActor private func voiceRig(screen: Bool, decisions: Bool = false, opened: Bool = true) async throws -> VoiceRig {
    let (app, w, sp) = voiceApp()
    var terminal: FakeTerminal?
    if screen {
        let t = FakeTerminal(w.rec)
        app.attachTerminal(t)
        t.onSize?(80, 24)
        terminal = t
    }
    let a = try await addOperable(app, w, machineOf("A"))
    if decisions {
        a.emit(.message(voiceSnapshot()))
        try await waitFor { app.store.items.count == 2 }
    }
    if screen && opened {
        try await waitFor { voiceSent(a, "screen_open").count >= 1 }
        a.emit(.message(jmsg("screen_opened", ["screen": .int(5)])))
        try await waitFor { app.screen.screenId == 5 }
    }
    let b = try await addOperable(app, w, machineOf("B"))
    return VoiceRig(app: app, w: w, sp: sp, a: a, b: b, restores: VoiceRestores(), voice: VoiceModel(app: app), terminal: terminal)
}

/// 送れなかった時の文（設計 6.7 の表の、今の文。試験は文を書き写して比べる）
private let voiceNoneText = "送信できませんでした。もう一度送ってください"
private let voiceDisconnectedText = "回線が切れています。再接続後に送り直してください"
private let voiceLockedText = "閲覧のみです。顔・指紋で操作再開してから送ってください"
private let voiceScreenNotOpenText = "PC の画面が開いていないので、送れませんでした"
private let voiceAbandonedText = "アプリから離れたので、録音を止めました"
private let voiceMovedText = "画面を移ったので、録音を止めました"
private let voiceFailedText = "文字起こしに失敗しました"

final class VoiceModelTests: XCTestCase {
    // MARK: 始め方・番号・準備中

    @MainActor func testStartsIdleWithNoOwnerAndNoMessage() async throws {
        let (app, _, _) = voiceApp()
        let v = VoiceModel(app: app)
        XCTAssertEqual(v.state, .idle)
        XCTAssertNil(v.owner)
        XCTAssertNil(v.message)
    }

    /// 使えない端末では、許可も録音も始めず、文を出す（画面を出す側の 🎤 で、どちらの持ち主でも同じ）
    @MainActor func testUnavailableSpeechShowsMessageWithoutAskingOrStarting() async throws {
        let (app, _, sp) = try await voiceCommentApp()
        sp.isAvailable = false
        let v = VoiceModel(app: app)
        await v.startForScreen(restoreToInputLine: { _ in })?.value
        XCTAssertEqual(v.message, "この端末では端末内の文字起こしが使えません")
        try await v.startForComment(detailOf(app, "A~d1"))?.value
        XCTAssertEqual(v.message, "この端末では端末内の文字起こしが使えません")
        XCTAssertEqual(v.state, .idle)
        XCTAssertNil(v.owner)
        XCTAssertEqual(sp.accessCalls, 0)
        XCTAssertEqual(sp.startCalls, 0)
    }

    /// 🎤 の押せる条件の表（buttonEnabled の1か所）。idle は canStart、自分の録音中は止められる（canStart を見ない）、ほかは押せない
    @MainActor func testButtonEnabledFollowsStateAndOwner() async throws {
        let (app, _, sp) = try await voiceCommentApp()
        let v = VoiceModel(app: app)
        let mine = VoiceModel.Owner.comment(decisionId: "A~d1")
        let other = VoiceModel.Owner.comment(decisionId: "A~d2")
        let screen = VoiceModel.Owner.screen(source: "A")
        XCTAssertTrue(v.buttonEnabled(for: mine, canStart: true))
        XCTAssertFalse(v.buttonEnabled(for: mine, canStart: false))
        XCTAssertTrue(v.buttonEnabled(for: screen, canStart: true))
        XCTAssertFalse(v.buttonEnabled(for: screen, canStart: false))

        sp.holdAccess = true
        let pressed1 = try detailOf(app, "A~d1")
        let starting = Task { await v.startForComment(pressed1)?.value }
        try await waitFor { sp.pendingAccess == 1 }
        XCTAssertEqual(v.state, .preparing)
        XCTAssertFalse(v.buttonEnabled(for: mine, canStart: true), "準備中は、どの持ち主の 🎤 も押せない")
        XCTAssertFalse(v.buttonEnabled(for: mine, canStart: false))
        XCTAssertFalse(v.buttonEnabled(for: screen, canStart: true))
        sp.answerAccess(true)
        await starting.value
        XCTAssertEqual(v.state, .recording)

        XCTAssertTrue(v.buttonEnabled(for: mine, canStart: false), "自分の録音中は、通信が切れて閲覧のみでも止められる")
        XCTAssertTrue(v.buttonEnabled(for: mine, canStart: true))
        XCTAssertFalse(v.buttonEnabled(for: other, canStart: true), "ほかの判断待ちの録音中は押せない")
        XCTAssertFalse(v.buttonEnabled(for: screen, canStart: true), "ほかの持ち主の録音中は押せない")

        sp.holdStop = true
        let stopping = Task { await v.stop() }
        try await waitFor { sp.pendingStop == 1 }
        XCTAssertEqual(v.state, .transcribing)
        XCTAssertFalse(v.buttonEnabled(for: mine, canStart: true), "文字にしている間は、どの 🎤 も押せない")
        XCTAssertFalse(v.buttonEnabled(for: mine, canStart: false))
        sp.releaseStop("")
        await stopping.value
        sp.drain()
    }

    /// 準備の間にもう一度押しても、許可の問い合わせは1回のまま。許可が返ると録音が始まり、録音装置は1回だけ動く
    @MainActor func testSecondPressWhilePreparingAsksOnceAndStartsOnce() async throws {
        let (app, _, sp) = try await voiceCommentApp()
        let v = VoiceModel(app: app)
        sp.holdAccess = true
        let pressed2 = try detailOf(app, "A~d1")
        let first = Task { await v.startForComment(pressed2)?.value }
        try await waitFor { sp.pendingAccess == 1 }
        let pressed3 = try detailOf(app, "A~d1")
        let second = Task { await v.startForComment(pressed3)?.value }
        await second.value
        XCTAssertEqual(sp.accessCalls, 1)
        XCTAssertEqual(v.state, .preparing)
        sp.answerAccess(true)
        await first.value
        XCTAssertEqual(v.state, .recording)
        XCTAssertEqual(sp.startCalls, 1)
    }

    /// 録音中・文字にしている間の 🎤 は、何も変えない（許可も、録音も、持ち主も）
    @MainActor func testStartWhileRecordingOrTranscribingChangesNothing() async throws {
        let (app, _, sp) = try await voiceCommentApp()
        let v = VoiceModel(app: app)
        try await v.startForComment(detailOf(app, "A~d1"))?.value
        await v.startForScreen(restoreToInputLine: { _ in })?.value
        try await v.startForComment(detailOf(app, "A~d2"))?.value
        XCTAssertEqual(v.state, .recording)
        XCTAssertEqual(v.owner, .comment(decisionId: "A~d1"))
        XCTAssertEqual(sp.accessCalls, 1)
        XCTAssertEqual(sp.startCalls, 1)

        sp.holdStop = true
        let stopping = Task { await v.stop() }
        try await waitFor { sp.pendingStop == 1 }
        try await v.startForComment(detailOf(app, "A~d2"))?.value
        XCTAssertEqual(v.state, .transcribing)
        XCTAssertEqual(v.owner, .comment(decisionId: "A~d1"))
        XCTAssertEqual(sp.accessCalls, 1)
        sp.releaseStop("")
        await stopping.value
    }

    /// 押した時に、その場で持ち主が決まる。録音の準備が動き出す前に鍵がかかっても・詳細を離れても、片付けが止める（許可も聞かず、後から始まらない）
    @MainActor func testPressClaimsOwnerImmediatelySoEarlySweepStopsIt() async throws {
        for event in ["lock", "leave", "cancel"] {
            let (app, _, sp) = try await voiceCommentApp()
            let v = VoiceModel(app: app)
            let starting = try v.startForComment(detailOf(app, "A~d1"))
            XCTAssertEqual(v.state, .preparing, "\(event): 待たずに、準備中になっている")
            XCTAssertEqual(v.owner, .comment(decisionId: "A~d1"))
            switch event {
            case "lock": app.connections.lock(source: "A", reason: .operateRequired)
            case "leave": app.detailLeft(decisionId: "A~d1")
            default: v.cancel()
            }
            XCTAssertEqual(v.state, .idle, event)
            await starting?.value
            XCTAssertEqual(v.state, .idle, event)
            XCTAssertEqual(sp.accessCalls, 0, "\(event): 許可も聞かない")
            XCTAssertEqual(sp.startCalls, 0, event)
        }
    }

    /// 準備中・録音中に、開いている詳細がコメントを書けない物になったら、止めて捨てて知らせる（🎤 が消えて、止める所が無くなるため）。ほかの判断待ちの変化・書けるままの更新では、続ける
    @MainActor func testRecordingStopsWhenTheOpenCommentCloses() async throws {
        func item(_ id: String, _ extra: [String: JSONValue]) -> JSONValue {
            .object(["id": .string(id), "title": .string("題"), "notify": .bool(true), "allow_text": .bool(true)].merging(extra) { $1 })
        }
        let closed: [String: [String: JSONValue]] = ["allow_text が false": ["allow_text": .bool(false)], "見出しだけ": ["locked": .bool(true)]]
        for (name, extra) in closed {
            for phase in ["準備中", "録音中"] {
                let label = "\(name)・\(phase)"
                let (app, w, sp) = try await voiceCommentApp()
                let link = w.links.made[0]
                let v = VoiceModel(app: app)
                sp.holdAccess = phase == "準備中"
                let starting = try v.startForComment(detailOf(app, "A~d1"))
                if phase == "準備中" { try await waitFor { sp.pendingAccess == 1 } } else { await starting?.value }
                XCTAssertEqual(v.state, phase == "準備中" ? .preparing : .recording, label)

                link.emit(.message(jmsg("snapshot", ["decisions": .array([item("d1", ["title": .string("新しい題")]), item("d2", extra)])])))
                try await waitFor { app.store.items.first?.raw["title"] == .string("新しい題") }
                await settle()
                XCTAssertNotEqual(v.state, .idle, "\(label): 書けるままの更新と、ほかの判断待ちの変化では続ける")

                link.emit(.message(jmsg("snapshot", ["decisions": .array([item("d1", extra), item("d2", [:])])])))
                try await waitFor { v.state == .idle }
                XCTAssertNil(v.owner, label)
                XCTAssertEqual(app.ui.toast, "コメントを書けなくなったので、録音を止めました", label)
                XCTAssertEqual(sp.cancelCalls, phase == "準備中" ? 0 : 1, label)
                sp.drain()
                await starting?.value
                XCTAssertEqual(sp.startCalls, phase == "準備中" ? 0 : 1, "\(label): 後から始まらない")
            }
        }
    }

    /// 文字にしている間に、コメントを書けない物になったら、結果を黙って捨てる
    @MainActor func testTranscriptIsDroppedWhenTheCommentClosed() async throws {
        let (app, w, sp) = try await voiceCommentApp()
        let v = VoiceModel(app: app)
        try await v.startForComment(detailOf(app, "A~d1"))?.value
        sp.holdStop = true
        let stopping = Task { await v.stop() }
        try await waitFor { sp.pendingStop == 1 }
        w.links.made[0].emit(.message(jmsg("snapshot", ["decisions": .array([.object(["id": .string("d1"), "title": .string("題"), "notify": .bool(true), "allow_text": .bool(false)])])])))
        try await waitFor { app.store.items.first?.raw["allow_text"] == .bool(false) }
        await settle()
        XCTAssertEqual(v.state, .transcribing, "文字にしている間は止めない")
        sp.releaseStop("話した文")
        await stopping.value
        XCTAssertEqual(v.state, .idle)
        XCTAssertEqual(app.answers.draft(for: "A~d1").text, "")
        XCTAssertNil(app.ui.toast)
    }

    /// 許可を待っている間にやめたら、準備の Task も取り消す（音声認識の側が、続きの許可を聞かずに済む）。やめていなければ取り消さない
    @MainActor func testCancellingWhilePreparingCancelsTheAccessRequest() async throws {
        for stops in [true, false] {
            let (app, _, sp) = try await voiceCommentApp()
            let v = VoiceModel(app: app)
            sp.holdAccess = true
            let starting = try v.startForComment(detailOf(app, "A~d1"))
            try await waitFor { sp.pendingAccess == 1 }
            if stops { v.cancel() }
            sp.answerAccess(true)
            await starting?.value
            XCTAssertEqual(sp.cancelledAtAnswer, [stops])
            XCTAssertEqual(v.state, stops ? .idle : .recording)
        }
    }

    /// コメントの録音を始められるのは、今開いている詳細で、コメントを書ける時だけ（閉じた・替えた後の古い詳細、閲覧のみ、鍵、コメントの無い判断待ち、送信中からは、始めない）
    @MainActor func testCommentStartsOnlyFromTheOpenEditableDetail() async throws {
        for event in ["none", "closed", "replaced", "readOnly", "locked", "sending", "noComment"] {
            let (app, w, sp) = try await voiceCommentApp()
            let link = w.links.made[0]
            if event == "noComment" {
                link.emit(.message(jmsg("snapshot", ["decisions": .array([.object(["id": .string("d1"), "title": .string("題"), "notify": .bool(true), "allow_text": .bool(false)]),
                                                                         .object(["id": .string("d2"), "title": .string("題"), "notify": .bool(true), "allow_text": .bool(true)])])])))
                try await waitFor { app.store.items.first?.raw["allow_text"] == .bool(false) }
            }
            let v = VoiceModel(app: app)
            let panel = DecisionsPanelModel(app: app)
            panel.open(id: "A~d1")
            let detail = try XCTUnwrap(panel.detail)
            switch event {
            case "closed": panel.closeDetail()
            case "replaced": panel.open(id: "A~d2")
            case "readOnly":
                link.finish(LinkClose(kind: .other))
                try await waitFor { app.connections.sources["A"]?.auth == .disconnected }
                XCTAssertTrue(app.connections.canReadBody(source: "A"), "前提: 本文は、閲覧のみで残っている")
                XCTAssertTrue(panel.detail === detail, "前提: 詳細は開いたまま")
            case "locked": app.connections.lock(source: "A", reason: .operateRequired)
            case "sending":
                detail.answer(voiceBusy: false)
                XCTAssertEqual(detail.status, .sending, "前提: 送信中")
            default: break
            }
            let starting = v.startForComment(detail)
            await starting?.value
            if event == "none" {
                XCTAssertEqual(v.state, .recording, "対照: 今の詳細からは始まる")
                XCTAssertEqual(v.owner, .comment(decisionId: "A~d1"))
            } else {
                XCTAssertNil(starting, event)
                XCTAssertEqual(v.state, .idle, event)
                XCTAssertNil(v.message, event)
                XCTAssertEqual(sp.accessCalls, 0, "\(event): 許可も聞かない")
            }
        }
    }

    /// コメントの録音の PC は、端末で見ている PC ではなく、その判断待ちの PC（見ている PC の鍵では続き、判断待ちの PC の鍵で止まる）
    @MainActor func testCommentRecordingBelongsToTheDecisionsPCNotTheViewedOne() async throws {
        let rig = try await voiceRig(screen: true, decisions: true)
        try await voiceAddDecision(rig.app, rig.b, id: "B~x")
        XCTAssertEqual(rig.app.screen.source, "A", "前提: 端末で見ているのは A")
        try await rig.voice.startForComment(detailOf(rig.app, "B~x"))?.value
        XCTAssertEqual(rig.voice.state, .recording)
        rig.app.connections.lock(source: "A", reason: .operateRequired)
        XCTAssertEqual(rig.voice.state, .recording, "A の鍵では止めない")
        rig.app.connections.lock(source: "B", reason: .operateRequired)
        XCTAssertEqual(rig.voice.state, .idle, "B の鍵で止める")
        XCTAssertEqual(rig.sp.cancelCalls, 1)
    }

    /// 文字になった時に、その PC の本文を読めなければ、下書きへ入れない（片付けで消した下書きを、作り直さない）
    @MainActor func testTextIsNotAddedToDraftOfLockedPC() async throws {
        let (app, _, sp) = try await voiceCommentApp()
        let v = VoiceModel(app: app)
        sp.holdStop = true
        try await v.startForComment(detailOf(app, "A~d1"))?.value
        let stopping = Task { await v.stop() }
        try await waitFor { sp.pendingStop == 1 }
        app.connections.lockAllStores()   // 片付けの知らせを通さずに、鍵だけかける
        sp.releaseStop("ひみつ")
        await stopping.value
        XCTAssertEqual(app.answers.draft(for: "A~d1").text, "")
        XCTAssertNil(app.ui.toast)
    }

    /// 許可が無ければ、録音は始めず、文を出す（待っている間に、許可の答えだけで状態は変わる）
    @MainActor func testAccessDeniedShowsMessageAndStaysIdle() async throws {
        let (app, _, sp) = try await voiceCommentApp()
        sp.accessAnswer = false
        let v = VoiceModel(app: app)
        try await v.startForComment(detailOf(app, "A~d1"))?.value
        XCTAssertEqual(v.state, .idle)
        XCTAssertNil(v.owner)
        XCTAssertEqual(v.message, "録音を始められませんでした: マイクと音声認識が許可されていません")
        XCTAssertEqual(sp.startCalls, 0)
        XCTAssertEqual(sp.cancelCalls, 0)
    }

    /// 始められなかった（start が投げた）: 録音にせず、文を出す。片付けは start の中で済んでいるので、cancel は呼ばない。もう一度押せば始まる
    @MainActor func testStartFailureShowsReasonWithoutCancelAndRetryWorks() async throws {
        let (app, _, sp) = try await voiceCommentApp()
        let v = VoiceModel(app: app)
        sp.startFailure = .failed("音声が使えません")
        try await v.startForComment(detailOf(app, "A~d1"))?.value
        XCTAssertEqual(v.state, .idle)
        XCTAssertNil(v.owner)
        XCTAssertEqual(v.message, "録音を始められませんでした: 音声が使えません")
        XCTAssertEqual(sp.cancelCalls, 0)

        sp.startFailure = nil
        try await v.startForComment(detailOf(app, "A~d1"))?.value
        XCTAssertEqual(v.state, .recording)
        XCTAssertNil(v.message, "次に 🎤 を押した時に、前の文は消える")
        XCTAssertEqual(sp.startCalls, 2)
    }

    /// 音が取れていない種類の失敗は、「録音できませんでした」の文で出す
    @MainActor func testStartFailureWithNoAudioUsesRecordingReason() async throws {
        let (app, _, sp) = try await voiceCommentApp()
        let v = VoiceModel(app: app)
        sp.startFailure = .noAudio
        try await v.startForComment(detailOf(app, "A~d1"))?.value
        XCTAssertEqual(v.message, "録音を始められませんでした: 録音できませんでした")
        XCTAssertEqual(v.state, .idle)
    }

    /// 録音していない時の止めるは、何もしない（文字起こしの要求も、知らせも出さない）
    @MainActor func testStopWhenNotRecordingDoesNothing() async throws {
        let (app, _, sp) = voiceApp()
        let v = VoiceModel(app: app)
        await v.stop()
        XCTAssertEqual(sp.stopCalls, 0)
        XCTAssertEqual(v.state, .idle)
        XCTAssertNil(app.ui.toast)
    }

    // MARK: PC の画面へ打つ

    /// 打てた: 文字は PC の画面へ1通で打たれ、入力欄は変わらず、知らせも出ない（Enter は押さない）
    @MainActor func testScreenResultIsTypedWithoutRestoreOrToast() async throws {
        let rig = try await voiceRig(screen: true)
        let v = rig.voice
        rig.sp.stopText = "こんにちは"
        await v.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        await v.stop()
        XCTAssertEqual(voiceTyped(rig.a), ["こんにちは"])
        XCTAssertEqual(rig.restores.texts, [])
        XCTAssertNil(rig.app.ui.toast)
        XCTAssertEqual(v.state, .idle)
    }

    /// 改行・タブの並びは空白1つにし、ほかの制御文字は除く（打つ前に、VoiceText.forTyping を通す）
    @MainActor func testScreenResultIsNormalizedForTyping() async throws {
        let rig = try await voiceRig(screen: true)
        rig.sp.stopText = "a\r\nb\tc\u{1}d"
        await rig.voice.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        await rig.voice.stop()
        XCTAssertEqual(voiceTyped(rig.a), ["a b cd"])
        XCTAssertEqual(rig.restores.texts, [])
    }

    /// 送る列に積めなかった（偽の接続の send が false）: 入力欄へ戻し、送れなかった知らせ（.none の文）を1回
    @MainActor func testScreenResultRestoredOnceWhenLinkRefusesIt() async throws {
        let rig = try await voiceRig(screen: true)
        rig.a.setAccepts(false)
        rig.sp.stopText = "こんにちは"
        await rig.voice.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        await rig.voice.stop()
        XCTAssertEqual(rig.restores.texts, ["こんにちは"])
        XCTAssertEqual(rig.app.ui.toast, voiceNoneText)
    }

    /// 画面がまだ無い（開く応答待ち）: 送らずに戻す。知らせは「画面が開いていない」
    @MainActor func testScreenResultRestoredWhenScreenNotOpenYet() async throws {
        let rig = try await voiceRig(screen: true, opened: false)
        rig.sp.stopText = "こんにちは"
        await rig.voice.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        await rig.voice.stop()
        XCTAssertEqual(voiceTyped(rig.a), [], "画面の番号が無いので、送らない")
        XCTAssertEqual(rig.restores.texts, ["こんにちは"])
        XCTAssertEqual(rig.app.ui.toast, voiceScreenNotOpenText)
    }

    /// 通信が切れた: 送らずに戻す。切断の知らせは出さず、文字起こしの結果だけを扱う（つなぎ直しの前に返る）
    @MainActor func testScreenResultRestoredWhenDisconnectedWithDisconnectedText() async throws {
        let rig = try await voiceRig(screen: true)
        rig.sp.stopText = "こんにちは"
        await rig.voice.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        rig.a.finish(LinkClose(kind: .timeout))
        try await waitFor { rig.app.connections.sources["A"]?.auth == .disconnected }
        let before = rig.w.links.made.count
        await rig.voice.stop()
        XCTAssertEqual(rig.w.links.made.count, before, "つなぎ直しは、この試験では進めない")
        XCTAssertEqual(rig.restores.texts, ["こんにちは"])
        XCTAssertEqual(rig.app.ui.toast, voiceDisconnectedText)
    }

    /// 鍵がかかった: 送らずに戻し、知らせを出し、認証を1回求める（偽の署名役が1回呼ばれる）
    @MainActor func testScreenResultRestoredWhenLockedAndAsksAuthOnce() async throws {
        let rig = try await voiceRig(screen: true)
        rig.sp.stopText = "こんにちは"
        await rig.voice.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        let signsBefore = rig.w.key.signing.calls
        rig.app.connections.lock(source: "A", reason: .operateRequired)
        await rig.voice.stop()
        XCTAssertEqual(rig.restores.texts, ["こんにちは"])
        XCTAssertEqual(rig.app.ui.toast, voiceLockedText)
        try await waitFor { rig.w.key.signing.calls > signsBefore }
        XCTAssertEqual(rig.w.key.signing.calls - signsBefore, 1)
        XCTAssertEqual(voiceTyped(rig.a), [])
    }

    /// 一覧（メニュー）が出ている間: 入力は受けられないので、送らずに戻す（知らせは .none の文）
    @MainActor func testScreenResultRestoredWhileMenuIsOpen() async throws {
        let rig = try await voiceRig(screen: true)
        rig.a.emit(.message(voiceMenu()))
        try await waitFor { rig.app.screen.menu != nil }
        XCTAssertFalse(rig.app.screen.acceptsUserInput)
        rig.sp.stopText = "こんにちは"
        await rig.voice.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        await rig.voice.stop()
        XCTAssertEqual(rig.restores.texts, ["こんにちは"])
        XCTAssertEqual(rig.app.ui.toast, voiceNoneText)
        XCTAssertEqual(voiceTyped(rig.a), [], "一覧が出ている間は、入力を送らない")
    }

    /// 送れない理由が鍵でない時は、認証を求めない（ほかの PC に鍵がかかっていても）
    @MainActor func testScreenResultBlockedWithoutLockNeverAsksForUnlock() async throws {
        let rig = try await voiceRig(screen: true)
        rig.terminal?.onDisplayable?(false)   // 送れない理由は「画面が開いていない」
        rig.app.connections.lock(source: "B", reason: .operateRequired)
        try await waitFor { rig.app.connections.sources["B"]?.auth == .headingsOnly }
        await settle()
        let signsBefore = rig.w.key.signing.calls
        rig.sp.stopText = "こんにちは"
        await rig.voice.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        await rig.voice.stop()
        await settle()
        XCTAssertEqual(rig.restores.texts, ["こんにちは"])
        XCTAssertEqual(rig.app.ui.toast, voiceScreenNotOpenText)
        XCTAssertEqual(rig.w.key.signing.calls, signsBefore)
        XCTAssertEqual(rig.app.connections.sources["B"]?.auth, .headingsOnly)
    }

    /// 表示できない大きさ（E24）になった: 覚えた送り先は無効。戻して、画面が無い文
    @MainActor func testScreenResultRestoredWhenNotDisplayable() async throws {
        let rig = try await voiceRig(screen: true)
        rig.sp.stopText = "こんにちは"
        await rig.voice.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        rig.terminal?.onDisplayable?(false)
        await rig.voice.stop()
        XCTAssertEqual(rig.restores.texts, ["こんにちは"])
        XCTAssertEqual(rig.app.ui.toast, voiceScreenNotOpenText)
        XCTAssertEqual(voiceTyped(rig.a), [])
    }

    /// 文字を打った後で、PC の画面が一度閉じて開き直された: 送り先は無効なので、新しい画面へは打たない（知らせは .none の文）
    @MainActor func testScreenResultNeverTypesIntoReopenedScreen() async throws {
        let rig = try await voiceRig(screen: true)
        rig.sp.holdStop = true
        await rig.voice.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        let stopping = Task { await rig.voice.stop() }
        try await waitFor { rig.sp.pendingStop == 1 }
        // 開いてから5秒以内に閉じた: 自動では開き直さず、利用者の操作で開き直す（時計は進めない。進めると、録音の5秒の時計が先に効く）
        rig.a.emit(.message(jmsg("screen_closed", ["screen": .int(5)])))
        try await waitFor { rig.app.screen.manualReopenRequired }
        rig.app.screen.reopen()
        try await waitFor { voiceSent(rig.a, "screen_open").count == 2 }
        rig.a.emit(.message(jmsg("screen_opened", ["screen": .int(6)])))
        try await waitFor { rig.app.screen.screenId == 6 }
        rig.sp.releaseStop("こんにちは")
        await stopping.value
        XCTAssertEqual(voiceTyped(rig.a), [])
        XCTAssertEqual(rig.restores.texts, ["こんにちは"])
        XCTAssertTrue(rig.app.ui.toast?.hasSuffix(voiceNoneText) == true, "\(String(describing: rig.app.ui.toast))")
    }

    /// 録音を始めた後に通信が切れ、つなぎ直して画面が開き直された: 新しい画面へは打たず、入力欄へ戻す
    @MainActor func testRecordingSurvivingReconnectNeverTypesIntoNewScreen() async throws {
        let rig = try await voiceRig(screen: true)
        rig.sp.holdStop = true
        await rig.voice.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        rig.a.finish(LinkClose(kind: .timeout))
        try await waitFor { rig.app.connections.sources["A"]?.auth == .disconnected }
        let link2 = try await voiceReconnect(rig.app, rig.w, "A")
        try await voiceOperateOK(rig.app, rig.w, link2, "A")
        try await waitFor { voiceSent(link2, "screen_open").count >= 1 }
        link2.emit(.message(jmsg("screen_opened", ["screen": .int(6)])))
        try await waitFor { rig.app.screen.screenId == 6 }
        let stopping = Task { await rig.voice.stop() }
        try await waitFor { rig.sp.pendingStop == 1 }
        rig.sp.releaseStop("こんにちは")
        await stopping.value
        XCTAssertEqual(voiceTyped(link2), [])
        XCTAssertEqual(rig.restores.texts, ["こんにちは"])
        XCTAssertEqual(rig.app.ui.toast, voiceNoneText)
    }

    /// 録音を始めた後に鍵がかかり、開け直して画面が開き直された: 同じく新しい画面へは打たない
    @MainActor func testRecordingSurvivingLockAndUnlockNeverTypesIntoNewScreen() async throws {
        let rig = try await voiceRig(screen: true)
        rig.sp.holdStop = true
        await rig.voice.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        rig.a.emit(.message(jmsg("operate_expired")))   // 実際の鍵のかかり方（画面の操作の試験と同じ入口）
        try await waitFor { rig.app.connections.sources["A"]?.auth == .headingsOnly }
        rig.app.unlockTapped()
        try await waitFor { voiceSent(rig.a, "operate").count == 2 }   // 1回目の認証は、PC を足した時の分
        try await voiceOperateOK(rig.app, rig.w, rig.a, "A")
        try await waitFor { voiceSent(rig.a, "screen_open").count >= 2 }
        rig.a.emit(.message(jmsg("screen_opened", ["screen": .int(6)])))
        try await waitFor { rig.app.screen.screenId == 6 }
        rig.w.clock.advance(by: .seconds(3))   // 鍵がかかった知らせが消えてから比べる（1秒以内に出すと、前の文に足される）
        try await waitFor { rig.app.ui.toast == nil }
        let stopping = Task { await rig.voice.stop() }
        try await waitFor { rig.sp.pendingStop == 1 }
        rig.sp.releaseStop("こんにちは")
        await stopping.value
        XCTAssertEqual(voiceTyped(rig.a), [])
        XCTAssertEqual(rig.restores.texts, ["こんにちは"])
        XCTAssertEqual(rig.app.ui.toast, voiceNoneText)
    }

    /// 画面を開いてから6秒後に録音を始め、その後で画面が閉じて自動で開き直された: 古い送り先へは打たない
    @MainActor func testRecordingStartedAfterScreenOpenedSixSecondsAgoNeverTypesIntoReopened() async throws {
        let rig = try await voiceRig(screen: true)
        rig.w.clock.advance(by: .seconds(6))
        rig.sp.holdStop = true
        await rig.voice.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        rig.a.emit(.message(jmsg("screen_closed", ["screen": .int(5)])))
        try await waitFor { voiceSent(rig.a, "screen_open").count == 2 }
        rig.a.emit(.message(jmsg("screen_opened", ["screen": .int(6)])))
        try await waitFor { rig.app.screen.screenId == 6 }
        let stopping = Task { await rig.voice.stop() }
        try await waitFor { rig.sp.pendingStop == 1 }
        rig.sp.releaseStop("こんにちは")
        await stopping.value
        XCTAssertEqual(voiceTyped(rig.a), [])
        XCTAssertEqual(rig.restores.texts, ["こんにちは"])
        XCTAssertTrue(rig.app.ui.toast?.hasSuffix(voiceNoneText) == true, "\(String(describing: rig.app.ui.toast))")
    }

    /// PC が1台も無い時に始めた録音は、結果を捨てる（入力欄へも戻さず、知らせも出さない）
    @MainActor func testScreenRecordingWithoutAnyPCDropsResult() async throws {
        let (app, _, sp) = voiceApp()
        let v = VoiceModel(app: app)
        let restores = VoiceRestores()
        sp.stopText = "こんにちは"
        await v.startForScreen(restoreToInputLine: restores.closure())?.value
        XCTAssertEqual(v.state, .recording)
        await v.stop()
        XCTAssertEqual(restores.texts, [])
        XCTAssertNil(app.ui.toast)
        XCTAssertEqual(v.state, .idle)
    }

    // MARK: 止めた結果（空・失敗・時計）

    @MainActor func testEmptyResultToastsNotHeardAndTypesNothing() async throws {
        let rig = try await voiceRig(screen: true)
        rig.sp.stopText = ""
        await rig.voice.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        await rig.voice.stop()
        XCTAssertEqual(rig.app.ui.toast, "声を聞き取れませんでした")
        XCTAssertEqual(voiceTyped(rig.a), [])
        XCTAssertEqual(rig.restores.texts, [])
    }

    /// 制御文字だけの文字は、打てる文字が無いので、聞き取れなかった扱い
    @MainActor func testControlOnlyResultCountsAsNotHeard() async throws {
        let rig = try await voiceRig(screen: true)
        rig.sp.stopText = "\u{1}\u{2}\n"
        await rig.voice.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        await rig.voice.stop()
        XCTAssertEqual(rig.app.ui.toast, "声を聞き取れませんでした")
        XCTAssertEqual(voiceTyped(rig.a), [])
    }

    /// 失敗の文: 音が取れていない・認識の失敗（文あり・空）の3通り。知らせは、どれも出して、次の録音は始められる
    @MainActor func testStopFailuresShowTheirOwnToasts() async throws {
        let rig = try await voiceRig(screen: false, decisions: true)
        let v = rig.voice
        let cases: [(SpeechFailure, String)] = [
            (.noAudio, "録音できませんでした"),
            (.failed(""), voiceFailedText),
            (.failed("認識エラー"), "認識エラー"),
        ]
        for (failure, text) in cases {
            rig.app.dropToast()
            rig.sp.stopFailure = failure
            try await v.startForComment(detailOf(rig.app, "A~d1"))?.value
            await v.stop()
            XCTAssertEqual(rig.app.ui.toast, text, "\(failure)")
            XCTAssertEqual(v.state, .idle)
        }
        rig.sp.stopFailure = nil
    }

    /// 文字起こしが5秒で返らない: 取り消して「文字起こしに失敗しました」。期限は、stop() が始まった時に決まっている（張った直後に時計を5秒進めても、期限どおりに効く）
    @MainActor func testFiveSecondDeadlineIsFixedWhenStopBegins() async throws {
        let rig = try await voiceRig(screen: false, decisions: true)
        let v = rig.voice
        try await v.startForComment(detailOf(rig.app, "A~d1"))?.value
        rig.sp.holdStop = true
        let clock = rig.w.clock
        rig.sp.onStop = { clock.advance(by: .seconds(5)) }
        let stopping = Task { await v.stop() }
        try await waitFor { rig.sp.pendingStop == 1 }
        try await waitFor { v.state == .idle }
        XCTAssertEqual(rig.sp.cancelCalls, 1)
        XCTAssertEqual(rig.app.ui.toast, voiceFailedText)
        rig.sp.releaseStop("遅れた文字")
        await stopping.value
        XCTAssertEqual(rig.sp.cancelCalls, 1, "遅れて返っても、もう一度は取り消さない")
        XCTAssertEqual(rig.app.ui.toast, voiceFailedText)
        XCTAssertEqual(rig.app.answers.draft(for: "A~d1").text, "")
    }

    /// 5秒の時計は、ちょうど5秒で効く（4.999秒では効かない）。効いた後は、停止のあと始まるものと同じく .idle
    @MainActor func testFiveSecondTimerFiresAtExactlyFiveSeconds() async throws {
        let rig = try await voiceRig(screen: false, decisions: true)
        let v = rig.voice
        try await v.startForComment(detailOf(rig.app, "A~d1"))?.value
        rig.sp.holdStop = true
        let base = rig.w.clock.waiting
        let stopping = Task { await v.stop() }
        try await waitFor { rig.sp.pendingStop == 1 }
        try await rig.w.clock.untilWaiting(base + 1)
        rig.w.clock.advance(by: .milliseconds(4999))
        await settle()
        XCTAssertEqual(v.state, .transcribing)
        XCTAssertEqual(rig.sp.cancelCalls, 0)
        rig.w.clock.advance(by: .milliseconds(1))
        try await waitFor { v.state == .idle }
        XCTAssertEqual(rig.sp.cancelCalls, 1)
        XCTAssertEqual(rig.app.ui.toast, voiceFailedText)
        rig.sp.drain()
        await stopping.value
    }

    /// 文字が先に返ったら、5秒の時計は取り消される（後で時計が進んでも、何も出さず、取り消さない）
    @MainActor func testResultReturningFirstCancelsFiveSecondTimer() async throws {
        let rig = try await voiceRig(screen: false, decisions: true)
        let v = rig.voice
        try await v.startForComment(detailOf(rig.app, "A~d1"))?.value
        rig.sp.holdStop = true
        let base = rig.w.clock.waiting
        let stopping = Task { await v.stop() }
        try await waitFor { rig.sp.pendingStop == 1 }
        try await rig.w.clock.untilWaiting(base + 1)
        rig.sp.releaseStop("こんにちは")
        await stopping.value
        XCTAssertEqual(rig.app.answers.draft(for: "A~d1").text, "こんにちは")
        rig.w.clock.advance(by: .seconds(5))
        await settle()
        XCTAssertEqual(rig.sp.cancelCalls, 0)
        XCTAssertNil(rig.app.ui.toast)
        XCTAssertEqual(rig.w.clock.waiting, base, "時計の待ちは、返った後に残っていない")
    }

    /// 停止の後に投げられても、番号が違えば何もしない（取り消しの後に別の録音が始まっていれば、その録音を壊さない）
    @MainActor func testLateStopThrowAfterCancelDoesNotTouchNewRecording() async throws {
        let rig = try await voiceRig(screen: false, decisions: true)
        let v = rig.voice
        try await v.startForComment(detailOf(rig.app, "A~d1"))?.value
        rig.sp.holdStop = true
        let stopping = Task { await v.stop() }
        try await waitFor { rig.sp.pendingStop == 1 }
        v.cancel()
        rig.sp.holdStop = false
        try await v.startForComment(detailOf(rig.app, "A~d2"))?.value
        XCTAssertEqual(v.state, .recording)
        rig.sp.releaseStop(throwing: .noAudio)
        await stopping.value
        XCTAssertEqual(v.state, .recording)
        XCTAssertEqual(v.owner, .comment(decisionId: "A~d2"))
        XCTAssertNil(rig.app.ui.toast)
        XCTAssertEqual(rig.sp.cancelCalls, 1)
        XCTAssertEqual(rig.sp.startCalls, 2)
    }

    // MARK: コメントへ足す

    @MainActor func testCommentResultAppendsWithNewlineAfterExistingText() async throws {
        let rig = try await voiceRig(screen: false, decisions: true)
        rig.app.answers.setDraft(Draft(text: "前"), for: "A~d1")
        rig.sp.stopText = "こんにちは"
        try await rig.voice.startForComment(detailOf(rig.app, "A~d1"))?.value
        await rig.voice.stop()
        XCTAssertEqual(rig.app.answers.draft(for: "A~d1").text, "前\nこんにちは")
        XCTAssertNil(rig.app.ui.toast)
        XCTAssertEqual(rig.voice.state, .idle)
    }

    @MainActor func testCommentResultFillsBlankDraftWithoutNewline() async throws {
        let rig = try await voiceRig(screen: false, decisions: true)
        rig.app.answers.setDraft(Draft(text: "  "), for: "A~d1")
        rig.sp.stopText = "こんにちは"
        try await rig.voice.startForComment(detailOf(rig.app, "A~d1"))?.value
        await rig.voice.stop()
        XCTAssertEqual(rig.app.answers.draft(for: "A~d1").text, "こんにちは")
    }

    /// 文字にしている間に回答が送られた（.sending）: 下書きは変えず、知らせも出さない（黙って捨てる）
    @MainActor func testCommentResultDroppedSilentlyWhenAnswerWasSentMeanwhile() async throws {
        let rig = try await voiceRig(screen: false, decisions: true)
        rig.sp.holdStop = true
        try await rig.voice.startForComment(detailOf(rig.app, "A~d1"))?.value
        let stopping = Task { await rig.voice.stop() }
        try await waitFor { rig.sp.pendingStop == 1 }
        let decision = try XCTUnwrap(rig.app.store.items.first { $0.id == "A~d1" })
        XCTAssertNotNil(rig.app.answers.submit(decision: decision))
        XCTAssertEqual(rig.app.answers.status(for: "A~d1"), .sending)
        rig.sp.releaseStop("こんにちは")
        await stopping.value
        XCTAssertEqual(rig.app.answers.draft(for: "A~d1").text, "")
        XCTAssertNil(rig.app.ui.toast)
    }

    /// 判断待ちが一覧から消えた（詳細も閉じた）: 黙って捨てる。どの下書きも変えない
    @MainActor func testCommentResultDroppedSilentlyWhenDecisionLeftList() async throws {
        let rig = try await voiceRig(screen: false, decisions: true)
        let panel = DecisionsPanelModel(app: rig.app)
        panel.open(id: "A~d1")
        rig.sp.holdStop = true
        try await rig.voice.startForComment(detailOf(rig.app, "A~d1"))?.value
        let stopping = Task { await rig.voice.stop() }
        try await waitFor { rig.sp.pendingStop == 1 }
        rig.a.emit(.message(jmsg("snapshot", ["decisions": .array([])])))
        try await waitFor { rig.app.store.items.isEmpty }
        XCTAssertNil(panel.detail, "判断待ちが無くなって、詳細は閉じる")
        rig.sp.releaseStop("こんにちは")
        await stopping.value
        XCTAssertEqual(rig.app.answers.draft(for: "A~d1").text, "")
        XCTAssertNil(rig.app.ui.toast)
    }

    /// 文字にしている間に詳細を離れた（一覧へ戻った）: 続けて、元の判断待ちの下書きに足す。ほかの判断待ちの下書きは変えない
    @MainActor func testCommentResultAppendsToOriginalDecisionAfterDetailLeft() async throws {
        let rig = try await voiceRig(screen: false, decisions: true)
        let panel = DecisionsPanelModel(app: rig.app)
        panel.open(id: "A~d1")
        rig.app.answers.setDraft(Draft(text: "別の下書き"), for: "A~d2")
        rig.sp.holdStop = true
        try await rig.voice.startForComment(detailOf(rig.app, "A~d1"))?.value
        let stopping = Task { await rig.voice.stop() }
        try await waitFor { rig.sp.pendingStop == 1 }
        panel.closeDetail()
        XCTAssertNil(panel.detail)
        XCTAssertEqual(rig.voice.state, .transcribing, "文字にしている間は、離れても続ける")
        panel.open(id: "A~d2")
        rig.sp.releaseStop("こんにちは")
        await stopping.value
        XCTAssertEqual(rig.app.answers.draft(for: "A~d1").text, "こんにちは")
        XCTAssertEqual(rig.app.answers.draft(for: "A~d2").text, "別の下書き")
        XCTAssertNil(rig.app.ui.toast)
    }

    /// 送信できなかった判断待ち（.failed）にも、足す。足すと、下書きの状態は .idle に戻る（setDraft の決まり）
    @MainActor func testCommentResultAppendsWhenDraftFailedBeforeSubmit() async throws {
        let rig = try await voiceRig(screen: false, decisions: true)
        rig.app.answers.setDraft(Draft(text: "前の下書き"), for: "A~d1")
        let decision = try XCTUnwrap(rig.app.store.items.first { $0.id == "A~d1" })
        XCTAssertNotNil(rig.app.answers.submit(decision: decision))
        let sequence = try XCTUnwrap(voiceSent(rig.a, "answer").first?["sequence"]?.stringValue)
        rig.a.emit(.message(jmsg("error", ["message": .string("回答できませんでした"), "sequence": .string(sequence)])))
        try await waitFor { rig.app.answers.status(for: "A~d1") == .failed("回答できませんでした") }
        XCTAssertEqual(rig.app.answers.draft(for: "A~d1").text, "前の下書き", "送れなかった下書きは残る")
        rig.sp.stopText = "こんにちは"
        try await rig.voice.startForComment(detailOf(rig.app, "A~d1"))?.value
        await rig.voice.stop()
        XCTAssertTrue(rig.app.answers.draft(for: "A~d1").text.hasSuffix("\nこんにちは"))
        XCTAssertEqual(rig.app.answers.status(for: "A~d1"), .idle)
    }

    /// 大きい文字（1 MB）でも、1回の結果の処理は1秒以内（持つ物が大きくなりうる所の試験）
    @MainActor func testOneMegabyteResultIsHandledWithinOneSecond() async throws {
        let rig = try await voiceRig(screen: false, decisions: true)
        rig.app.answers.setDraft(Draft(text: String(repeating: "x", count: 1_000_000)), for: "A~d1")
        rig.sp.stopText = String(repeating: "あ", count: 300_000)
        try await rig.voice.startForComment(detailOf(rig.app, "A~d1"))?.value
        let started = cpuNow()
        await rig.voice.stop()
        let took = cpuNow() - started
        XCTAssertLessThan(took, .seconds(1))
        XCTAssertEqual(rig.app.answers.draft(for: "A~d1").text.unicodeScalars.count, 1_000_000 + 1 + 300_000)
    }

    /// 1 MB の文字を PC へ打つ時も、同じ（打てた場合）
    @MainActor func testOneMegabyteScreenResultIsTypedWithinOneSecond() async throws {
        let rig = try await voiceRig(screen: true)
        rig.sp.stopText = String(repeating: "a\n", count: 500_000)
        await rig.voice.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        let started = cpuNow()
        await rig.voice.stop()
        let took = cpuNow() - started
        XCTAssertLessThan(took, .seconds(1))
        // 1回の送信の上限があるので、打つ文字は小さく分けて送られる。全部を合わせて数える
        XCTAssertEqual(voiceTyped(rig.a).reduce(0) { $0 + $1.utf8.count }, 1_000_000)
    }

    // MARK: 詳細を離れた

    @MainActor func testDetailLeftWhileRecordingStopsOnceWithToast() async throws {
        let rig = try await voiceRig(screen: false, decisions: true)
        let panel = DecisionsPanelModel(app: rig.app)
        panel.open(id: "A~d1")
        try await rig.voice.startForComment(detailOf(rig.app, "A~d1"))?.value
        rig.app.detailLeft(decisionId: "A~d2")
        XCTAssertEqual(rig.voice.state, .recording, "ほかの判断待ちを離れても、止めない")
        panel.closeDetail()
        XCTAssertEqual(rig.voice.state, .idle)
        XCTAssertEqual(rig.sp.cancelCalls, 1)
        XCTAssertEqual(rig.app.ui.toast, voiceMovedText)
        XCTAssertEqual(rig.app.answers.draft(for: "A~d1").text, "")
    }

    /// 準備中に詳細を離れた: 止めて、知らせ。許可が後で返っても、録音は始めず、装置にも触らない
    @MainActor func testDetailLeftWhilePreparingNeverStartsWhenAccessReturns() async throws {
        let rig = try await voiceRig(screen: false, decisions: true)
        let panel = DecisionsPanelModel(app: rig.app)
        panel.open(id: "A~d1")
        rig.sp.holdAccess = true
        let pressed4 = try detailOf(rig.app, "A~d1")
        let starting = Task { await rig.voice.startForComment(pressed4)?.value }
        try await waitFor { rig.sp.pendingAccess == 1 }
        panel.closeDetail()
        XCTAssertEqual(rig.voice.state, .idle)
        XCTAssertEqual(rig.app.ui.toast, voiceMovedText)
        rig.sp.answerAccess(true)
        await starting.value
        XCTAssertEqual(rig.voice.state, .idle)
        XCTAssertEqual(rig.sp.startCalls, 0)
        XCTAssertEqual(rig.sp.cancelCalls, 0)
    }

    /// 画面の判断待ちの詳細を開き直す・閉じる回答の画面からの操作: 録音中の回答は送らない、文字にし終わるまで（A3。PC の画面の録音は、回答を止めない）
    @MainActor func testAnswerIsHeldWhileCommentIsBeingTranscribedAndSentAfter() async throws {
        let rig = try await voiceRig(screen: false, decisions: true)
        let panel = DecisionsPanelModel(app: rig.app)
        panel.open(id: "A~d1")
        let detail = try XCTUnwrap(panel.detail)
        let v = rig.voice
        try await v.startForComment(detailOf(rig.app, "A~d1"))?.value
        rig.sp.holdStop = true
        let stopping = Task { await v.stop() }
        try await waitFor { rig.sp.pendingStop == 1 }
        detail.answer(voiceBusy: v.owner == .comment(decisionId: "A~d1"))
        XCTAssertEqual(voiceSent(rig.a, "answer").count, 0)
        XCTAssertEqual(rig.app.ui.toast, "話した内容を文字にし終わってから送ってください")
        rig.sp.releaseStop("こんにちは")
        await stopping.value
        rig.app.dropToast()
        detail.answer(voiceBusy: v.owner == .comment(decisionId: "A~d1"))
        try await waitFor { voiceSent(rig.a, "answer").count == 1 }
        XCTAssertEqual(voiceSent(rig.a, "answer").first?["text"]?.stringValue, "こんにちは")
        XCTAssertEqual(detail.status, .sending)
        XCTAssertFalse(detail.canStartVoice, "送った後は、録音を始められない")
    }

    /// PC の画面へ打つ録音の最中は、回答を止めない（voice.owner は .screen なので、voiceBusy は false）
    @MainActor func testAnswerIsNotHeldWhileScreenRecordingRuns() async throws {
        let rig = try await voiceRig(screen: true, decisions: true)
        let panel = DecisionsPanelModel(app: rig.app)
        panel.open(id: "A~d1")
        let detail = try XCTUnwrap(panel.detail)
        let v = rig.voice
        await v.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        XCTAssertEqual(v.owner, .screen(source: "A"))
        detail.answer(voiceBusy: v.owner == .comment(decisionId: "A~d1"))
        try await waitFor { voiceSent(rig.a, "answer").count == 1 }
        XCTAssertNil(rig.app.ui.toast)
        v.cancel()
    }

    /// 文字にしている最中に詳細の別の判断待ちを開いても、録音の文字は元の判断待ちへ足す（上の試験と合わせて、詳細の出入りで捨てない）
    @MainActor func testCommentRecordingButtonFollowsOwnerOnly() async throws {
        let rig = try await voiceRig(screen: false, decisions: true)
        let v = rig.voice
        try await v.startForComment(detailOf(rig.app, "A~d1"))?.value
        XCTAssertTrue(v.buttonEnabled(for: .comment(decisionId: "A~d1"), canStart: false))
        XCTAssertFalse(v.buttonEnabled(for: .comment(decisionId: "A~d2"), canStart: true))
        v.cancel()
    }

    // MARK: 裏へ回る・PC を替える・消す

    /// 裏へ回ると録音を止めて1回だけ。知らせは、前面へ戻った時に出る（裏にいる間は出さない）。2回目の裏・前面では出ない
    @MainActor func testBackgroundStopsRecordingAndToastsOnlyOnReturn() async throws {
        let rig = try await voiceRig(screen: true)
        await rig.voice.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        await rig.app.scenePhaseChanged(.background)
        XCTAssertEqual(rig.voice.state, .idle)
        XCTAssertEqual(rig.sp.cancelCalls, 1)
        XCTAssertNil(rig.app.ui.toast, "裏にいる間は出さない")
        await rig.app.scenePhaseChanged(.active)
        XCTAssertEqual(rig.app.ui.toast, voiceAbandonedText)
        await rig.app.scenePhaseChanged(.background)
        await rig.app.scenePhaseChanged(.active)
        XCTAssertEqual(rig.sp.cancelCalls, 1, "録音が無いので、もう一度は取り消さない")
        XCTAssertNil(rig.app.ui.toast, "2回目は出ない")
    }

    /// 見ている PC を替えると、PC の画面の録音は止めて捨てる（結果が遅れて出ても、打たず、戻さず、知らせもない）
    @MainActor func testSwitchingPCDropsScreenRecordingResult() async throws {
        let rig = try await voiceRig(screen: true)
        rig.sp.holdStop = true
        await rig.voice.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        let stopping = Task { await rig.voice.stop() }
        try await waitFor { rig.sp.pendingStop == 1 }
        rig.app.selectMachine(id: "B")
        XCTAssertEqual(rig.voice.state, .idle)
        XCTAssertEqual(rig.sp.cancelCalls, 1)
        rig.sp.releaseStop("こんにちは")
        await stopping.value
        XCTAssertEqual(voiceTyped(rig.a), [])
        XCTAssertEqual(voiceTyped(rig.b), [])
        XCTAssertEqual(rig.restores.texts, [])
        XCTAssertNil(rig.app.ui.toast)
    }

    /// 見ている PC を替えても、コメントの録音は続く（止めない。結果は元の判断待ちの下書きへ足す）
    @MainActor func testSwitchingPCKeepsCommentRecording() async throws {
        let rig = try await voiceRig(screen: false, decisions: true)
        try await rig.voice.startForComment(detailOf(rig.app, "A~d1"))?.value
        rig.app.selectMachine(id: "B")
        XCTAssertEqual(rig.voice.state, .recording)
        XCTAssertEqual(rig.sp.cancelCalls, 0)
        rig.sp.stopText = "こんにちは"
        await rig.voice.stop()
        XCTAssertEqual(rig.app.answers.draft(for: "A~d1").text, "こんにちは")
    }

    /// 見ている PC を消すと、録音を止める。同じ PC を登録し直しても、もう一度は止めず、結果も打たない
    @MainActor func testRemovingViewedPCCancelsOnceAndReAddingDoesNotRestore() async throws {
        let rig = try await voiceRig(screen: true)
        rig.sp.stopText = "こんにちは"
        await rig.voice.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        try rig.app.removeMachine(id: "A")
        XCTAssertEqual(rig.voice.state, .idle)
        XCTAssertEqual(rig.sp.cancelCalls, 1)
        try rig.app.addMachine(machineOf("A"))
        XCTAssertEqual(rig.sp.cancelCalls, 1)
        XCTAssertEqual(rig.restores.texts, [])
        XCTAssertNil(rig.app.ui.toast)
    }

    /// PC の画面へ打つ録音が始まる前に PC を替えた（送り先の無い録音）: 結果は、見ている PC が違うので捨てる
    @MainActor func testScreenResultDroppedWhenPCChangedBeforeStop() async throws {
        let rig = try await voiceRig(screen: true)
        rig.sp.stopText = "こんにちは"
        await rig.voice.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        rig.app.selectMachine(id: "B")
        rig.app.selectMachine(id: "A")
        await rig.voice.stop()
        XCTAssertEqual(rig.restores.texts, [])
        XCTAssertEqual(rig.app.ui.toast, nil)
    }

    // MARK: A と B（別の録音が始まった後の、遅れた結果）

    /// PC1 のコメントの録音を文字にしている最中に PC1 が鍵になり、PC2 の画面へ録音を始めた。5秒経っても、B は録音のまま。A の結果が来ても、B は壊れない
    @MainActor func testOldCommentTranscriptionCannotStopOrFeedNewScreenRecording() async throws {
        let rig = try await voiceRig(screen: true, decisions: true)
        let v = rig.voice
        rig.sp.holdStop = true
        try await v.startForComment(detailOf(rig.app, "A~d1"))?.value
        let stopping = Task { await v.stop() }
        try await waitFor { rig.sp.pendingStop == 1 }
        rig.app.connections.lock(source: "A", reason: .operateRequired)
        XCTAssertEqual(v.state, .idle)
        rig.app.selectMachine(id: "B")
        try await waitFor { voiceSent(rig.b, "screen_open").count >= 1 }
        rig.b.emit(.message(jmsg("screen_opened", ["screen": .int(5)])))
        try await waitFor { rig.app.screen.screenId == 5 }
        rig.sp.holdStop = false
        await v.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        XCTAssertEqual(v.state, .recording)
        XCTAssertEqual(v.owner, .screen(source: "B"))
        let cancelsBefore = rig.sp.cancelCalls
        rig.w.clock.advance(by: .seconds(5))
        await settle()
        XCTAssertEqual(v.state, .recording, "5秒の時計は、古い文字起こしの分。B は録音のまま")
        XCTAssertEqual(rig.sp.cancelCalls, cancelsBefore)
        XCTAssertNil(rig.app.ui.toast)

        rig.sp.releaseStop("古い文字")
        await stopping.value
        XCTAssertEqual(v.state, .recording, "古い文字は、B へ打たない・入力欄へも戻さない")
        XCTAssertEqual(voiceTyped(rig.b), [])
        XCTAssertEqual(rig.restores.texts, [])
        XCTAssertEqual(rig.app.answers.draft(for: "A~d1").text, "")
        XCTAssertNil(rig.app.ui.toast)

        rig.sp.stopText = "新しい文字"
        await v.stop()
        XCTAssertEqual(voiceTyped(rig.b), ["新しい文字"])
        XCTAssertEqual(v.state, .idle)
    }

    /// 同じ場面で、古い文字起こしが投げた場合も、知らせは出さず、B は録音のまま
    @MainActor func testOldTranscriptionThrowingDoesNotShowToastOrStopNewRecording() async throws {
        let rig = try await voiceRig(screen: true, decisions: true)
        let v = rig.voice
        rig.sp.holdStop = true
        try await v.startForComment(detailOf(rig.app, "A~d1"))?.value
        let stopping = Task { await v.stop() }
        try await waitFor { rig.sp.pendingStop == 1 }
        v.cancel()
        rig.sp.holdStop = false
        await v.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        rig.sp.releaseStop(throwing: .failed("古い失敗"))
        await stopping.value
        XCTAssertEqual(v.state, .recording)
        XCTAssertEqual(v.owner, .screen(source: "A"))
        XCTAssertNil(rig.app.ui.toast)
        v.cancel()
    }

    /// A の許可が後で返っても、B は録音のまま（許可が false でも、文は出さない）
    @MainActor func testOldAccessAnswerNeverTouchesNewRecording() async throws {
        let (app, w, sp) = try await voiceCommentApp()
        let b = try await addOperable(app, w, machineOf("B"))
        try await voiceAddDecision(app, b, id: "B~x")
        let v = VoiceModel(app: app)
        sp.holdAccess = true
        let pressed5 = try detailOf(app, "A~d1")
        let first = Task { await v.startForComment(pressed5)?.value }
        try await waitFor { sp.pendingAccess == 1 }
        v.cancel()
        sp.holdAccess = false
        try await v.startForComment(detailOf(app, "B~x"))?.value
        XCTAssertEqual(v.state, .recording)
        sp.answerAccess(false)
        await first.value
        XCTAssertEqual(v.state, .recording)
        XCTAssertEqual(v.owner, .comment(decisionId: "B~x"))
        XCTAssertNil(v.message)
        XCTAssertEqual(sp.startCalls, 1)
        XCTAssertEqual(sp.cancelCalls, 0, "準備中に取り消しても、録音装置には触っていない")
        v.cancel()
    }

    // MARK: 止める・文を消す

    /// 録音中でない時の stop() は、何もしない（準備中・文字にしている間・待ち）
    @MainActor func testStopOutsideRecordingDoesNothing() async throws {
        let rig = try await voiceRig(screen: false, decisions: true)
        await rig.voice.stop()
        XCTAssertEqual(rig.sp.stopCalls, 0, "待ち")
        rig.sp.holdAccess = true
        let pressed6 = try detailOf(rig.app, "A~d1")
        let starting = Task { await rig.voice.startForComment(pressed6)?.value }
        try await waitFor { rig.sp.pendingAccess == 1 }
        await rig.voice.stop()
        XCTAssertEqual(rig.sp.stopCalls, 0, "準備中")
        XCTAssertEqual(rig.voice.state, .preparing)
        rig.sp.answerAccess(true)
        await starting.value
        rig.sp.holdStop = true
        let stopping = Task { await rig.voice.stop() }
        try await waitFor { rig.sp.pendingStop == 1 }
        await rig.voice.stop()
        XCTAssertEqual(rig.sp.stopCalls, 1, "文字にしている間")
        rig.sp.releaseStop("こんにちは")
        await stopping.value
        XCTAssertEqual(rig.app.answers.draft(for: "A~d1").text, "こんにちは")
    }

    /// 文字になったら、5秒の時計は残らない
    @MainActor func testDeadlineTimerIsGoneAfterResult() async throws {
        let rig = try await voiceRig(screen: false, decisions: true)
        await rig.w.clock.settle()
        let base = rig.w.clock.waiting
        rig.sp.holdStop = true
        try await rig.voice.startForComment(detailOf(rig.app, "A~d1"))?.value
        let stopping = Task { await rig.voice.stop() }
        try await rig.w.clock.untilWaiting(base + 1)
        rig.sp.releaseStop("こんにちは")
        await stopping.value
        try await waitFor { rig.w.clock.waiting == base }
        XCTAssertEqual(rig.w.clock.waiting, base)
    }

    /// 取り消した録音の5秒の時計は、後から始めて文字にしている別の録音を、早く終わらせない（後の録音は、自分の5秒まで待つ）
    @MainActor func testOldDeadlineDoesNotEndTheNextTranscription() async throws {
        let rig = try await voiceRig(screen: false, decisions: true)
        rig.sp.holdStop = true
        await rig.w.clock.settle()
        let base = rig.w.clock.waiting
        try await rig.voice.startForComment(detailOf(rig.app, "A~d1"))?.value
        let first = Task { await rig.voice.stop() }
        try await rig.w.clock.untilWaiting(base + 1)
        rig.voice.cancel()
        rig.w.clock.advance(by: .seconds(2))
        try await rig.voice.startForComment(detailOf(rig.app, "A~d2"))?.value
        let second = Task { await rig.voice.stop() }
        try await rig.w.clock.untilWaiting(base + 2)
        let cancels = rig.sp.cancelCalls
        rig.w.clock.advance(by: .seconds(3))   // 前の録音の5秒
        await settle()
        XCTAssertEqual(rig.voice.state, .transcribing)
        XCTAssertEqual(rig.sp.cancelCalls, cancels)
        XCTAssertNil(rig.app.ui.toast)
        rig.w.clock.advance(by: .seconds(2))   // 今の録音の5秒
        try await waitFor { rig.voice.state == .idle }
        XCTAssertEqual(rig.app.ui.toast, voiceFailedText)
        rig.sp.drain()
        await first.value
        await second.value
    }

    /// 始められなかった理由の文は、cancel()・片付け ①②③ のどれでも消える
    @MainActor func testMessageIsClearedByCancelAndEverySweep() async throws {
        let rig = try await voiceRig(screen: false, decisions: true)
        rig.sp.accessAnswer = false
        let clears: [(String, () -> Void)] = [
            ("cancel", { rig.voice.cancel() }),
            ("①", { rig.voice.sweep(.transportLost(source: "A")) }),
            ("②", { rig.voice.sweep(.machine(source: "B", reason: .operateRequired)) }),
            ("③", { rig.voice.sweep(.all) }),
        ]
        for (name, clear) in clears {
            try await rig.voice.startForComment(detailOf(rig.app, "A~d1"))?.value
            XCTAssertEqual(rig.voice.message, "録音を始められませんでした: マイクと音声認識が許可されていません", name)
            clear()
            XCTAssertNil(rig.voice.message, name)
        }
    }

    // MARK: 待ちの途中の出来事（3か所の待ち × 持ち主 × 出来事）

    @MainActor func testWaitAccessMatrixCommentOwner() async throws {
        let wrong = try await waitMatrixMismatches(.access, .comment)
        XCTAssertEqual(wrong, [])
    }
    @MainActor func testWaitAccessMatrixScreenOwner() async throws {
        let wrong = try await waitMatrixMismatches(.access, .screen)
        XCTAssertEqual(wrong, [])
    }
    @MainActor func testWaitRecordingMatrixCommentOwner() async throws {
        let wrong = try await waitMatrixMismatches(.recording, .comment)
        XCTAssertEqual(wrong, [])
    }
    @MainActor func testWaitRecordingMatrixScreenOwner() async throws {
        let wrong = try await waitMatrixMismatches(.recording, .screen)
        XCTAssertEqual(wrong, [])
    }
    @MainActor func testWaitStopMatrixCommentOwner() async throws {
        let wrong = try await waitMatrixMismatches(.stop, .comment)
        XCTAssertEqual(wrong, [])
    }
    @MainActor func testWaitStopMatrixScreenOwner() async throws {
        let wrong = try await waitMatrixMismatches(.stop, .screen)
        XCTAssertEqual(wrong, [])
    }
    @MainActor func testWaitTimerMatrixCommentOwner() async throws {
        let wrong = try await waitMatrixMismatches(.timer, .comment)
        XCTAssertEqual(wrong, [])
    }
    @MainActor func testWaitTimerMatrixScreenOwner() async throws {
        let wrong = try await waitMatrixMismatches(.timer, .screen)
        XCTAssertEqual(wrong, [])
    }

    // MARK: 片付けの表の、このモデルの行（①②③。試験の順: 1つの出来事ごとに、録音・文字起こし・準備中で比べる）

    /// 片付けの表の ①（通信断）: 録音は止めない。PC の画面の分は、文字になった時に送り先で打てなければ入力欄へ戻す
    @MainActor func testSweepTransportLostKeepsCommentTranscription() async throws {
        let rig = try await voiceRig(screen: false, decisions: true)
        rig.sp.holdStop = true
        try await rig.voice.startForComment(detailOf(rig.app, "A~d1"))?.value
        let stopping = Task { await rig.voice.stop() }
        try await waitFor { rig.sp.pendingStop == 1 }
        rig.voice.sweep(.transportLost(source: "A"))
        XCTAssertEqual(rig.voice.state, .transcribing)
        XCTAssertEqual(rig.sp.cancelCalls, 0)
        XCTAssertNil(rig.app.ui.toast)
        rig.sp.releaseStop("こんにちは")
        await stopping.value
        XCTAssertEqual(rig.app.answers.draft(for: "A~d1").text, "こんにちは")
    }

    /// 片付けの表の ③（裏へ回った）: 準備中・録音中・文字起こし中は、止めて捨て、知らせ（戻った時に出る）
    @MainActor func testSweepAllStopsEveryStateOnceWithToast() async throws {
        for stage in ["preparing", "recording", "transcribing"] {
            let rig = try await voiceRig(screen: false, decisions: true)
            let v = rig.voice
            switch stage {
            case "preparing":
                rig.sp.holdAccess = true
                let pressed7 = try detailOf(rig.app, "A~d1")
                let starting = Task { await v.startForComment(pressed7)?.value }
                try await waitFor { rig.sp.pendingAccess == 1 }
                rig.app.inBackground = true
                v.sweep(.all)
                XCTAssertEqual(v.state, .idle)
                XCTAssertEqual(rig.sp.cancelCalls, 0)
                rig.sp.answerAccess(true)
                await starting.value
                XCTAssertEqual(v.state, .idle, "許可が返っても、録音は始めない")
            case "recording":
                try await v.startForComment(detailOf(rig.app, "A~d1"))?.value
                rig.app.inBackground = true
                v.sweep(.all)
                XCTAssertEqual(v.state, .idle)
                XCTAssertEqual(rig.sp.cancelCalls, 1)
            default:
                rig.sp.holdStop = true
                try await v.startForComment(detailOf(rig.app, "A~d1"))?.value
                let stopping = Task { await v.stop() }
                try await waitFor { rig.sp.pendingStop == 1 }
                rig.app.inBackground = true
                v.sweep(.all)
                XCTAssertEqual(v.state, .idle)
                XCTAssertEqual(rig.sp.cancelCalls, 1)
                rig.sp.releaseStop("こんにちは")
                await stopping.value
                XCTAssertEqual(rig.app.answers.draft(for: "A~d1").text, "", "止めた後に返った文字は、捨てる")
            }
            XCTAssertNil(rig.app.ui.toast, "\(stage): 裏にいる間は出さない")
            rig.app.leaveBackground()
            XCTAssertEqual(rig.app.ui.toast, voiceAbandonedText, "\(stage): 戻った時に1回")
            rig.sp.drain()
        }
    }

    /// 片付けの表の ②（1台の鍵）: コメントの分は、その PC のものだけ止めて捨てる。PC の画面の分と、別の PC の分は続ける
    @MainActor func testSweepMachineStopsOnlyOwnPCCommentWithoutToast() async throws {
        let rig = try await voiceRig(screen: false, decisions: true)
        rig.sp.holdStop = true
        try await rig.voice.startForComment(detailOf(rig.app, "A~d1"))?.value
        let stopping = Task { await rig.voice.stop() }
        try await waitFor { rig.sp.pendingStop == 1 }
        rig.voice.sweep(.machine(source: "B", reason: .operateRequired))
        XCTAssertEqual(rig.voice.state, .transcribing, "別の PC の鍵では続ける")
        rig.voice.sweep(.machine(source: "A", reason: .operateRequired))
        XCTAssertEqual(rig.voice.state, .idle)
        XCTAssertEqual(rig.sp.cancelCalls, 1)
        XCTAssertNil(rig.app.ui.toast, "知らせは出さない")
        rig.sp.releaseStop("こんにちは")
        await stopping.value
        XCTAssertEqual(rig.app.answers.draft(for: "A~d1").text, "")
    }

    // MARK: 送り先が替わった後（録音を始めるのは1回。打たない）

    /// PC の画面の録音を始めた後で、画面が開き直された（送り先の番号が進んだ）: 打たず、入力欄へ戻す。（既存の試験と同じ形）
    @MainActor func testScreenRecordingNeverTypesAfterSendTargetMoved() async throws {
        let rig = try await voiceRig(screen: true)
        rig.sp.stopText = "こんにちは"
        await rig.voice.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        rig.a.emit(.message(jmsg("screen_closed", ["screen": .int(5)])))
        try await waitFor { rig.app.screen.manualReopenRequired }
        rig.app.screen.reopen()
        try await waitFor { voiceSent(rig.a, "screen_open").count == 2 }
        rig.a.emit(.message(jmsg("screen_opened", ["screen": .int(7)])))
        try await waitFor { rig.app.screen.screenId == 7 }
        await rig.voice.stop()
        XCTAssertEqual(voiceTyped(rig.a), [])
        XCTAssertEqual(rig.restores.texts, ["こんにちは"])
        XCTAssertEqual(rig.app.ui.toast, voiceNoneText)
    }

    /// 送った後にもう一度、録音は1回だけ始まる（送り先が替わった後でも、録音装置は増えない）
    @MainActor func testOneStartPerRecordingEvenAfterSendTargetMoved() async throws {
        let rig = try await voiceRig(screen: true)
        rig.sp.stopText = "こんにちは"
        await rig.voice.startForScreen(restoreToInputLine: rig.restores.closure())?.value
        rig.app.screen.reopen()
        XCTAssertEqual(rig.sp.startCalls, 1)
        XCTAssertEqual(rig.sp.accessCalls, 1)
        rig.voice.cancel()
    }

    // MARK: 試験用の偽物の確かめ（この試験ファイルの道具が、思った通りに動くこと）

    @MainActor func testSpeechFakeHoldsAccessAndStopUntilAnswered() async throws {
        let (app, _, sp) = try await voiceCommentApp()
        let v = VoiceModel(app: app)
        sp.holdAccess = true
        let pressed8 = try detailOf(app, "A~d1")
        let starting = Task { await v.startForComment(pressed8)?.value }
        try await waitFor { sp.pendingAccess == 1 }
        XCTAssertEqual(v.state, .preparing)
        sp.answerAccess(true)
        await starting.value
        XCTAssertEqual(v.state, .recording)
        sp.holdStop = true
        let stopping = Task { await v.stop() }
        try await waitFor { sp.pendingStop == 1 }
        XCTAssertEqual(v.state, .transcribing)
        sp.releaseStop("確か")
        await stopping.value
        XCTAssertEqual(v.state, .idle)
        XCTAssertEqual(sp.stopCalls, 1)
        XCTAssertEqual(sp.pendingStop, 0)
    }

    // MARK: 試験の本体（待ちの途中の出来事の表）

    /// 1つの待ちの途中で起きる出来事。待ちに答える前に、ここで1つだけ起きる
    private enum Event: CaseIterable {
        case cancel, detailLeft, transportLost, lockSame, lockOther, sweepAll, selectOther, newRecording
    }
    /// 待っている所（録音の開始の許可・録音中（まだ止めていない）・止めた後の返り・5秒の時計）
    private enum Wait {
        case access, recording, stop, timer
    }
    /// 持ち主の種類（コメントは A の判断待ち d1、PC の画面は A を見ている）
    private enum Own {
        case comment, screen
    }

    /// 試験の結果を、1つにまとめたもの（比べるのは、この値。どれも試験の関数の中で比べる）
    private struct Cell: Equatable, CustomStringConvertible {
        var state: VoiceModel.State = .idle
        var owner: VoiceModel.Owner?
        var starts = 0
        var cancels = 0
        var typed: [String] = []
        var restored: [String] = []
        var draft = ""
        var toast: String?
        var signs = 0
        var description: String { "state=\(state) owner=\(String(describing: owner)) starts=\(starts) cancels=\(cancels) typed=\(typed) restored=\(restored) draft=\(draft) toast=\(toast ?? "nil") signs=\(signs)" }
    }

    /// 設計 7.3・7.6 の表から、この升の答えを決める（実装を読んで決めたのではなく、表の文を当てはめる）
    private func expectedCell(_ wait: Wait, _ own: Own, _ e: Event) -> Cell {
        let started: Bool
        switch wait {
        case .access: started = false
        case .recording, .stop, .timer: started = true
        }
        var c = Cell()
        c.starts = started ? 1 : 0
        let dropped: Bool
        switch e {
        case .cancel, .sweepAll, .newRecording: dropped = true
        case .detailLeft: dropped = own == .comment && (wait == .access || wait == .recording)
        case .transportLost, .lockOther: dropped = false
        case .lockSame: dropped = own == .comment
        case .selectOther: dropped = own == .screen
        }
        if dropped {
            c.cancels = started ? 1 : 0   // 録音装置を動かしていた時だけ取り消す（準備中は触っていない）
            switch e {
            case .sweepAll: c.toast = voiceAbandonedText
            case .detailLeft: c.toast = voiceMovedText
            default: c.toast = nil
            }
            if e == .newRecording {   // 取り消した後、ほかの判断待ちの録音が始まった（この試験では、録音装置は1回ぶん増える）
                c.state = .recording
                c.owner = .comment(decisionId: "B~x")
                c.starts += 1
            }
            return c
        }
        switch wait {
        case .access:   // 許可が返って、ここで初めて録音を始める
            c.starts = 1
            c.state = .recording
            c.owner = own == .comment ? .comment(decisionId: "A~d1") : .screen(source: "A")
        case .recording, .stop:   // 止めて文字にした「x」が返った
            switch (own, e) {
            case (.comment, _): c.draft = "x"
            case (.screen, .transportLost):
                c.restored = ["x"]
                c.toast = voiceDisconnectedText
            case (.screen, .lockSame):
                c.restored = ["x"]
                c.toast = voiceLockedText
                c.signs = 1
            default: c.typed = ["x"]
            }
        case .timer:   // 5秒で返らない: 取り消して、文字起こしの失敗
            c.cancels = 1
            c.toast = voiceFailedText
        }
        return c
    }

    /// 1つの升を流して、結果を返す（待ちは、試験が答えるまで止めておく。終わったら、止めている物を全部返す）
    @MainActor private func runCell(_ wait: Wait, _ own: Own, _ e: Event) async throws -> Cell {
        let rig = try await voiceRig(screen: own == .screen, decisions: true)
        let v = rig.voice, app = rig.app, sp = rig.sp, w = rig.w
        let ownerValue: VoiceModel.Owner = own == .comment ? .comment(decisionId: "A~d1") : .screen(source: "A")
        sp.stopText = "x"
        let detail = own == .comment ? try detailOf(app, "A~d1") : nil
        func begin() async {
            if let detail {
                await v.startForComment(detail)?.value
            } else {
                await v.startForScreen(restoreToInputLine: rig.restores.closure())?.value
            }
        }
        var pending: Task<Void, Never>?
        var base = 0
        switch wait {
        case .access:
            sp.holdAccess = true
            pending = Task { await begin() }
            try await waitFor { sp.pendingAccess == 1 }
        case .recording:
            await begin()
        case .stop, .timer:
            sp.holdStop = true
            await begin()
            base = w.clock.waiting
            pending = Task { await v.stop() }
            try await waitFor { sp.pendingStop == 1 }
            if wait == .timer { try await w.clock.untilWaiting(base + 1) }
        }
        let signsBefore = w.key.signing.calls
        switch e {
        case .cancel: v.cancel()
        case .detailLeft: app.detailLeft(decisionId: "A~d1")
        case .transportLost:
            rig.a.finish(LinkClose(kind: .timeout))
            try await waitFor { app.connections.sources["A"]?.auth == .disconnected }
        case .lockSame: app.connections.lock(source: "A", reason: .operateRequired)
        case .lockOther: app.connections.lock(source: "B", reason: .operateRequired)
        case .sweepAll:
            app.inBackground = true
            app.coordinator.sweep(.all)
        case .selectOther: app.selectMachine(id: "B")
        case .newRecording:
            v.cancel()
            sp.holdAccess = false
            sp.holdStop = false
            try await voiceAddDecision(app, rig.b, id: "B~x")
            try await v.startForComment(detailOf(app, "B~x"))?.value
        }
        // 待ちに答える（ここで初めて、待っていた所が戻る）
        switch wait {
        case .access: sp.answerAccess(true, at: 0)
        case .recording:
            if v.state == .recording, v.owner == ownerValue { await v.stop() }
        case .stop: sp.releaseStop("x")
        case .timer: w.clock.advance(by: .seconds(5))
        }
        await settle()
        if e == .sweepAll { app.leaveBackground() }
        var c = Cell()
        c.state = v.state
        c.owner = v.owner
        c.starts = sp.startCalls
        c.cancels = sp.cancelCalls
        c.typed = voiceTyped(rig.a)
        c.restored = rig.restores.texts
        c.draft = app.answers.draft(for: "A~d1").text
        c.toast = app.ui.toast
        c.signs = w.key.signing.calls - signsBefore
        // 後片付け（止めている物を返して、待ちの Task を終わらせる）
        sp.drain()
        if let pending { await pending.value }
        return c
    }

    /// 1つの待ちと持ち主について、出来事の全部を流し、表と違った升を返す（空なら、全部表のとおり）
    @MainActor private func waitMatrixMismatches(_ wait: Wait, _ own: Own) async throws -> [String] {
        var wrong: [String] = []
        for e in Event.allCases {
            let got = try await runCell(wait, own, e)
            let want = expectedCell(wait, own, e)
            if got != want { wrong.append("待ち \(wait)・持ち主 \(own)・出来事 \(e): 表は \(want)、結果は \(got)") }
        }
        return wrong
    }
}
