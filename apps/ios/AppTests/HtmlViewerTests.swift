import XCTest
import SwiftUI
import UIKit
import QuickLook
import WebKit
import IkesuFeatures
import IkesuLink
import IkesuCore
@testable import Ikesu

/// HTML と画像のビューア（規則の結果・開けなかった理由・出すものの入れ替え・閉じる）。取得は IkesuKit の試験と同じ偽物（ViewerRig）で流し込む。
@MainActor final class HtmlViewerTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = try makeTempFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// 壊れた規則（閉じない `{`）は、投げずに nil を返す
    func testBrokenRuleJSONCompilesToNil() async throws {
        let result = await ContentBlockRules.compile("{")
        XCTAssertNil(result)
    }

    /// 本物の規則の文（LocalContentPolicy.blockRulesJSON）は、コンパイルできる
    func testRealRuleJSONCompiles() async throws {
        let result = await ContentBlockRules.compile(LocalContentPolicy.blockRulesJSON)
        XCTAssertNotNil(result)
    }

    /// 閉じた（dismantle）あとは、WKWebView の参照が残らない（弱い参照が nil）
    func testDismantledWebViewIsReleased() async throws {
        let viewer = ViewerModel(app: makeApp(), probe: NeverProbe())
        let origin = try await makeOrigin()
        weak var released: WKWebView?
        autoreleasepool {
            let (web, navigation) = HtmlViewer.makeWebView(file: folder.appendingPathComponent("missing.html"), origin: origin, viewer: viewer)
            released = web
            HtmlViewer.dismantleUIView(web, coordinator: HtmlViewer.Coordinator())
            withExtendedLifetime(navigation) {}
        }
        // WebKit が参照を手放すまで、実行の回し直しで待つ（決まった時間の sleep ではない）
        let deadline = ContinuousClock.now + .seconds(15)
        while released != nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(released)
    }

    /// 守りつきの WKWebView は、保存領域を残さず（nonPersistent）、リンクのプレビューを出さない
    func testWebViewIsNonPersistentAndHasNoLinkPreview() async throws {
        let viewer = ViewerModel(app: makeApp(), probe: NeverProbe())
        let origin = try await makeOrigin()
        let (web, navigation) = HtmlViewer.makeWebView(file: folder.appendingPathComponent("missing.html"), origin: origin, viewer: viewer)
        XCTAssertFalse(web.configuration.websiteDataStore.isPersistent)
        XCTAssertFalse(web.allowsLinkPreview)
        withExtendedLifetime(navigation) {}
    }

    /// 共有は、出どころの部品（iPad の popover の sourceView と sourceRect）を渡して出す
    func testSharePresenterPresentsFromSourceView() async throws {
        let window = UIWindow(windowScene: try testWindowScene())
        let host = UIViewController()
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        let source = UIView(frame: CGRect(x: 10, y: 20, width: 44, height: 44))
        host.view.addSubview(source)
        let file = folder.appendingPathComponent("share.txt")
        try "x".write(to: file, atomically: true, encoding: .utf8)
        SharePresenter.present(url: file, from: source, on: host)
        let deadline = ContinuousClock.now + .seconds(15)
        while host.presentedViewController == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        let activity = try XCTUnwrap(host.presentedViewController as? UIActivityViewController)
        let popover = try XCTUnwrap(activity.popoverPresentationController)
        XCTAssertTrue(popover.sourceView === source)
        XCTAssertEqual(popover.sourceRect, source.bounds)
        activity.dismiss(animated: false)
    }

    /// 開けなかった理由も、出すものも無いときは、ビューアを出さない（重ねて出す場所の判定）
    func testPresentsViewerOnlyOnMatchingHostWithContent() {
        XCTAssertTrue(OverlayPresenter.presentsViewer(host: .root, current: .root, hasContent: true))
        XCTAssertFalse(OverlayPresenter.presentsViewer(host: .root, current: .root, hasContent: false))
        XCTAssertFalse(OverlayPresenter.presentsViewer(host: .root, current: .panel, hasContent: true))
        XCTAssertFalse(OverlayPresenter.presentsViewer(host: .panel, current: .root, hasContent: true))
        XCTAssertFalse(OverlayPresenter.presentsViewer(host: .settings, current: .waiting, hasContent: true))
    }

    /// 開けなかった理由が無いビューアの画面には、文と閉じるボタンの入れ物（mark.viewer.message）が出ない
    func testViewerHostWithoutMessageShowsNoMessageMark() async throws {
        let viewer = ViewerModel(app: makeApp(), probe: NeverProbe())
        let window = try mountForTest(ViewerHost(viewer: viewer))
        defer { window.isHidden = true }
        let hidden = await testMarkStaysAbsent("mark.viewer.message", in: window)
        XCTAssertTrue(hidden, "文が無いので、入れ物も出ない")
    }

    // MARK: 規則の結果（ruleResult）

    /// 規則が作れなかったら、読み込まずに「表示できません」を出して閉じる。WKWebView は読み込まない
    func testRuleFailureShowsMessageAndNeverLoads() async throws {
        let rig = try await makeRig()
        let item = try await openedHTML(rig, locator: .path("/r"))
        let (web, navigation) = HtmlViewer.makeWebView(file: item.url, origin: item.origin, viewer: rig.viewer)
        HtmlViewer.ruleResult(nil, cancelled: false, item: item, viewer: rig.viewer, webView: web)
        XCTAssertEqual(rig.viewer.message, "表示できません")
        XCTAssertNil(rig.viewer.presented)
        XCTAssertNil(web.url)
        withExtendedLifetime(navigation) {}
    }

    /// 規則ができたら、今出している取得元のものとして、配る URL を読み込む
    func testRulesReadyLoadsEntryURL() async throws {
        let rig = try await makeRig()
        let item = try await openedHTML(rig, locator: .path("/ok"))
        let (web, navigation) = HtmlViewer.makeWebView(file: item.url, origin: item.origin, viewer: rig.viewer)
        let compiled = await ContentBlockRules.compile(LocalContentPolicy.blockRulesJSON)
        HtmlViewer.ruleResult(compiled, cancelled: false, item: item, viewer: rig.viewer, webView: web)
        let started = await eventually { web.url == LocalContentPolicy.entryURL }
        XCTAssertTrue(started, "配る URL の読み込みが始まる")
        XCTAssertNil(rig.viewer.message)
        withExtendedLifetime(navigation) {}
    }

    /// 取り消された（閉じた後に遅れて届いた）規則の結果は、規則の成否によらず何もしない
    func testCancelledRuleResultChangesNothing() async throws {
        let rig = try await makeRig()
        let item = try await openedHTML(rig, locator: .path("/c"))
        let (web, navigation) = HtmlViewer.makeWebView(file: item.url, origin: item.origin, viewer: rig.viewer)
        HtmlViewer.ruleResult(nil, cancelled: true, item: item, viewer: rig.viewer, webView: web)
        XCTAssertNil(rig.viewer.message)
        XCTAssertEqual(rig.viewer.presented, .html(item))
        let compiled = await ContentBlockRules.compile(LocalContentPolicy.blockRulesJSON)
        HtmlViewer.ruleResult(compiled, cancelled: true, item: item, viewer: rig.viewer, webView: web)
        XCTAssertNil(web.url, "取り消されたら読み込まない")
        XCTAssertEqual(rig.viewer.presented, .html(item))
        withExtendedLifetime(navigation) {}
    }

    /// 前の HTML の規則の結果が、後から開いた HTML の後に返っても、今のビューアは閉じず、読み込みも変えない
    func testLateResultForEarlierHTMLLeavesCurrentOneAlone() async throws {
        let rig = try await makeRig()
        let a = try await openedHTML(rig, locator: .path("/a"))
        let b = try await openedHTML(rig, locator: .path("/b"))
        let compiled = await ContentBlockRules.compile(LocalContentPolicy.blockRulesJSON)
        let (webB, navB) = HtmlViewer.makeWebView(file: b.url, origin: b.origin, viewer: rig.viewer)
        HtmlViewer.ruleResult(compiled, cancelled: false, item: b, viewer: rig.viewer, webView: webB)
        let bStarted = await eventually { webB.url == LocalContentPolicy.entryURL }
        XCTAssertTrue(bStarted)
        let (webA, navA) = HtmlViewer.makeWebView(file: a.url, origin: a.origin, viewer: rig.viewer)
        HtmlViewer.ruleResult(nil, cancelled: false, item: a, viewer: rig.viewer, webView: webA)
        HtmlViewer.ruleResult(compiled, cancelled: false, item: a, viewer: rig.viewer, webView: webA)
        XCTAssertNil(rig.viewer.message, "前の物の失敗は、今のビューアを閉じない")
        XCTAssertEqual(rig.viewer.presented, .html(b))
        XCTAssertNil(webA.url, "前の物は読み込まない")
        XCTAssertEqual(webB.url, LocalContentPolicy.entryURL, "今の物の読み込みは変わらない")
        withExtendedLifetime(navA) {}
        withExtendedLifetime(navB) {}
    }

    // MARK: 取得中の表示（MediaProgressView）

    /// 合計が分からない（0）の間の文は「安全に取得中」だけ。% は出さない
    func testProgressTextWithoutTotalHasNoPercent() {
        XCTAssertEqual(MediaProgressView.progressText(received: 0, total: 0), "安全に取得中")
        XCTAssertEqual(MediaProgressView.progressText(received: 5, total: 0), "安全に取得中")
    }

    /// 合計が分かると、進み具合の % を出す（100 を超えない）
    func testProgressTextShowsPercentWhenTotalIsKnown() {
        XCTAssertEqual(MediaProgressView.progressText(received: 50, total: 200), "安全に取得中 25%")
        XCTAssertEqual(MediaProgressView.progressText(received: 300, total: 200), "安全に取得中 100%")
    }

    /// 境界: 合計が 0 や負なら文だけ。1/3 は 33%、ちょうどは 100%、合計を超えても 100%
    func testProgressTextBoundaries() {
        XCTAssertEqual(MediaProgressView.progressText(received: 0, total: -1), "安全に取得中")
        XCTAssertEqual(MediaProgressView.progressText(received: 1, total: 3), "安全に取得中 33%")
        XCTAssertEqual(MediaProgressView.progressText(received: 3, total: 3), "安全に取得中 100%")
        XCTAssertEqual(MediaProgressView.progressText(received: 4, total: 3), "安全に取得中 100%")
    }

    /// 取得中だけ、取得中の表示に大きさがある（取得していない時は中身が空で、大きさが 0）。窓に載せて見る
    func testMediaProgressHasSizeOnlyWhileFetching() async throws {
        let idle = try await makeRig()
        let idleWindow = try mountForTest(MediaProgressView(app: idle.app))
        defer { idleWindow.isHidden = true }
        await settle()
        let idleSize = try XCTUnwrap(idleWindow.rootViewController?.view.intrinsicContentSize)
        XCTAssertFalse(idleSize.width > 0 && idleSize.height > 0, "取得していない時は大きさが無い")

        let fetching = try await makeRig()
        _ = try begin(fetching, kind: "image", mime: "image/png", name: "s.png", bytes: pngBytes)
        let fetchingWindow = try mountForTest(MediaProgressView(app: fetching.app))
        defer { fetchingWindow.isHidden = true }
        let sized = await eventually {
            guard let size = fetchingWindow.rootViewController?.view.intrinsicContentSize else { return false }
            return size.width > 0 && size.height > 0
        }
        XCTAssertTrue(sized, "取得中は大きさがある")
    }

    /// 取得中の「キャンセル」は、枠を含めて 44×44 以上（高さは 46 以下）。当たりは枠の中に作る
    func testMediaCancelHasA44HitArea() async throws {
        let rig = try await makeRig()
        _ = try begin(rig, kind: "image", mime: "image/png", name: "s.png", bytes: pngBytes)
        let window = try mountForTest(MediaProgressView(app: rig.app))
        defer { window.isHidden = true }
        let found = await testMarkAppears("mark.mediaProgress.cancel", in: window)
        let view = try XCTUnwrap(found, "前提: 取得中のキャンセルがある")
        let frame = view.convert(view.bounds, to: window)
        XCTAssertGreaterThanOrEqual(frame.width, 44, "キャンセルの幅が 44 より狭い")
        XCTAssertGreaterThanOrEqual(frame.height, 44, "キャンセルの高さが 44 より狭い")
        XCTAssertLessThanOrEqual(frame.height, 46, "キャンセルの高さが 46 より高い")
    }

    /// 取得の流れのとおり、合計が分かる前の取得中の画面は、文を出して（% は無し）、途中の画面は % を出す
    func testMediaProgressWhileFetchingBeforeAndAfterTotal() async throws {
        let rig = try await makeRig()
        guard rig.app.media.open(source: "A", locator: .path("/p0"), kind: .image, name: "p0.png", decisionId: nil) else {
            return XCTFail("取得を始められない")
        }
        guard case .fetching(_, _, let unknownTotal) = rig.app.media.state else { return XCTFail("取得中になっていない") }
        XCTAssertEqual(unknownTotal, 0, "合計が分からない")
        let window = try mountForTest(MediaProgressView(app: rig.app))
        defer { window.isHidden = true }
        let shownBeforeTotal = await testMarkAppears("mark.media.progress", in: window)
        XCTAssertNotNil(shownBeforeTotal, "取得中の表示が出る")

        let bytes = Data(repeating: 1, count: 200)
        let rid = try begin(rig, kind: "image", mime: "image/png", name: "p1.png", bytes: bytes, locator: .path("/p1"))
        deliver(rig, rid: rid, index: 0, bytes: bytes.prefix(50))
        try await waitFor {
            if case .fetching(_, let received, _) = rig.app.media.state { return received == 50 }
            return false
        }
        guard case .fetching(_, let received, let total) = rig.app.media.state else { return XCTFail("途中の取得中になっていない") }
        XCTAssertEqual(total, 200)
        XCTAssertEqual(received, 50)
        XCTAssertEqual(MediaProgressView.progressText(received: received, total: total), "安全に取得中 25%")
    }

    // MARK: 閉じた後の片付け（実際の流れ）

    /// 閉じると、ビューの中の WKWebView は解放され、窓の中にも残らない
    func testClosingHTMLReleasesItsWebView() async throws {
        let rig = try await makeRig()
        let state = try await fetchHTML(rig, locator: .path("/rel"))
        await rig.viewer.mediaStateChanged(state)
        let window = try mountForTest(ViewerHost(viewer: rig.viewer))
        defer { window.isHidden = true }
        let shown = await eventually { !webViews(in: window).isEmpty }
        XCTAssertTrue(shown, "HTML の WKWebView が載る")
        let box = WeakWebView()
        box.web = webViews(in: window).first
        rig.viewer.close()
        let released = await eventually { box.web == nil }
        XCTAssertTrue(released, "閉じた後、WKWebView は解放される")
        XCTAssertTrue(webViews(in: window).isEmpty, "窓の中に残らない")
    }

    // MARK: 同じページの中の移動（#）

    /// 同じページの中の # の移動は、メインフレームなら許し、子フレームなら断る（設計 7.2）
    func testInPageHashNavigationAllowedOnlyInMainFrame() {
        let url = URL(string: LocalContentPolicy.entryURL.absoluteString + "#a")!
        XCTAssertTrue(LocalContentPolicy.allowsNavigation(to: url, isInitialLoad: false, isMainFrame: true))
        XCTAssertFalse(LocalContentPolicy.allowsNavigation(to: url, isInitialLoad: false, isMainFrame: false))
    }

    /// 子フレームの # の移動は、移動の守りが断って、知らせを出す（子フレームは、targetFrame が無い移動として作る）
    func testSubframeHashNavigationIsCancelledAndNoticed() async throws {
        let viewer = ViewerModel(app: makeApp(), probe: NeverProbe())
        let delegate = HtmlNavigationDelegate(viewer: viewer, origin: try await makeOrigin())
        let url = URL(string: LocalContentPolicy.entryURL.absoluteString + "#a")!
        // 最初の移動の判定を済ませてから、同じページの中の移動を判定する
        let first = FakeNavigationAction(url: LocalContentPolicy.entryURL)
        delegate.webView(WKWebView(frame: .zero), decidePolicyFor: first) { _ in }
        var policy: WKNavigationActionPolicy?
        delegate.webView(WKWebView(frame: .zero), decidePolicyFor: FakeNavigationAction(url: url)) { policy = $0 }
        XCTAssertEqual(policy, .cancel)
        XCTAssertEqual(viewer.notice, "安全表示のため外部リンクは開きません")
    }

    // MARK: 応答の判定（移動の後に届く応答。配る URL のメインフレームの text/html だけ許す）

    /// 配る URL のメインフレームの text/html は許す
    func testEntryMainFrameHTMLResponseIsAllowed() async throws {
        let policy = try await responsePolicy(url: LocalContentPolicy.entryURL.absoluteString, isMain: true, mime: "text/html")
        XCTAssertEqual(policy, .allow)
    }

    /// 配る URL でも、サブフレームの応答は断る（メインフレームの判定が効いている）
    func testSubframeResponseIsCancelled() async throws {
        let policy = try await responsePolicy(url: LocalContentPolicy.entryURL.absoluteString, isMain: false, mime: "text/html")
        XCTAssertEqual(policy, .cancel)
    }

    /// 配る URL 以外の応答は、メインフレームでも断る
    func testOtherURLResponseIsCancelled() async throws {
        let policy = try await responsePolicy(url: "ikesu-local://local/other.html", isMain: true, mime: "text/html")
        XCTAssertEqual(policy, .cancel)
    }

    /// 配る URL でも、text/html 以外（画像など）は断る
    func testNonHTMLEntryResponseIsCancelled() async throws {
        let policy = try await responsePolicy(url: LocalContentPolicy.entryURL.absoluteString, isMain: true, mime: "image/png")
        XCTAssertEqual(policy, .cancel)
    }

    /// 応答1つについての移動の守りの判定を、偽の応答（WKNavigationResponse の派生）で得る
    private func responsePolicy(url: String, isMain: Bool, mime: String) async throws -> WKNavigationResponsePolicy? {
        let delegate = HtmlNavigationDelegate(viewer: ViewerModel(app: makeApp(), probe: NeverProbe()), origin: try await makeOrigin())
        let response = FakeNavigationResponse(url: URL(string: url)!, mime: mime, isMain: isMain)
        // WebKit の初期化を通らない偽物は、解放のとき WebKit の中身（初期化されていない）を読んで落ちるため、解放させない（試験の中の少数）
        _ = Unmanaged.passRetained(response)
        var policy: WKNavigationResponsePolicy?
        delegate.webView(WKWebView(frame: .zero), decidePolicyFor: response) { policy = $0 }
        return policy
    }

    // MARK: 文の後の閉じる（閉じるボタンは1つ）

    /// 規則の失敗の文が出たら、入れ物（mark.viewer.message）が出て、閉じると消える
    func testRuleFailureMessageMarkDisappearsOnClose() async throws {
        let rig = try await makeRig()
        let item = try await openedHTML(rig, locator: .path("/m"))
        let (web, navigation) = HtmlViewer.makeWebView(file: item.url, origin: item.origin, viewer: rig.viewer)
        HtmlViewer.ruleResult(nil, cancelled: false, item: item, viewer: rig.viewer, webView: web)
        withExtendedLifetime(navigation) {}
        try await expectMessageMarkThenCloseRemoves(rig)
    }

    /// 期限が切れた HTML は、読み込む前に文を出し、入れ物が出て、閉じると消える
    func testExpiredMessageMarkDisappearsOnClose() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "html", mime: "text/html", name: "h.html", bytes: htmlBytes, asked: .html, locator: .path("/e"))
        rig.now.date.addTimeInterval(25 * 3600)
        await rig.viewer.mediaStateChanged(state)
        XCTAssertNotNil(rig.viewer.message)
        try await expectMessageMarkThenCloseRemoves(rig)
    }

    private func expectMessageMarkThenCloseRemoves(_ rig: ViewerRig) async throws {
        let window = try mountForTest(ViewerHost(viewer: rig.viewer))
        defer { window.isHidden = true }
        let mark = await testMarkAppears("mark.viewer.message", in: window)
        XCTAssertNotNil(mark, "文の入れ物が出る")
        rig.viewer.close()
        let gone = await testMarkDisappears("mark.viewer.message", in: window)
        XCTAssertTrue(gone, "閉じると文の入れ物も消える")
    }

    // MARK: 出すものが替わる時は、実体も替わる（ViewerHost の identity）

    /// 画像 A を載せたまま画像 B を開くと、載っている QLPreviewController は別の物になり、B の URL を出す
    func testImageReplacedByAnotherImageMakesNewPreview() async throws {
        let rig = try await makeRig()
        let a = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes, locator: .path("/ia"))
        await rig.viewer.mediaStateChanged(a)
        let window = try mountForTest(ViewerHost(viewer: rig.viewer))
        defer { window.isHidden = true }
        let shownA = await eventually { previewController(in: window) != nil }
        XCTAssertTrue(shownA, "画像 A が載る")
        let first = try XCTUnwrap(previewController(in: window))

        let b = try await fetch(rig, kind: "image", mime: "image/png", name: "b.png", bytes: pngBytes, locator: .path("/ib"))
        await rig.viewer.mediaStateChanged(b)
        guard case .image(let bItem)? = rig.viewer.presented else { return XCTFail("画像 B が出ていない") }
        let replaced = await eventually { previewController(in: window).map { $0 !== first } ?? false }
        XCTAssertTrue(replaced, "載っている QLPreviewController が、別の物に替わる")
        let current = try XCTUnwrap(previewController(in: window))
        XCTAssertEqual(previewURL(current), bItem.url)
    }

    /// HTML A を載せたまま HTML B を開くと、WKWebView は別の物になり、前の物は窓から外れている（isLoading は、止めた後も WebKit が true のまま返すため見ない）
    func testHTMLReplacedByAnotherHTMLMakesNewWebView() async throws {
        let rig = try await makeRig()
        let a = try await fetchHTML(rig, locator: .path("/ha"))
        await rig.viewer.mediaStateChanged(a)
        let window = try mountForTest(ViewerHost(viewer: rig.viewer))
        defer { window.isHidden = true }
        let shownA = await eventually { !webViews(in: window).isEmpty }
        XCTAssertTrue(shownA, "HTML A の WKWebView が載る")
        let first = try XCTUnwrap(webViews(in: window).first)

        let b = try await fetchHTML(rig, locator: .path("/hb"))
        await rig.viewer.mediaStateChanged(b)
        let replaced = await eventually { webViews(in: window).contains { $0 !== first } }
        XCTAssertTrue(replaced, "載っている WKWebView が、別の物に替わる")
        XCTAssertNil(first.window, "前の物は窓から外れている")
    }

    // MARK: 準備

    // MARK: 読み込みの失敗（本番のデリゲートを、窓に載せて通す）

    /// 規則の結果より前にファイルを消す（読みに来た時には無い）。読み込みの失敗が「表示できません」を出し、ビューアは閉じる
    func testLoadFailureShowsMessageAndCloses() async throws {
        let rig = try await makeRig()
        let item = try await openedHTML(rig, locator: .path("/lf"))
        try FileManager.default.removeItem(at: item.url)
        let window = try mountForTest(ViewerHost(viewer: rig.viewer))
        defer { window.isHidden = true }
        let failed = await eventually { rig.viewer.message == "表示できません" }
        XCTAssertTrue(failed, "読めなかった理由が、文で出る")
        XCTAssertNil(rig.viewer.presented, "ビューアは閉じる")
    }

    /// 表示した後にリンクを押すと、断ったことの知らせだけが出る。ビューアは閉じず、文も出ない（WebKit の別の移動の失敗で閉じない）
    func testLinkBlockedAfterLoadShowsNoticeAndKeepsViewer() async throws {
        let rig = try await makeRig()
        let page = Data(#"<!doctype html><html><head><meta charset="utf-8"></head><body><p id="mark">before</p><a id="go" href="http://127.0.0.1:9/x">go</a><script>document.getElementById('mark').textContent = 'ran';</script></body></html>"#.utf8)
        let state = try await fetch(rig, kind: "html", mime: "text/html", name: "l.html", bytes: page, asked: .html, locator: .path("/link"))
        await rig.viewer.mediaStateChanged(state)
        let window = try mountForTest(ViewerHost(viewer: rig.viewer))
        defer { window.isHidden = true }
        var ran = false
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if await markText(in: window) == "ran" { ran = true; break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(ran, "表示される")
        _ = try? await webViews(in: window).first?.evaluateJavaScript("document.getElementById('go').click()")
        let noticed = await eventually { rig.viewer.notice == "安全表示のため外部リンクは開きません" }
        XCTAssertTrue(noticed, "断ったことが、ビューアの中の知らせで出る")
        XCTAssertNotNil(rig.viewer.presented, "ビューアは閉じない")
        XCTAssertNil(rig.viewer.message, "文は出ない")
    }

    /// 表示の途中で location.href を書き換えるページも、断った知らせだけを出し、ビューアは閉じない
    func testLocationRewriteDuringLoadShowsNoticeAndKeepsViewer() async throws {
        let rig = try await makeRig()
        let page = Data(#"<!doctype html><html><head><meta charset="utf-8"></head><body><p id="mark">before</p><script>document.getElementById('mark').textContent = 'ran'; location.href = 'http://127.0.0.1:9/loc';</script></body></html>"#.utf8)
        let state = try await fetch(rig, kind: "html", mime: "text/html", name: "w.html", bytes: page, asked: .html, locator: .path("/loc"))
        await rig.viewer.mediaStateChanged(state)
        let window = try mountForTest(ViewerHost(viewer: rig.viewer))
        defer { window.isHidden = true }
        let noticed = await eventually { rig.viewer.notice == "安全表示のため外部リンクは開きません" }
        XCTAssertTrue(noticed, "断ったことが、ビューアの中の知らせで出る")
        XCTAssertNotNil(rig.viewer.presented, "ビューアは閉じない")
        XCTAssertNil(rig.viewer.message, "文は出ない")
    }

    /// 閉じた後に、その HTML の読み込みの失敗が届いても、何も出さない
    func testFailureAfterCloseChangesNothing() async throws {
        let rig = try await makeRig()
        let item = try await openedHTML(rig, locator: .path("/fc"))
        let (web, navigation) = HtmlViewer.makeWebView(file: item.url, origin: item.origin, viewer: rig.viewer)
        try FileManager.default.removeItem(at: item.url)
        let compiled = try await Self.compiledRules()
        HtmlViewer.load(compiled, into: web)
        rig.viewer.close()
        let done = await eventually { !web.isLoading }
        XCTAssertTrue(done, "読み込みの失敗が返る")
        XCTAssertNil(rig.viewer.message, "閉じた後の失敗は、文を出さない")
        XCTAssertNil(rig.viewer.presented)
        withExtendedLifetime(navigation) {}
    }

    /// 閉じて別の HTML に替わった後に、前の HTML の読み込みの失敗が届いても、今の HTML には触らない
    func testFailureAfterReplacementLeavesNewHTMLAlone() async throws {
        let rig = try await makeRig()
        let a = try await openedHTML(rig, locator: .path("/fa"))
        let (web, navigation) = HtmlViewer.makeWebView(file: a.url, origin: a.origin, viewer: rig.viewer)
        try FileManager.default.removeItem(at: a.url)
        let compiled = try await Self.compiledRules()
        HtmlViewer.load(compiled, into: web)
        rig.viewer.close()
        let b = try await openedHTML(rig, locator: .path("/fb"))
        let done = await eventually { !web.isLoading }
        XCTAssertTrue(done, "前の HTML の読み込みの失敗が返る")
        XCTAssertNil(rig.viewer.message, "前の HTML の失敗は、今の HTML に文を出さない")
        XCTAssertEqual(rig.viewer.presented, .html(b))
        withExtendedLifetime(navigation) {}
    }

    /// 配る URL を読み込んだ WKNavigation の失敗（didFailProvisionalNavigation・didFail の両方）は、文を出して閉じる。別の WKNavigation の失敗では閉じない
    func testEntryNavigationFailureCallbacksCloseOnlyForTheEntryNavigation() async throws {
        let rig = try await makeRig()
        let item = try await openedHTML(rig, locator: .path("/cb"))
        let (web, navigation) = HtmlViewer.makeWebView(file: item.url, origin: item.origin, viewer: rig.viewer)
        let entry = web.load(URLRequest(url: LocalContentPolicy.entryURL))
        navigation.expectEntry(entry)
        let other = web.load(URLRequest(url: URL(string: "ikesu-local://local/other.html")!))
        let failure = URLError(.cannotLoadFromNetwork)
        navigation.webView(web, didFailProvisionalNavigation: other, withError: failure)
        navigation.webView(web, didFail: other, withError: failure)
        XCTAssertNil(rig.viewer.message, "別の読み込みの失敗では、文を出さない")
        XCTAssertNotNil(rig.viewer.presented, "別の読み込みの失敗では、閉じない")
        navigation.webView(web, didFailProvisionalNavigation: entry, withError: failure)
        XCTAssertEqual(rig.viewer.message, "表示できません", "配る URL の読み込みの失敗（途中）で、文が出る")
        XCTAssertNil(rig.viewer.presented, "配る URL の読み込みの失敗で、閉じる")
        withExtendedLifetime(navigation) {}
    }

    /// 配る URL を読み込んだ WKNavigation の失敗（読み込みの後の didFail）も、文を出して閉じる
    func testEntryDidFailClosesViewer() async throws {
        let rig = try await makeRig()
        let item = try await openedHTML(rig, locator: .path("/df"))
        let (web, navigation) = HtmlViewer.makeWebView(file: item.url, origin: item.origin, viewer: rig.viewer)
        let entry = web.load(URLRequest(url: LocalContentPolicy.entryURL))
        navigation.expectEntry(entry)
        navigation.webView(web, didFail: entry, withError: URLError(.cannotLoadFromNetwork))
        XCTAssertEqual(rig.viewer.message, "表示できません", "didFail でも、文が出る")
        XCTAssertNil(rig.viewer.presented, "didFail でも、閉じる")
        withExtendedLifetime(navigation) {}
    }

    /// 閉じた後に、同じ読み込みの失敗（didFail）が届いても、今の HTML には触らない
    func testEntryFailureAfterReplacementDoesNotTouchNewHTML() async throws {
        let rig = try await makeRig()
        let first = try await openedHTML(rig, locator: .path("/cb1"))
        let (web, navigation) = HtmlViewer.makeWebView(file: first.url, origin: first.origin, viewer: rig.viewer)
        let entry = web.load(URLRequest(url: LocalContentPolicy.entryURL))
        navigation.expectEntry(entry)
        rig.viewer.close()
        let second = try await openedHTML(rig, locator: .path("/cb2"))
        navigation.webView(web, didFail: entry, withError: URLError(.cannotLoadFromNetwork))
        XCTAssertNil(rig.viewer.message, "閉じて替わった後の失敗は、文を出さない")
        XCTAssertEqual(rig.viewer.presented, .html(second))
        withExtendedLifetime(navigation) {}
    }

    /// 中身のプロセスが落ちたら、読み込みの失敗と同じく、文を出して閉じる
    func testWebContentProcessTerminationShowsMessageAndCloses() async throws {
        let rig = try await makeRig()
        let item = try await openedHTML(rig, locator: .path("/pt"))
        let (web, navigation) = HtmlViewer.makeWebView(file: item.url, origin: item.origin, viewer: rig.viewer)
        navigation.webViewWebContentProcessDidTerminate(web)
        XCTAssertNil(rig.viewer.presented, "閉じる")
        XCTAssertEqual(rig.viewer.message, "表示できません")
        withExtendedLifetime(navigation) {}
    }

    /// 規則を1つ作る（本物の規則の文）。できなければ試験を失敗にする
    private static func compiledRules() async throws -> WKContentRuleList {
        let rules = await ContentBlockRules.compile(LocalContentPolicy.blockRulesJSON)
        return try XCTUnwrap(rules, "規則が入る")
    }

    /// 取り終えた HTML を、今出している状態にして、その項目を返す
    private func openedHTML(_ rig: ViewerRig, locator: MediaLocator) async throws -> ViewerModel.Item {
        let state = try await fetchHTML(rig, locator: locator)
        await rig.viewer.mediaStateChanged(state)
        guard case .html(let item)? = rig.viewer.presented else { throw FakeFailure() }
        return item
    }

    /// 取り終えた HTML の取得の状態（開くのは呼ぶ側）
    private func fetchHTML(_ rig: ViewerRig, locator: MediaLocator) async throws -> MediaState {
        try await fetch(rig, kind: "html", mime: "text/html", name: "h.html", bytes: htmlBytes, asked: .html, locator: locator)
    }

    /// 条件が成り立つまで、最大15秒待つ（WebKit のプロセスの起動は、混んだ Mac で 3 秒を超える。状態を見て待つ。決まった時間だけの sleep ではない）
    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(15)
        while true {
            if condition() { return true }
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// 取得元（MediaOrigin）を1つ作る。HTML を1つ取り終えた状態から取る（試験の材料）
    private func makeOrigin() async throws -> MediaOrigin {
        let rig = try await makeRig()
        let state = try await fetchHTML(rig, locator: .path("/origin"))
        guard case .done(let origin, _, _, _, _) = state else { throw FakeFailure() }
        return origin
    }

    private func makeApp() -> AppModel {
        AppModel(makeTestDependencies(cover: PrivacyCoverWindow(), secrets: MemorySecrets(),
                                      operateKey: SecureEnclaveOperateKey(secrets: MemorySecrets()),
                                      machinesFile: folder.appendingPathComponent("machines.json"),
                                      mediaRoot: folder))
    }
}

/// 窓の中の WKWebView の印（id="mark" の文字）を読む。まだ読めない時は nil
@MainActor private func markText(in window: UIWindow) async -> String? {
    guard let web = webViews(in: window).first else { return nil }
    return try? await web.evaluateJavaScript("document.getElementById('mark') ? document.getElementById('mark').textContent : ''") as? String
}

/// 窓の中の WKWebView を、すべて見つける（ViewerHost が載せた物を探す）
@MainActor private func webViews(in window: UIWindow) -> [WKWebView] {
    var found: [WKWebView] = []
    var stack: [UIView] = [window]
    while let view = stack.popLast() {
        if let web = view as? WKWebView { found.append(web) }
        stack.append(contentsOf: view.subviews)
    }
    return found
}

/// 窓の中で、QLPreviewController の view の responder の鎖をたどって見つける
@MainActor private func previewController(in window: UIWindow) -> QLPreviewController? {
    var stack: [UIView] = [window]
    while let view = stack.popLast() {
        var responder: UIResponder? = view
        while let current = responder {
            if let preview = current as? QLPreviewController { return preview }
            responder = current.next
        }
        stack.append(contentsOf: view.subviews)
    }
    return nil
}

/// 画像のビューアが今示している URL（データソースの最初の項目）
@MainActor private func previewURL(_ controller: QLPreviewController) -> URL? {
    guard let source = controller.dataSource else { return nil }
    return source.previewController(controller, previewItemAt: 0) as? URL
}

/// 応答の偽物。URL・種類・メインフレームかどうかを、試験が決める
final class FakeNavigationResponse: WKNavigationResponse {
    private let fakeResponse: URLResponse
    private let fakeMainFrame: Bool
    init(url: URL, mime: String, isMain: Bool) {
        fakeResponse = URLResponse(url: url, mimeType: mime, expectedContentLength: 0, textEncodingName: nil)
        fakeMainFrame = isMain
        super.init()
    }
    override var response: URLResponse { fakeResponse }
    override var isForMainFrame: Bool { fakeMainFrame }
}

/// 弱い参照の箱（WKWebView が解放されたかを見る）
@MainActor final class WeakWebView {
    weak var web: WKWebView?
}

/// 移動の偽物（WKNavigationAction の派生）。URL だけ決め、子フレームとして作る（targetFrame は無し）。解放させない（WebKit の初期化を通らないため）
final class FakeNavigationAction: WKNavigationAction {
    private let fakeRequest: URLRequest
    init(url: URL) {
        fakeRequest = URLRequest(url: url)
        super.init()
        _ = Unmanaged.passRetained(self)
    }
    override var request: URLRequest { fakeRequest }
    override var targetFrame: WKFrameInfo? { nil }
}
