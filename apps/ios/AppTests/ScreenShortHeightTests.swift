import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink

/// 縦の広さが足りない時の置き方の試験。横向きの iPhone でキーの段とキーボードが両方出ている時と、それでも最小の高さに足りない時
@MainActor final class ScreenShortHeightTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var models: ScreenModels!
    private var window: UIWindow!

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        _ = try await addOperableWithScreen(app, w, "a", terminal: FakeTerminal(w.rec))
        models = ScreenModels(app: app)
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        models = nil
        world = nil
        app = nil
    }

    private func findTextField(_ view: UIView) -> UITextField? {
        if let field = view as? UITextField { return field }
        return view.subviews.lazy.compactMap { self.findTextField($0) }.first
    }

    private func findMark(_ id: String, _ view: UIView) -> Bool {
        view.accessibilityIdentifier == id || view.subviews.contains { findMark(id, $0) }
    }

    /// 高さが足りない時は、上がはみ出し、入力欄はその高さの中に残る（中央にそろえると、入力欄がキーボードの後ろへ隠れる）
    func testInputStaysInsideAShortArea() async throws {
        let height: CGFloat = 178   // 横向きの iPhone で、キーボードの上に残る高さ
        let m = models!
        m.keys.open = true
        let screen = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        window = try mountForTest(VStack(spacing: 0) {
            screen
                .background(TestMark(id: "test.area"))
                .frame(height: height)
            Color.clear
        }.ignoresSafeArea())
        try await waitFor { self.findTextField(self.window) != nil }
        let field = try XCTUnwrap(findTextField(window))
        let shown = await testMarkAppears("test.area", in: window)
        let area = try XCTUnwrap(shown, "置いた場所の目印が出る")
        let areaFrame = area.convert(area.bounds, to: window)
        XCTAssertEqual(areaFrame.height, height, accuracy: 0.5, "画面が、渡された高さより高いと申告している")
        XCTAssertLessThanOrEqual(field.convert(field.bounds, to: window).maxY, areaFrame.maxY, "入力欄が、残りの高さの外（キーボードの後ろ）に出ている")
    }

    /// 縦が短い画面のキーの名前が、描いた幅に入るか（文字は accessibility1 まで。縮めてよいのは ExtraKeyButton.smallestScale まで）。今出ている組だけを見る
    private func checkKeyWidths(_ size: DynamicTypeSize, _ note: String) async throws {
        let category: UIContentSizeCategory = size == .large ? .large : .accessibilityMedium
        let font = UIFont.preferredFont(forTextStyle: .callout, compatibleWith: UITraitCollection(preferredContentSizeCategory: category))
        for label in ["BKSP", "⏎", "ESC"] {
            let found = await testMarkAppears("mark.screen.key.\(label)", in: window)
            let width = try XCTUnwrap(found, "\(note): \(label) が出る").bounds.width
            let needed = (label as NSString).size(withAttributes: [.font: font]).width * ExtraKeyButton.smallestScale
            XCTAssertGreaterThanOrEqual(width, needed, "\(note): \(label) が欠ける")
        }
    }

    /// 横向きの iPhone で、キーの段とキーボードが両方出ている時: 上の帯（≡・ベル）・取っ手・「キーボードを閉じる」・入力欄が全部、残りの広さの中にあり、端末も2行ぶんより高く残る。最大の文字でも、パネルを並べて幅が狭い時（435）も同じ
    func testShortHeightKeepsTheBarAndTheTerminal() async throws {
        try await checkShortHeight(partial: false)
    }

    /// 同じ5つの組（高さ 178）で、途中の文字を出したまま、同じ確かめを全部通す。送り先は、出す前と同じ
    func testShortHeightKeepsTheTerminalWhilePartialIsShown() async throws {
        // 画面を載せ終えてから、送り先を取る（途中の文字は、まだ出していない）。載せ直すと開く印が替わるので、比べ終えるまで載せ直さない
        _ = try await mountShortArea(width: 750, size: .large)
        let target = try XCTUnwrap(app.screen.currentTarget(), "前提: 送り先がある")
        models.voice.startForScreen(restoreToInputLine: { _ in })
        let recording = await settle { models.voice.state == .recording }
        XCTAssertTrue(recording, "前提: 録音が始まった")
        world.speech.partial("途中の文")
        let shown = await testMarkAppears("mark.screen.voice.partial", in: window)
        XCTAssertNotNil(shown, "前提: 途中の文字が出ている（比べる前に確かめる）")
        // 送り先の全体（PC・世代・画面の番号・開く印）が、出す前と同じで、今も有効
        XCTAssertEqual(app.screen.currentTarget(), target, "途中の文字を出した後に、送り先が替わった")
        XCTAssertTrue(app.screen.isCurrent(target), "送り先が、今の画面として有効でない")
        // 載せ直して、短い高さの枠の確かめ（送り先は、ここまでで比べ終えた）
        try await checkShortHeight(partial: true)
        models.voice.cancel()
    }

    /// 知らせは、🎤 を押した本物の道で出す（取得の最初で門を閉じ、「取得中」を見てから進める）。5つの組・高さ 178 で、取得中・取得できた・取得できなかったの3つの文と、端末・入力欄の枠が替わらない事を見る
    func testModelToastsDoNotShrinkTheTerminal() async throws {
        let m = models!
        let gate = InstallGate()
        world.speech.installGate = { await gate.wait() }
        world.speech.readiness = .modelMissing
        m.keys.open = true
        let installing = "日本語の音声認識を準備しています。終わったら、もう一度 🎤 を押してください"
        let done = "日本語の音声認識の準備ができました。🎤 を押すと録音できます"
        let failed = "日本語の音声認識を準備できませんでした。通信できる所で、もう一度 🎤 を押してください"
        for (width, size) in [(750.0, DynamicTypeSize.large), (750, .accessibility5), (451, .large), (451, .accessibility5), (395, .accessibility5)] {
            let screen = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                    files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                    touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
            window?.isHidden = true
            window = try mountForTest(VStack(spacing: 0) {
                screen
                    .modifier(OverlayPresenter(app: app, viewer: m.viewer, host: .root))   // 知らせ（screen.toast）は、この重ねの中に出る
                    .background(TestMark(id: "test.area"))
                    .frame(width: width, height: 178)
                    .environment(\.verticalSizeClass, .compact)
                    .environment(\.dynamicTypeSize, size)
                Color.clear
            }.ignoresSafeArea())
            let area = await testMarkAppears("test.area", in: window)
            XCTAssertNotNil(area, "置いた場所の目印が出る")
            try await waitFor { self.findTextField(self.window) != nil }
            let field = try XCTUnwrap(findTextField(window))
            let terminal = try XCTUnwrap(firstSubview(TerminalHostView.self, in: window), "前提: 実際の端末の部品がある")
            let baseTerminal = frameIn(terminal, window)
            let baseField = frameIn(field, window)
            // 成功の道: 取得中 → 取得できた
            world.speech.installFailure = nil
            gate.close()
            m.voice.startForScreen(restoreToInputLine: { _ in })
            await expectToast(installing, "\(size)・取得中", terminal, field, baseTerminal, baseField)
            gate.release()
            await expectToast(done, "\(size)・取得できた", terminal, field, baseTerminal, baseField)
            // 失敗の道: 取得中 → 取得できなかった
            world.speech.installFailure = CocoaError(.fileReadUnknown)
            gate.close()
            m.voice.startForScreen(restoreToInputLine: { _ in })
            await expectToast(installing, "\(size)・取得中（失敗の道）", terminal, field, baseTerminal, baseField)
            gate.release()
            await expectToast(failed, "\(size)・取得できなかった", terminal, field, baseTerminal, baseField)
        }
    }

    /// 知らせが出ている事を先に見て（目印と、本物の文）、端末と入力欄の枠が、知らせの前と同じである事を見る。そのあと、知らせを消す
    private func expectToast(_ text: String, _ label: String, _ terminal: UIView, _ field: UIView, _ baseTerminal: CGRect, _ baseField: CGRect) async {
        let shown = await testMarkAppears("mark.screen.toast", in: window)
        XCTAssertNotNil(shown, "\(label): 知らせの目印が出ている（比べる前に確かめる）")
        XCTAssertEqual(app.ui.toast, text, "\(label): 本物の文が出ている")
        XCTAssertEqual(frameIn(terminal, window), baseTerminal, "\(label): 端末の枠が替わらない")
        XCTAssertEqual(frameIn(field, window), baseField, "\(label): 入力欄の枠が替わらない")
        world.clock.advance(by: .seconds(4))
        let gone = await testMarkDisappears("mark.screen.toast", in: window)
        XCTAssertTrue(gone, "\(label): 知らせが消える")
    }

    /// 短い高さの画面を、1つの組（幅・文字の大きさ）で高さ 178 の場所に載せ、置いた場所の目印を返す（送り先を取る前の準備にも使う）
    private func mountShortArea(width: CGFloat, size: DynamicTypeSize) async throws -> UIView {
        let m = models!
        m.keys.open = true
        let screen = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        window?.isHidden = true
        window = try mountForTest(VStack(spacing: 0) {
            screen
                .background(TestMark(id: "test.area"))
                .frame(width: width, height: 178)   // 750 = 横向きの iPhone 18 Pro、451・395 = 大きい iPhone と iPhone Air でパネルを並べた時に、キーボードの上に残る広さ
                .environment(\.verticalSizeClass, .compact)
                .environment(\.dynamicTypeSize, size)
            Color.clear
        }.ignoresSafeArea())
        let shown = await testMarkAppears("test.area", in: window)
        return try XCTUnwrap(shown, "置いた場所の目印が出る")
    }

    /// 同じ5つの組の確かめ。partial が true なら、途中の文字の目印が出ていることを、比べる前に見る
    private func checkShortHeight(partial: Bool) async throws {
        for (width, size) in [(750.0, DynamicTypeSize.large), (750, .accessibility5), (451, .large), (451, .accessibility5), (395, .accessibility5)] {
            let areaView = try await mountShortArea(width: width, size: size)
            if partial {
                let p = await testMarkAppears("mark.screen.voice.partial", in: window)
                XCTAssertNotNil(p, "\(size): 前提: 途中の文字の目印が出ている（比べる前に確かめる）")
            }
            let area = areaView.convert(areaView.bounds, to: window)
            try await waitFor { self.findTextField(self.window) != nil }
            let field = try XCTUnwrap(findTextField(window))
            XCTAssertLessThanOrEqual(field.convert(field.bounds, to: window).maxY, area.maxY, "\(size): 入力欄が、キーボードの後ろに出ている")
            window.makeKey()
            XCTAssertTrue(field.becomeFirstResponder(), "前提: 入力欄にカーソルが入る（「キーボードを閉じる」が出る）")
            var barBottom = area.minY
            for id in ["mark.screen.menu", "mark.screen.bell", "mark.screen.keys.handle", "mark.screen.keyboard.hide"] {
                let found = await testMarkAppears(id, in: window)
                let view = try XCTUnwrap(found, "\(size): \(id) が出る")
                let frame = view.convert(view.bounds, to: window)
                XCTAssertGreaterThanOrEqual(frame.minY, area.minY, "\(width)・\(size): \(id) が、画面の上へはみ出している")
                XCTAssertGreaterThanOrEqual(frame.minX, area.minX, "\(width)・\(size): \(id) が、画面の左へはみ出している")
                XCTAssertLessThanOrEqual(frame.maxX, area.maxX, "\(width)・\(size): \(id) が、画面の右へはみ出している")
                if id == "mark.screen.keys.handle" {
                    XCTAssertGreaterThan(frame.minY - barBottom, 30, "\(size): 帯とキーの間に、端末が2行ぶん残らない")
                } else if id != "mark.screen.keyboard.hide" {
                    barBottom = max(barBottom, frame.maxY)
                }
            }
            try await checkKeyWidths(size, "\(width)・\(size)")
            field.resignFirstResponder()
        }
    }

    /// 取得中（「キャンセル」）と知らせを出したまま、5つの組・高さ 178 で載せ直す。「キャンセル」は端末の枠の中にあり、上の帯（≡・ベル）と交わらず、当たりは 44 以上。知らせも、「キャンセル」と交わらない
    func testShortHeightKeepsCancelAndNoticeWhileFetching() async throws {
        _ = app.media.open(source: "a", locator: .path("/x"), kind: .image, name: "s.png", decisionId: nil)
        app.showToast("通知が許可されていません。設定アプリの「通知」→「ikesu」で許可してください")
        for (width, size) in [(750.0, DynamicTypeSize.large), (750, .accessibility5), (451, .large), (451, .accessibility5), (395, .accessibility5)] {
            let areaView = try await mountShortArea(width: width, size: size)
            let area = areaView.convert(areaView.bounds, to: window)
            let cancelFound = await testMarkAppears("mark.mediaProgress.cancel", in: window)
            let cancelView = try XCTUnwrap(cancelFound, "\(width)・\(size): 「キャンセル」が出る")
            let cancel = cancelView.convert(cancelView.bounds, to: window)
            XCTAssertGreaterThanOrEqual(cancel.minY, area.minY, "\(width)・\(size): 「キャンセル」が端末の上へはみ出している")
            XCTAssertLessThanOrEqual(cancel.maxY, area.maxY, "\(width)・\(size): 「キャンセル」が端末の下へはみ出している")
            XCTAssertGreaterThanOrEqual(cancel.height, 43.5, "\(width)・\(size): 「キャンセル」の当たりが 44 より低い（43.5 は小数の誤差の許し）")
            for id in ["mark.screen.menu", "mark.screen.bell"] {
                let found = await testMarkAppears(id, in: window)
                let view = try XCTUnwrap(found, "\(width)・\(size): \(id) が出る")
                let bar = view.convert(view.bounds, to: window)
                XCTAssertFalse(bar.intersects(cancel), "\(width)・\(size): 「キャンセル」が \(id) と交わる")
            }
            // 幅が 600 未満の低い端末は、取得中を優先して知らせを描かない（NoticeLayer の tight）。600 以上の時だけ、知らせを出して並べる
            let toast = await testMarkAppears("mark.screen.toast", in: window)
            if width < 600 {
                XCTAssertNil(toast, "\(width)・\(size): 低い端末で幅が 600 未満の時、知らせは描かない（取得中を優先）")
            } else {
                let noticeView = try XCTUnwrap(toast, "\(width)・\(size): 知らせが出る（取得中と並べて見る）")
                let notice = noticeView.convert(noticeView.bounds, to: window)
                XCTAssertFalse(notice.intersects(cancel), "\(width)・\(size): 知らせが「キャンセル」と交わる")
            }
        }
    }

    /// 取得中の「キャンセル」を、高さ 178 の本物の画面で押すと、取得が止まる（押せない・届かないなら落ちる）
    func testShortHeightCancelWhileFetchingStopsTheFetch() async throws {
        _ = app.media.open(source: "a", locator: .path("/x"), kind: .image, name: "s.png", decisionId: nil)
        _ = try await mountShortArea(width: 750, size: .large)
        guard case .fetching = app.media.state else { return XCTFail("前提: 取得が始まっている") }
        let pressed = await testPress("mediaProgress.cancel", in: window)
        XCTAssertTrue(pressed, "「キャンセル」を押せる")
        try await waitFor {
            if case .fetching = self.app.media.state { return false }
            return true
        }
    }

    /// PC 名の一覧も 📎 の選択も、iPhone では画面の幅いっぱい、広い幅の iPad では標準の大きさのシートで出る（中身の幅に合わせると、iPad で一覧は細長くなり、📎 は上下のボタンが切れた）。一覧には、今見ている PC の印が出る
    func testShortSheetsAreNotNarrow() async throws {
        let m = models!
        window = try mountForTest(ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                             files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                             touch: m.touch, settings: m.settings, pairing: m.pairing, models: m))
        let ready = await testMarkAppears("mark.screen.menu", in: window)
        XCTAssertNotNil(ready)
        app.setMachineListShown(true)
        try await waitFor { (self.window.rootViewController?.presentedViewController?.view.bounds.width ?? 0) > 0 }
        let enough = min(450, window.bounds.width - 40)
        let list = try XCTUnwrap(window.rootViewController?.presentedViewController?.view)
        XCTAssertGreaterThan(list.bounds.width, enough, "一覧のシートが細長い")
        try await waitFor { self.findMark("mark.screen.machine.current", list) }
        app.setMachineListShown(false)
        try await waitFor { self.window.rootViewController?.presentedViewController == nil }
        let clip = try XCTUnwrap(ExtraKeys.rows.joined().first { $0.label == "📎" })
        let number = m.keys.touchDown(clip, y: 0)
        m.keys.touchUp(press: number)
        try await waitFor { (self.window.rootViewController?.presentedViewController?.view.bounds.width ?? 0) > 0 }
        XCTAssertGreaterThan(window.rootViewController?.presentedViewController?.view.bounds.width ?? 0, enough, "📎 のシートが小さい")
        window.rootViewController?.dismiss(animated: false)
    }
}

/// 取得の最初で止める門（試験が「取得中」の知らせを見てから、取得を進める）
@MainActor private final class InstallGate {
    private var open = false
    private var waiting: CheckedContinuation<Void, Never>?
    func wait() async {
        if open { return }
        await withCheckedContinuation { waiting = $0 }
    }
    func close() { open = false }
    func release() {
        open = true
        waiting?.resume()
        waiting = nil
    }
}
