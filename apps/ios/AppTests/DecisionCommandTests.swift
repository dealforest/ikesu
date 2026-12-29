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

    /// 12行の原文（改行つき。2行や3行の制限が掛かれば、高さが足りなくなる）
    private let twelveLines = (0..<12).map { "echo line \($0) " + String(repeating: "abcdefghij", count: 4) }.joined(separator: "\n")

    /// 窓の中の、見出しの目印の文字（TestMark の text。見出しの文字そのもの）
    private func headingTexts(_ id: String, in window: UIWindow) -> [String] {
        findMarks(id, in: window).compactMap { $0.accessibilityLabel }.sorted()
    }

    private func unit(_ text: String, verdict: String, extra: [String: JSONValue] = [:]) -> JSONValue {
        var fields: [String: JSONValue] = ["label": .string("L"), "text": .string(text), "verdict": .string(verdict), "op": .string("")]
        fields.merge(extra) { _, new in new }
        return .object(fields)
    }

    // MARK: 全文

    /// 危険でない長い行（12行の原文）も、2行で切らず全文が出る（1行の何倍もの高さ）。コピーの文字は、元の原文のまま
    func testLongSafeLineShowsItsWholeText() async throws {
        let (app, detail, voice) = try await openedDetail(["approval_units": .array([unit("ls", verdict: "allow"), unit(twelveLines, verdict: "allow")])])
        let window = try mount(app, detail, voice)
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.decisions.unit.line", in: window)
        let lines = frames("mark.decisions.unit.line", in: window)
        XCTAssertEqual(lines.count, 2, "対照: 行が2つ")
        XCTAssertTrue(AccessibilityTree.enable(), "部品の木を出せる（読み上げの設定の入口）")
        let short = try XCTUnwrap(lines.first), long = try XCTUnwrap(lines.last)
        XCTAssertGreaterThanOrEqual(long.height, short.height * 11.5, "12行の原文は、全部の行が出ている（1行 \(short.height)、原文 \(long.height)）")
        let copied = await settle { selectableTexts(in: window).contains(twelveLines) }   // 木が出るまで待つ（状態を見る）
        XCTAssertTrue(copied, "選べる文に、12行の原文が全部入っている")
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
        XCTAssertEqual(headingTexts("mark.decisions.heading.caution", in: window), ["注意"], "危険な行の注意の見出しは1つ（文字は「注意」）")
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
        XCTAssertEqual(headingTexts("mark.decisions.heading.caution", in: window), ["注意", "注意"], "危険な行と警告で、注意が2つ（どちらも「注意」）")
    }

    /// 送れなかった理由（retry_error）の警告にも「注意」が付き、理由の文字は出る（警告の道）
    func testCautionHeadingForRetryWarning() async throws {
        let (app, detail, voice) = try await openedDetail(["retry_error": .string("送信に失敗しました")])
        let window = try mount(app, detail, voice)
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.decisions.heading.caution", in: window)
        XCTAssertEqual(headingTexts("mark.decisions.heading.caution", in: window), ["注意"], "警告の注意は1つ（文字は「注意」）")
        XCTAssertTrue(AccessibilityTree.enable(), "部品の木を出せる（読み上げの設定の入口）")
        let reason = await settle { selectableTexts(in: window).contains("送信に失敗しました") }
        XCTAssertTrue(reason, "警告の理由の文字が出ている")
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
        XCTAssertEqual(headingTexts("mark.decisions.heading.variable", in: window), ["変数", "変数"], "行の変数の見出し1つ + PC の変数の見出し1つ（それぞれ3行でも1つ。文字は「変数」）")
    }

    /// 「確認するコマンド」は、コマンド（承認の行が無い時の1行）の前に1つ
    func testCommandHeadingAboveCommand() async throws {
        let (app, detail, voice) = try await openedDetail(["approval_command": .string("make build")])
        let window = try mount(app, detail, voice)
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.decisions.heading.command", in: window)
        _ = await testMarkAppears("mark.decisions.command.text", in: window)
        let headings = frames("mark.decisions.heading.command", in: window)
        XCTAssertEqual(headingTexts("mark.decisions.heading.command", in: window), ["確認するコマンド"], "確認するコマンドの見出しは1つ（文字も）")
        let command = try XCTUnwrap(frames("mark.decisions.command.text", in: window).first)
        XCTAssertLessThan(try XCTUnwrap(headings.first).maxY, command.minY + 1, "見出しは、コマンドの上にある")
    }

    /// 選んでコピーできる文字（読み上げの木に出る文字）は、見出しを混ぜない元の行の文字と同じ。
    /// 注意: 実際に選んで写す事は見ていない（シミュレータのコピーは、Mac のクリップボードを書き換えるため、試験では使わない）
    func testLineTextMatchesTheOriginalBytes() async throws {
        let (app, detail, voice) = try await openedDetail(["approval_units": .array([
            unit("rm -rf /tmp/x", verdict: "ask", extra: ["variables": .array([.string("A")])]),
        ])])
        let window = try mount(app, detail, voice)
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.decisions.unit.line", in: window)
        XCTAssertTrue(AccessibilityTree.enable(), "部品の木を出せる（読み上げの設定の入口）")
        let copied = await settle { selectableTexts(in: window).contains("rm -rf /tmp/x") }   // 木が出るまで待つ（状態を見る）
        XCTAssertTrue(copied, "行の文字が、原文と同じ（見出しを混ぜない）: \(selectableTexts(in: window))")
    }
}
