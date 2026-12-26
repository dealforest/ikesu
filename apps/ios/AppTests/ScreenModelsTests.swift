import XCTest
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink

/// ScreenModels の配線の試験。追加のキーの ⏎・📎・🎤 が、入力欄・画面の入口・声の入力へ届くこと、
/// 🎤 の理由の文を、持ち主の条件（VoiceButton.shownMessage の1つの関数）で決めること。
/// 「待つ」は、状態を見て待つ（waitFor。決まった時間の sleep は書かない）。
@MainActor final class ScreenModelsTests: XCTestCase {
    /// モデルは AppModel を弱く持つ。試験の間ずっと、ここで強く持つ
    private var app: AppModel!
    private var world: World!
    private var terminal: FakeTerminal!
    private var link: FakeLink!
    private var models: ScreenModels!

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        terminal = FakeTerminal(w.rec)
        link = try await addOperableWithScreen(app, w, "a", terminal: terminal)
        models = ScreenModels(app: app)
    }

    override func tearDown() async throws {
        models = nil
        link = nil
        terminal = nil
        world = nil
        app = nil
    }

    /// 偽の接続へ送られた screen_input の中身（送った順。送れなかった試みも入る）
    private func inputs() -> [Data] {
        link.sent.compactMap { m -> Data? in
            guard m["type"]?.stringValue == "screen_input", let s = m["data"]?.stringValue else { return nil }
            return Data(base64Encoded: s)
        }
    }

    /// ⏎（追加のキーの .submit）は、入力欄の文字を送る（Enter は送らない）
    func testSubmitActionSendsTypedLine() throws {
        models.input.text = "ls"
        models.keys.onAction?(.submit)
        XCTAssertEqual(inputs(), [Data("ls".utf8)], "入力欄の文字だけが送られる")
        XCTAssertEqual(models.input.text, "", "送れたら、欄は空になる")
    }

    /// 入力欄が空の ⏎ は、Enter（\r）を送る
    func testSubmitActionOnEmptyLineSendsEnter() throws {
        models.keys.onAction?(.submit)
        XCTAssertEqual(inputs(), [Data([0x0D])], "空の欄の ⏎ は Enter")
    }

    /// 📎（.pickFile）は、画面の入口（onAttachment）を1回呼ぶ。通は送らない
    func testPickFileActionCallsAttachmentHookOnce() throws {
        var calls = 0
        models.onAttachment = { calls += 1 }
        models.keys.onAction?(.pickFile)
        XCTAssertEqual(calls, 1, "📎 は画面の入口を1回呼ぶ")
        XCTAssertEqual(inputs(), [], "📎 は PC へ通を送らない")
    }

    /// 🎤（.voice）は声の入力を始める。録音が始まると、持ち主は PC の画面（この source）になる
    func testVoiceActionStartsRecordingForThisScreen() async throws {
        models.keys.onAction?(.voice)
        try await waitFor { models.voice.state == .recording }
        XCTAssertEqual(models.voice.owner, .screen(source: "a"), "持ち主は、この PC の画面")
    }

    /// 録音を始められなかった時の文は、持ち主が無くなった後に出る（VoiceButton.shownMessage が決める）。
    /// 持ち主が無い失敗は、どの持ち主の行にも同じく出る（判定の1つの関数の結果）
    func testVoiceFailureMessageShowsAfterOwnerIsGone() async throws {
        world.speech.startFailure = .noAudio
        models.startVoice()
        try await waitFor { models.voice.message != nil && models.voice.state == .idle }
        let mine = VoiceButton.shownMessage(models.voice, owner: .screen(source: "a"))
        XCTAssertNotNil(mine, "持ち主が無い失敗の文は、この画面のボタンの行に出る")
        XCTAssertEqual(mine, models.voice.message)
        let other = VoiceButton.shownMessage(models.voice, owner: .comment(decisionId: "x"))
        XCTAssertEqual(other, models.voice.message)
    }

    /// 🎤 の理由の文が無い時は、何も出さない
    func testNoVoiceMessageWhenNothingFailed() {
        XCTAssertNil(models.voice.message)
        XCTAssertNil(VoiceButton.shownMessage(models.voice, owner: .screen(source: "a")))
    }
}
