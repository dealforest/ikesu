import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuFeatures

/// 目印（TestMark）と、画面を窓に載せる道具（Mounting）の試験。RootView・場面の取り付けも、ここで見る
@MainActor final class MountingTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = try makeTempFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// 目印を付けた画面を載せると、目印が見つかる。目印を出さない画面では、見つからない（対照）
    func testTestMarkAppearsOnlyWhenPlaced() async throws {
        let marked = try mountForTest(Color.clear.background(TestMark(id: "mark.test.one")))
        let mark1 = await testMarkAppears("mark.test.one", in: marked); XCTAssertNotNil(mark1)
        let plain = try mountForTest(Color.clear)
        let mark2 = await testMarkAppears("mark.test.one", in: plain); XCTAssertNil(mark2, "対照: 目印が無い画面では出ない")
        marked.isHidden = true
        plain.isHidden = true
    }

    /// 目印を付けた部品を出すのをやめると、消えるまで待って true。残っていれば false
    func testTestMarkDisappearsWhenRemoved() async throws {
        let switchModel = MarkSwitch()
        let window = try mountForTest(MarkToggle(model: switchModel))
        let mark3 = await testMarkAppears("mark.test.toggle", in: window); XCTAssertNotNil(mark3)
        switchModel.show = false
        let gone = await testMarkDisappears("mark.test.toggle", in: window)
        XCTAssertTrue(gone)
        window.isHidden = true
    }

    /// 目印を出したままでは、消えたと判定しない（false）
    func testTestMarkStillThereIsNotGone() async throws {
        let window = try mountForTest(Color.clear.background(TestMark(id: "mark.test.still")))
        let mark4 = await testMarkAppears("mark.test.still", in: window); XCTAssertNotNil(mark4)
        let gone = await testMarkDisappears("mark.test.still", in: window)
        XCTAssertFalse(gone)
        window.isHidden = true
    }

    /// RootView: 載せると、中身（mark.root.content）が出る。前面にいる（canConnect が true のまま。裏へ回っていない）
    func testRootViewShowsContentAndStaysForeground() async throws {
        let cover = PrivacyCoverWindow()
        let app = AppModel(makeTestDependencies(cover: cover, secrets: MemorySecrets(),
                                                operateKey: SecureEnclaveOperateKey(secrets: MemorySecrets()),
                                                machinesFile: folder.appendingPathComponent("machines.json"),
                                                mediaRoot: folder))
        let models = ScreenModels(app: app)
        let window = try mountForTest(RootView(app: app, cover: cover, models: models))
        defer {
            cover.hide()
            window.isHidden = true
        }
        let mark5 = await testMarkAppears("mark.root.content", in: window); XCTAssertNotNil(mark5, "中身が出る")
        XCTAssertTrue(app.connections.canConnect, "裏へ回っていない")
    }

    /// RootView の入れ物（root.content）は、中の目印と一緒に見つかる（入れ物が中身を隠さない）
    func testRootViewContainerDoesNotHideItsContent() async throws {
        let cover = PrivacyCoverWindow()
        let app = AppModel(makeTestDependencies(cover: cover, secrets: MemorySecrets(),
                                                operateKey: SecureEnclaveOperateKey(secrets: MemorySecrets()),
                                                machinesFile: folder.appendingPathComponent("machines.json"),
                                                mediaRoot: folder))
        let models = ScreenModels(app: app)
        let window = try mountForTest(RootView(app: app, cover: cover, models: models))
        defer {
            cover.hide()
            window.isHidden = true
        }
        let content = await testMarkAppears("mark.root.content", in: window)
        XCTAssertNotNil(content)
        XCTAssertNotNil(content?.window, "目印が窓の中にある")
    }

    /// 場面への取り付け（覆い・収録の最初の値）が済むまでは、中身を出さない。場面の無い窓では、取り付けは起きない
    func testContentIsHiddenUntilAttachedToAScene() throws {
        let cover = PrivacyCoverWindow()
        let app = AppModel(makeTestDependencies(cover: cover, secrets: MemorySecrets(),
                                                operateKey: SecureEnclaveOperateKey(secrets: MemorySecrets()),
                                                machinesFile: folder.appendingPathComponent("machines.json"),
                                                mediaRoot: folder))
        XCTAssertTrue(try marksWithoutScene(Color.clear.background(TestMark(id: "mark.test.bare"))).contains("mark.test.bare"), "対照: 場面が無くても、描いた物は見つかる")
        let models = ScreenModels(app: app)
        XCTAssertFalse(try marksWithoutScene(RootView(app: app, cover: cover, models: models)).contains("mark.root.content"))
    }

    /// 場面の無い窓に載せて配置し、出た目印の名前を集める
    private func marksWithoutScene<V: View>(_ view: V) throws -> Set<String> {
        let host = UIHostingController(rootView: view.environment(\.scenePhase, .active))
        let window = UIWindow(windowScene: try testWindowScene())
        window.windowScene = nil   // 場面の無い窓にする
        window.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        window.rootViewController = host
        window.isHidden = false
        window.layoutIfNeeded()
        XCTAssertNil(window.windowScene)
        defer { window.isHidden = true }
        var found: Set<String> = []
        var stack: [UIView] = [host.view]
        while let v = stack.popLast() {
            if let id = v.accessibilityIdentifier { found.insert(id) }
            stack.append(contentsOf: v.subviews)
        }
        return found
    }

    /// 場面の作り直し: 2つ目の RootView を別の窓に載せると、新しい場面でも取り付けが済んで中身が出る
    func testRecreatedSceneShowsContentAgain() async throws {
        let cover = PrivacyCoverWindow()
        let app = AppModel(makeTestDependencies(cover: cover, secrets: MemorySecrets(),
                                                operateKey: SecureEnclaveOperateKey(secrets: MemorySecrets()),
                                                machinesFile: folder.appendingPathComponent("machines.json"),
                                                mediaRoot: folder))
        let models = ScreenModels(app: app)
        let first = try mountForTest(RootView(app: app, cover: cover, models: models))
        let mark6 = await testMarkAppears("mark.root.content", in: first); XCTAssertNotNil(mark6)
        let second = try mountForTest(RootView(app: app, cover: cover, models: models))
        defer {
            cover.hide()
            first.isHidden = true
            second.isHidden = true
        }
        let mark7 = await testMarkAppears("mark.root.content", in: second); XCTAssertNotNil(mark7, "新しい場面でも、取り付けが済んで中身が出る")
        // 窓が明るくても、作り直した根は暗く、列の印は dark（DarkChrome を RootView から外すと、ここで落ちる）
        second.overrideUserInterfaceStyle = .light
        let dark = await testTextAppears("mark.screen.column.scheme", equal: "dark", in: second)
        XCTAssertTrue(dark, "窓が明るくても、作り直した根の列は暗い")
        XCTAssertEqual(second.rootViewController?.overrideUserInterfaceStyle, .dark, "作り直した根は dark")
    }

    /// 場面の状態の変換（OS の値を3つに変える、ただ1つの所）
    func testCaptureStateMapping() throws {
        XCTAssertEqual(SceneProbe.captureState(.inactive), .inactive)
        XCTAssertEqual(SceneProbe.captureState(.active), .active)
        XCTAssertEqual(SceneProbe.captureState(.unspecified), .unknown)
        let unknown = try XCTUnwrap(UISceneCaptureState(rawValue: 7), "SDK に無い値を作れる（確かめる）")
        XCTAssertEqual(SceneProbe.captureState(unknown), .unknown, "知らない値は不明")
    }

    /// C3: 裏の状態で付いた（通知で起こされた）時は、つながない（前面の印を立てない）。前面で付いた時は、今の起動と同じ（前面になる）
    func testC3AttachInBackgroundLeavesConnectionsAlone() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        for (background, foreground) in [(true, false), (false, true)] {
            let cover = PrivacyCoverWindow()
            let app = AppModel(makeTestDependencies(cover: cover, secrets: MemorySecrets(),
                                                    operateKey: SecureEnclaveOperateKey(secrets: MemorySecrets()),
                                                    machinesFile: folder.appendingPathComponent("c3-\(background).json"),
                                                    mediaRoot: folder))
            RootView.attach(background: background, capture: .unknown, to: app)
            XCTAssertEqual(app.connections.canConnect, foreground, "background: \(background)")
            cover.hide()
        }
    }

    /// C4: 場面の状態の値。裏と、まだ付いていない時は裏として扱い、前面の2つは前面として扱う
    func testC4IsBackgroundReadsTheActivationState() {
        XCTAssertTrue(RootView.isBackground(.background))
        XCTAssertTrue(RootView.isBackground(.unattached))
        XCTAssertFalse(RootView.isBackground(.foregroundActive))
        XCTAssertFalse(RootView.isBackground(.foregroundInactive))
    }
}

/// 目印を出すかどうかの持ち主（試験の中だけで使う）
@MainActor @Observable final class MarkSwitch {
    var show = true
}

/// 目印を出したり消したりする見本（試験の中だけで使う）
private struct MarkToggle: View {
    let model: MarkSwitch
    var body: some View {
        Color.clear.background {
            if model.show {
                TestMark(id: "mark.test.toggle")
            }
        }
    }
}
