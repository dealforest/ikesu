import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuProtocol
import IkesuLink
import IkesuFeatures

/// 覆いの窓（設計 7.1）。本物の窓を、今の場面に付けて試す。通知は投稿しない（AppModel.scenePhaseChanged を呼ぶ）
@MainActor final class PrivacyCoverWindowTests: XCTestCase {
    private var folder: URL!
    private var scene: UIWindowScene!

    override func setUp() async throws {
        folder = try makeTempFolder()
        scene = try testWindowScene()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeApp(_ cover: PrivacyCoverWindow) -> AppModel {
        AppModel(makeTestDependencies(cover: cover, secrets: MemorySecrets(),
                                      operateKey: SecureEnclaveOperateKey(secrets: MemorySecrets()),
                                      machinesFile: folder.appendingPathComponent("machines.json"),
                                      mediaRoot: folder))
    }

    /// 覆いの窓は、この場面の窓のうち、覆いの窓の level に当たるもの
    private func coverWindows() -> [UIWindow] {
        scene.windows.filter { $0.windowLevel.rawValue == UIWindow.Level.alert.rawValue + 1 }
    }

    /// 作った時は隠れている。show で出て、hide で隠れる
    func testStartsHiddenAndShowsAndHides() throws {
        let cover = PrivacyCoverWindow()
        cover.attach(to: scene)
        let window = try XCTUnwrap(cover.window)
        XCTAssertTrue(window.isHidden)
        XCTAssertFalse(cover.isShown)
        cover.show(message: nil)
        XCTAssertFalse(window.isHidden)
        XCTAssertTrue(cover.isShown)
        cover.hide()
        XCTAssertTrue(window.isHidden)
        XCTAssertFalse(cover.isShown)
    }

    /// 前面でなくなった知らせから戻った時には、もう覆い終えている（次の順番を待たない。待つと、切り替え画面の画像に中身が写りうる）
    func testCoverIsShownBeforeTheSceneNoticeReturns() async throws {
        for phase in [ScenePhase.inactive, .background] {
            let cover = PrivacyCoverWindow()
            cover.attach(to: scene)
            let app = makeApp(cover)
            app.sceneAttached(capture: .inactive)
            app.start()
            RootView.forward(.active, to: app)
            XCTAssertFalse(cover.isShown, "前提: 前面では、覆いが無い")
            RootView.forward(phase, to: app)   // ここから下に await は無い
            XCTAssertTrue(cover.isShown, "\(phase)")
            XCTAssertEqual(cover.window?.isHidden, false, "\(phase)")
            cover.hide()
        }
    }

    /// 場面の作り直し: 出したまま attach をもう一度 → 窓は1つで、出たまま
    func testReattachKeepsOneWindowAndShownState() throws {
        let cover = PrivacyCoverWindow()
        cover.attach(to: scene)
        cover.show(message: "画面の収録中は表示しません")
        let old = try XCTUnwrap(cover.window)
        cover.attach(to: scene)
        XCTAssertTrue(cover.isShown)
        XCTAssertFalse(old === cover.window, "前の場面の窓は捨てて、作り直す")
        XCTAssertTrue(old.isHidden, "前の窓は隠す")
        XCTAssertEqual(coverWindows().filter { $0 === cover.window }.count, 1)
        XCTAssertFalse(try XCTUnwrap(cover.window).isHidden)
        XCTAssertEqual(cover.message, "画面の収録中は表示しません")
        cover.hide()
    }

    /// 覆いの窓は、キーの窓にならない
    func testCoverIsNotKeyWindow() throws {
        let cover = PrivacyCoverWindow()
        cover.attach(to: scene)
        cover.show(message: nil)
        XCTAssertFalse(try XCTUnwrap(cover.window).isKeyWindow)
        cover.hide()
    }

    /// AppModel の流れ: 最初は覆う → 前面で、収録していない（inactive）なら外す → 収録中（active）で出す（文つき）→ 不明（unknown）で出す → 収録していない（inactive）で外す
    func testAppModelDrivesCoverThroughSceneAndCapture() async throws {
        let cover = PrivacyCoverWindow()
        cover.attach(to: scene)
        let app = makeApp(cover)
        app.sceneAttached(capture: .inactive)
        XCTAssertTrue(cover.isShown, "最初は覆う")
        app.start()
        await app.scenePhaseChanged(.active)
        XCTAssertFalse(cover.isShown, "前面で、収録していない → 覆いを外す")
        XCTAssertTrue(try XCTUnwrap(cover.window).isHidden, "外した時は窓も隠れている")

        app.captureStateChanged(.active)
        XCTAssertTrue(cover.isShown, "収録中は覆う")
        XCTAssertEqual(cover.message, "画面の収録中は表示しません")

        app.captureStateChanged(.unknown)
        XCTAssertTrue(cover.isShown, "分からない間も覆う")
        XCTAssertEqual(cover.message, "画面の状態を確かめています")

        app.captureStateChanged(.inactive)
        XCTAssertFalse(cover.isShown, "収録していない・前面 → 外す")
        cover.hide()
    }

    /// 窓の並び: 覆いの窓が、シート・全画面・共有シートを出した窓より上（いちばん上）にある。できなければ、このタスクを止めて報告する
    func testCoverIsAboveSheetFullScreenAndShareSheet() async throws {
        let cover = PrivacyCoverWindow()
        cover.attach(to: scene)
        cover.show(message: "試験")
        defer { cover.hide() }
        let host = try mountForTest(SheetHostView(kind: .sheet))
        defer { host.isHidden = true }
        let mark = await testMarkAppears("mark.test.sheet", in: host)
        XCTAssertNotNil(mark, "シートが出ている")
        let top = scene.windows.filter { !$0.isHidden }.max { $0.windowLevel < $1.windowLevel }
        XCTAssertTrue(top === cover.window, "覆いがいちばん上")
    }

    /// 全画面（fullScreenCover）でも、覆いがいちばん上
    func testCoverIsAboveFullScreenCover() async throws {
        let cover = PrivacyCoverWindow()
        cover.attach(to: scene)
        cover.show(message: "試験")
        defer { cover.hide() }
        let host = try mountForTest(SheetHostView(kind: .fullScreen))
        defer { host.isHidden = true }
        let mark1 = await testMarkAppears("mark.test.sheet", in: host); XCTAssertNotNil(mark1)
        let top = scene.windows.filter { !$0.isHidden }.max { $0.windowLevel < $1.windowLevel }
        XCTAssertTrue(top === cover.window)
    }

    /// 共有シート（UIActivityViewController）を出した状態でも、覆いがいちばん上
    func testCoverIsAboveShareSheet() async throws {
        let cover = PrivacyCoverWindow()
        cover.attach(to: scene)
        cover.show(message: "試験")
        defer { cover.hide() }
        let host = try mountForTest(Color.clear)
        defer { host.isHidden = true }
        let root = try XCTUnwrap(host.rootViewController)
        root.loadViewIfNeeded()
        host.makeKeyAndVisible()
        let share = UIActivityViewController(activityItems: ["試験"], applicationActivities: nil)
        // 共有シートを出す前に、同じ窓で別の画面を1回出して閉じる。そうしないと、共有シートが出たかどうかを、この窓の上で確かめられない
        let warmUp = UIViewController()
        root.present(warmUp, animated: false)
        let warmShown = await waitForPresentation(of: root)
        XCTAssertTrue(warmShown, "準備の表示が出る")
        warmUp.dismiss(animated: false)
        root.present(share, animated: false)
        let presented = await waitForPresentation(of: root)
        XCTAssertTrue(presented, "共有シートが出ている")
        let top = scene.windows.filter { !$0.isHidden }.max { $0.windowLevel < $1.windowLevel }
        XCTAssertTrue(top === cover.window)
        share.dismiss(animated: false)
    }

    /// 出ているのを、状態で待つ（上限1秒）
    private func waitForPresentation(of vc: UIViewController) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(1)
        while vc.presentedViewController == nil {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }
}

/// シート・全画面を、目印つきで出す見本（試験の中だけで使う）
private struct SheetHostView: View {
    enum Kind { case sheet, fullScreen }
    let kind: Kind
    @State private var shown = true
    var body: some View {
        Color.clear
            .sheet(isPresented: kind == .sheet ? $shown : .constant(false)) {
                Text("試験のシート").background(TestMark(id: "mark.test.sheet"))
            }
            .fullScreenCover(isPresented: kind == .fullScreen ? $shown : .constant(false)) {
                Text("試験の全画面").background(TestMark(id: "mark.test.sheet"))
            }
    }
}
