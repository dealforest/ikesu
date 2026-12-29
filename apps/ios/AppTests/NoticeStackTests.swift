import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink

/// 端末の下の端の置き場所（NoticeStackLayout）: 知らせ・取得中・送っている間の文・途中の文字の並びと、枠・重なりの試験
@MainActor final class NoticeStackTests: XCTestCase {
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

    /// 本物の ScreenView を、指定の大きさと文字の大きさで窓に載せる
    private func mount(width: CGFloat, height: CGFloat, category: UIContentSizeCategory, orientation: Orientation? = nil) throws -> UIWindow {
        let m = models!
        let screen = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        // 向きは、窓の寸法と、同じ縦の大きさの区分（compact = 横向きの iPhone）を、一緒に変える
        let w = try mountForTest(Turning(box: orientation ?? Orientation(), content: screen), category: category)
        w.frame = CGRect(x: 0, y: 0, width: width, height: height)
        w.layoutIfNeeded()
        window = w
        return w
    }

    private func findTextField(_ view: UIView) -> UITextField? {
        if let field = view as? UITextField { return field }
        return view.subviews.lazy.compactMap { self.findTextField($0) }.first
    }

    private func findTerminalHostView(_ view: UIView) -> UIView? {
        if view is TerminalHostView { return view }
        for child in view.subviews {
            if let found = findTerminalHostView(child) { return found }
        }
        return nil
    }

    private func frameIn(_ view: UIView) -> CGRect { view.convert(view.bounds, to: window) }

    private func terminalRect() throws -> CGRect {
        let term = try XCTUnwrap(findTerminalHostView(window), "端末がある")
        return term.convert(term.bounds, to: window)
    }

    /// 録音を始め、途中の文字を出す（目印が出るまで）
    private func startPartial(_ text: String) async throws -> CGRect {
        models.voice.startForScreen(restoreToInputLine: { _ in })
        let recording = await settle { self.models.voice.state == .recording }
        XCTAssertTrue(recording, "前提: 録音が始まった")
        world.speech.partial(text)
        let mark = await testMarkAppears("mark.screen.voice.partial", in: window)
        return frameIn(try XCTUnwrap(mark, "前提: 途中の文字が出ている"))
    }

    /// 送っている間の文を出す（取り込みを止めたまま。終わるまで待たない）
    private func startFileProgress() throws -> Task<Void, Never> {
        let target = try XCTUnwrap(models.files.begin())
        return Task {
            await self.models.files.picked(target: target, name: "a.jpg", fileExtension: "jpg", load: { () async -> Data? in
                try? await Task.sleep(for: .seconds(600))
                return nil
            })
        }
    }

    /// 取得中の表示（「キャンセル」の付いた物）を出す。取り終えない取得を始める
    private func startMediaProgress() {
        _ = app.media.open(source: "a", locator: .path("/x"), kind: .image, name: "s.png", decisionId: nil)
    }

    // MARK: 知らせも取得中も無い時、途中の文字は端末の下端に付く（直す前は、知らせ用の余白の 16pt と隙間 6pt が上に浮いていた）

    func testPartialSitsOnTheTerminalBottomWithoutNotice() async throws {
        _ = try mount(width: 390, height: 844, category: .large)
        try await waitFor { self.findTextField(self.window) != nil }
        let partial = try await startPartial("途中の文")
        let term = try terminalRect()
        XCTAssertEqual(partial.maxY, term.maxY, accuracy: 1, "知らせも取得中も無い時、途中の文字の下端が端末の下端に付いていない（途中の文字 \(partial.maxY)、端末 \(term.maxY)）")
    }

    // MARK: 設定を開いて閉じた後、上の行たちの位置は、開く前と同じに戻る（知らせが消えた後）

    func testLowerLinesKeepTheirPlaceAfterSettingsCloses() async throws {
        _ = try mount(width: 390, height: 844, category: .large)
        try await waitFor { self.findTextField(self.window) != nil }
        let before = try await startPartial("途中の文")
        app.showToast("設定を開いて閉じる試験")
        _ = await testMarkAppears("mark.screen.toast", in: window)
        app.openSettings()
        _ = await testMarkAppears("mark.screen.toast", in: window)
        app.closeSettings()
        world.clock.advance(by: .seconds(4))
        let gone = await testMarkDisappears("mark.screen.toast", in: window)
        XCTAssertTrue(gone, "前提: 知らせが消えた")
        let afterMark = await testMarkAppears("mark.screen.voice.partial", in: window)
        let after = frameIn(try XCTUnwrap(afterMark, "途中の文字が出ている"))
        XCTAssertEqual(after.maxY, before.maxY, accuracy: 1, "設定を開いて閉じた後、途中の文字の下端が変わった（前 \(before.maxY)、後 \(after.maxY)）")
        XCTAssertEqual(after.minY, before.minY, accuracy: 1, "設定を開いて閉じた後、途中の文字の上端（高さの上限）が変わった（前 \(before.minY)、後 \(after.minY)）")
    }

    // MARK: 短い知らせは、端末の中心に出る

    func testShortNoticeIsCentredOnTheTerminal() async throws {
        _ = try mount(width: 390, height: 844, category: .large)
        try await waitFor { self.findTextField(self.window) != nil }
        app.showToast("短い知らせ")
        window.layoutIfNeeded()
        let toastMark = await testMarkAppears("mark.screen.toast", in: window)
        let toast = frameIn(try XCTUnwrap(toastMark, "知らせが出ている"))
        let term = try terminalRect()
        XCTAssertEqual(toast.midX, term.midX, accuracy: 1, "短い知らせの中心が端末の中心にない（知らせ \(toast.midX)、端末 \(term.midX)）")
    }

    // MARK: 知らせ・取得中・進み・途中の文字の4つを同時に。全部が端末の枠の中に入り、互いに重ならない。最大の文字で落ちてよいのは、進みの2行目 → 途中の文字 → 進みの順

    func testFourItemsPortraitStandard() async throws { try await checkFourItems(width: 390, height: 844, category: .large, requireAll: true) }
    func testFourItemsPortraitMax() async throws { try await checkFourItems(width: 390, height: 844, category: .accessibilityExtraExtraExtraLarge) }
    func testFourItemsLandscapeStandard() async throws { try await checkFourItems(width: 844, height: 390, category: .large) }
    func testFourItemsLandscapeMax() async throws { try await checkFourItems(width: 844, height: 390, category: .accessibilityExtraExtraExtraLarge) }

    /// `requireAll`: 縦・標準では、途中の文字と進みも必ず出る（無いと落ちる）。横・最大などは端末が低く、残りの高さが 0 で出ない時があるので、出た物だけを見る
    private func checkFourItems(width: CGFloat, height: CGFloat, category: UIContentSizeCategory, requireAll: Bool = false) async throws {
        let box = Orientation()
        box.compact = width > height   // 横向きは、縦の区分が compact（横向きの iPhone）
        _ = try mount(width: width, height: height, category: category, orientation: box)
        try await waitFor { self.findTextField(self.window) != nil }
        _ = try await startPartial("途中の文字の例")
        let progress = try startFileProgress()
        defer { progress.cancel() }
        startMediaProgress()
        app.showToast("通知が許可されていません。設定アプリの「通知」→「ikesu」で許可してください")
        let toastFound = await testMarkAppears("mark.screen.toast", in: window)
        let mediaFound = await testMarkAppears("mark.media.progress", in: window)
        _ = try XCTUnwrap(toastFound, "知らせが出ている")
        _ = try XCTUnwrap(mediaFound, "取得中が出ている")
        window.layoutIfNeeded()
        let term = try terminalRect()
        // 知らせと取得中は必ず出る（落ちない）
        let toastView = try XCTUnwrap(findMarks("mark.screen.toast", in: window).first, "知らせの目印")
        let mediaView = try XCTUnwrap(findMarks("mark.media.progress", in: window).first, "取得中の目印")
        var items: [(String, CGRect)] = [("知らせ", frameIn(toastView)), ("取得中", frameIn(mediaView))]
        for (name, id) in [("途中の文字", "mark.screen.voice.partial"), ("進み", "mark.screen.fileProgress")] {
            let found = await testMarkAppears(id, in: window)
            if requireAll {
                let view = try XCTUnwrap(found, "\(name) が出る（縦・標準では4項目すべて出る）")
                items.append((name, frameIn(view)))
            } else if let view = found {
                items.append((name, frameIn(view)))
            }
        }
        for (name, rect) in items {
            XCTAssertTrue(term.contains(rect), "\(name) が端末の枠の外へ出ている（\(rect)、端末 \(term)）")
        }
        if let field = findTextField(window) {
            let input = frameIn(field)
            for (name, rect) in items {
                XCTAssertFalse(rect.intersects(input), "\(name) が入力欄と重なる（\(rect)、入力欄 \(input)）")
            }
        }
        // 上の帯（≡・PC 名・ベル）と交わらない。「キャンセル」の当たりは 44 以上
        for id in ["mark.screen.menu", "mark.screen.bell"] {
            if let bar = findMarks(id, in: window).first {
                let barRect = frameIn(bar)
                for (name, rect) in items {
                    XCTAssertFalse(rect.intersects(barRect), "\(name) が上の帯（\(id)）と重なる（\(rect)、帯 \(barRect)）")
                }
            }
        }
        let cancelView = try XCTUnwrap(findMarks("mark.mediaProgress.cancel", in: window).first, "「キャンセル」の目印")
        XCTAssertGreaterThanOrEqual(frameIn(cancelView).height, 43.5, "「キャンセル」の当たりが 44 より低い（小数の誤差 0.5 までは許す）（\(frameIn(cancelView))）")
        for i in 0..<items.count {
            for j in (i + 1)..<items.count {
                XCTAssertFalse(items[i].1.intersects(items[j].1), "\(items[i].0) と \(items[j].0) が重なる（\(items[i].1)、\(items[j].1)）")
            }
        }
    }

    /// 取得中の右端が、知らせの左端より左（横に並んでいる）。どちらかの目印が無ければ false
    private func mediaIsBesideToast() -> Bool {
        guard let media = findMarks("mark.media.progress", in: window).first,
              let toast = findMarks("mark.screen.toast", in: window).first else { return false }
        return frameIn(media).maxX <= frameIn(toast).minX
    }

    /// 長い知らせ（全文では端末に入らない）でも、知らせの下端は端末の下端から 8 上にあり、上端は端末の中に残る（縁を 0 にして、下の段にくっつけない）
    func testLongNoticeKeepsItsEdgeOffTheKeys() async throws {
        _ = try mount(width: 390, height: 844, category: .accessibilityExtraExtraExtraLarge)
        try await waitFor { self.findTextField(self.window) != nil }
        app.showToast(String(repeating: "通知が許可されていません。設定アプリの「通知」→「ikesu」で許可してください。", count: 6))
        let shown = await testMarkAppears("mark.screen.toast", in: window)
        let toastView = try XCTUnwrap(shown, "前提: 長い知らせが出ている")
        window.layoutIfNeeded()
        let term = try terminalRect()
        let toast = frameIn(toastView)
        XCTAssertEqual(term.maxY - toast.maxY, 8, accuracy: 0.5, "知らせの下端と端末の下端の間が 8（0 なら、下の段にくっつく）")
        XCTAssertGreaterThanOrEqual(toast.minY, term.minY, "知らせの上端が、端末の外へ出ている")
    }

    /// 形の値の表: 高さ・幅・文字・取得中・知らせの全部の組で、選んだ形が高さに入る（入らない時は、知らせを隠す）。
    /// 44 未満と、ボタンが入らない高さは入らなくてよい（取得中が上の帯へ重なる事を許す。DESIGN.md）
    func testNoticeFormFitsTheHeight() {
        let sizes: [(name: String, title: CGFloat, note: CGFloat, button: CGFloat)] = [
            ("標準", 22, 20, 44),
            ("accessibility1", 30, 26, 60),
        ]
        for size in sizes {
            for height in [43, 44, 99, 100, 101, 130, 140] as [CGFloat] {
                for wide in [false, true] {
                    for lowArea in [false, true] {
                        for fetching in [false, true] {
                            for toast in [false, true] {
                                let form = NoticeForm.resolve(height: height, wide: wide, lowArea: lowArea, fetching: fetching, toast: toast,
                                                              titleLine: size.title, noteLine: size.note, button: size.button)
                                let label = "\(size.name)・高さ \(height)・幅 \(wide ? 600 : 599)・低い場所 \(lowArea)・取得中 \(fetching)・知らせ \(toast)"
                                if !wide { XCTAssertFalse(form.sideBySide, "\(label): 幅が 600 未満で横に並べた") }
                                guard height >= max(44, size.button) else { continue }
                                let card: CGFloat = fetching ? (form.row ? (form.flat ? size.button : size.button + 12) : 24 + size.title + 4 + size.button) : 0
                                let notice: CGFloat = toast && form.showsToast ? size.note + 16 : 0
                                let needed = form.sideBySide ? max(card, notice) : card + (notice > 0 && card > 0 ? 8 + notice : notice)
                                XCTAssertLessThanOrEqual(needed, height, "\(label): 選んだ形が高さに入らない（要る \(needed)）")
                            }
                        }
                    }
                }
            }
        }
    }

    /// 提案の寸法の整え: 無い・無限・負は 0、普通の値はそのまま
    func testFiniteProposalValues() {
        XCTAssertEqual(NoticeStackLayout.finite(nil), 0)
        XCTAssertEqual(NoticeStackLayout.finite(.infinity), 0)
        XCTAssertEqual(NoticeStackLayout.finite(-5), 0)
        XCTAssertEqual(NoticeStackLayout.finite(30), 30)
    }

    /// 縦 → 横 → 縦に回しても、「キャンセル」は同じ部品のまま（作り直されない。押している途中の指が外れない）。横では、取得中と知らせが横に並ぶのを待ってから比べる
    func testCancelButtonIsKeptWhenTheWindowTurns() async throws {
        let box = Orientation()
        _ = try mount(width: 390, height: 844, category: .large, orientation: box)
        try await waitFor { self.findTextField(self.window) != nil }
        startMediaProgress()
        app.showToast("通知が許可されていません。設定アプリの「通知」→「ikesu」で許可してください")
        let shown = await testMarkAppears("mark.media.progress", in: window)
        XCTAssertNotNil(shown, "前提: 取得中が出ている")
        let before = try XCTUnwrap(findMarks("mark.mediaProgress.cancel", in: window).first, "前提: 「キャンセル」の目印")
        for (w, h, compact) in [(844.0, 390.0, true), (390.0, 844.0, false)] {
            box.compact = compact
            window.frame = CGRect(x: 0, y: 0, width: w, height: h)
            window.layoutIfNeeded()
            if compact {
                // 横に並んだ（取得中の右端が、知らせの左端より左）のを、状態を見て待つ。並ばなければ、ここで落ちる
                try await waitFor { self.mediaIsBesideToast() }
            }
            let after = await testMarkAppears("mark.mediaProgress.cancel", in: window)
            XCTAssertTrue(after === before, "\(w)×\(h): 「キャンセル」の部品が作り直された")
        }
    }
}

/// 向き（縦の大きさの区分）を、窓を載せたまま変える箱。横向きの iPhone は compact
@MainActor @Observable final class Orientation {
    var compact = false
}

/// 向きの区分を、中身へ環境として渡す（窓の寸法と一緒に変えて、横向きの形を取らせる）
private struct Turning<Content: View>: View {
    let box: Orientation
    let content: Content
    var body: some View {
        content.environment(\.verticalSizeClass, box.compact ? .compact : .regular)
    }
}
