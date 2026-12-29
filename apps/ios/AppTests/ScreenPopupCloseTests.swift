import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink

/// 小さな一覧（PC の帯の長押し）が、画面の配線で閉じる2つの条件を、本物の ScreenView で見る: 端末の知らせ（ビューア）が出た時・幅が変わった時（回転・分割）。
@MainActor final class ScreenPopupCloseTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var models: ScreenModels!
    private var window: UIWindow!
    private var link: FakeLink!
    private var widthBox: WidthBox!

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        link = try await addOperableWithScreen(app, w, "a", terminal: FakeTerminal(w.rec))
        _ = try await addOperable(app, w, machineOf("b"))   // 2台（一覧で替えられる）
        models = ScreenModels(app: app)
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        models = nil
        world = nil
        app = nil
    }

    /// 画面を載せる。wide = true なら、幅の区分を広く固定して載せる（横に並ぶパネルの試験。どの端末でも同じ）。ほかは、端末の幅のまま
    private func mountScreen(wide: Bool = false) throws {
        let m = models!
        let screen = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        if wide {
            widthBox = WidthBox()
            widthBox.width = .regular
            window = try mountForTest(WidthHost(box: widthBox, content: screen.background(DarkChrome())))
        } else {
            window = try mountForTest(screen.background(DarkChrome()))
        }
    }

    private func layerIsUp() -> Bool { !findMarks("mark.screen.popup.layer", in: window).isEmpty }

    /// 端末の知らせ（ビューア）が出たら、小さな一覧は閉じる
    func testViewerNoticeClosesThePopup() async throws {
        try mountScreen()
        app.openMachinePopup()
        let shown = await waitUntil { self.layerIsUp() }
        XCTAssertTrue(shown, "前提: 小さな一覧が出る")
        models.viewer.linkBlocked()
        let closed = await waitUntil { !self.layerIsUp() }
        XCTAssertTrue(closed, "ビューアの知らせが出ると、小さな一覧は閉じる")
        XCTAssertFalse(app.ui.machinePopupShown)
    }

    /// 広い幅で判断のパネルが横に並んでいる時、小さな一覧が出ている間だけ、パネルの上に受ける面がある（外押しが、パネルへ抜けない）。
    /// AdaptiveLayout を、広い幅の箱の中に直接載せて見る（パネルの中身は見ない。受ける面の出し入れだけを見る）
    func testWidePanelGetsAScrimOnlyWhilePopupIsUp() async throws {
        let m = models!
        let box = WidthBox()
        box.width = .regular
        widthBox = box
        window = try mountForTest(WidthHost(box: box, content: Color.black
            .modifier(AdaptiveLayout(app: app, screen: m.screen, panel: Color.red))
            .background(DarkChrome())))
        app.setDecisionsShown(true, byUser: false)
        try await waitFor { !self.app.ui.compactWidth && self.app.ui.showDecisions }
        app.openMachinePopup()
        XCTAssertTrue(app.ui.machinePopupShown, "前提: 小さな一覧が出る（横に並ぶパネルの時は出る）")
        try await waitFor { !findMarks("mark.screen.popup.panelscrim", in: self.window).isEmpty }
        app.closeMachinePopup()
        try await waitFor { findMarks("mark.screen.popup.panelscrim", in: self.window).isEmpty }
        XCTAssertTrue(app.ui.showDecisions, "閉じただけで、パネルは出たまま")
    }

    /// 小さな一覧が出ている間は、外付けキーを PC へ送る第一応答者（HardwareKeyController）が名乗らない。閉じると、また名乗る
    func testPopupTakesTheHardwareKeysAwayUntilItCloses() async throws {
        try mountScreen()
        // キーの試験と同じ順: 画面の入口と部品が出てから、PC が画面を開いた（screen_opened）と答える。先に答えると、画面の開く依頼に届かない
        let menu = await testMarkAppears("mark.screen.menu", in: window)
        XCTAssertNotNil(menu, "画面の入口（メニューの目印）が出る")
        let present = await waitUntil { self.keyController() != nil }
        XCTAssertTrue(present, "画面の中に、外付けキーの部品（HardwareKeyController）がある")
        try await waitFor { self.link.sent.contains { $0["type"]?.stringValue == "screen_open" } }
        link.emit(.message(jmsg("screen_opened", ["screen": .int(1), "terminal_reply": .bool(false)])))
        try await waitFor { self.app.screen.screenId == 1 }
        try await waitFor { self.keyController()?.canBecomeFirstResponder == true }   // 前提: 画面が操作できる
        app.openMachinePopup()
        try await waitFor { self.keyController()?.canBecomeFirstResponder == false }
        app.closeMachinePopup()
        try await waitFor { self.keyController()?.canBecomeFirstResponder == true }
    }

    /// 画面の中の HardwareKeyController を、窓の部品の次の応答者から探す（ScreenView に置かれたものそのもの）
    private func keyController() -> HardwareKeyController? {
        func find(_ view: UIView) -> HardwareKeyController? {
            if let c = view.next as? HardwareKeyController { return c }
            for sub in view.subviews {
                if let c = find(sub) { return c }
            }
            return nil
        }
        return find(window)
    }

    /// 幅が変わった（回転・分割）時は、小さな一覧は閉じる（位置を合わせ直さない）
    func testWidthChangeClosesThePopup() async throws {
        try mountScreen()
        app.openMachinePopup()
        let shown = await waitUntil { self.layerIsUp() }
        XCTAssertTrue(shown, "前提: 小さな一覧が出る")
        app.ui.compactWidth.toggle()
        let closed = await waitUntil { !self.layerIsUp() }
        XCTAssertTrue(closed, "幅が変わると、小さな一覧は閉じる")
        XCTAssertFalse(app.ui.machinePopupShown)
    }
}
