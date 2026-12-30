import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink
import IkesuProtocol

/// スペースの一覧（≡）が開いている間の、上の帯と下の段。本物の ScreenView を、狭い幅で窓に載せて見る。
/// 開いているかは PC から届く配置（ikesu-ui の panes）だけで決まるので、試験もその合図を届けて替える。
@MainActor final class SpacesBarTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var link: FakeLink!
    private var models: ScreenModels!

    override func tearDown() async throws {
        models = nil
        link = nil
        world = nil
        app = nil
    }

    /// 狭い幅の画面を載せて、PC の画面が開き、ふだんの配置（スマホ用の形）が届いた所まで進める
    private func mountOpened() async throws -> UIWindow {
        let (a, w) = startedApp()
        app = a
        world = w
        link = try await addOperableWithScreen(a, w, "a", terminal: FakeTerminal(w.rec), name: "自宅")
        models = ScreenModels(app: a)
        let m = models!
        let screen = ScreenView(app: a, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        let window = try mountForTest(screen.environment(\.horizontalSizeClass, .compact), category: .large)
        try await waitFor { self.link.sent.filter { $0["type"]?.stringValue == "screen_open" }.count >= 2 }
        link.emit(.message(jmsg("screen_opened", ["screen": .int(2)])))
        try await waitFor { self.app.screen.screenId == 2 && self.app.ui.compactWidth }
        try await emitLayout(spaces: false)
        try await waitFor { self.app.screen.isPhoneLayout }
        return window
    }

    /// PC の配置の合図。spaces = 一覧が開いている（ペインは空になる）
    private func emitLayout(spaces: Bool) async throws {
        let panes = spaces ? "[]" : #"[{"id":1,"x":1,"y":3,"w":48,"h":20}]"#
        let json = #"{"kind":"panes","cols":50,"rows":24,"panes":\#(panes),"spaces":\#(spaces),"space":"work"}"#
        let bytes = Data([0x1B]) + Data("]7767;ikesu-ui;".utf8) + Data(Data(json.utf8).base64EncodedString().utf8) + Data([0x07])
        link.emit(.message(jmsg("screen_data", ["screen": .int(2), "data": .string(bytes.base64EncodedString())])))
        try await waitFor { self.models.screen.spacesShown == spaces }
    }

    private func resizes() -> Int {
        link.sent.filter { $0["type"]?.stringValue == "screen_resize" }.count
    }

    /// 一覧の間は、題と2つのボタンに替わる。端末の広さと打ちかけの文字は変わらず、閉じると入力欄に戻る
    func testBarAndTrayChangeWhileTheListIsOpen() async throws {
        let window = try await mountOpened()
        defer { window.isHidden = true }
        models.input.text = "打ちかけ"
        let terminal = try XCTUnwrap(firstSubview(TerminalHostView.self, in: window), "前提: 実際の端末の部品がある")
        let field = await testElementAppears("screen.input", in: window)
        XCTAssertNotNil(field, "前提: 入力欄が出ている")
        window.layoutIfNeeded()
        let before = frameIn(terminal, window)
        let sentBefore = resizes()

        try await emitLayout(spaces: true)
        let title = await testMarkAppears("mark.screen.spaces.title", in: window)
        XCTAssertNotNil(title, "題が「<PC> のスペース」に替わる")
        let bar = await testMarkAppears("mark.screen.spaces.bar", in: window)
        XCTAssertNotNil(bar, "下の段が「PC」「設定」に替わる")
        XCTAssertNotNil(testElementNow("screen.menu", in: window), "≡（×）は残る")
        XCTAssertEqual(testElementNow("screen.menu", in: window)?.accessibilityLabel, "スペース一覧を閉じる")
        let hidden = await settle { testElementNow("screen.input", in: window) == nil && testElementNow("screen.machine", in: window) == nil }
        XCTAssertTrue(hidden, "入力欄と PC 名のボタンは、読み上げからも消える")
        for id in ["mark.screen.spaces.machines", "mark.screen.spaces.settings"] {
            let found = await testMarkAppears(id, in: window)
            let view = try XCTUnwrap(found, "\(id) が出る")
            let frame = frameIn(view, window)
            XCTAssertGreaterThanOrEqual(frame.height, leastTouch, "\(id) の高さが 44 より小さい: \(frame)")
            XCTAssertTrue(window.bounds.contains(frame), "\(id) が窓の外へ出ている: \(frame)")
        }
        window.layoutIfNeeded()
        XCTAssertEqual(frameIn(terminal, window), before, "端末の広さが変わっている（PC の画面の行数が替わる）")
        XCTAssertEqual(resizes(), sentBefore, "PC へ大きさを送り直している")

        try await emitLayout(spaces: false)
        let back = await testElementAppears("screen.input", in: window)
        XCTAssertNotNil(back, "閉じると、入力欄に戻る")
        let gone = await testMarkDisappears("mark.screen.spaces.bar", in: window)
        XCTAssertTrue(gone, "閉じると、2つのボタンは消える")
        XCTAssertEqual(models.input.text, "打ちかけ", "打ちかけの文字が消えた")
        XCTAssertEqual(frameIn(terminal, window), before)
    }

    /// 「PC」は PC の一覧、「設定」は設定を開く
    func testTheTwoButtonsOpenTheListAndTheSettings() async throws {
        let window = try await mountOpened()
        defer { window.isHidden = true }
        try await emitLayout(spaces: true)
        let machines = await testPress("screen.spaces.machines", in: window)
        XCTAssertTrue(machines, "「PC」を押せる")
        XCTAssertTrue(app.ui.showMachines)
        XCTAssertFalse(app.ui.addingMachine, "開くのは一覧")
        let list = await testMarkAppears("mark.screen.machines", in: window)
        XCTAssertNotNil(list, "PC の一覧のシートが出る")
        app.setMachineListShown(false)
        let closed = await settle { firstPresented(window) == nil }
        XCTAssertTrue(closed, "前提: 一覧のシートが閉じ切った")
        let settings = await testPress("screen.spaces.settings", in: window)
        XCTAssertTrue(settings, "「設定」を押せる")
        XCTAssertTrue(app.ui.showSettings)
    }

    /// 端末への声が動いている間は、🎤 で止められるように、入力欄のまま。止まると替わる
    func testTheInputStaysWhileTheVoiceIsRunning() async throws {
        let window = try await mountOpened()
        defer { window.isHidden = true }
        models.voice.startForScreen(restoreToInputLine: { _ in })
        let recording = await settle { self.models.voice.state == .recording }
        XCTAssertTrue(recording, "前提: 録音が始まった")
        try await emitLayout(spaces: true)
        let absent = await testMarkStaysAbsent("mark.screen.spaces.bar", for: .milliseconds(300), in: window)
        XCTAssertTrue(absent, "声の間は、入力欄を隠さない")
        XCTAssertNotNil(testElementNow("screen.voice", in: window), "🎤 が押せる所にある")
        models.voice.cancel()
        let bar = await testMarkAppears("mark.screen.spaces.bar", in: window)
        XCTAssertNotNil(bar, "声が終わると、2つのボタンに替わる")
    }

    private func firstPresented(_ window: UIWindow) -> UIViewController? { window.rootViewController?.presentedViewController }
}
