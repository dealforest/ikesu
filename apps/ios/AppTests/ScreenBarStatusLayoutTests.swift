import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink
import IkesuProtocol

/// 帯の中に出した状態の区画が、帯の高さ 48 の中（上下の余白 2 を除く 44）に収まり、ボタンの高さが 28 以上、
/// 3つの当たり（mark.screen.hit.*）が 44 以上のままかを、窓の幅（374・375・376・430）と文字の大きさを変えながら確かめる。
/// 状態は2つ: 「回線が切れました」（ボタン無し）と「再接続しました」（「顔・指紋で操作再開」のボタン）。PC 名は短い物と長い物。
/// 落ちた組み合わせは、すべて1つの失敗にまとめて書き出す。
@MainActor final class ScreenBarStatusLayoutTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var link: FakeLink!
    private var models: ScreenModels!

    /// PC 名を入れて、画面を開ける所まで作る（ScreenBarTests と同じ道）
    private func prepare(machine: String) async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        link = try await addOperableWithScreen(app, w, "a", terminal: FakeTerminal(w.rec), name: machine)
        models = ScreenModels(app: app)
    }

    override func tearDown() async throws {
        models = nil
        link = nil
        world = nil
        app = nil
    }

    /// 本物の ScreenView を、窓に載せる（ScreenBarTests と同じ組み合わせ）
    private func mountScreen(category: UIContentSizeCategory) throws -> UIWindow {
        let m = models!
        return try mountForTest(ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                           files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                           touch: m.touch, settings: m.settings, pairing: m.pairing, models: m),
                                category: category)
    }

    /// 画面を開き、スペース名を届け、「$ 」を届けて最後の画面を残す（hasLastScreen が立つ）
    private func openScreenWithLastScreen() async throws {
        try await waitFor { self.link.sent.filter { $0["type"]?.stringValue == "screen_open" }.count >= 2 }
        link.emit(.message(jmsg("screen_opened", ["screen": .int(2)])))
        try await waitFor { self.app.screen.screenId == 2 }
        let object: [String: Any] = ["kind": "panes", "cols": 80, "rows": 24, "panes": [], "space": "main"]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        let bytes = Data([0x1B]) + Data("]7767;ikesu-ui;".utf8) + Data(Data(json.utf8).base64EncodedString().utf8) + Data([0x07])
        link.emit(.message(jmsg("screen_data", ["screen": .int(2), "data": .string(bytes.base64EncodedString())])))
        link.emit(.message(jmsg("screen_data", ["screen": .int(2), "data": .string(Data("$ ".utf8).base64EncodedString())])))
        try await waitFor { self.app.screen.hasLastScreen }
    }

    /// 回線を切る。最後の画面が残っている間の文「回線が切れました · 再接続中（閲覧のみ）」（ボタン無し・帯に出る）
    private func disconnect() async throws {
        link.finish(LinkClose(kind: .timeout))
        try await waitFor { self.models.screen.status?.place == .banner && self.models.screen.status?.button == ScreenStatus.Button.none }
    }

    /// つなぎ直して鍵がかかっている間の文「再接続しました（閲覧のみ）」（ボタン「顔・指紋で操作再開」）
    private func reconnectLocked() async throws {
        world.key.signing.setOutcome(.cancelled)
        app.connections.connectDisconnected()
        try await waitFor { self.world.links.made.count == 2 }
        world.links.made[1].emit(.ready(handshakeHash: Data(repeating: 2, count: 64)))
        try await waitFor { self.app.connections.sources["a"]?.auth == .headingsOnly }
        try await waitFor { self.models.screen.status?.place == .banner && self.models.screen.status?.button == .resume }
    }

    /// 窓の座標での、目印の枠（出ていなければ nil）。出るはずの目印に使う（出るまで最大1秒待つ）
    private func frame(_ id: String, in window: UIWindow) async -> CGRect? {
        guard let view = await testMarkAppears(id, in: window) else { return nil }
        return view.convert(view.bounds, to: window)
    }

    /// 窓の座標での、目印の枠を、待たずに見る（出ないはずの目印に使う。配置が決まった後で呼ぶ）
    private func frameNow(_ id: String, in window: UIWindow) -> CGRect? {
        guard let view = findMarks(id, in: window).first else { return nil }
        return view.convert(view.bounds, to: window)
    }

    /// 組み合わせを1つ測って、落ちた所を失敗の文に書き出す。帯に状態が出るのは、幅 375 以上・文字が xLarge より小さい時だけ
    private func measureCase(_ window: UIWindow, width: CGFloat, size: UIContentSizeCategory, label: String,
                             expectBarStatus: Bool, failures: inout [String]) async {
        window.frame = CGRect(x: 0, y: 0, width: width, height: 800)
        window.traitOverrides.preferredContentSizeCategory = size
        window.layoutIfNeeded()
        // 窓の幅が変わって、右の端が 8 の余白で揃うまで待つ（状態を見る待ち。最大1秒）
        let deadline = ContinuousClock.now + .seconds(1)
        while ContinuousClock.now < deadline {
            if let bell = await frame("mark.screen.hit.bell", in: window), abs(bell.maxX - (width - 8)) < 1 { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard let space = await frame("mark.screen.space", in: window),
              let menu = await frame("mark.screen.hit.menu", in: window),
              let machine = await frame("mark.screen.hit.machine", in: window),
              let bell = await frame("mark.screen.hit.bell", in: window) else {
            failures.append("\(label): 目印が出ない"); return
        }
        let button = frameNow("mark.screen.statusAction", in: window)   // 題のボタンが無い状態もあるので、待たない
        for (name, r) in [("≡", menu), ("PC 名", machine), ("ベル", bell)] {
            if r.width < 44 || r.height < 44 { failures.append("\(label): \(name) の当たりが 44 より小さい \(r.width)x\(r.height)") }
            if r.minX < 0 || r.maxX > width + 0.5 { failures.append("\(label): \(name) の当たりが窓の外 \(r)") }
        }
        let inBar = !findMarks("mark.screen.statusText", in: window).isEmpty
        if inBar != expectBarStatus { failures.append("\(label): 帯に状態が出るかが違う（期待 \(expectBarStatus)）") }
        // 状態は、帯の中と上の帯の外（banner）の、どちらか一方だけに出る
        let inBanner = !findMarks("mark.screen.bannerStatus", in: window).isEmpty
        if models.screen.status != nil, inBar == inBanner { failures.append("\(label): 状態が、帯の中と外の両方か、どちらにも無い（帯 \(inBar) / 外 \(inBanner)）") }
        guard expectBarStatus else { return }
        if space.height > 44 { failures.append("\(label): 区画の高さ \(space.height) > 44") }
        if let b = button, b.height < 28 { failures.append("\(label): ボタンの高さ \(b.height) < 28") }
        failures += fitFailures(label: label, space: space, button: button)
    }

    /// 文とボタンの題が切れないか。切れない時の幅（別の大きさ無しの版）と比べる。題は fixedSize の幅、文は1行の幅の 0.8 まで縮められる
    private func fitFailures(label: String, space: CGRect, button: CGRect?) -> [String] {
        guard let result = models.screen.status else { return [] }
        var out: [String] = []
        if let title = ScreenStatusView.title(for: result.button) {
            if button == nil { out.append("\(label): 題のボタンの目印が出ない") }
            let natural = UIHostingController(rootView: Button(title) {}.buttonStyle(.bordered).controlSize(.small).fixedSize().font(.callout).dynamicTypeSize(.large))
                .sizeThatFits(in: CGSize(width: 100_000, height: 100_000)).width
            if let b = button, b.width < natural - 0.5 { out.append("\(label): 題が切れる（必要 \(Int(natural)) / 実際 \(Int(b.width))）") }
            let line = UIHostingController(rootView: Text(result.text).font(.caption).fixedSize().dynamicTypeSize(.large))
                .sizeThatFits(in: CGSize(width: 100_000, height: 100_000)).width
            if space.width < line * 0.8 { out.append("\(label): 文が切れる（必要 \(Int(line * 0.8)) / 区画 \(Int(space.width))）") }
        } else {
            let two = UIHostingController(rootView: Text("あ\nあ").font(.caption).dynamicTypeSize(.large))
                .sizeThatFits(in: CGSize(width: 100_000, height: 100_000)).height
            let h = UIHostingController(rootView: Text(result.text).font(.caption).fixedSize(horizontal: false, vertical: true).frame(width: space.width / 0.8).dynamicTypeSize(.large))
                .sizeThatFits(in: CGSize(width: space.width / 0.8, height: 100_000)).height
            if h > two + 1 { out.append("\(label): 文が2行に収まらない（高さ \(Int(h)) / 2行 \(Int(two))）") }
        }
        return out
    }

    /// 1つの状態・1つの文字の大きさで、幅 374・375・376・430 の境を見る（試験を分けて、1つを短く保つ）
    private func runBoundary(state: String, size: UIContentSizeCategory) async throws {
        var failures: [String] = []
        let name = "とても長い PC の名前 " + String(repeating: "あ", count: 40)
        try await prepare(machine: name)
        let window = try mountScreen(category: .large)
        try await openScreenWithLastScreen()
        try await disconnect()
        if state == "操作再開" { try await reconnectLocked() }
        for width in [CGFloat(374), 375, 376, 430] {
            await measureCase(window, width: width, size: size, label: "\(state) 幅\(Int(width)) \(size.rawValue)",
                              expectBarStatus: width >= 375 && size == .large, failures: &failures)
        }
        window.isHidden = true
        XCTAssertTrue(failures.isEmpty, "落ちた組み合わせ:\n" + failures.joined(separator: "\n"))
    }

    func testCutOffStatusAtLargeText() async throws { try await runBoundary(state: "切れた", size: .large) }
    func testCutOffStatusAtXLargeText() async throws { try await runBoundary(state: "切れた", size: .extraLarge) }
    func testResumeStatusAtLargeText() async throws { try await runBoundary(state: "操作再開", size: .large) }
    func testResumeStatusAtXLargeText() async throws { try await runBoundary(state: "操作再開", size: .extraLarge) }

    /// 判断待ちの1件（一覧の項目）。件数だけを使う試験で使う
    private func decisionItem(_ id: String) -> JSONValue {
        .object([
            "id": .string(id), "title": .string("題 \(id)"), "notify": .bool(true),
            "options": .array([.object(["id": .string("o1"), "label": .string("L1")])]),
            "allow_text": .bool(true), "multi_select": .bool(false), "media_items": .array([]),
            "location": .string("場所 \(id)"), "kind": .string("agent_prompt"),
            "locked": .bool(false), "offline_readonly": .bool(false),
        ])
    }

    /// ベルの件数: 0 件では数字が出ず、99 件では数字が出ても、ベルの当たりは 44 以上のまま窓の中に残る
    func testBellCountKeepsTheTargetAtZeroAndNinetyNine() async throws {
        var failures: [String] = []
        try await prepare(machine: "a")
        let window = try mountScreen(category: .large)
        try await openScreenWithLastScreen()
        // つながっている間に判断待ちを入れる（切れている間は、一覧の更新を受けない）
        for count in [0, 99] {
            link.emit(.message(jmsg("snapshot", ["decisions": .array((0..<count).map { decisionItem("d\($0)") })])))
            try await waitFor { self.models.screen.decisionCount == count }
            await measureCase(window, width: 360, size: .large, label: "件数 \(count)",
                              expectBarStatus: false, failures: &failures)
            // 件数の文字（レイアウトの後で見る）: 0 件では出ず、99 件では「99」が出ている
            let shownCount = findMarks("mark.screen.bell.count", in: window).first
            if count == 0, shownCount != nil { failures.append("件数 0 で件数の文字が出ている") }
            if count == 99, shownCount?.accessibilityLabel != "99" { failures.append("件数 99 で「99」が出ていない（今 \(shownCount?.accessibilityLabel ?? "なし")）") }
        }
        window.isHidden = true
        XCTAssertTrue(failures.isEmpty, "落ちた件数:\n" + failures.joined(separator: "\n"))
    }

    /// 窓の中の端末（TerminalHostView）を探す（深さ優先）
    private func findTerminal(_ view: UIView) -> TerminalHostView? {
        if let t = view as? TerminalHostView { return t }
        for sub in view.subviews { if let t = findTerminal(sub) { return t } }
        return nil
    }

    /// 端末の大きさが決まるまで待つ（配置し直して、大きさが2回続けて同じになるまで。時間では待たない）
    private func settledTerminal(_ window: UIWindow, _ term: TerminalHostView) async -> CGRect {
        var last: CGRect?
        for _ in 0..<200 {
            window.layoutIfNeeded()
            let now = term.convert(term.bounds, to: window)
            if now == last && now.height > 0 { return now }
            last = now
            try? await Task.sleep(for: .milliseconds(10))
        }
        return last ?? .zero
    }

    /// 状態が切れた・操作再開と変わっても、端末の大きさ（pt と列・行）は変わらない。開き直した後の送りは、ここでは見ていない（つなぎ直しの後に、送りが出ない流れのため）
    func testStatusChangesDoNotResizeTheTerminal() async throws {
        try await prepare(machine: "a")
        let window = try mountScreen(category: .large)
        try await openScreenWithLastScreen()
        guard let term = findTerminal(window) else { return XCTFail("端末が見つからない") }
        // 各状態の配置が決まった後で、端末を取り直して比べる（作り直し・配置の変化を、次の状態へ進む前に見る）
        let connected = await settledTerminal(window, term)
        let grid = term.gridSize
        let layout = term.lastLayout
        let cell = term.cellSize
        try await Task.sleep(for: .milliseconds(500))   // 200ms の待ちを越えてから数える
        let resizes = resizeCount()

        try await disconnect()
        let cutFound = findTerminal(window)
        let cut = await settledTerminal(window, term)
        let cutGrid = term.gridSize
        XCTAssertTrue(cutFound === term, "切れた時に端末が作り直された")
        XCTAssertEqual(cut, connected, "切れた時に端末の大きさ（pt）が変わった")
        XCTAssertEqual(cutGrid.cols, grid.cols, "切れた時に列が変わった")
        XCTAssertEqual(cutGrid.rows, grid.rows, "切れた時に行が変わった")
        XCTAssertEqual(term.lastLayout, layout, "切れた時に端末の配置の値が変わった")
        XCTAssertEqual(term.cellSize.width, cell.width, "切れた時に 1 文字の幅が変わった")

        try await reconnectLocked()
        let lockedFound = findTerminal(window)
        let locked = await settledTerminal(window, term)
        XCTAssertTrue(lockedFound === term, "つなぎ直して鍵がかかっている時に端末が作り直された")
        XCTAssertEqual(locked, connected, "鍵がかかっている時に端末の大きさ（pt）が変わった")
        XCTAssertEqual(term.lastLayout, layout, "鍵がかかっている時に端末の配置の値が変わった")

        // 操作できる所まで戻す（鍵を解いて、画面を開き直す）
        try await unlockReconnected()
        let resumedFound = findTerminal(window)
        let resumed = await settledTerminal(window, term)
        let resumedGrid = term.gridSize
        window.isHidden = true
        XCTAssertTrue(resumedFound === term, "操作できる時に端末が作り直された")
        XCTAssertEqual(resumed, connected, "操作できる時に端末の大きさ（pt）が変わった")
        XCTAssertEqual(resumedGrid.cols, grid.cols, "操作できる時に列が変わった")
        XCTAssertEqual(resumedGrid.rows, grid.rows, "操作できる時に行が変わった")
        XCTAssertEqual(term.lastLayout, layout, "操作できる時に端末の配置の値が変わった")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(resizeCount(), resizes, "状態が変わった時に、PC へ screen_resize が増えた")
    }

    /// つなぎ直した回線の鍵を解き、PC が操作を許し、画面を開き直す（ScreenKeyRoutingTests と同じ手順）
    private func unlockReconnected() async throws {
        world.key.signing.setOutcome(.signed(Data([1])))
        let fresh = world.links.made[1]
        app.unlockTapped()
        try await waitFor { self.app.connections.sources["a"]?.auth == .awaitingOperateOK }
        fresh.emit(.message(jmsg("operate_ok")))
        try await waitFor { self.app.connections.sources["a"]?.auth == .operable }
        try await waitFor { fresh.sent.last?["type"]?.stringValue == "screen_open" }
        fresh.emit(.message(jmsg("screen_opened", ["screen": .int(2), "terminal_reply": .bool(false)])))
        try await waitFor { self.app.screen.screenId == 2 }
        try await waitFor { self.models.screen.status == nil }
    }

    /// 今まで PC へ出た screen_resize の数（つなぎ直した先の回線も含む）
    private func resizeCount() -> Int {
        world.links.made.reduce(0) { $0 + $1.sent.filter { $0["type"]?.stringValue == "screen_resize" }.count }
    }

    /// 上の帯（文字が大きくて、状態を帯の外へ出す時）は、端末の半分までしか広がらない
    func testTopBannersStayWithinHalfTheTerminal() async throws {
        try await prepare(machine: "a")
        let window = try mountScreen(category: .extraLarge)
        try await openScreenWithLastScreen()
        try await disconnect()
        var failures: [String] = []
        for height in [CGFloat(800), 320] {
            window.frame = CGRect(x: 0, y: 0, width: 390, height: height)
            window.layoutIfNeeded()
            guard let term = findTerminal(window) else { return XCTFail("端末が見つからない") }
            let termRect = await settledTerminal(window, term)
            guard let banners = await frame("mark.screen.banners", in: window) else {
                failures.append("高さ \(Int(height)): 目印が出ない"); continue
            }
            if banners.height > termRect.height / 2 + 0.5 { failures.append("高さ \(Int(height)): 帯 \(Int(banners.height)) > 端末の半分 \(Int(termRect.height / 2))") }
        }
        window.isHidden = true
        XCTAssertTrue(failures.isEmpty, "落ちた組み合わせ:\n" + failures.joined(separator: "\n"))
    }

    /// 長い知らせ（1000字）を出しても、上の帯は端末の半分で止まる（高さ 320 の窓で、上限に届く）
    func testLongBannerStopsAtHalfTheTerminal() async throws {
        try await prepare(machine: "a")
        let window = try mountScreen(category: .large)
        try await openScreenWithLastScreen()
        app.ui.banner = UIState.Banner(text: String(repeating: "長い知らせ。", count: 200), source: nil, kind: .key)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 320)
        window.layoutIfNeeded()
        guard let term = findTerminal(window) else { return XCTFail("端末が見つからない") }
        let termRect = await settledTerminal(window, term)
        let banners = await frame("mark.screen.banners", in: window)
        window.isHidden = true
        guard let b = banners else { return XCTFail("目印が出ない") }
        XCTAssertLessThanOrEqual(b.height, termRect.height / 2 + 0.5, "上の帯が端末の半分を超えた")
        XCTAssertGreaterThan(b.height, termRect.height / 2 - 2, "長い知らせが、半分の上限に届いていない（上限の試験になっていない）")
    }

    /// 空の上の帯は、端末の上端の当たりを取らない（知らせが無い時。左・中・右の上端 4pt）
    func testEmptyTopBannersDoNotTakeTheTerminalTop() async throws {
        try await prepare(machine: "a")
        let window = try mountScreen(category: .large)
        try await openScreenWithLastScreen()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        window.layoutIfNeeded()
        guard let term = findTerminal(window) else { return XCTFail("端末が見つからない") }
        _ = await settledTerminal(window, term)
        let empty = frameNow("mark.screen.banners", in: window)   // 知らせが無い時は出ないので、待たない
        XCTAssertLessThanOrEqual(empty?.height ?? -1, 40, "知らせが無い時、上の帯は中身の高さ（小さい）だけ")
        var failures: [String] = []
        for x in [CGFloat(20), 195, 370] {
            let p = term.convert(CGPoint(x: x, y: 4), to: window)
            guard let hit = window.hitTest(p, with: nil), hit.isDescendant(of: term) else {
                failures.append("x \(Int(x)): 端末の上端で、端末以外が当たりを取る")
                continue
            }
        }
        window.isHidden = true
        XCTAssertTrue(failures.isEmpty, "\n" + failures.joined(separator: "\n"))
    }

    /// 広い窓で、上の帯の横の空いた所は、端末が当たりを取る（知らせは中央の 420 だけ）
    func testTopBannerSideSpaceGoesToTheTerminal() async throws {
        try await prepare(machine: "a")
        let window = try mountScreen(category: .extraLarge)
        try await openScreenWithLastScreen()
        try await disconnect()
        window.frame = CGRect(x: 0, y: 0, width: 820, height: 800)
        window.layoutIfNeeded()
        guard let term = findTerminal(window) else { return XCTFail("端末が見つからない") }
        _ = await settledTerminal(window, term)
        var failures: [String] = []
        for x in [CGFloat(20), 800] {
            let p = term.convert(CGPoint(x: x, y: 24), to: window)
            guard let hit = window.hitTest(p, with: nil), hit.isDescendant(of: term) else {
                failures.append("x \(Int(x)): 知らせの横で、端末以外が当たりを取る")
                continue
            }
        }
        window.isHidden = true
        XCTAssertTrue(failures.isEmpty, "\n" + failures.joined(separator: "\n"))
    }
    /// 3つの押す所（≡・PC 名・ベル）の当たりは、互いに重ならない（識別子の数は、UI テスト側で見る）
    func testThreeTargetsDoNotOverlap() async throws {
        try await prepare(machine: "a")
        let window = try mountScreen(category: .large)
        try await openScreenWithLastScreen()
        try await disconnect()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        window.layoutIfNeeded()
        var failures: [String] = []
        var rects: [(String, CGRect)] = []
        for (name, id) in [("≡", "mark.screen.hit.menu"), ("PC 名", "mark.screen.hit.machine"), ("ベル", "mark.screen.hit.bell")] {
            guard let r = await frame(id, in: window) else { failures.append("\(name): 目印が出ない"); continue }
            rects.append((name, r))
        }
        for i in 0..<rects.count { for j in (i + 1)..<rects.count where rects[i].1.intersects(rects[j].1) {
            failures.append("\(rects[i].0) と \(rects[j].0) の当たりが重なる")
        } }
        window.isHidden = true
        XCTAssertTrue(failures.isEmpty, "\n" + failures.joined(separator: "\n"))
    }
    /// 画面を開いている間（placeholder）は、文を帯にも上の帯にも出さない（入力欄の下の案内だけ）
    func testPlaceholderNeverShowsOnTheBarOrTheTop() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        link = try await addOperable(a, w, machineOf("a", name: "a"))
        models = ScreenModels(app: a)
        let window = try mountScreen(category: .large)
        try await waitFor { self.models.screen.status?.place == .placeholder }
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        window.layoutIfNeeded()
        let inBar = findMarks("mark.screen.statusText", in: window).isEmpty
        let banners = frameNow("mark.screen.banners", in: window)   // 開いている間は出ないので、待たない
        window.isHidden = true
        XCTAssertTrue(inBar, "開いている間の文が、帯に出ている")
        XCTAssertLessThanOrEqual(banners?.height ?? -1, 40, "開いている間の文が、上の帯に出ている")
    }
    /// 中央の案内は、横向きの低い窓（縦の段が compact）でも、窓の中に収まり、端末の上端は地が取る。
    /// 2つの状態を見る: 接続が切れた時（ボタン無し・文と地）と、PC が無い時（文・ボタン・地）
    func testCentreCutStaysInsideAShortWindow() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        link = try await addOperableWithScreen(a, w, "a", terminal: FakeTerminal(w.rec))
        models = ScreenModels(app: a)
        let window = try mountCentreWindow()
        defer { window.isHidden = true }   // 窓を隠すのは終わりの defer に（途中で失敗しても、窓が残らない）
        link.finish(LinkClose(kind: .timeout))
        try await waitFor { self.models.screen.status?.place == .center }
        try await assertCentreFits(window, expectButton: false)
    }

    /// 縦の iPhone で、中央の状態のボタンが出ている時、知らせは端末の枠の中に出て、ボタンと重ならない
    func testToastAvoidsTheCentreButtonOnAPortraitPhone() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        models = ScreenModels(app: a)
        let m = models!
        let screen = ScreenView(app: a, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        let window = try mountForTest(screen, category: .large)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)   // 縦の iPhone
        window.layoutIfNeeded()
        try await waitFor { self.models.screen.status?.place == .center && self.models.screen.status?.button == .openSettings }
        app.showToast("知らせの試験")
        let toast = await frame("mark.screen.toast", in: window)
        let button = await frame("mark.screen.centerButton", in: window)
        let term = try XCTUnwrap(findTerminal(window), "端末が見つからない")
        let termRect = term.convert(term.bounds, to: window)
        let toastRect = try XCTUnwrap(toast, "知らせの目印が出ている")
        _ = try XCTUnwrap(button, "中央のボタンの目印が出ている（比べる前に確かめる）")
        XCTAssertTrue(termRect.contains(toastRect), "縦の iPhone: 知らせが端末の枠の外へ出ている（知らせ \(toastRect)、端末 \(termRect)）")
        XCTAssertFalse(toastRect.intersects(button!), "縦の iPhone: 知らせが中央のボタンと重なる（知らせ \(toastRect)、ボタン \(button!)）")
        window.isHidden = true
    }

    func testCentreNoPCStaysInsideAShortWindow() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        models = ScreenModels(app: a)
        let window = try mountCentreWindow()
        defer { window.isHidden = true }
        try await waitFor { self.models.screen.status?.place == .center && self.models.screen.status?.button == .openSettings }
        try await assertCentreFits(window, expectButton: true)
    }

    /// 横向きの低い窓（compact）に、画面を載せる
    private func mountCentreWindow() throws -> UIWindow {
        let m = models!
        let screen = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        let window = try mountForTest(screen.environment(\.verticalSizeClass, .compact), category: .large)
        window.frame = CGRect(x: 0, y: 0, width: 568, height: 320)
        window.layoutIfNeeded()
        return window
    }

    /// 文・（ボタン）・地が窓の中に収まり、地が端末の上端を覆い、上端の当たりを端末が取らないこと
    private func assertCentreFits(_ window: UIWindow, expectButton: Bool) async throws {
        let term = try XCTUnwrap(findTerminal(window), "端末が見つからない")
        _ = await settledTerminal(window, term)
        let textFrame = await frame("mark.screen.centerText", in: window)
        let buttonFrame = await frame("mark.screen.centerButton", in: window)
        let backdropFrame = await frame("mark.screen.centerBackdrop", in: window)
        let top = term.convert(CGPoint(x: term.bounds.midX, y: 4), to: nil)
        let hit = window.hitTest(top, with: nil)
        let text = try XCTUnwrap(textFrame, "中央の案内の文が出ていない")
        let bounds = window.bounds
        XCTAssertTrue(bounds.contains(text), "中央の文が窓の外に出た: \(text) / \(bounds)")
        if expectButton {
            // 0台の手順は文が長く、ボタンは地を下へ動かして届く（U5 の要件）。届かなければ、動かしてから確かめる
            var button = try XCTUnwrap(buttonFrame, "中央の案内のボタンが出ていない")
            if !bounds.contains(button), let target = findMarks("mark.screen.centerButton", in: window).first {
                var v: UIView? = target.superview
                while let cur = v, !(cur is UIScrollView) { v = cur.superview }
                if let scroll = v as? UIScrollView {
                    scroll.scrollRectToVisible(target.convert(target.bounds, to: scroll), animated: false)
                    window.layoutIfNeeded()
                    button = target.convert(target.bounds, to: window)
                }
            }
            XCTAssertTrue(bounds.contains(button), "中央のボタンが、動かしても窓の外に出たまま: \(button) / \(bounds)")
        }
        let backdrop = try XCTUnwrap(backdropFrame, "中央の地が出ていない")
        XCTAssertTrue(backdrop.contains(top), "中央の地が、端末の上端の当たりを覆っていない")
        XCTAssertFalse(hit.map { $0.isDescendant(of: term) } ?? false, "中央の地が、端末の上端の当たりを取っていない")
    }

    /// 空の上の帯は、端末が低い（高さ 40）時も枠を取らず、端末の上端の当たりが端末に届く（C）。
    /// 端末の高さは窓の高さから一定の分を引いたものなので、800 の窓で測ってから、高さ 40 の端末になる窓の高さを決める
    func testEmptyBannersInALowWindowLeaveTheTerminalTop() async throws {
        try await prepare(machine: "a")
        let window = try mountScreen(category: .large)
        try await openScreenWithLastScreen()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        window.layoutIfNeeded()
        guard let term = findTerminal(window) else { return XCTFail("端末が見つからない") }
        let tall = await settledTerminal(window, term)
        let windowHeight = 800 - tall.height + 40   // 40 は目安（行の高さで刻むので、20〜60 に入れば低い端末として扱う）
        var height = windowHeight
        var low = tall
        // 行の高さで刻むので、一度で狙えない時は、測った分だけ窓を縮めて測り直す（機種で刻みが違う）
        for _ in 0..<5 {
            window.frame = CGRect(x: 0, y: 0, width: 390, height: height)
            window.layoutIfNeeded()
            low = await settledTerminal(window, term)
            if (20...60).contains(low.height) { break }
            height -= low.height - 40
        }
        let empty = frameNow("mark.screen.banners", in: window)   // 知らせが無い時は出ないので、待たない
        let p = CGPoint(x: low.midX, y: low.minY + 2)
        let hit = window.hitTest(p, with: nil)
        window.isHidden = true
        XCTAssertTrue((20...60).contains(low.height), "端末が低い高さ（20〜60）にならない（前提）: \(low.height)")
        XCTAssertLessThanOrEqual(empty?.height ?? 0, 1, "知らせが無いのに、上の帯が高さを取っている")
        XCTAssertTrue(hit?.isDescendant(of: term) ?? false, "端末が低い時、上端の当たりを端末が取れていない")
    }

    /// 低い窓で、長いエラー・途中の文字（下の端）・送っている間の文を同時に出しても、上の帯と下の重ねは交わらず、どちらも端末の半分まで（D）
    func testBottomPartialAndLongBannerDoNotOverlapInALowWindow() async throws {
        try await prepare(machine: "a")
        let window = try mountScreen(category: .large)
        try await openScreenWithLastScreen()
        app.ui.banner = UIState.Banner(text: String(repeating: "長い知らせ。", count: 200), source: nil, kind: .key)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 260)
        window.layoutIfNeeded()
        models.voice.startForScreen(restoreToInputLine: { _ in })
        let recording = await settle { self.models.voice.state == .recording }
        XCTAssertTrue(recording, "前提: 録音が始まった")
        world.speech.partial(String(repeating: "途中の長い文。", count: 40))
        guard let term = findTerminal(window) else { models.voice.cancel(); return XCTFail("端末が見つからない") }
        let termRect = await settledTerminal(window, term)
        let banners = await frame("mark.screen.banners", in: window)
        let partial = await frame("mark.screen.voice.partial", in: window)
        models.voice.cancel()
        window.isHidden = true
        let b = try XCTUnwrap(banners, "前提: 上の帯が出ている")
        let p = try XCTUnwrap(partial, "前提: 途中の文字が出ている")
        XCTAssertFalse(b.intersects(p), "上の帯と途中の文字が重なる")
        XCTAssertLessThanOrEqual(b.height, termRect.height / 2 + 0.5, "上の帯が端末の半分を超えた")
        XCTAssertLessThanOrEqual(p.height, termRect.height / 2 + 0.5, "途中の文字が端末の半分を超えた")
    }

    /// 未登録で長いエラーが出ても、「設定を開く」は届く（縦・横の2つ）。
    /// (i) 案内の見える範囲は 44 以上の高さで、上の帯と交わらない。(ii) 下の端まで送ると、ボタンが見える範囲に入り、真ん中を端末が取らない。(iii) エラーを消した後も同じ
    func testUnregisteredLongErrorKeepsTheCentreButtonReachable() async throws {
        var failures: [String] = []
        for (label, size, compact) in [("縦 390×800", CGSize(width: 390, height: 800), false),
                                       ("横 667×375", CGSize(width: 667, height: 375), true)] {
            let (a, w) = startedApp()
            app = a
            world = w
            models = ScreenModels(app: a)
            let m = models!
            let screen = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                    files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                    touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
            let root = compact ? AnyView(screen.environment(\.verticalSizeClass, .compact)) : AnyView(screen)
            let window = try mountForTest(root, category: .large)
            window.frame = CGRect(origin: .zero, size: size)
            window.layoutIfNeeded()
            try await waitFor { self.models.screen.status?.place == .center && self.models.screen.status?.button == .openSettings }
            app.ui.banner = UIState.Banner(text: String(repeating: "長い知らせ。", count: 200), source: nil, kind: .key)
            window.layoutIfNeeded()
            let before = await reachFailures(window, label: label + "・エラーあり")
            app.dismissBanner()
            try await waitFor { self.app.ui.banner == nil }
            let after = await reachFailures(window, label: label + "・エラーを消した後")
            window.isHidden = true
            failures += before + after
        }
        XCTAssertTrue(failures.isEmpty, "\n" + failures.joined(separator: "\n"))
    }

    /// 案内の見える範囲（一番近い UIScrollView）と、ボタン・帯の位置を見て、落ちた所を返す
    private func reachFailures(_ window: UIWindow, label: String) async -> [String] {
        var out: [String] = []
        guard let term = findTerminal(window) else { return ["\(label): 端末が見つからない"] }
        let termRect = await settledTerminal(window, term)
        _ = termRect
        guard let buttonMark = findMarks("mark.screen.centerButton", in: window).first else {
            return ["\(label): 設定を開くボタンが出ない"]
        }
        var up: UIView? = buttonMark.superview
        while let v = up, !(v is UIScrollView) { up = v.superview }
        guard let scroll = up as? UIScrollView else {
            // 動かさずに見える形（横に並べた時、ボタンは動かない列に置く）。窓の中にあり、真ん中を端末が取らないこと
            guard let button = await frame("mark.screen.centerButton", in: window) else { return ["\(label): 動かさずに見えるボタンが出ない"] }
            if !window.bounds.contains(button) { out.append("\(label): 動かさずに、ボタンが窓の外に出ている") }
            let hit = window.hitTest(CGPoint(x: button.midX, y: button.midY), with: nil)
            if hit?.isDescendant(of: term) ?? false { out.append("\(label): ボタンの真ん中を端末が取っている") }
            return out
        }
        let visible = scroll.convert(scroll.bounds, to: window)
        if visible.height < 44 { out.append("\(label): 案内の見える範囲が 44 より低い（\(Int(visible.height))）") }
        // 出ていなければ、重なりは無い
        if let banners = frameNow("mark.screen.banners", in: window), banners.intersects(visible) {
            out.append("\(label): 案内の見える範囲が上の帯と交わる")
        }
        // 下の端まで送る。ボタンが見える範囲に入り、ボタンの真ん中を端末が取らない
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x,
                                        y: max(0, scroll.contentSize.height - scroll.bounds.height)), animated: false)
        window.layoutIfNeeded()
        if let button = await frame("mark.screen.centerButton", in: window) {
            let visibleNow = scroll.convert(scroll.bounds, to: window)
            if !visibleNow.contains(button) { out.append("\(label): 下まで送っても、ボタンが見える範囲に入らない") }
            let hit = window.hitTest(CGPoint(x: button.midX, y: button.midY), with: nil)
            if hit?.isDescendant(of: term) ?? false { out.append("\(label): ボタンの真ん中を端末が取っている") }
        } else {
            out.append("\(label): 下まで送った後、ボタンが出ない")
        }
        return out
    }
    /// PC 名のカプセルは、既定・大・XXL で、幅が整数の点・名前が切れない（文字の幅 + 余白 20 以上）、状態を出す時は 72 以下
    func testMachineNameCapsuleIsWholeAndNotCut() async throws {
        var failures: [String] = []
        let longName = "とても長い PC の名前 " + String(repeating: "あ", count: 40)
        let sizes: [(String, UIContentSizeCategory, DynamicTypeSize)] = [("既定", .large, .large),
                                                                       ("大", .extraLarge, .xLarge),
                                                                       ("XXL", .accessibilityExtraLarge, .accessibility1)]
        for (label, category, typeSize) in sizes {
            for (state, name) in [("ふだん", "a"), ("状態あり", longName)] {
                try await prepare(machine: name)
                let window = try mountScreen(category: category)
                try await openScreenWithLastScreen()
                if state == "状態あり" { try await disconnect() }
                window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
                window.layoutIfNeeded()
                let key = "\(label)・\(state)"
                guard let cap = await frame("mark.screen.machine", in: window) else {
                    failures.append("\(key): PC 名の目印が出ない"); window.isHidden = true; continue
                }
                if abs(cap.width - cap.width.rounded()) > 0.001 { failures.append("\(key): 幅が整数の点でない（\(cap.width)）") }
                if state == "ふだん" {
                    let text = UIHostingController(rootView: Text(name).dynamicTypeSize(typeSize).padding(.horizontal, 10))
                        .sizeThatFits(in: CGSize(width: 100_000, height: 100_000)).width
                    if cap.width < text - 0.5 { failures.append("\(key): 名前が切れる（文字 \(Int(text)) / 実際 \(Int(cap.width))）") }
                } else if category == .large, cap.width > 72.5 {   // 大きな文字では、状態は帯に出ず（banner）、上限は掛からない
                    failures.append("\(key): 状態を出す時の幅が 72 を超えた（\(Int(cap.width))）")
                }
                window.isHidden = true
            }
        }
        XCTAssertTrue(failures.isEmpty, "\n" + failures.joined(separator: "\n"))
    }

    /// 低い窓で、大きな文字の途中の文字（下の端）と「読み込んでいます…」の行（下の端・長いファイル名）と長いエラーを同時に出しても、
    /// 上の帯と交わらず、下の2つは端末の下の半分に収まる（縦 390×300）
    func testBottomLinesAndLongBannerDoNotOverlapInALowWindow() async throws {
        try await assertBottomLinesFit(width: 390, height: 300)
    }

    /// 横向き（キーボードを出した時の低い端末）でも、同じ3つが重ならず、下の2つは端末の下の半分に収まる（横 667×375）
    func testBottomLinesDoNotOverlapInLandscape() async throws {
        try await assertBottomLinesFit(width: 667, height: 375)
    }

    private func assertBottomLinesFit(width: CGFloat, height: CGFloat) async throws {
        try await prepare(machine: "a")
        let window = try mountScreen(category: .accessibilityExtraLarge)
        try await openScreenWithLastScreen()
        app.ui.banner = UIState.Banner(text: String(repeating: "長い知らせ。", count: 200), source: nil, kind: .key)
        window.frame = CGRect(x: 0, y: 0, width: width, height: height)
        window.layoutIfNeeded()
        models.voice.startForScreen(restoreToInputLine: { _ in })
        let recording = await settle { self.models.voice.state == .recording }
        XCTAssertTrue(recording, "前提: 録音が始まった")
        world.speech.partial(String(repeating: "途中の長い文。", count: 40))
        let target = try XCTUnwrap(models.files.begin(), "前提: 送り先がある")
        let longName = String(repeating: "長いファイル名", count: 6) + ".jpg"
        let job = Task {
            await models.files.picked(target: target, name: longName, fileExtension: "jpg",
                                      load: { try? await Task.sleep(for: .seconds(60)); return nil })
        }
        let progress = await frame("mark.screen.fileProgress", in: window)
        let partial = await frame("mark.screen.voice.partial", in: window)
        let banners = await frame("mark.screen.banners", in: window)
        var termRect: CGRect?
        if let term = findTerminal(window) { termRect = await settledTerminal(window, term) }
        models.voice.cancel()
        job.cancel()
        await job.value
        window.isHidden = true
        // 両方が半分に入らない時は、途中の文字を落とす（送っている間の文は必ず残る）。途中の文字が出ている時だけ、重なりを見る
        let g = try XCTUnwrap(progress, "前提: 読み込みの行が出ている")
        let b = try XCTUnwrap(banners, "前提: 上の帯が出ている")
        let t = try XCTUnwrap(termRect, "端末が見つからない")
        var bottom = [g]
        if let p = partial {
            bottom.append(p)
            XCTAssertFalse(b.intersects(p), "上の帯と途中の文字が重なる")
            XCTAssertFalse(p.intersects(g), "途中の文字と読み込みの行が重なる")
        }
        XCTAssertFalse(b.intersects(g), "上の帯と読み込みの行が重なる")
        for r in bottom {
            XCTAssertGreaterThanOrEqual(r.minY, t.midY - 1, "下の文が、端末の下の半分に収まらない（文の高さ \(Int(r.height))・端末 \(Int(t.height))・窓の高さ \(Int(height))）")
            XCTAssertLessThanOrEqual(r.maxY, t.maxY + 1, "下の文が、端末の下の端を越えた")
        }
    }

    /// 幅 375・とても長い PC 名・99 件・「操作を再開」が同時の時も、題は切れず、ベルは 64 以下、状態のボタンは 155 以上
    func testResumeWithLongNameAndNinetyNineKeepsTheTitleAndTheBell() async throws {
        var failures: [String] = []
        let name = "とても長い PC の名前 " + String(repeating: "あ", count: 40)
        try await prepare(machine: name)
        let window = try mountScreen(category: .large)
        try await openScreenWithLastScreen()
        link.emit(.message(jmsg("snapshot", ["decisions": .array((0..<99).map { decisionItem("d\($0)") })])))
        try await waitFor { self.models.screen.decisionCount == 99 }
        try await disconnect()
        try await reconnectLocked()
        try await waitFor { self.models.screen.decisionCount == 99 }
        await measureCase(window, width: 375, size: .large, label: "操作再開・長い名・99件 幅375", expectBarStatus: true, failures: &failures)
        if let bell = await frame("mark.screen.bell", in: window), bell.width > 64 {
            failures.append("ベルが 64 より広い（\(Int(bell.width))）")
        }
        if let button = await frame("mark.screen.statusAction", in: window), button.width < 155 {
            failures.append("状態のボタンが 155 より狭い（\(Int(button.width))）")
        }
        window.isHidden = true
        XCTAssertTrue(failures.isEmpty, "\n" + failures.joined(separator: "\n"))
    }

    /// 普通の文字・縦 390×800 で、長いファイル名の「送っています…」は2行で出る（1行の余白に縮めない）
    func testLongFileNameSendingLineIsTwoLinesAtNormalSize() async throws {
        try await prepare(machine: "a")
        let window = try mountScreen(category: .large)
        try await openScreenWithLastScreen()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        window.layoutIfNeeded()
        let target = try XCTUnwrap(app.screen.currentTarget(), "前提: 送り先がある")
        let longName = String(repeating: "長いファイル名", count: 6) + ".jpg"
        let job = Task {
            await models.files.picked(target: target, name: longName, fileExtension: "jpg",
                                      load: { try? await Task.sleep(for: .seconds(60)); return nil })
        }
        let line = await frame("mark.screen.fileProgress", in: window)
        job.cancel()
        await job.value
        window.isHidden = true
        let r = try XCTUnwrap(line, "前提: 読み込みの行が出ている")
        // 1行の文は約 19pt、2行は約 38pt。余白（外側 16 ＋内側 16）を足すと、1行は約 51、2行は約 70
        XCTAssertGreaterThanOrEqual(r.height, 62, "長いファイル名が2行で出ていない（高さ \(Int(r.height))）")
    }

    /// 途中の文字の出入りで、端末の枠・列と行の数・配置の値が変わらない（縦 390×300・大きな文字）
    func testPartialLineComingAndGoingKeepsTheTerminal() async throws {
        try await prepare(machine: "a")
        let window = try mountScreen(category: .accessibilityExtraLarge)
        try await openScreenWithLastScreen()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 300)
        window.layoutIfNeeded()
        let term = try XCTUnwrap(findTerminal(window), "前提: 端末がある")
        let before = await settledTerminal(window, term)
        let layoutBefore = term.lastLayout
        try await Task.sleep(for: .milliseconds(250))   // 端末の大きさの確定（200ms）を越えてから、数える
        let resizesBefore = resizeCount()
        var during: [CGRect] = [], layoutDuring: [TerminalHostView.LayoutSnapshot?] = []
        var after: [CGRect] = [], layoutAfter: [TerminalHostView.LayoutSnapshot?] = []
        // 出す → 消す → 出す（同じ録音の道で、二度）
        for _ in 0..<2 {
            models.voice.startForScreen(restoreToInputLine: { _ in })
            let recording = await settle { self.models.voice.state == .recording }
            XCTAssertTrue(recording, "前提: 録音が始まった")
            world.speech.partial("途中の文")
            let shown = await frame("mark.screen.voice.partial", in: window)
            XCTAssertNotNil(shown, "前提: 途中の文字が出ている")
            during.append(await settledTerminal(window, term))
            layoutDuring.append(term.lastLayout)
            models.voice.cancel()
            let gone = await settle { self.frameNow("mark.screen.voice.partial", in: window) == nil }
            XCTAssertTrue(gone, "前提: 途中の文字が消えた")
            after.append(await settledTerminal(window, term))
            layoutAfter.append(term.lastLayout)
        }
        try await Task.sleep(for: .milliseconds(250))
        let resizesAfter = resizeCount()
        window.isHidden = true
        for f in during + after { XCTAssertEqual(f, before, "途中の文字を出し入れしたら、端末の枠が変わった") }
        for l in layoutDuring + layoutAfter { XCTAssertEqual(l, layoutBefore, "途中の文字を出し入れしたら、列と行の数が変わった") }
        XCTAssertEqual(resizesAfter, resizesBefore, "途中の文字を出し入れしたら、PC へ screen_resize が増えた")
    }

    /// 途中の文字だけが出ている時、端末の下の半分の空いた所は、端末が受け取る（下の文の重ねが当たりを取らない）
    func testLowerHalfOfTheTerminalIsTappableWithOnlyThePartialLine() async throws {
        try await prepare(machine: "a")
        let window = try mountScreen(category: .large)
        try await openScreenWithLastScreen()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        window.layoutIfNeeded()
        let term = try XCTUnwrap(findTerminal(window), "前提: 端末がある")
        let t = await settledTerminal(window, term)
        models.voice.startForScreen(restoreToInputLine: { _ in })
        let recording = await settle { self.models.voice.state == .recording }
        XCTAssertTrue(recording, "前提: 録音が始まった")
        world.speech.partial("途中の文")
        let shown = await frame("mark.screen.voice.partial", in: window)
        XCTAssertNotNil(shown, "前提: 途中の文字が出ている")
        // 下の半分の中で、途中の文字より上の空いた所（端末の高さの 3/4 の所）
        let point = CGPoint(x: t.midX, y: t.minY + t.height * 0.75)
        let hit = window.hitTest(point, with: nil)
        models.voice.cancel()
        window.isHidden = true
        XCTAssertTrue(hit?.isDescendant(of: term) == true, "下の半分の空いた所が、端末に届かない（届いた先: \(String(describing: hit)))")
    }
}
