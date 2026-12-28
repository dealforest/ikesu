import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuLink
import IkesuProtocol
import IkesuFeatures

/// コマンドの表示（P9b）の試験。全文が切れず、見出しが付く所に・付く数だけ付き、選んでコピーできる文字は今と同じ。
/// 見る物は目印（行・見出しの枠）と、選べる文の実体（UITextView の文字）。
@MainActor final class DecisionCommandTests: XCTestCase {
    /// 判断待ちの1件（コマンドの項目を足す）を入れて、詳細を開いた状態
    private func openedDetail(_ extra: [String: JSONValue]) async throws -> (AppModel, DecisionDetailModel, VoiceModel) {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("A"))
        var item: [String: JSONValue] = [
            "id": .string("d0"), "title": .string("題 d0"), "notify": .bool(true),
            "options": .array([.object(["id": .string("o1"), "label": .string("L1")])]),
            "allow_text": .bool(false), "multi_select": .bool(false), "media_items": .array([]),
            "location": .string("場所 d0"), "kind": .string("agent_prompt"),
            "locked": .bool(false), "offline_readonly": .bool(false),
        ]
        item.merge(extra) { _, new in new }
        link.emit(.message(jmsg("snapshot", ["decisions": .array([.object(item)])])))
        try await waitFor { app.store.items.count == 1 }
        let panel = DecisionsPanelModel(app: app)
        panel.open(id: app.store.items[0].id)
        return (app, try XCTUnwrap(panel.detail), VoiceModel(app: app))
    }

    /// 詳細の本文を、高さを十分に取って窓に載せる（全部が窓の中に入るように）
    private func mount(_ app: AppModel, _ detail: DecisionDetailModel, _ voice: VoiceModel, height: CGFloat = 1600) throws -> UIWindow {
        try mountForTest(DecisionDetailView(app: app, detail: detail, voice: voice)
            .frame(width: 375, height: height)
            .ignoresSafeArea()
            .environment(\.dynamicTypeSize, .large))
    }

    /// 窓の中の、目印の枠（窓の座標）を、上から順に
    private func frames(_ id: String, in window: UIWindow) -> [CGRect] {
        findMarks(id, in: window).map { $0.convert($0.bounds, to: window) }.sorted { $0.minY < $1.minY }
    }

    /// 窓の中の、文字の部品の文（アクセシビリティの木の見出しの文字。選べる文の実体は、SwiftUI の文字の部品にあり、ここから読む）
    private func selectableTexts(in window: UIView) -> [String] {
        var found: [String] = []
        var stack: [NSObject] = [window]
        var seen = Set<ObjectIdentifier>()
        while let object = stack.popLast() {
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            if let label = object.accessibilityLabel { found.append(label) }
            stack.append(contentsOf: (object as? UIView)?.subviews ?? [])
            stack.append(contentsOf: object.accessibilityElements?.compactMap { $0 as? NSObject } ?? [])
        }
        return found
    }

    /// 送れる長い行（2行の制限を超える）と、短い行
    private let longLine = "echo " + String(repeating: "abcdefghij", count: 16)   // 165 文字

    private func unit(_ text: String, verdict: String, extra: [String: JSONValue] = [:]) -> JSONValue {
        var fields: [String: JSONValue] = ["label": .string("L"), "text": .string(text), "verdict": .string(verdict), "op": .string("")]
        fields.merge(extra) { _, new in new }
        return .object(fields)
    }

    // MARK: 全文

    /// 危険でない長い行も、2行で切らず全文が出る（短い行の何倍もの高さ）。コピーの文字は、元の行そのまま
    func testLongSafeLineShowsItsWholeText() async throws {
        let (app, detail, voice) = try await openedDetail(["approval_units": .array([unit("ls", verdict: "allow"), unit(longLine, verdict: "allow")])])
        let window = try mount(app, detail, voice)
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.decisions.unit.line", in: window)
        let lines = frames("mark.decisions.unit.line", in: window)
        XCTAssertEqual(lines.count, 2, "対照: 行が2つ")
        let short = try XCTUnwrap(lines.first), long = try XCTUnwrap(lines.last)
        XCTAssertGreaterThanOrEqual(long.height, 3 * short.height, "長い行は3行以上の高さで、切られていない（短い行 \(short.height)、長い行 \(long.height)）")
        let copied = selectableTexts(in: window)
        XCTAssertTrue(copied.contains(longLine), "選べる文に、長い行が全部入っている")
    }

    // MARK: 見出し

    /// 危険な行の上に「注意」が1つ付く（見出しは、行の上）
    func testCautionHeadingAboveFlaggedLine() async throws {
        let (app, detail, voice) = try await openedDetail(["approval_units": .array([
            unit("rm -rf /tmp/x", verdict: "ask", extra: ["target": .string("/tmp/x"), "reason": .string("削除"), "rule": .string("r1")]),
        ])])
        let window = try mount(app, detail, voice)
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.decisions.unit.line", in: window)
        let caution = frames("mark.decisions.heading.caution", in: window)
        XCTAssertEqual(caution.count, 1, "危険な行の注意の見出しは1つ")
        let line = try XCTUnwrap(frames("mark.decisions.unit.line", in: window).first)
        XCTAssertLessThan(try XCTUnwrap(caution.first).maxY, line.minY + 1, "注意は行の上にある")
    }

    /// 警告（permission_warning）の前にも「注意」が付く（危険な行と合わせて2つ）
    func testCautionHeadingForWarningPermission() async throws {
        let (app, detail, voice) = try await openedDetail([
            "approval_units": .array([unit("rm -rf /tmp/x", verdict: "ask")]),
            "permission_warning": .string("この操作は元に戻せません"),
        ])
        let window = try mount(app, detail, voice)
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.decisions.heading.caution", in: window)
        XCTAssertEqual(frames("mark.decisions.heading.caution", in: window).count, 2, "危険な行と警告で、注意が2つ")
    }

    /// 変数の見出しは、変数のかたまりごとに1つ（3つ並んでも1つ）。PC の変数（approval_variables）も同じく1つ
    func testVariableHeadingOncePerGroup() async throws {
        let (app, detail, voice) = try await openedDetail([
            "approval_units": .array([unit("cp a b", verdict: "ask", extra: ["variables": .array([.string("A"), .string("B"), .string("C")])])]),
            "approval_variables": .array([.string("X"), .string("Y"), .string("Z")]),
        ])
        let window = try mount(app, detail, voice)
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.decisions.heading.variable", in: window)
        XCTAssertEqual(frames("mark.decisions.heading.variable", in: window).count, 2, "行の変数の見出し1つ + PC の変数の見出し1つ（それぞれ3行でも1つ）")
    }

    /// 「確認するコマンド」は、コマンド（承認の行が無い時の1行）の前に1つ
    func testCommandHeadingAboveCommand() async throws {
        let (app, detail, voice) = try await openedDetail(["approval_command": .string("make build")])
        let window = try mount(app, detail, voice)
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.decisions.heading.command", in: window)
        XCTAssertEqual(frames("mark.decisions.heading.command", in: window).count, 1, "確認するコマンドの見出しは1つ")
    }

    /// 選んでコピーできる文字は、見出しを混ぜない元の行のまま
    func testCopiedLineIsTheOriginalText() async throws {
        let (app, detail, voice) = try await openedDetail(["approval_units": .array([
            unit("rm -rf /tmp/x", verdict: "ask", extra: ["variables": .array([.string("A")])]),
        ])])
        let window = try mount(app, detail, voice)
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.decisions.unit.line", in: window)
        let texts = selectableTexts(in: window)
        XCTAssertTrue(texts.contains("rm -rf /tmp/x"), "行の文字は元のまま（見出しを混ぜない）: \(texts)")
    }
}

extension DecisionCommandTests {
    /// 写真（P9b の比べ用）。環境変数 IKESU_SHOT_DIR が有る時だけ書く（無ければ飛ばす）。暗い表示で、iPhone・iPad を別の場所へ。
    func testP9bCommandShots() async throws {
        guard let root = ProcessInfo.processInfo.environment["IKESU_SHOT_DIR"] else {
            throw XCTSkip("IKESU_SHOT_DIR が無い（写真は、流す時だけ書く）")
        }
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let dir = URL(fileURLWithPath: root).appendingPathComponent(device)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func snap(_ window: UIWindow, _ name: String) {
            window.overrideUserInterfaceStyle = .dark
            window.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            try? image.pngData()?.write(to: dir.appendingPathComponent("\(name).png"))
        }
        let longText = "echo " + String(repeating: "abcdefghij", count: 16)
        // 1つのコマンド（危険でない）
        do {
            let (app, detail, voice) = try await openedDetail(["approval_units": .array([unit("ls -la", verdict: "allow")])])
            let window = try mount(app, detail, voice)
            _ = await testMarkAppears("mark.decisions.unit.line", in: window)
            snap(window, "command-one")
            window.isHidden = true
        }
        // 危険なコマンド（注意と変数の見出し）
        do {
            let (app, detail, voice) = try await openedDetail(["approval_units": .array([
                unit("rm -rf /tmp/x", verdict: "ask", extra: ["target": .string("/tmp/x"), "reason": .string("削除"), "rule": .string("r1"),
                                                             "variables": .array([.string("A"), .string("B")])]),
            ]), "permission_warning": .string("この操作は元に戻せません")])
            let window = try mount(app, detail, voice, height: UIScreen.main.bounds.height)
            _ = await testMarkAppears("mark.decisions.heading.variable", in: window)
            snap(window, "command-danger")
            window.isHidden = true
        }
        // 長いコマンド（全文）
        do {
            let (app, detail, voice) = try await openedDetail(["approval_units": .array([unit(longText, verdict: "allow")])])
            let window = try mount(app, detail, voice)
            _ = await testMarkAppears("mark.decisions.unit.line", in: window)
            snap(window, "command-long")
            window.isHidden = true
        }
    }
}
