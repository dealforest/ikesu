import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink
import IkesuProtocol

/// 帯の中に出した状態の区画が、帯の高さ 48 の中（上下の余白 2 を除く 44）に収まり、ボタンの高さが 28 以上、
/// 3つの当たり（mark.screen.hit.*）が 44 以上のままかを、窓の幅（359・360・361・430）と文字の大きさを変えながら確かめる。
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

    /// 窓の座標での、目印の枠（出ていなければ nil）
    private func frame(_ id: String, in window: UIWindow) async -> CGRect? {
        guard let view = await testMarkAppears(id, in: window) else { return nil }
        return view.convert(view.bounds, to: window)
    }

    /// 組み合わせを1つ測って、落ちた所を失敗の文に書き出す。帯に状態が出るのは、幅 360 以上・accessibility でない文字の時だけ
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
        let button = await frame("mark.screen.statusAction", in: window)
        for (name, r) in [("≡", menu), ("PC 名", machine), ("ベル", bell)] {
            if r.width < 44 || r.height < 44 { failures.append("\(label): \(name) の当たりが 44 より小さい \(r.width)x\(r.height)") }
            if r.minX < 0 || r.maxX > width + 0.5 { failures.append("\(label): \(name) の当たりが窓の外 \(r)") }
        }
        let inBar = !findMarks("mark.screen.statusText", in: window).isEmpty
        if inBar != expectBarStatus { failures.append("\(label): 帯に状態が出るかが違う（期待 \(expectBarStatus)）") }
        guard expectBarStatus else { return }
        if space.height > 44 { failures.append("\(label): 区画の高さ \(space.height) > 44") }
        if let b = button, b.height < 28 { failures.append("\(label): ボタンの高さ \(b.height) < 28") }
    }

    /// 1つの状態・1つの文字の大きさで、幅 359・360・361・430 の境を見る（試験を分けて、1つを短く保つ）
    private func runBoundary(state: String, size: UIContentSizeCategory) async throws {
        var failures: [String] = []
        let name = "とても長い PC の名前 " + String(repeating: "あ", count: 40)
        try await prepare(machine: name)
        let window = try mountScreen(category: .large)
        try await openScreenWithLastScreen()
        try await disconnect()
        if state == "操作再開" { try await reconnectLocked() }
        for width in [CGFloat(359), 360, 361, 430] {
            await measureCase(window, width: width, size: size, label: "\(state) 幅\(Int(width)) \(size.rawValue)",
                              expectBarStatus: width >= 360 && size == .large, failures: &failures)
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
        }
        window.isHidden = true
        XCTAssertTrue(failures.isEmpty, "落ちた件数:\n" + failures.joined(separator: "\n"))
    }

    /// 状態が切れた・操作再開と変わっても、端末の大きさは変わらない（screen_resize を送らない）
    func testStatusChangesDoNotResizeTheTerminal() async throws {
        try await prepare(machine: "a")
        let window = try mountScreen(category: .large)
        try await openScreenWithLastScreen()
        let resizes = { self.link.sent.filter { $0["type"]?.stringValue == "screen_resize" }.count }
        let before = resizes()
        try await disconnect()
        try await reconnectLocked()
        window.isHidden = true
        XCTAssertEqual(resizes(), before, "状態の変化で screen_resize を送っている")
    }
}
