import XCTest
import UIKit
import VisionKit
@testable import Ikesu
import IkesuFeatures

/// QR の読み取りの画面（QRReadController）と、アダプターが回ごとの画面を持つ決まり（DataScannerAdapter）。
/// カメラの無いシミュレータでは startScanning() を呼べないので、「始める」の所は試験の関数に替える（回数と、投げるかだけを見る）
@MainActor final class DataScannerAdapterTests: XCTestCase {
    /// 「始める」を呼んだ回数と、投げさせるかどうか
    @MainActor final class StartCounter {
        var count = 0
        var fail = false
    }

    /// 知らせを受けた数（文字・失敗）
    @MainActor final class Received {
        var texts: [String] = []
        var failures = 0
    }

    private struct Boom: Error {}

    private func makeAdapter(_ counter: StartCounter) -> DataScannerAdapter {
        DataScannerAdapter(scan: { _ in
            counter.count += 1
            if counter.fail { throw Boom() }
        })
    }

    private func start(_ adapter: DataScannerAdapter, _ received: Received) {
        adapter.start(onText: { received.texts.append($0) }, onFailure: { received.failures += 1 })
    }

    /// 条件が成り立つまで、最大2秒待つ（状態を見て待つ。決まった時間の sleep ではない）
    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition() {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    /// シミュレータには、カメラの読み取りが無い。だから、準備は「使えない」と答える
    func testPrepareIsUnsupportedOnSimulator() async {
        XCTAssertFalse(DataScannerViewController.isSupported, "シミュレータでは読み取りが使えない（前提）")
        let readiness = await DataScannerAdapter().prepare()
        XCTAssertEqual(readiness, .unsupported)
    }

    /// 設定の「使えない」を返す実装ではなく、読み取りのアダプターを返す（Live.qr）
    func testLiveQRIsTheScannerAdapter() {
        XCTAssertTrue(Live.qr() is DataScannerAdapter)
    }

    /// 読み取り1回ごとに、新しい画面を作る。start の前と stop の後は、画面が無い
    func testPreviewIsNilBeforeStartAndAfterStop() {
        let counter = StartCounter()
        let adapter = makeAdapter(counter)
        XCTAssertNil(adapter.previewController, "start の前は無い")
        start(adapter, Received())
        XCTAssertNotNil(adapter.previewController, "start の後は、その回の画面がある")
        adapter.stop()
        XCTAssertNil(adapter.previewController, "stop の後は無い")
        adapter.stop()
        XCTAssertNil(adapter.previewController, "stop を2回呼んでも同じ")
        XCTAssertEqual(counter.count, 0, "start は、出た時に呼ぶ（この段では、まだ呼ばない）")
    }

    /// その回の画面の viewDidAppear で、「始める」が1回。2回目の viewDidAppear では呼ばない
    func testViewDidAppearStartsScanningOnce() throws {
        let counter = StartCounter()
        let adapter = makeAdapter(counter)
        start(adapter, Received())
        let screen = try XCTUnwrap(adapter.previewController as? QRReadController)
        screen.viewDidAppear(false)
        XCTAssertEqual(counter.count, 1, "出たら1回")
        screen.viewDidAppear(false)
        XCTAssertEqual(counter.count, 1, "2回目の出現では呼ばない")
    }

    /// 実際に窓に載せると、画面の viewDidAppear が届き、「始める」が1回呼ばれる（状態を見て待つ）
    func testScreenInWindowStartsScanningOnAppear() async throws {
        let counter = StartCounter()
        let adapter = makeAdapter(counter)
        start(adapter, Received())
        let screen = try XCTUnwrap(adapter.previewController as? QRReadController)
        let scene = try testWindowScene()
        let window = UIWindow(windowScene: scene)
        window.rootViewController = screen
        window.isHidden = false
        defer {
            adapter.stop()
            window.isHidden = true
        }
        let started = await eventually { counter.count == 1 }
        XCTAssertTrue(started, "窓に載ると、自分の viewDidAppear で1回始める")
        XCTAssertEqual(counter.count, 1)
    }

    /// 止めた後に、その回の画面が出ても、「始める」は呼ばれない
    func testStoppedScreenDoesNotStartWhenAppearing() throws {
        let counter = StartCounter()
        let adapter = makeAdapter(counter)
        start(adapter, Received())
        let screen = try XCTUnwrap(adapter.previewController as? QRReadController)
        adapter.stop()
        screen.viewDidAppear(false)
        XCTAssertEqual(counter.count, 0, "止めた回は始めない")
    }

    /// A を始め → 止め → B を始め → A の画面が出る → A は始めず、画面は B（A と別の実体）
    func testOldScreenDoesNotStartAfterNewStart() throws {
        let counter = StartCounter()
        let adapter = makeAdapter(counter)
        start(adapter, Received())
        let a = try XCTUnwrap(adapter.previewController as? QRReadController)
        adapter.stop()
        start(adapter, Received())
        let b = try XCTUnwrap(adapter.previewController as? QRReadController)
        XCTAssertFalse(a === b, "読み取り1回ごとに、新しい画面")
        a.viewDidAppear(false)
        XCTAssertEqual(counter.count, 0, "前の回の画面は始めない")
        XCTAssertTrue(adapter.previewController === b, "画面は今の回（B）")
        b.viewDidAppear(false)
        XCTAssertEqual(counter.count, 1, "今の回は出た時に1回")
    }

    /// stop を呼ばずに次の start を呼んでも、前の回は止まる（前の回の画面は、後から出ても始めない）
    func testStartHaltsThePreviousScreen() throws {
        let counter = StartCounter()
        let adapter = makeAdapter(counter)
        start(adapter, Received())
        let a = try XCTUnwrap(adapter.previewController as? QRReadController)
        start(adapter, Received())
        let b = try XCTUnwrap(adapter.previewController as? QRReadController)
        a.viewDidAppear(false)
        XCTAssertEqual(counter.count, 0, "前の回は、次の start で止まっている")
        b.viewDidAppear(false)
        XCTAssertEqual(counter.count, 1)
    }

    /// 始められなかった（投げた）ときは、onFailure が1回。2回出ても、もう一度は始めない
    func testStartThrowingReportsFailureOnce() throws {
        let counter = StartCounter()
        counter.fail = true
        let adapter = makeAdapter(counter)
        let received = Received()
        start(adapter, received)
        let screen = try XCTUnwrap(adapter.previewController as? QRReadController)
        screen.viewDidAppear(false)
        XCTAssertEqual(received.failures, 1, "投げたら onFailure が1回")
        screen.viewDidAppear(false)
        XCTAssertEqual(counter.count, 1, "2回目は始めない")
        XCTAssertEqual(received.failures, 1, "知らせは増えない")
    }

    /// 止めた後は、その回の文字も失敗も届かない。止める前は届く（対照）
    func testHaltedScreenDeliversNothing() throws {
        let counter = StartCounter()
        let adapter = makeAdapter(counter)
        let received = Received()
        start(adapter, received)
        let screen = try XCTUnwrap(adapter.previewController as? QRReadController)
        screen.received("first")
        XCTAssertEqual(received.texts, ["first"], "止める前は届く")
        adapter.stop()
        screen.received("second")
        screen.unavailable()
        XCTAssertEqual(received.texts, ["first"], "止めた後の文字は届かない")
        XCTAssertEqual(received.failures, 0, "止めた後の失敗は届かない")
    }

    /// 読み取りの途中で使えなくなった（DataScanner の知らせ）→ onFailure が1回。デリゲートの知らせとして受ける
    func testBecameUnavailableReportsFailure() throws {
        let counter = StartCounter()
        let adapter = makeAdapter(counter)
        let received = Received()
        start(adapter, received)
        let screen = try XCTUnwrap(adapter.previewController as? QRReadController)
        screen.dataScanner(screen.scanner, becameUnavailableWithError: .cameraRestricted)
        XCTAssertEqual(received.failures, 1, "使えなくなったら onFailure が1回")
    }

    /// デリゲートが、読み取りの画面の子の読み取り機に、自分をつなぐ（知らせを受けるため）
    func testScannerDelegateIsTheScreen() throws {
        let adapter = makeAdapter(StartCounter())
        start(adapter, Received())
        let screen = try XCTUnwrap(adapter.previewController as? QRReadController)
        screen.loadViewIfNeeded()
        XCTAssertTrue(screen.scanner.delegate === screen, "読み取りの知らせは、この画面が受ける")
    }

    /// 画面が読み込まれると、読み取り機が子として付く（空の画面にならない）
    func testScreenHostsTheScanner() throws {
        let adapter = makeAdapter(StartCounter())
        start(adapter, Received())
        let screen = try XCTUnwrap(adapter.previewController as? QRReadController)
        screen.loadViewIfNeeded()
        XCTAssertTrue(screen.children.first === screen.scanner, "読み取り機が子として付いている")
    }

    /// 停止を2回呼んでも、同じ。始めていない回を止めても壊れない
    func testStopWithoutStartIsSafe() {
        let adapter = makeAdapter(StartCounter())
        adapter.stop()
        adapter.stop()
        XCTAssertNil(adapter.previewController)
    }

    /// 設定の中に出す画面の入れ物（QRScannerSheet）は、渡した今の回の画面を子として載せる
    func testSheetHostsTheCurrentScreen() async throws {
        let adapter = makeAdapter(StartCounter())
        start(adapter, Received())
        let screen = try XCTUnwrap(adapter.previewController as? QRReadController)
        let window = try mountForTest(QRScannerSheet(controller: screen))
        defer { window.isHidden = true }
        let attached = await eventually { screen.parent != nil }
        XCTAssertTrue(attached, "入れ物が、画面を子として持つ")
        XCTAssertNotNil(screen.view.superview, "画面の view が、入れ物の中にある")
        adapter.stop()
    }

    /// 画面が無いとき（差し込み口・使えない実装のとき）も、入れ物は空で出る
    func testSheetWithoutScreenMounts() async throws {
        let window = try mountForTest(QRScannerSheet(controller: nil))
        defer { window.isHidden = true }
        let mounted = await eventually { window.rootViewController != nil }
        XCTAssertTrue(mounted)
    }
}
