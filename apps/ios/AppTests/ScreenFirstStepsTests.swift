import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink
import IkesuProtocol

/// U5: PC が0台の面の手順4つと「QR を読み取る」。低い窓と大きな文字でも、ボタンが動かせば届く
@MainActor final class ScreenFirstStepsTests: XCTestCase {
    /// 0台の面を窓に載せる（大きさと文字の大きさを先に決める）
    private func mount(_ models: ScreenModels, app: AppModel, width: CGFloat, height: CGFloat, size: DynamicTypeSize) throws -> UIWindow {
        let m = models
        let view = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                              files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                              touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        let window = UIWindow(windowScene: try testWindowScene())
        window.frame = CGRect(x: 0, y: 0, width: width, height: height)
        window.rootViewController = UIHostingController(rootView: view.environment(\.scenePhase, .active).environment(\.dynamicTypeSize, size))
        window.isHidden = false
        window.layoutIfNeeded()
        return window
    }

    /// 目印の枠（窓の座標）。出ていなければ nil
    private func frame(_ id: String, in window: UIWindow) async -> CGRect? {
        guard let view = await testMarkAppears(id, in: window) else { return nil }
        return view.convert(view.bounds, to: window)
    }

    /// ボタン自身の押せる大きさ（accessibilityFrame の幅と高さ。外側の目印ではなく、押せる所を測る）
    /// 目印の名前（mark.screen.scanQR・mark.screen.centerButton）から、ボタンの識別子を選んで測る
    private func buttonSize(_ mark: String, in window: UIWindow) async -> CGSize? {
        let identifier = mark == "mark.screen.scanQR" ? "screen.scanQR" : "screen.statusAction"
        return await testElementAppears(identifier, in: window)?.accessibilityFrame.size
    }

    /// 入力欄の UITextField（SwiftUI の TextField の中の実体。見つけるのは、いま出ている案内の文）
    private func inputField(in window: UIWindow) -> UITextField? {
        var found: UITextField?
        func walk(_ v: UIView) {
            if found == nil, let f = v as? UITextField, f.placeholder != nil { found = f }
            v.subviews.forEach(walk)
        }
        walk(window)
        return found
    }

    /// 条件が成り立つまで待つ（上限つき）。成り立てば true
    private func waitFor(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<50 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        return condition()
    }

    private func testMachine(_ index: Int) -> Machine {
        Machine(id: "machine-\(index)", name: "試験の PC \(index)", relay: "https://relay.example",
                room: "room-\(index)", bridge: "bridge-\(index)", device: "dev-\(index)", tag: "tag", permissions: [])
    }

    /// 0台の面では、入力欄と ⏎ を無効にする（押すとキーボードが出て、手順が隠れるため）
    func testZeroPCDisablesInputAndEnter() async throws {
        let (app, _) = startedApp()
        let models = ScreenModels(app: app)
        let window = try mount(models, app: app, width: 402, height: 874, size: .large)
        defer { window.isHidden = true }
        let disabled = await waitFor { self.inputField(in: window)?.isEnabled == false }
        XCTAssertTrue(disabled, "0台の入力欄は無効（isEnabled == false）")
        let enter = await testElementAppears("screen.enter", in: window)
        XCTAssertTrue(enter?.accessibilityTraits.contains(.notEnabled) ?? false, "0台の ⏎ は無効")
    }

    /// 端末の面を押す道（onShowKeyboard）でも、0台の入力欄にカーソルが入らない
    func testZeroPCTerminalTapDoesNotFocusInput() async throws {
        let (app, _) = startedApp()
        let models = ScreenModels(app: app)
        let window = try mount(models, app: app, width: 402, height: 874, size: .large)
        defer { window.isHidden = true }
        let field = await waitFor { self.inputField(in: window) != nil }
        XCTAssertTrue(field, "前提: 入力欄が出ている")
        let show = try XCTUnwrap(models.touch.onShowKeyboard, "前提: 端末の面がキーボードを出す道をつないでいる")
        show()
        try? await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertFalse(inputField(in: window)?.isFirstResponder ?? true, "0台の入力欄に、端末を押してもカーソルが入らない")
    }

    /// PC を1台登録すると、入力欄と ⏎ は有効に戻り、カーソルも入る
    func testAddingAPCEnablesInputAgain() async throws {
        let (app, _) = startedApp()
        let models = ScreenModels(app: app)
        let window = try mount(models, app: app, width: 402, height: 874, size: .large)
        defer { window.isHidden = true }
        _ = await waitFor { self.inputField(in: window)?.isEnabled == false }
        try app.addMachine(testMachine(1))
        let enabled = await waitFor { self.inputField(in: window)?.isEnabled == true }
        XCTAssertTrue(enabled, "PC を登録すると、入力欄が有効に戻る")
        let enter = await testElementAppears("screen.enter", in: window)
        XCTAssertFalse(enter?.accessibilityTraits.contains(.notEnabled) ?? true, "⏎ も有効に戻る")
    }

    /// 0台に戻った時（PC を消した）、出ていたキーボードは閉じ、書きかけは捨てる（行 3 の登録を外された時と同じ、今見ている PC が消えた扱い）
    func testRemovingTheLastPCClosesKeyboardAndDropsDraft() async throws {
        let (app, _) = startedApp()
        let models = ScreenModels(app: app)
        try app.addMachine(testMachine(1))
        let window = try mount(models, app: app, width: 402, height: 874, size: .large)
        defer { window.isHidden = true }
        let enabled = await waitFor { self.inputField(in: window)?.isEnabled == true }
        XCTAssertTrue(enabled, "前提: PC が1台あり、入力欄が有効")
        let field = try XCTUnwrap(inputField(in: window))
        XCTAssertTrue(field.becomeFirstResponder(), "前提: 入力欄にカーソルが入る")
        models.input.text = "書きかけ"
        try app.removeMachine(id: "machine-1")
        let gone = await waitFor { !field.isEnabled }
        XCTAssertTrue(gone, "0台に戻ると、入力欄が無効になる")
        XCTAssertFalse(field.isFirstResponder, "0台に戻ると、出ていたキーボードが閉じる")
        XCTAssertEqual(models.input.text, "", "書きかけは、今見ていた PC が消えた時に捨てる")
    }

    /// 0台の間は 🎤 も無効で、押しても録音が始まらない（音声の部品を呼ばない）。1台登録すると、また始められる
    func testZeroPCVoiceIsDisabledAndDoesNotStartThenWorksAfterAPC() async throws {
        let (app, _) = startedApp()
        let speech = try XCTUnwrap(app.deps.speech as? FakeSpeech)
        let models = ScreenModels(app: app)
        let window = try mount(models, app: app, width: 402, height: 874, size: .large)
        defer { window.isHidden = true }
        _ = await testElementAppears("screen.voice", in: window)
        _ = await testPress("screen.voice", in: window)
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(speech.prepareCalls, 0, "0台の🎤は押しても、音声の部品を呼ばない")
        XCTAssertEqual(models.voice.state, .idle, "0台の🎤は録音に入らない")
        try app.addMachine(testMachine(1))
        let back = await waitFor { models.voice.buttonEnabled(for: .screen(source: app.screen.source ?? ""), canStart: app.machines.isEmpty == false) }
        XCTAssertTrue(back, "PC を登録すると、🎤は始められる")
    }

    /// 録音の途中で PC を消して 0台になっても、止める・取り消すことはできる（始めるだけが止まる）
    func testRecordingCanStillBeStoppedAfterTheLastPCIsRemoved() async throws {
        let (app, _) = startedApp()
        try app.addMachine(testMachine(1))
        let models = ScreenModels(app: app)
        let window = try mount(models, app: app, width: 402, height: 874, size: .large)
        defer { window.isHidden = true }
        models.voice.startForScreen(restoreToInputLine: { _ in })
        let started = await waitFor { models.voice.state != .idle }
        XCTAssertTrue(started, "前提: 録音を始めた")
        try app.removeMachine(id: "machine-1")
        _ = await waitFor { self.inputField(in: window)?.isEnabled == false }
        models.voice.stopTapped()
        let stopped = await waitFor { models.voice.state == .idle }
        XCTAssertTrue(stopped, "0台になっても、録音は止められる（取り消せる）")
    }

    /// 目印を含む一番内側の UIScrollView（中央の地の ScrollView）
    private func scrollAncestor(of id: String, in window: UIWindow) -> UIScrollView? {
        guard let mark = findMarks(id, in: window).first else { return nil }
        var v: UIView? = mark.superview
        while let cur = v {
            if let s = cur as? UIScrollView { return s }
            v = cur.superview
        }
        return nil
    }

    /// 0台の面に、手順4つ・命令・「QR を読み取る」・「設定を開く」が出る
    func testNoPCShowsStepsCommandAndBothButtons() async throws {
        let (app, _) = startedApp()
        let models = ScreenModels(app: app)
        let window = try mount(models, app: app, width: 402, height: 874, size: .large)
        defer { window.isHidden = true }
        let steps = await frame("mark.screen.pairSteps", in: window)
        XCTAssertNotNil(steps, "手順が出ている")
        let command = await testMarkAppears("mark.screen.pairCommand", in: window)
        XCTAssertEqual(command?.accessibilityLabel, PairingCopy.command, "命令の文は、1つの値")
        let qr = await frame("mark.screen.scanQR", in: window)
        XCTAssertNotNil(qr, "「QR を読み取る」が出ている")
        let settingsButton = await frame("mark.screen.centerButton", in: window)
        XCTAssertNotNil(settingsButton, "「設定を開く」も出ている（次の手）")
    }

    /// 中央の地（動かせる所）は、キーの盆（取っ手の目印より下）に入らず、動かせば、ボタンが盆の上に全部出る
    private func assertReachesAboveTray(_ id: String, in window: UIWindow, file: StaticString = #filePath, line: UInt = #line) async {
        guard let target = findMarks(id, in: window).first else {
            return XCTFail("\(id) の目印が無い", file: file, line: line)
        }
        guard let handle = await frame("mark.screen.keys.handle", in: window) else {
            return XCTFail("キーの盆の取っ手の目印が無い", file: file, line: line)
        }
        let size = await buttonSize(id, in: window)   // 押せる大きさは、ボタン自身の accessibilityFrame で測る
        // 動かさずに見える形（横に並べた時）は、動かさなくても盆の上に全部出ていること
        guard let scroll = scrollAncestor(of: id, in: window) else {
            let shown = target.convert(target.bounds, to: window)
            XCTAssertLessThanOrEqual(shown.maxY, handle.minY + 1, "\(id): 動かさずに盆の上に出ている", file: file, line: line)
            XCTAssertGreaterThanOrEqual(size?.height ?? 0, 44, "\(id) の押せる高さは 44pt 以上", file: file, line: line)
            XCTAssertGreaterThanOrEqual(size?.width ?? 0, 44, "\(id) の押せる幅は 44pt 以上", file: file, line: line)
            return
        }
        let scrollFrame = scroll.convert(scroll.bounds, to: window)
        XCTAssertLessThanOrEqual(scrollFrame.maxY, handle.minY + 1, "動かせる所は、キーの盆の上で止まる", file: file, line: line)
        scroll.scrollRectToVisible(target.convert(target.bounds, to: scroll), animated: false)
        window.layoutIfNeeded()
        let shown = target.convert(target.bounds, to: window)
        XCTAssertGreaterThanOrEqual(shown.minY, scrollFrame.minY - 1, "\(id): 動かすと、上の端が見える", file: file, line: line)
        XCTAssertLessThanOrEqual(shown.maxY, min(scrollFrame.maxY, handle.minY) + 1, "\(id): 動かすと、盆の上に全部出る", file: file, line: line)
        XCTAssertGreaterThanOrEqual(size?.height ?? 0, 44, "\(id) の押せる高さは 44pt 以上", file: file, line: line)
        XCTAssertGreaterThanOrEqual(size?.width ?? 0, 44, "\(id) の押せる幅は 44pt 以上", file: file, line: line)
    }

    /// 低い横向き・最大の文字・小さい窓では、手順が入りきらない。動かせば、「QR を読み取る」と「設定を開く」の両方が盆の上に届く
    func testShortLandscapeAccessibility5ReachesBothButtons() async throws {
        let (app, _) = startedApp()
        let models = ScreenModels(app: app)
        let window = try mount(models, app: app, width: 844, height: 390, size: .accessibility5)
        defer { window.isHidden = true }
        await assertReachesAboveTray("mark.screen.scanQR", in: window)
        await assertReachesAboveTray("mark.screen.centerButton", in: window)
    }

    /// 手順は4つの文（1つずつ読み上げる）と、「Mac の準備のしかた」のリンク（押せる高さ 44pt、開く先の値）
    func testFourStepSentencesAndGuideLink() async throws {
        let (app, _) = startedApp()
        let models = ScreenModels(app: app)
        let window = try mount(models, app: app, width: 402, height: 874, size: .large)
        defer { window.isHidden = true }
        for id in ["mark.screen.pairStep1", "mark.screen.pairStep2", "mark.screen.pairStep3", "mark.screen.pairStep4", "mark.screen.pairNote"] {
            let stepFrame = await frame(id, in: window)
            XCTAssertNotNil(stepFrame, "\(id) の文が出ている")
        }
        guard let guide = await frame("mark.screen.pairGuide", in: window) else { return XCTFail("「Mac の準備のしかた」の目印が出ていない") }
        XCTAssertGreaterThanOrEqual(guide.height, 43.5, "リンクは押せる高さ 44pt 以上（丸めの 0.5 を許す）")
        let value = await testMarkAppears("mark.screen.pairGuide", in: window)
        XCTAssertEqual(value?.accessibilityLabel, PairingCopy.guideURL.absoluteString, "リンクの開き先の値")
    }

    /// 低い横向き・標準の文字（568×320）では、動かさなくても、2つのボタンが盆の上に全部見える（左に文と手順、右にボタン）
    func testLowLandscapeStandardShowsBothButtonsWithoutScrolling() async throws {
        let (app, _) = startedApp()
        let models = ScreenModels(app: app)
        let window = try mount(models, app: app, width: 568, height: 320, size: .large)
        defer { window.isHidden = true }
        guard let handle = await frame("mark.screen.keys.handle", in: window) else { return XCTFail("キーの盆の取っ手の目印が無い") }
        for id in ["mark.screen.scanQR", "mark.screen.centerButton"] {
            guard let shown = await frame(id, in: window) else { return XCTFail("\(id) の目印が出ていない") }
            XCTAssertTrue(window.bounds.contains(shown), "\(id) が、動かさずに窓の中に出ている: \(shown)")
            XCTAssertLessThanOrEqual(shown.maxY, handle.minY + 1, "\(id) が、動かさずに盆の上に出ている（盆 \(handle.minY)、ボタン \(shown)）")
            let size = await buttonSize(id, in: window)
            XCTAssertGreaterThanOrEqual(size?.height ?? 0, 44, "\(id) の押せる高さは 44pt 以上")
            XCTAssertGreaterThanOrEqual(size?.width ?? 0, 44, "\(id) の押せる幅は 44pt 以上")
        }
    }

    /// 「Mac の準備のしかた」の開き先は、README の節「Mac の準備」へ直接行く値で、日本語の見出しは %エンコード済みで、URL として読める
    func testGuideURLIsTheReadmeSectionAndParses() {
        let expected = "https://github.com/kazuph/ikesu/blob/main/apps/ios/README.md#mac-%E3%81%AE%E6%BA%96%E5%82%99"
        XCTAssertEqual(PairingCopy.guideURL.absoluteString, expected, "開き先は README の節（#mac-の準備）")
        XCTAssertNotNil(URL(string: expected), "%エンコード済みの値が URL として読める")
    }

    /// 命令は、標準の文字・幅390で1行に入る（折れない）
    func testCommandFitsOneLineAtStandardText() async throws {
        let (app, _) = startedApp()
        let models = ScreenModels(app: app)
        let window = try mount(models, app: app, width: 390, height: 844, size: .large)
        defer { window.isHidden = true }
        guard let command = await frame("mark.screen.pairCommand", in: window) else { return XCTFail("命令の目印が出ていない") }
        XCTAssertLessThan(command.height, 30, "命令が2行に折れている（高さ \(command.height)）")
    }

    /// 横に並べた2つのボタンの列（約100pt）が、中央の地の高さに入らない時は縦へ戻り、動かせば2つのボタンに届く（盆より上）。
    /// 568×290 では地が約70pt なので縦になる（キーの盆の高さは、キーを出す・出さないで変わる。盆より下へは出ない）
    func testShortLandscapeHeightFallsBackToScrollingWithinTheTray() async throws {
        let (app, _) = startedApp()
        let models = ScreenModels(app: app)
        let window = try mount(models, app: app, width: 568, height: 290, size: .large)
        defer { window.isHidden = true }
        await assertReachesAboveTray("mark.screen.scanQR", in: window)
        await assertReachesAboveTray("mark.screen.centerButton", in: window)
    }

    /// 縦向き・最大の文字（手順が画面の下へはみ出す）でも、2つのボタンは動かせば盆の上に届く
    func testPortraitAccessibility5ReachesBothButtons() async throws {
        let (app, _) = startedApp()
        let models = ScreenModels(app: app)
        let window = try mount(models, app: app, width: 402, height: 874, size: .accessibility5)
        defer { window.isHidden = true }
        await assertReachesAboveTray("mark.screen.scanQR", in: window)
        await assertReachesAboveTray("mark.screen.centerButton", in: window)
    }

    /// 最大の文字（縦）では、手順の4つ・命令・リンクの1つずつが、動かせば盆の上に全部出る（続きは動かして読む）
    func testMaxTextEveryStepReachableByScrolling() async throws {
        let (app, _) = startedApp()
        let models = ScreenModels(app: app)
        let window = try mount(models, app: app, width: 402, height: 874, size: .accessibility5)
        defer { window.isHidden = true }
        guard let handle = await frame("mark.screen.keys.handle", in: window) else { return XCTFail("キーの盆の取っ手の目印が無い") }
        for id in ["mark.screen.pairStep1", "mark.screen.pairCommand", "mark.screen.pairStep2", "mark.screen.pairStep3", "mark.screen.pairStep4", "mark.screen.pairGuide"] {
            guard let target = await testMarkAppears(id, in: window), let scroll = scrollAncestor(of: id, in: window) else {
                XCTFail("\(id) の目印か、動かせる所が無い")
                continue
            }
            scroll.scrollRectToVisible(target.convert(target.bounds, to: scroll), animated: false)
            window.layoutIfNeeded()
            let shown = target.convert(target.bounds, to: window)
            let area = scroll.convert(scroll.bounds, to: window)
            XCTAssertTrue(shown.minY >= area.minY - 1 && shown.maxY <= min(area.maxY, handle.minY) + 1,
                          "\(id): 動かすと、盆の上に全部出る（ボタンではなく文の確認）")
        }
    }

    /// 手順の全部が確実に入らない大きさ（ごく小さい窓と最大の文字）でも、「QR を読み取る」は動かせば盆の上に届く
    func testTinyWindowAccessibility5StillReachesQR() async throws {
        let (app, _) = startedApp()
        let models = ScreenModels(app: app)
        let window = try mount(models, app: app, width: 640, height: 300, size: .accessibility5)
        defer { window.isHidden = true }
        await assertReachesAboveTray("mark.screen.scanQR", in: window)
    }
}
