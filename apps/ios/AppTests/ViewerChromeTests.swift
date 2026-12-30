import XCTest
import SwiftUI
import AVKit
import QuickLook
import UIKit
import WebKit
import IkesuFeatures
@testable import Ikesu

/// ビューアの帯と地（P3）。閉じる・残り時間・共有の位置、黒い地の置き場所、知らせと「音を出す」の重なり。取得は ViewerRig の偽物で流し込む。
@MainActor final class ViewerChromeTests: XCTestCase {
    /// 画像を1つ取り終えて、今出している状態にする
    private func openedImage(_ rig: ViewerRig) async throws -> ViewerModel.Item {
        let state = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes)
        await rig.viewer.mediaStateChanged(state)
        guard case .image(let item)? = rig.viewer.presented else { throw FakeFailure() }
        return item
    }

    /// HTML を1つ取り終えて、今出している状態にする
    private func openedHTML(_ rig: ViewerRig) async throws -> ViewerModel.Item {
        let state = try await fetch(rig, kind: "html", mime: "text/html", name: "h.html", bytes: htmlBytes, asked: .html, locator: .path("/h"))
        await rig.viewer.mediaStateChanged(state)
        guard case .html(let item)? = rig.viewer.presented else { throw FakeFailure() }
        return item
    }

    /// 窓を、画面の表示どおりに画像にして、左の端の1点の色（0〜255）を読む。窓の端は、どの場合も地だけが見える
    private func edgeColor(in window: UIWindow) throws -> (r: Int, g: Int, b: Int) {
        try XCTUnwrap(colors(in: window, at: ["端": CGPoint(x: 2, y: window.bounds.height / 2)])["端"])
    }

    /// 窓を1回だけ画像にして、名前の付いた点（窓の座標）の色を読む
    private func colors(in window: UIWindow, at points: [String: CGPoint]) throws -> [String: (r: Int, g: Int, b: Int)] {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let cg = try XCTUnwrap(image.cgImage)
        let w = cg.width, h = cg.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        data.withUnsafeMutableBytes { buf in
            let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            ctx?.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return points.mapValues { p in
            let x = min(w - 1, Int(p.x * image.scale)), y = min(h - 1, Int(p.y * image.scale))
            let i = (y * w + x) * 4
            return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]))
        }
    }

    /// 条件が成り立つまで、最大3秒待つ（状態を見て待つ。決まった時間だけの sleep ではない）
    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while true {
            if condition() { return true }
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// 黒い地は、画像・動画の後ろだけ。HTML は、システムの地（明るい表示では白）
    func testBlackGroundIsOnlyBehindMedia() async throws {
        let rig = try await makeRig()
        let window = try mountForTest(ViewerHost(viewer: rig.viewer))
        window.overrideUserInterfaceStyle = .light
        defer { window.isHidden = true }
        _ = try await openedImage(rig)
        let black = await eventually { (try? self.edgeColor(in: window)).map { $0.r < 16 && $0.g < 16 && $0.b < 16 } == true }
        XCTAssertTrue(black, "画像の後ろが、黒い地になっていない")
        rig.viewer.close()
        _ = try await openedHTML(rig)
        let white = await eventually { (try? self.edgeColor(in: window)).map { $0.r > 240 && $0.g > 240 && $0.b > 240 } == true }
        XCTAssertTrue(white, "HTML の後ろが、システムの地（白）になっていない")
    }

    /// 地は、ビューア自身が敷く。半分の高さのシート（長押しのメニュー）が閉じきる前に開くと、OS は全画面の重ねの地を透明にするため、敷かないと後ろの端末の文字が透ける。
    /// 赤い画面の上で、その順に開いて、帯の中・左右の端・下の端に、赤が出ないことを見る。メニューは OS が明るくても暗いが、ビューアは OS に従う（明るい時は白い地）
    func testHTMLOpenedRightAfterAMenuHidesTheScreenBehind() async throws { try await checkGroundAfterMenu(.light, openHTMLOnly) }
    func testMessageOpenedRightAfterAMenuHidesTheScreenBehind() async throws { try await checkGroundAfterMenu(.dark, openMessageOnly) }

    private func checkGroundAfterMenu(_ style: UIUserInterfaceStyle, _ open: (ViewerRig) async throws -> Void) async throws {
        let rig = try await makeRig()
        try await open(rig)
        let shown = MenuThenViewer.Shown()
        let window = try mountForTest(MenuThenViewer(shown: shown, viewer: rig.viewer))
        defer { window.isHidden = true }
        window.overrideUserInterfaceStyle = style
        window.makeKeyAndVisible()
        // 重ねている物が、出終わっているか
        func settled() -> Bool {
            guard let top = window.rootViewController?.presentedViewController else { return false }
            return !top.isBeingPresented && !top.isBeingDismissed && top.transitionCoordinator == nil && top.viewIfLoaded?.window != nil
        }
        shown.menu = true
        let menuShown = await eventually { settled() }
        XCTAssertTrue(menuShown, "前提: メニューのシートが出ない")
        let menu = try XCTUnwrap(window.rootViewController?.presentedViewController)
        shown.menu = false
        // 閉じ始めてから、閉じきる前に開く（同じ時に指示すると、OS が閉じきってから開くので、透明にならない）
        let closing = await eventually { menu.isBeingDismissed }
        XCTAssertTrue(closing, "前提: メニューのシートが閉じ始めない")
        shown.viewer = true
        // OS は、メニューの入れ物をビューアに使い回すことがあるので（暗い指定も残る。FollowsOSScheme が外す）、入れ物が替わったかでなく、閉じるのボタンが出たかで見る
        let viewerShown = await eventually { settled() && self.leadingBarButtonFrame(in: window) != nil }
        XCTAssertTrue(viewerShown, "前提: ビューアが出ない")
        let size = window.bounds.size, barY = window.safeAreaInsets.top + 22
        let seen = try colors(in: window, at: [
            "帯の × と文の間": CGPoint(x: size.width * 0.2, y: barY), "左の端": CGPoint(x: 2, y: size.height / 2),
            "右の端": CGPoint(x: size.width - 3, y: size.height / 2), "下の端": CGPoint(x: size.width / 2, y: size.height - 3)])
        for (place, c) in seen {
            let ground = style == .light ? c.r > 240 && c.g > 240 && c.b > 240 : c.r < 16 && c.g < 16 && c.b < 16
            XCTAssertTrue(ground, "\(place)が、システムの地になっていない（後ろが透けている）\(c)")
        }
    }

    private func openHTMLOnly(_ rig: ViewerRig) async throws { _ = try await openedHTML(rig) }
    private func openMessageOnly(_ rig: ViewerRig) async throws {
        let state = try await fetch(rig, kind: "image", mime: "image/png", name: "bad.png", bytes: Data("not an image".utf8))
        await rig.viewer.mediaStateChanged(state)
        guard rig.viewer.presented == nil, rig.viewer.message != nil else { throw FakeFailure() }
    }

    /// 画像と HTML は左右と下の端まで、動画は左右の端まで使い、どれも上は帯の下から始まる（余白を付けると、拡大した画像がその内側で切れる）
    func testMediaAndPagesUseTheWholeWidthBelowTheBar() async throws {
        let cases: [(String, Bool, (ViewerRig) async throws -> Void, (UIView) -> Bool)] = [
            ("画像", true, { _ = try await self.openedImage($0) }, { $0.next is QLPreviewController }),
            ("動画", false, { _ = try await self.openedVideo($0, playable: true) }, { $0.next is AVPlayerViewController }),
            ("HTML", true, openHTMLOnly, { $0 is WKWebView }),
        ]
        for (name, toBottom, open, isContent) in cases {
            let rig = try await makeRig()
            let window = try mountForTest(ViewerHost(viewer: rig.viewer))
            defer { window.isHidden = true }
            try await open(rig)
            func content() -> CGRect? { allViews(under: window).first(where: isContent).map { $0.convert($0.bounds, to: nil) } }
            let full = await eventually {
                content().map { $0.minX == 0 && $0.maxX == window.bounds.width && (!toBottom || $0.maxY == window.bounds.height) } == true
            }
            XCTAssertTrue(full, "\(name)が、端まで届いていない \(String(describing: content())) 窓 \(window.bounds)")
            let close = await closeFrame(window)
            let bar = try XCTUnwrap(close, "\(name): 閉じるが無い")
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(content()).minY, bar.maxY, "\(name)が、上の帯の下に潜っている")
        }
    }

    /// 動画を1つ取り終えて、今出している状態にする（確かめの答えは、引数で決める）
    private func openedVideo(_ rig: ViewerRig, playable: Bool) async throws -> ViewerModel.Item {
        rig.probe.setAnswer(playable: playable, seconds: playable ? 3 : 0)
        let state = try await fetch(rig, kind: "video", mime: "video/mp4", name: "v.mp4", bytes: Data("video".utf8), asked: .video)
        await rig.viewer.mediaStateChanged(state)
        switch rig.viewer.presented {
        case .video(let item)?, .exportOnly(let item, _)?: return item
        default: throw FakeFailure()
        }
    }

    /// 目印（識別子）の付いた、窓の中の部品を1つ。窓の座標での大きさを返す
    private func frame(of id: String, in window: UIWindow) -> CGRect? {
        findMarks(id, in: window).first.map { $0.convert($0.bounds, to: nil) }
    }

    /// 帯の中のボタン（UIKit の _UIButtonBarButton）の、窓での位置。いちばん左が閉じる（SwiftUI の識別子・目印は、帯の中では UIKit の木に届かない）
    private func leadingBarButtonFrame(in window: UIWindow) -> CGRect? {
        let frames = allViews(under: window)
            .filter { String(describing: type(of: $0)).contains("BarButton") }
            .map { $0.convert($0.bounds, to: nil) }
        return frames.min { $0.minX < $1.minX }
    }

    /// 閉じるの位置が出るまで、最大3秒待つ（状態を見て待つ）
    private func closeFrame(_ window: UIWindow) async -> CGRect? {
        _ = await eventually { self.leadingBarButtonFrame(in: window) != nil }
        return leadingBarButtonFrame(in: window)
    }

    /// 窓の中の部品を全部（自分を含めて）集める
    private func allViews(under root: UIView) -> [UIView] {
        var out: [UIView] = []
        var stack = [root]
        while let v = stack.popLast() {
            out.append(v)
            stack.append(contentsOf: v.subviews)
        }
        return out
    }

    /// 窓の中の、ほかの部品（ボタン）を、識別子の部品の中から探す
    private func button(under view: UIView) -> UIButton? {
        var stack: [UIView] = [view]
        while let current = stack.popLast() {
            if let button = current as? UIButton { return button }
            stack.append(contentsOf: current.subviews)
        }
        return nil
    }

    /// 残り時間の要素は、開いている項目のときに出る（文字の中身は、UIKit の木に出ないため、画面の写真で確かめる）
    func testRemainingTimeTextIsShownForTheOpenedItem() async throws {
        let rig = try await makeRig()
        let window = try mountForTest(ViewerHost(viewer: rig.viewer))
        defer { window.isHidden = true }
        let item = try await openedImage(rig)
        XCTAssertFalse(item.remaining.isEmpty, "残り時間の文が空")
        let shownRemaining = await testMarkAppears("mark.viewer.remaining", in: window)
        XCTAssertNotNil(shownRemaining, "残り時間が出ていない")
    }

    /// 期限が切れたら、文だけを出す。残り時間と共有は出さず、閉じるは出す
    func testExpiredItemShowsOnlyTheMessageAndClose() async throws {
        let rig = try await makeRig()
        let window = try mountForTest(ViewerHost(viewer: rig.viewer))
        defer { window.isHidden = true }
        let state = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes)
        await rig.viewer.mediaStateChanged(state)
        guard case .done(let origin, _, _, _, _) = state else { throw FakeFailure() }
        rig.now.date = rig.now.date.addingTimeInterval(60 * 60 * 24 * 365)   // 期限を過ぎさせる
        await rig.viewer.open(origin)
        let shownMark1 = await testMarkAppears("mark.viewer.message", in: window)
        XCTAssertNotNil(shownMark1, "期限切れの文が出ていない")
        XCTAssertNil(rig.viewer.presented, "期限切れなのに、中身を出している")
        XCTAssertTrue(findMarks("mark.viewer.remaining", in: window).isEmpty, "期限切れなのに、残り時間を出している")
        XCTAssertTrue(findMarks("viewer.share", in: window).isEmpty, "期限切れなのに、共有を出している")
        let shownMark2 = await closeFrame(window)
        XCTAssertNotNil(shownMark2, "閉じるが無い")
    }

    /// 開けなかった理由だけの時は、残り時間と共有を出さない（閉じるは出す）
    func testMessageOnlyHasNoRemainingNorShare() async throws {
        let rig = try await makeRig()
        let window = try mountForTest(ViewerHost(viewer: rig.viewer))
        defer { window.isHidden = true }
        let state = try await fetch(rig, kind: "image", mime: "image/png", name: "bad.png", bytes: Data("not an image".utf8))
        await rig.viewer.mediaStateChanged(state)
        let shownMark3 = await testMarkAppears("mark.viewer.message", in: window)
        XCTAssertNotNil(shownMark3, "開けなかった文が出ていない")
        XCTAssertTrue(findMarks("mark.viewer.remaining", in: window).isEmpty, "開けなかったのに、残り時間を出している")
        XCTAssertTrue(findMarks("viewer.share", in: window).isEmpty, "開けなかったのに、共有を出している")
        let shownMark4 = await closeFrame(window)
        XCTAssertNotNil(shownMark4, "閉じるが無い")
    }

    /// 書き出しだけの面（再生できない動画）は、残り時間と共有を出し、中身の代わりに説明の文を出す
    func testExportOnlyShowsRemainingAndShareWithTheNote() async throws {
        let rig = try await makeRig()
        let window = try mountForTest(ViewerHost(viewer: rig.viewer))
        defer { window.isHidden = true }
        _ = try await openedVideo(rig, playable: false)
        let shownMark5 = await testMarkAppears("viewer.share", in: window)
        XCTAssertNotNil(shownMark5, "書き出しの共有が出ていない")
        let shownMark6 = await testMarkAppears("mark.viewer.remaining", in: window)
        XCTAssertNotNil(shownMark6, "書き出しの残り時間が出ていない")
        let shownMark7 = await closeFrame(window)
        XCTAssertNotNil(shownMark7, "閉じるが無い")
        XCTAssertTrue(findMarks("mark.viewer.sound", in: window).isEmpty, "再生できない動画に、音のボタンを出している")
    }

    /// 共有は、押した時だけ作って出す（出した時に勝手に走らない）。出す先は、押したボタンを起点にする（iPad の popover の起点）
    func testShareIsPresentedOnlyAfterTapAndAnchoredOnTheButton() async throws {
        let rig = try await makeRig()
        let window = try mountForTest(ViewerHost(viewer: rig.viewer))
        defer { window.isHidden = true }
        _ = try await openedImage(rig)
        let markFound = await testMarkAppears("viewer.share", in: window)
        let mark = try XCTUnwrap(markFound, "共有が出ていない")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(window.rootViewController?.presentedViewController, "押していないのに、共有シートが出た")
        let shareButton = try XCTUnwrap(button(under: mark), "共有のボタンが無い")
        shareButton.sendActions(for: .primaryActionTriggered)
        let presented = await eventually { window.rootViewController?.presentedViewController is UIActivityViewController }
        XCTAssertTrue(presented, "押したのに、共有シートが出ない")
        let activity = try XCTUnwrap(window.rootViewController?.presentedViewController as? UIActivityViewController)
        XCTAssertTrue(activity.popoverPresentationController?.sourceView === shareButton, "共有シートの起点が、押したボタンではない")
        activity.dismiss(animated: false)
    }

    /// 閉じるは、どの状態でも同じ場所（左上）にある。状態ごとに、別の試験の組（rig と窓）で1つずつ開く（同じ組で続けて取ると、前の取得の途中の状態と混ざる）
    func testCloseKeepsTheSameTopLeftPlaceInEveryState() async throws {
        var places: [String: CGRect] = [:]
        func record(_ name: String, open: (ViewerRig) async throws -> Void) async throws {
            let rig = try await makeRig()
            let window = try mountForTest(ViewerHost(viewer: rig.viewer))
            defer { window.isHidden = true }
            try await open(rig)
            let closeFound = await closeFrame(window)
            let close = try XCTUnwrap(closeFound, "\(name): 閉じるが無い")
            places[name] = close
        }
        try await record("画像") { rig in _ = try await self.openedImage(rig) }
        try await record("HTML") { rig in _ = try await self.openedHTML(rig) }
        try await record("書き出し") { rig in _ = try await self.openedVideo(rig, playable: false) }
        try await record("開けなかった") { rig in
            let bad = try await fetch(rig, kind: "image", mime: "image/png", name: "bad.png", bytes: Data("x".utf8))
            await rig.viewer.mediaStateChanged(bad)
        }
        let first = try XCTUnwrap(places["画像"])
        XCTAssertLessThan(first.minX, 80, "閉じるが左にない")
        XCTAssertLessThan(first.minY, 120, "閉じるが上にない")
        for (name, rect) in places {
            XCTAssertEqual(rect.minX, first.minX, accuracy: 1, "\(name): 閉じるの横の位置が違う")
            XCTAssertEqual(rect.minY, first.minY, accuracy: 1, "\(name): 閉じるの縦の位置が違う")
        }
    }

    /// 中の知らせと「音を出す」は、重ならない（動画を出している間に、知らせを出す）
    func testNoticeDoesNotOverlapTheSoundButton() async throws {
        let rig = try await makeRig()
        let window = try mountForTest(ViewerHost(viewer: rig.viewer))
        defer { window.isHidden = true }
        _ = try await openedVideo(rig, playable: true)
        let soundFound = await testMarkAppears("mark.viewer.sound", in: window)
        let sound = try XCTUnwrap(soundFound, "音を出すボタンが無い")
        rig.viewer.linkBlocked()
        let noticeFound = await testMarkAppears("mark.viewer.notice", in: window)
        let notice = try XCTUnwrap(noticeFound, "中の知らせが出ていない")
        let soundRect = sound.convert(sound.bounds, to: nil)
        let noticeRect = notice.convert(notice.bounds, to: nil)
        XCTAssertFalse(soundRect.intersects(noticeRect), "中の知らせと「音を出す」が重なっている（音: \(soundRect)・知らせ: \(noticeRect)）")
    }

    /// 「音を出す」は、プレイヤーの下の段にある（プレイヤーの上に重ねない）。プレイヤーの下の辺より下から始まる
    func testSoundButtonSitsBelowThePlayerNotOverlaid() async throws {
        let rig = try await makeRig()
        let window = try mountForTest(ViewerHost(viewer: rig.viewer))
        defer { window.isHidden = true }
        _ = try await openedVideo(rig, playable: true)
        let playerFound = await testMarkAppears("mark.viewer.player", in: window)
        let player = try XCTUnwrap(playerFound, "動画のプレイヤーが出ていない")
        let soundFound = await testMarkAppears("mark.viewer.sound", in: window)
        let sound = try XCTUnwrap(soundFound, "音を出すボタンが無い")
        let playerRect = player.convert(player.bounds, to: nil)
        let soundRect = sound.convert(sound.bounds, to: nil)
        XCTAssertGreaterThanOrEqual(soundRect.minY, playerRect.maxY - 1, "「音を出す」がプレイヤーの上に重なっている（音: \(soundRect)・プレイヤー: \(playerRect)）")
    }
}

/// 赤い画面の上に、半分の高さのシートと、全画面のビューアを出す（本物の画面と同じ部品の順）
private struct MenuThenViewer: View {
    @Observable @MainActor final class Shown {
        var menu = false
        var viewer = false
    }
    @Bindable var shown: Shown
    let viewer: ViewerModel
    var body: some View {
        Color.red.ignoresSafeArea()
            .sheet(isPresented: $shown.menu) { Text("メニュー").presentationDetents([.medium, .large]).modifier(DarkSheet()) }   // 本物の長押しのメニューと同じく、いつも暗い
            .fullScreenCover(isPresented: $shown.viewer) { ViewerHost(viewer: viewer) }
    }
}
