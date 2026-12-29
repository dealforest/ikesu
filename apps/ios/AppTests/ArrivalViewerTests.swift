import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink

/// 押せる知らせと、ビューア・動画の確かめ（openingOrShown）の関係。出ている間は描かず読まず、閉じた後に1回だけ読む
@MainActor final class ArrivalViewerTests: XCTestCase {
    private var window: UIWindow?
    private var cover: PrivacyCoverWindow?
    private var spoken: [String] = []
    private var savedAnnounce: ((String) -> Void)?

    override func setUp() async throws {
        savedAnnounce = NoticeAnnounce.send
        NoticeAnnounce.send = { [weak self] text in self?.spoken.append(text) }
    }

    override func tearDown() async throws {
        NoticeAnnounce.send = savedAnnounce ?? { _ in }
        window?.isHidden = true
        window = nil
        cover = nil
    }

    /// 行が出るまで、短く待つ（出ない時は nil）
    private func until<T>(_ check: () -> T?) async -> T? {
        for _ in 0..<200 {
            if let value = check() { return value }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return nil
    }

    /// PC A を操作できる状態にし、覆いを外し、画面（ルート）を出す
    private func uncoveredRoot() async throws -> (ViewerRig, ScreenModels) {
        let rig = try await makeRig(probe: FakeVideoProbe(hold: true))
        rig.app.sceneAttached(capture: .inactive)
        await rig.app.scenePhaseChanged(.active)
        let models = ScreenModels(app: rig.app, probe: rig.probe)
        let cover = PrivacyCoverWindow()
        self.cover = cover
        window = try mountForTest(RootView(app: rig.app, cover: cover, models: models))
        _ = await testMarkAppears("mark.screen.menu", in: window!)
        return (rig, models)
    }

    /// ビューアが出ている間は、押せる知らせを描かず読まない。閉じると、行が出て1回だけ読まれる
    func testArrivalWaitsWhileAnImageViewerIsOpenAndIsReadOnceAfterItCloses() async throws {
        let (rig, models) = try await uncoveredRoot()
        _ = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes)
        let opened = await until { models.viewer.hasContent ? true : nil }
        XCTAssertNotNil(opened, "（前提）画像のビューアが出ている")
        rig.app.showArrival(source: "A", id: "A~x1", count: 1, heading: "題A")
        let line = try XCTUnwrap(rig.app.ui.arrival).line(readable: rig.app.connections.canReadBody(source: "A"))
        let absent = await testMarkStaysAbsent("mark.screen.arrival", for: .seconds(1), in: window!)
        XCTAssertTrue(absent, "ビューアの間は、行を描かない")
        XCTAssertEqual(spoken.filter { $0 == line }.count, 0, "ビューアの間は、読まない")
        models.viewer.close()
        let back = await testMarkAppears("mark.screen.arrival", in: window!)
        XCTAssertNotNil(back, "閉じたら、行が出る")
        window?.layoutIfNeeded()
        XCTAssertEqual(spoken.filter { $0 == line }.count, 1, "閉じた後に1回だけ読む")
    }

    /// 動画の確かめの間（準備の最中）は、押せる知らせを描かず読まない。確かめが失敗して保存だけの表示になっても、閉じれば出る
    func testArrivalWaitsWhileAVideoIsCheckedAndComesBackWhenTheCheckFailsAndItCloses() async throws {
        let (rig, models) = try await uncoveredRoot()
        rig.probe.setAnswer(playable: false, seconds: 0)   // 確かめは再生できないと答える
        _ = try await fetch(rig, kind: "video", mime: "video/mp4", name: "v.mp4", bytes: videoBytes, asked: .video)   // 取り終える（確かめは返事を待ったまま）
        let checking = await until { rig.probe.calls == 1 ? true : nil }
        XCTAssertNotNil(checking, "（前提）確かめが始まった（まだ返事はしていない）")
        rig.app.showArrival(source: "A", id: "A~x1", count: 1, heading: "題A")
        let line = try XCTUnwrap(rig.app.ui.arrival).line(readable: rig.app.connections.canReadBody(source: "A"))
        let absent = await testMarkStaysAbsent("mark.screen.arrival", for: .seconds(1), in: window!)
        XCTAssertTrue(absent, "確かめの間は、行を描かない")
        XCTAssertEqual(spoken.filter { $0 == line }.count, 0, "確かめの間は、読まない")
        rig.probe.release(playable: false, seconds: 0)   // 確かめが返る: 再生できない → 保存だけの表示
        let shown = await until { models.viewer.hasContent ? true : nil }
        XCTAssertNotNil(shown, "（前提）保存だけの表示が出ている")
        models.viewer.close()
        let back = await testMarkAppears("mark.screen.arrival", in: window!)
        XCTAssertNotNil(back, "閉じたら、行が出る（ずっと出なくならない）")
        window?.layoutIfNeeded()
        XCTAssertEqual(spoken.filter { $0 == line }.count, 1, "閉じた後に1回だけ読む")
    }
}
