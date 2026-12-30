import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink

/// 画面の帯・知らせ・🎤 の理由の文の置き場所の試験。窓に本物の ScreenView を載せて、目印（TestMark）と部品の枠を見る。
/// 「待つ」は、目印が出る・消えるまでの、状態を見る待ち（最大1秒）。決まった時間の sleep は使わない。
@MainActor final class ScreenBannerToastTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var models: ScreenModels!
    private var window: UIWindow!
    private var link: FakeLink!

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        link = try await addOperableWithScreen(app, w, "a", terminal: FakeTerminal(w.rec))
        models = ScreenModels(app: app)
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        models = nil
        world = nil
        app = nil
    }

    private func mountScreen(withToast: Bool = false) throws {
        let m = models!
        let screen = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        if withToast {
            // 端末の下の端の知らせは、ScreenView の中に出る。RootView と同じ、ビューア（.root の fullScreenCover）の組み合わせで載せる
            window = try mountForTest(screen.modifier(OverlayPresenter(app: app, viewer: m.viewer, host: .root)))
        } else {
            window = try mountForTest(screen)
        }
    }

    /// 窓の中の、入力欄（UITextField）を探す
    private func findTextField(_ view: UIView) -> UITextField? {
        if let field = view as? UITextField { return field }
        for sub in view.subviews {
            if let found = findTextField(sub) { return found }
        }
        return nil
    }

    /// 条件が成り立つまで、最大1秒、20ms ごとに状態を見る
    private func until(_ cond: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(1)
        while !cond() {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    /// この PC の画面で、録音を始める（持ち主は画面）。録音が始まるまで待つ
    private func startScreenRecording() async -> Bool {
        models.voice.startForScreen(restoreToInputLine: { _ in })
        return await settle { models.voice.state == .recording }
    }

    /// 途中の文字は、端末の下の端に重なる（端末の枠も、下の帯の枠も、替えても変わらない）。空になると消え、短い・長い・空・短いと替えても、入力欄は空のまま
    func testScreenPartialOverlaysTerminalWithoutResizing() async throws {
        try mountScreen(withToast: true)
        try await waitFor { self.findTextField(self.window) != nil }
        let field = try XCTUnwrap(findTextField(window))
        let terminal = try XCTUnwrap(firstSubview(TerminalHostView.self, in: window), "前提: 実際の端末の部品がある")
        let baseTerminal = frameIn(terminal, window)
        let baseField = frameIn(field, window)
        let recording = await startScreenRecording()
        XCTAssertTrue(recording, "前提: 録音が始まった")
        let target = String(describing: app.screen.currentTarget())
        for text in ["途中", String(repeating: "あ", count: 300), "", "短い"] {
            world.speech.partial(text)
            if text.isEmpty {
                let gone = await testMarkDisappears("mark.screen.voice.partial", in: window)
                XCTAssertTrue(gone, "空の文字では、途中の文字は消える")
            } else {
                // 表示の文が、この文に替わったことを見てから、枠を比べる（前の文の目印が残っていても通さない）
                let replaced = await testTextAppears("mark.screen.voice.partial", equal: text, in: window)
                XCTAssertTrue(replaced, "\(text.count) 字: 途中の文字の表示が、この文に替わった（表示: \(shownText("mark.screen.voice.partial", in: window) ?? "無い")）")
            }
            XCTAssertEqual(frameIn(terminal, window), baseTerminal, "\(text.count) 字: 端末の枠が替わらない")
            XCTAssertEqual(frameIn(field, window), baseField, "\(text.count) 字: 下の帯（入力欄）の枠が替わらない")
            XCTAssertEqual(models.input.text, "", "途中の文字は入力欄に入らない")
            XCTAssertEqual(String(describing: app.screen.currentTarget()), target, "送り先が替わらない")
        }
        models.voice.cancel()
    }

    /// 途中の文字と、送っている間の文は、同じ入れ物の中で上と下に並ぶ（重ならない）
    func testPartialAndFileProgressDoNotOverlap() async throws {
        try mountScreen()
        try await waitFor { self.findTextField(self.window) != nil }
        let recording = await startScreenRecording()
        XCTAssertTrue(recording, "前提: 録音が始まった")
        world.speech.partial("途中の文")
        let partial = await testMarkAppears("mark.screen.voice.partial", in: window)
        let partialView = try XCTUnwrap(partial, "前提: 途中の文字の目印が出ている")
        let target = try XCTUnwrap(models.files.begin())
        let held = HeldLoad()
        let job = Task { await models.files.picked(target: target, name: "a.jpg", fileExtension: "jpg", load: { await held.wait() }) }
        let line = await testMarkAppears("mark.screen.fileProgress", in: window)
        let lineView = try XCTUnwrap(line, "前提: 送っている間の文の目印が出ている")
        XCTAssertFalse(frameIn(partialView, window).intersects(frameIn(lineView, window)), "途中の文字と送っている間の文が重ならない")
        held.release()
        await job.value
        models.voice.cancel()
    }

    /// 窓の座標での、目印の枠
    private func frameInWindow(_ view: UIView) -> CGRect {
        view.convert(view.bounds, to: window)
    }

    // MARK: 状態の文のボタン

    /// ボタンの文は、設計 6.7 の表の「ボタン」の列のとおり（「開く」と「操作再開」は、行で分かれる）
    func testStatusButtonTitlesFollowTheDesignTable() {
        XCTAssertNil(ScreenStatusView.title(for: .none), "ボタンの無い行")
        XCTAssertEqual(ScreenStatusView.title(for: .openSettings), "設定を開く")
        XCTAssertEqual(ScreenStatusView.title(for: .addMachine), "PC を追加")
        XCTAssertEqual(ScreenStatusView.title(for: .unlock), "顔・指紋で開く")
        XCTAssertEqual(ScreenStatusView.title(for: .resume), "顔・指紋で操作再開")
        XCTAssertEqual(ScreenStatusView.title(for: .reopen), "開き直す")
    }

    // MARK: 帯（エラーの帯）は、いる所に1つだけ

    /// 設定を閉じている間は、帯は PC の画面（screen.banner）にだけ出る
    func testBannerShowsOnTheScreenWhileSettingsAreClosed() async throws {
        try mountScreen()
        app.ui.banner = UIState.Banner(text: "帯の試験", source: nil, kind: .key)
        let onScreen = await testMarkAppears("mark.screen.banner", in: window)
        XCTAssertNotNil(onScreen, "設定を閉じている間は、PC の画面に帯が出る")
        let notInSettings = await testMarkDisappears("mark.settings.banner", in: window)
        XCTAssertTrue(notInSettings, "設定を閉じている間は、設定の中の帯は出ない")
    }

    /// 設定を開いている間は、帯は設定の中（settings.banner）だけに出る。閉じると PC の画面へ戻る
    func testBannerMovesIntoSettingsWhileSettingsAreOpen() async throws {
        try mountScreen()
        app.ui.banner = UIState.Banner(text: "帯の試験", source: nil, kind: .key)
        _ = await testMarkAppears("mark.screen.banner", in: window)

        app.openSettings()
        let inSettings = await testMarkAppears("mark.settings.banner", in: window)
        XCTAssertNotNil(inSettings, "設定を開いている間は、設定の中に帯が出る")
        let hiddenUnder = await testMarkDisappears("mark.screen.banner", in: window)
        XCTAssertTrue(hiddenUnder, "設定を開いている間は、PC の画面の帯は出ない（二つ出ない）")

        // 利用者が設定を下へ払う（UIKit の閉じ方。SwiftUI がそれを知らせて、設定の表示が閉じる）
        var topmost = window.rootViewController
        while let next = topmost?.presentedViewController { topmost = next }
        // 出し終わるまで待つ（出し始めた直後に閉じると、出し終わるまでの約0.5秒が、閉じる待ちの1秒に入る）
        let top = try XCTUnwrap(topmost)
        let presented = await settle { !top.isBeingPresented && top.transitionCoordinator == nil }
        XCTAssertTrue(presented, "（土台）設定が出し終わった")
        top.dismiss(animated: false)
        let closed = await until { !app.ui.showSettings }
        XCTAssertTrue(closed, "（土台）設定が閉じて、状態も閉じた")
        let backOnScreen = await testMarkAppears("mark.screen.banner", in: window)
        XCTAssertNotNil(backOnScreen, "設定を閉じたら、帯は PC の画面へ戻る")
        let gone = await testMarkDisappears("mark.settings.banner", in: window)
        XCTAssertTrue(gone, "設定を閉じたら、設定の中の帯は消える")
    }

    /// 「PC を追加」のページの間は、帯はそのページの上（machines.banner）だけに出る。登録の失敗などの理由を、シートの後ろに隠さない
    func testBannerMovesIntoTheAddMachinePage() async throws {
        try mountScreen()
        app.ui.banner = UIState.Banner(text: "帯の試験", source: nil, kind: .key)
        _ = await testMarkAppears("mark.screen.banner", in: window)
        app.openAddMachine()
        let inPage = await testMarkAppears("mark.machines.banner", in: window)
        XCTAssertNotNil(inPage, "「PC を追加」の間は、そのページの上に帯が出る")
        let hiddenUnder = await testMarkDisappears("mark.screen.banner", in: window)
        XCTAssertTrue(hiddenUnder, "PC の画面の帯は出ない（二つ出ない）")
        app.setMachineListShown(false)
        let back = await testMarkAppears("mark.screen.banner", in: window)
        XCTAssertNotNil(back, "閉じたら、帯は PC の画面へ戻る")
    }

    /// 知らせが出ていても、下の段の ESC・改行は押せて、PC へ送る数は知らせが無い時と同じ。🎤 も押せる
    func testBottomKeysStillSendTheSameWithAToast() async throws {
        func sentCount() -> Int { link.sent.filter { $0["type"]?.stringValue == "screen_input" }.count }
        func pressBottomKeys() async throws -> Int {
            try await waitFor { self.findTextField(self.window) != nil }   // 画面が出きってから押す（前の窓の部品を押さない）
            // PC が画面を開いた（screen_open に応える screen_opened）。これで画面の番号が決まり、キーを送れる
            try await waitFor { self.link.sent.contains { $0["type"]?.stringValue == "screen_open" } }
            if app.screen.screenId == nil {
                link.emit(.message(jmsg("screen_opened", ["screen": .int(1), "terminal_reply": .bool(false)])))
                try await waitFor { self.app.screen.screenId == 1 }
            }
            let before = sentCount()
            let esc = await testPress("screen.key.ESC", in: window)
            XCTAssertTrue(esc, "ESC を押せる")
            let enter = await testPress("screen.enter", in: window)
            XCTAssertTrue(enter, "改行を押せる")
            let mic = await testPress("screen.voice", in: window)
            XCTAssertTrue(mic, "🎤 を押せる")
            models.voice.cancel()
            return sentCount() - before
        }
        models.keys.open = true   // 追加のキーの段を出す（ESC・改行は、この段と同じ組の中の物として押す）
        try mountScreen(withToast: false)
        let without = try await pressBottomKeys()
        XCTAssertGreaterThan(without, 0, "前提: 知らせが無い時に、送った物がある")
        window.isHidden = true
        app.showToast("知らせの試験")
        try mountScreen(withToast: true)
        let toastShown = await testMarkAppears("mark.screen.toast", in: window)
        XCTAssertNotNil(toastShown, "前提: 知らせが出ている")
        let with = try await pressBottomKeys()
        XCTAssertEqual(with, without, "知らせが出ている間に、PC へ送った数が、知らせが無い時と違う")
    }

    // MARK: 知らせ（ToastView）の下も押せる

    /// 端末の上に出る知らせ（.root）は、触れを受けて捨てる。知らせの上の触れは、PC の端末へ届かない。知らせは端末の枠の中にあり、入力欄とは重ならない
    func testToastNeitherCoversKeysNorClicksThePC() async throws {
        try mountScreen(withToast: true)
        app.showToast("知らせの試験")
        let toastFound = await testMarkAppears("mark.screen.toast", in: window)
        let toast = try XCTUnwrap(toastFound, "知らせが出ている")
        let terminal = try XCTUnwrap(findTerminalHostView(window), "端末がある")
        let toastRect = frameInWindow(toast)
        let terminalRect = frameInWindow(terminal)
        XCTAssertTrue(terminalRect.contains(toastRect), "知らせが端末の枠の外へ出ている（知らせ \(toastRect)、端末 \(terminalRect)）")
        let hit = try XCTUnwrap(window.hitTest(CGPoint(x: toastRect.midX, y: toastRect.midY), with: nil), "知らせの上で、何かが当たる")
        XCTAssertFalse(hit.isDescendant(of: terminal), "知らせの上の触れが、PC の端末へ届いている")
        if let field = findTextField(window) {
            XCTAssertFalse(frameInWindow(field).intersects(toastRect), "知らせが入力欄に重なる")
        }
    }

    /// 本物の設定の経路（OverlayPresenter の .settings）で、知らせが出ている間も、下の部品が押せて当たりが変わらない。
    /// 注: 触れの横取りは、この試験では見つけられない（UIKit の hitTest は SwiftUI の触れの受け手を見ない）。横取りは、下の値の試験で見る
    func testToastOnTheRealSettingsPassesTouchesThrough() async throws {
        final class Hits { var count = 0 }
        let hits = Hits()
        let m = models!
        window = try mountForTest(ZStack(alignment: .bottom) {
            Button("下の部品") { hits.count += 1 }
                .accessibilityIdentifier("under.button")
                .frame(width: 300, height: 400, alignment: .bottom)
        }.modifier(OverlayPresenter(app: app, viewer: m.viewer, host: .settings)))
        app.openSettings()
        app.showToast("知らせの試験")
        let toastFound = await testMarkAppears("mark.screen.toast", in: window)
        let toastView = try XCTUnwrap(toastFound, "前提: 設定の中に知らせが出ている")
        let toast = frameInWindow(toastView)
        let center = CGPoint(x: toast.midX, y: toast.midY)
        let underToast = window.hitTest(center, with: nil)
        let pressed = await testPress("under.button", in: window)
        XCTAssertTrue(pressed, "設定の中の知らせが出ている間も、下の部品を押せる")
        XCTAssertEqual(hits.count, 1, "押した動きが、下の部品に1回届く")

        // 触れの当たり（実際に指が取る部品）が、知らせが無い時と同じ。知らせが触れを取ると、ここが変わる
        app.ui.toast = nil
        let gone = await testMarkDisappears("mark.screen.toast", in: window)
        XCTAssertTrue(gone, "知らせを消すと、目印も消える")
        let withoutToast = window.hitTest(center, with: nil)
        XCTAssertNotNil(underToast, "知らせの下に、押せる部品がある")
        XCTAssertTrue(underToast === withoutToast, "設定の中の知らせが、触れの当たりを取っている（知らせが無い時と違う部品）")
    }

    /// 設定・パネルの中の知らせ（passesTouches）は、下の部品へ触れを通す（今と同じ）。設定の末尾の「登録する」などが押せなくならない
    func testToastPassesTouchesThroughOnSettingsAndPanel() async throws {
        // 押す部品は、知らせと同じ下端の中央に置く（知らせの真下に、確かに部品がある）
        final class Hits { var count = 0 }
        let hits = Hits()
        window = try mountForTest(ZStack(alignment: .bottom) {
            Button("下の部品") { hits.count += 1 }
                .accessibilityIdentifier("under.button")
                .frame(width: 300, height: 400, alignment: .bottom)
            ToastView(app: app, passesTouches: true)
        })
        app.showToast("知らせの試験")
        let toast = await testMarkAppears("mark.screen.toast", in: window)
        XCTAssertNotNil(toast, "知らせが出ている")
        let toastFrame = frameInWindow(toast!)
        XCTAssertEqual(toastFrame.midX, window.bounds.midX, accuracy: 1, "前提: 知らせの中心が、下の部品の中心と同じ列にある")
        let center = CGPoint(x: toastFrame.midX, y: toastFrame.midY)
        let underToast = window.hitTest(center, with: nil)
        XCTAssertNotNil(underToast, "知らせの下に、押せる部品がある")
        XCTAssertFalse(underToast?.isDescendant(of: toast!) ?? false, "知らせの上の触れを、知らせが取っている（passesTouches: true なのに）")
        let pressed = await testPress("under.button", in: window)
        XCTAssertTrue(pressed, "知らせが出ている間も、下の部品を押せる")
        XCTAssertEqual(hits.count, 1, "押した動きが、下の部品に1回届く")

        app.ui.toast = nil
        let gone = await testMarkDisappears("mark.screen.toast", in: window)
        XCTAssertTrue(gone, "知らせを消すと、目印も消える")
        let withoutToast = window.hitTest(center, with: nil)
        XCTAssertTrue(underToast === withoutToast, "知らせが出ていても、知らせが無い時と同じ部品が押せる（知らせは当たりを取らない）")
    }

    /// 知らせの面が触れを通すかの値を、置き場所の全部で見る。新しい置き場所を足すと、switch が書き足しを求めて止まる
    func testPassesTouchesValuePerHost() {
        func expected(_ host: OverlayHost) -> Bool {
            switch host {
            case .root: return false
            case .panel, .settings, .waiting: return true
            }
        }
        for host in [OverlayHost.root, .panel, .settings, .waiting] {
            XCTAssertEqual(NoticeLayer.passesTouches(host: host), expected(host), "\(host) の触れの値")
        }
    }

    /// 窓の中の、端末の UIKit の面（PC へ触れを届ける所）
    private func findTerminalHostView(_ view: UIView) -> UIView? {
        if view is TerminalHostView { return view }
        for child in view.subviews {
            if let found = findTerminalHostView(child) { return found }
        }
        return nil
    }

    /// 2行になる長い知らせは、標準の文字で全部見える（1行の知らせより高く、端末の枠の中に入る）
    func testLongNoticeShowsWholeAtStandardText() async throws {
        try mountScreen(withToast: true)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)   // 縦の iPhone
        window.layoutIfNeeded()
        app.showToast("短い知らせ")
        window.layoutIfNeeded()
        let shortMark = await testMarkAppears("mark.screen.toast", in: window)
        let short = frameInWindow(try XCTUnwrap(shortMark, "1行の知らせが出る")).height
        // 短い文が消えてから、長い文を出す（残っていると、2つの文が連結されて、長さの試験が別の理由で通る）
        world.clock.advance(by: .seconds(4))
        _ = await testMarkDisappears("mark.screen.toast", in: window)
        app.showToast("通知が許可されていません。設定アプリの「通知」→「ikesu」で許可してください")
        window.layoutIfNeeded()
        let longFound = await testMarkAppears("mark.screen.toast", in: window)
        let longMark = try XCTUnwrap(longFound, "長い知らせが出る")
        let long = frameInWindow(longMark)
        let term = try XCTUnwrap(findTerminalHostView(window), "端末がある")
        XCTAssertGreaterThanOrEqual(long.height, short + 14, "長い知らせが2行に入っていない（1行 \(short)、長い \(long.height)、端末 \(term.convert(term.bounds, to: window))）")
        XCTAssertTrue(term.convert(term.bounds, to: window).contains(long), "長い知らせが端末の枠の外へ出ている")
    }

    /// 知らせは、出た時に全文を1回だけ読み上げる。置き場所が替わって同じ文が残っていても、読み直さない
    func testNoticeIsAnnouncedOnceInFull() async throws {
        var spoken: [String] = []
        let saved = NoticeAnnounce.send
        NoticeAnnounce.send = { spoken.append($0) }
        defer { NoticeAnnounce.send = saved }
        try mountScreen(withToast: false)
        // 画面が一度描かれてから出す（描く前に出すと、最初の値が基準になって、変わった事にならない）
        _ = await testMarkAppears("mark.screen.menu", in: window)
        let text = "通知が許可されていません。設定アプリの「通知」→「ikesu」で許可してください"
        app.showToast(text)
        let shown = await testMarkAppears("mark.screen.toast", in: window)
        XCTAssertNotNil(shown, "前提: 知らせが出ている（置き場所 \(app.overlayHost)、知らせ \(app.ui.toast ?? "なし")）")
        XCTAssertEqual(spoken, [text], "出た知らせを、全文で1回読む")
        app.openSettings()
        window.layoutIfNeeded()
        XCTAssertEqual(spoken, [text], "置き場所が替わっただけでは、読み直さない")
    }

    /// 最大の文字でも、長い知らせは端末の枠の中に収まり、入力欄と重ならない
    func testNoticeStaysInTerminalAtMaxText() async throws {
        let m = models!
        let screen = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        window = try mountForTest(screen, category: .accessibilityExtraExtraExtraLarge)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.layoutIfNeeded()
        app.showToast("通知が許可されていません。設定アプリの「通知」→「ikesu」で許可してください。許可すると、PC からの知らせがここに出ます")
        let found = await testMarkAppears("mark.screen.toast", in: window)
        let mark = try XCTUnwrap(found, "知らせが出ている")
        let term = try XCTUnwrap(findTerminalHostView(window), "端末がある")
        let rect = frameInWindow(mark)
        XCTAssertTrue(term.convert(term.bounds, to: window).contains(rect), "最大の文字: 知らせが端末の枠の外へ出ている（\(rect)）")
        if let field = findTextField(window) {
            XCTAssertFalse(frameInWindow(field).intersects(rect), "最大の文字: 知らせが入力欄に重なる")
        }
    }

    // MARK: 🎤 の理由の文は、入力欄の幅を変えない

    /// 🎤 の理由の文が出る前と後で、入力欄の幅は同じ。文は入力欄の行の上に出て、ほかの持ち主の文は出ない
    func testVoiceMessageDoesNotChangeTheInputWidth() async throws {
        try mountScreen()
        // SwiftUI が入力欄を描くまで、状態を見て待つ（最大1秒）
        let deadline = ContinuousClock.now + .seconds(1)
        while findTextField(window) == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        let field = try XCTUnwrap(findTextField(window), "入力欄がある")
        let before = frameInWindow(field)
        XCTAssertNil(VoiceButton.shownMessage(models.voice, owner: .screen(source: "a")), "（確認）最初は文が無い")

        world.speech.startFailure = .noAudio
        models.startVoice()
        try await waitFor { self.models.voice.message != nil }
        let shown = await testMarkAppears("mark.screen.voice.message", in: window)
        let message = try XCTUnwrap(shown, "🎤 の理由の文が出る")

        let after = frameInWindow(field)
        XCTAssertEqual(before.width, after.width, accuracy: 0.5, "文が出ても、入力欄の幅は変わらない")
        XCTAssertLessThanOrEqual(frameInWindow(message).maxY, after.minY + 1, "文は入力欄の行の上に出る（行の中に入れない）")
    }

    // MARK: 送っている間の文と、保存の帯は、入力欄の幅・位置を変えない

    /// 送っている間の文と保存の帯が出ても、入力欄の幅と位置は同じ。文は、読み込みの途中と保存の後に、目印で見つかる
    func testFileProgressAndSavedBandDoNotMoveTheInput() async throws {
        try mountScreen()
        let deadline = ContinuousClock.now + .seconds(1)
        while findTextField(window) == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        let field = try XCTUnwrap(findTextField(window), "入力欄がある")
        let before = frameInWindow(field)

        let target = try XCTUnwrap(models.files.begin())
        let held = HeldLoad()
        let job = Task { await models.files.picked(target: target, name: "a.jpg", fileExtension: "jpg", load: { await held.wait() }) }
        let line = await testMarkAppears("mark.screen.fileProgress", in: window)
        XCTAssertNotNil(line, "読み込みの途中の文が出る")
        XCTAssertEqual(models.files.progress, .loading(name: "a.jpg"))
        XCTAssertEqual(frameInWindow(field), before, "送っている間の文が出ても、入力欄は動かない")
        held.release()
        await job.value

        app.screen.onFileSaved?("/Users/a/Downloads/a.jpg")
        let saved = await testMarkAppears("mark.screen.saved", in: window)
        XCTAssertNotNil(saved, "保存の帯が出る")
        XCTAssertEqual(models.files.savedBanner?.contains("/Users/a/Downloads/a.jpg"), true, "帯は、PC の名前とパスを運ぶ")
        XCTAssertEqual(frameInWindow(field), before, "保存の帯が出ても、入力欄は動かない")
    }

    /// エラーの帯の × は、当たりが 44×44 以上（見た目の大きさは変えない）
    func testErrorBannerCloseHasA44HitArea() async throws {
        try mountScreen()
        try await waitFor { self.findTextField(self.window) != nil }
        app.ui.banner = UIState.Banner(text: "帯の試験", source: nil, kind: .key)
        let found = await testMarkAppears("mark.close.screen.banner", in: window)
        let view = try XCTUnwrap(found, "前提: 帯の × がある")
        let frame = view.convert(view.bounds, to: window)
        XCTAssertGreaterThanOrEqual(frame.width, 44, "× の当たりの幅が 44 より狭い")
        XCTAssertGreaterThanOrEqual(frame.height, 44, "× の当たりの高さが 44 より狭い")
    }

    // MARK: 押せる知らせ（開いている間に来た質問）

    /// 覆いを外す（前面にいる）。押せる知らせの行は、覆いの外でだけ出る
    private func uncover() async {
        app.sceneAttached(capture: .inactive)
        await app.scenePhaseChanged(.active)
    }

    /// 押せる知らせの行は、端末の下の端に出る。知らせが出ている間は出さない（1つずつ）
    func testArrivalRowShowsAtTheRootAndYieldsToAToast() async throws {
        await uncover()
        try mountScreen(withToast: true)
        app.showArrival(source: "a", id: "a~x1", count: 1, heading: "題A")
        let arrival = try XCTUnwrap(app.ui.arrival)
        let expected = arrival.line(readable: app.connections.canReadBody(source: "a"))
        let row = await testMarkAppears("mark.screen.arrival", in: window)
        XCTAssertEqual(row?.accessibilityLabel, expected, "行の文は、Arrival.line と同じ")
        app.showToast("知らせの試験")
        let hidden = await until { findMarks("mark.screen.arrival", in: window).isEmpty }
        XCTAssertTrue(hidden, "一時の知らせが出ている間は、押せる知らせを出さない")
    }

    /// 覆いの外で出た押せる知らせは、覆われると引っ込み、時計も止まる（覆いの裏で5秒が進まない）。覆いが外れたら残りの時間で戻る。読むのは最初の1回だけ
    func testArrivalHidesUnderTheCoverAndItsClockStops() async throws {
        var spoken: [String] = []
        let saved = NoticeAnnounce.send
        NoticeAnnounce.send = { spoken.append($0) }
        defer { NoticeAnnounce.send = saved }
        try mountScreen(withToast: false)
        _ = await testMarkAppears("mark.screen.menu", in: window)
        await uncover()
        app.showArrival(source: "a", id: "a~x1", count: 1, heading: "題A")
        let line = try XCTUnwrap(app.ui.arrival).line(readable: app.connections.canReadBody(source: "a"))
        _ = await testMarkAppears("mark.screen.arrival", in: window)
        window.layoutIfNeeded()
        XCTAssertEqual(spoken.filter { $0 == line }.count, 1, "（前提）覆いの外で1回読んだ")
        app.captureStateChanged(.active)   // 収録が始まる: 覆う
        let hidden = await testMarkDisappears("mark.screen.arrival", in: window)
        XCTAssertTrue(hidden, "覆いの間は、行が引っ込む")
        world.clock.advance(by: .seconds(10))   // 覆いの間は、5秒が過ぎても知らせは残る（時計が止まっている）
        app.captureStateChanged(.inactive)   // 収録が終わる: 覆いが外れる
        let back = await testMarkAppears("mark.screen.arrival", in: window)
        XCTAssertNotNil(back, "覆いが外れたら、知らせは残っていて行が戻る")
        window.layoutIfNeeded()
        XCTAssertEqual(spoken.filter { $0 == line }.count, 1, "戻っても読み直さない")
        world.clock.advance(by: .seconds(5))   // 外れてから5秒
        let gone = await testMarkDisappears("mark.screen.arrival", in: window)
        XCTAssertTrue(gone, "外れてから5秒で消える")
    }

    /// 一時の知らせの間に来た押せる知らせは、PC 一覧（短いシート）を開いて閉じた後に、行が出て1回だけ読まれる（本物のシートで確かめる）
    func testArrivalComesBackAfterTheMachineListClosesAndIsReadOnce() async throws {
        var spoken: [String] = []
        let saved = NoticeAnnounce.send
        NoticeAnnounce.send = { spoken.append($0) }
        defer { NoticeAnnounce.send = saved }
        let cover = PrivacyCoverWindow()   // 本物の配線（frontBusy は、短いシートの表示を見る）
        cover.attach(to: try testWindowScene())
        IkesuApp.wireFront(app, models: models, cover: cover)
        try mountScreen(withToast: false)
        _ = await testMarkAppears("mark.screen.menu", in: window)
        await uncover()
        app.showToast("知らせの試験")
        app.showArrival(source: "a", id: "a~x1", count: 1, heading: "題A")
        let line = try XCTUnwrap(app.ui.arrival).line(readable: app.connections.canReadBody(source: "a"))
        _ = await testMarkAppears("mark.screen.toast", in: window)
        app.setMachineListShown(true)   // PC 名の一覧（短いシート）を開く
        try await Task.sleep(nanoseconds: 600_000_000)   // 出し終える
        world.clock.advance(by: .seconds(4))   // 一時の知らせが消える（一覧の間）
        let toastGone = await testMarkDisappears("mark.screen.toast", in: window)
        XCTAssertTrue(toastGone, "（前提）一時の知らせが消えた")
        app.setMachineListShown(false)   // 一覧を閉じる
        let back = await testMarkAppears("mark.screen.arrival", in: window)
        XCTAssertNotNil(back, "一覧を閉じたら、行が出る（描き直しが起きる）")
        window.layoutIfNeeded()
        XCTAssertEqual(spoken.filter { $0 == line }.count, 1, "出た時に1回だけ読む")
    }

    /// 読んだ押せる知らせは、一時の知らせで引っ込んで戻っても、同じ番号を読み直さない（NoticeLayer の announcedSerial を外すと落ちる）
    func testArrivalIsNotReadAgainWhenTheRowComesBack() async throws {
        var spoken: [String] = []
        let saved = NoticeAnnounce.send
        NoticeAnnounce.send = { spoken.append($0) }
        defer { NoticeAnnounce.send = saved }
        try mountScreen(withToast: false)
        _ = await testMarkAppears("mark.screen.menu", in: window)
        await uncover()
        app.showArrival(source: "a", id: "a~x1", count: 1, heading: "題A")
        let line = try XCTUnwrap(app.ui.arrival).line(readable: app.connections.canReadBody(source: "a"))
        _ = await testMarkAppears("mark.screen.arrival", in: window)
        window.layoutIfNeeded()
        XCTAssertEqual(spoken.filter { $0 == line }.count, 1, "（前提）1回読んだ")
        app.showToast("知らせの試験")   // 行が引っ込む
        let hiddenByToast = await testMarkDisappears("mark.screen.arrival", in: window)
        XCTAssertTrue(hiddenByToast, "（前提）一時の知らせで、行が引っ込んだ")
        world.clock.advance(by: .seconds(4))   // 一時の知らせが消える
        let back = await testMarkAppears("mark.screen.arrival", in: window)
        XCTAssertNotNil(back, "（前提）行が戻る")
        window.layoutIfNeeded()
        XCTAssertEqual(spoken.filter { $0 == line }.count, 1, "同じ番号は、戻っても読み直さない")
    }

    /// 一時の知らせの間に来た押せる知らせは、知らせが消えて行が出た時に1回だけ読む（知らせの間は読まない）
    func testArrivalShownDuringAToastIsReadWhenTheRowAppears() async throws {
        var spoken: [String] = []
        let saved = NoticeAnnounce.send
        NoticeAnnounce.send = { spoken.append($0) }
        defer { NoticeAnnounce.send = saved }
        try mountScreen(withToast: false)
        _ = await testMarkAppears("mark.screen.menu", in: window)
        await uncover()
        app.showToast("知らせの試験")
        app.showArrival(source: "a", id: "a~x1", count: 1, heading: "題A")
        let line = try XCTUnwrap(app.ui.arrival).line(readable: app.connections.canReadBody(source: "a"))
        _ = await testMarkAppears("mark.screen.toast", in: window)
        XCTAssertEqual(spoken.filter { $0 == line }.count, 0, "一時の知らせの間は読まない")
        world.clock.advance(by: .seconds(4))   // 一時の知らせの時計（端末の時計）を進める（上の試験と同じ）
        let gone = await testMarkDisappears("mark.screen.toast", in: window)
        XCTAssertTrue(gone, "（前提）一時の知らせが消えた")
        let shown = await testMarkAppears("mark.screen.arrival", in: window)
        XCTAssertNotNil(shown, "知らせが消えたら、行が出る")
        window.layoutIfNeeded()
        XCTAssertEqual(spoken.filter { $0 == line }.count, 1, "行が出た時に1回だけ読む")
    }

    /// 「開く」は、押すとパネルを開き、PC へ何も送らない
    func testArrivalOpenButtonOpensThePanelAndSendsNothingToThePC() async throws {
        await uncover()
        try mountScreen(withToast: true)
        func sentCount() -> Int { link.sent.filter { $0["type"]?.stringValue == "screen_input" }.count }
        app.showArrival(source: "a", id: "a~x1", count: 1, heading: "題A")
        _ = await testMarkAppears("mark.screen.arrival", in: window)
        let before = sentCount()
        let pressed = await testPress("screen.arrivalOpen", in: window)
        XCTAssertTrue(pressed, "「開く」が押せる")
        XCTAssertTrue(app.ui.showDecisions, "「開く」で判断待ちのパネルが出る")
        XCTAssertNil(app.ui.arrival, "押したら、知らせは消える")
        XCTAssertEqual(sentCount() - before, 0, "「開く」は PC へ入力を送らない")
    }

    /// 行の上を触っても、端末（PC の画面）へ触れが届かない（「開く」の外も、行の中も）
    func testTouchOnTheArrivalRowDoesNotReachTheTerminal() async throws {
        await uncover()
        try mountScreen(withToast: true)
        app.showArrival(source: "a", id: "a~x1", count: 1, heading: "題A")
        let found = await testMarkAppears("mark.screen.arrival", in: window)
        let row = try XCTUnwrap(found)
        let terminal = try XCTUnwrap(findTerminalHostView(window), "前提: 端末がある")
        let point = row.convert(CGPoint(x: row.bounds.midX, y: row.bounds.midY), to: window)
        let hit = try XCTUnwrap(window.hitTest(point, with: nil), "行の上に、触れを受ける部品がある")
        XCTAssertFalse(hit.isDescendant(of: terminal), "行の上の触れは、端末へ届かない")
    }

    /// 覆い・選ぶ画面の間（blocked）は、押せる知らせの行を描かない。出ていない間（blocked: false）は描く
    /// （NoticeLayer の !blocked を外すと、この試験が落ちる）
    func testArrivalRowIsNotDrawnWhileBlocked() async throws {
        await uncover()
        let m = models!
        let shown = try mountForTest(NoticeLayer(app: app, host: .root, panel: m.panel, blocked: false, blockedNow: { false }))
        defer { shown.isHidden = true }
        app.showArrival(source: "a", id: "a~x1", count: 1, heading: "題A")
        let open = await testMarkAppears("mark.screen.arrival", in: shown)
        XCTAssertNotNil(open, "（前提）blocked が false の時は、行が出る")
        let hidden = try mountForTest(NoticeLayer(app: app, host: .root, panel: m.panel, blocked: true, blockedNow: { true }))
        defer { hidden.isHidden = true }
        for _ in 0..<20 { await Task.yield() }
        hidden.layoutIfNeeded()
        XCTAssertTrue(findMarks("mark.screen.arrival", in: hidden).isEmpty, "覆い・選ぶ画面の間（blocked）は、行を描かない")
    }

}

/// 読み込みを、試験が解くまで止める（送っている間の文を、途中で見るため）
@MainActor private final class HeldLoad {
    private var continuation: CheckedContinuation<Data?, Never>?
    private var released = false

    func wait() async -> Data? {
        if released { return nil }
        return await withCheckedContinuation { c in
            if released { c.resume(returning: nil) } else { continuation = c }
        }
    }

    func release() {
        released = true
        continuation?.resume(returning: nil)
        continuation = nil
    }

}
