import Foundation
import XCTest
@testable import IkesuClientCore

final class LocalDocumentRendererTests: XCTestCase {
    func testMarkdownRendersUTF8JapaneseTableAndLinks() throws {
        let md = """
        # Track A 実証結果

        > candidate_2/rewrite: Gemini応答を取得できません

        | 比較群 | 合成得点 | めくり点 |
        | --- | --- | --- |
        | 信玄のスピーチライター（実原稿） | 1.136 | 0.304 |

        - [UTF-8グラフと比較表](report.html)
        - コマンド: `uv run python audit.py`
        """
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("RESULT_TRACK_A_\(UUID().uuidString).md")
        try Data(md.utf8).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        XCTAssertTrue(LocalDocumentRenderer.shouldRender(tmp))
        let html = try XCTUnwrap(LocalDocumentRenderer.renderFile(at: tmp))
        XCTAssertTrue(html.contains("<meta charset=\"utf-8\">"))
        XCTAssertTrue(html.contains("<h1>Track A 実証結果</h1>"))
        XCTAssertTrue(html.contains("<table>"))
        XCTAssertTrue(html.contains("<th>比較群</th>"))
        XCTAssertTrue(html.contains("<td>信玄のスピーチライター（実原稿）</td>"))
        XCTAssertTrue(html.contains("<blockquote>"))
        XCTAssertTrue(html.contains("<a href=\"report.html\">UTF-8グラフと比較表</a>"))
        XCTAssertTrue(html.contains("<code>uv run python audit.py</code>"))
    }

    func testPlainTextFilesRenderWithUTF8MetaAndEscaping() throws {
        let json = "{\"タイトル\": \"<script>alert(1)</script>\"}\n"
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("experiment_\(UUID().uuidString).json")
        try Data(json.utf8).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        XCTAssertTrue(LocalDocumentRenderer.shouldRender(tmp))
        let html = try XCTUnwrap(LocalDocumentRenderer.renderFile(at: tmp))
        XCTAssertTrue(html.contains("<meta charset=\"utf-8\">"))
        XCTAssertTrue(html.contains("タイトル"))
        XCTAssertTrue(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"))
        XCTAssertFalse(html.contains("<script>alert(1)</script>"))
    }

    func testHTMLAndNonFileURLsAreNotIntercepted() {
        XCTAssertFalse(LocalDocumentRenderer.shouldRender(URL(fileURLWithPath: "/tmp/report.html")))
        XCTAssertFalse(LocalDocumentRenderer.shouldRender(URL(fileURLWithPath: "/tmp/image.png")))
        XCTAssertFalse(LocalDocumentRenderer.shouldRender(URL(string: "https://example.com/README.md")!))
    }

    func testSanitizesDangerousLinksAndRawHTMLInMarkdown() {
        let html = LocalDocumentRenderer.renderMarkdownHTML(
            "[click](javascript:alert(1)) <script>evil()</script>",
            title: "test.md"
        )
        XCTAssertFalse(html.contains("javascript:"))
        XCTAssertFalse(html.contains("<script>evil()</script>"))
        XCTAssertTrue(html.contains("href=\"#\""))
    }

    func testDecodeTextHandlesUTF8BOM() {
        let bom = Data([0xEF, 0xBB, 0xBF]) + Data("日本語テスト".utf8)
        XCTAssertEqual(LocalDocumentRenderer.decodeText(bom), "日本語テスト")
    }

    func testVideoViewerHTMLIncludesVideoPlayerSpinnerAndTimelineHook() {
        let url = URL(fileURLWithPath: "/tmp/demo.mp4")
        XCTAssertTrue(LocalDocumentRenderer.isVideoFile(url))
        let html = LocalDocumentRenderer.renderVideoViewerHTML(videoURL: url, title: "demo.mp4")
        XCTAssertTrue(html.contains("<meta charset=\"utf-8\">"))
        XCTAssertTrue(html.contains("<video id=\"ikesu-video\""))
        XCTAssertTrue(html.contains("file:///tmp/demo.mp4"))
        XCTAssertTrue(html.contains("__ikesuSetVideoScenes"))
        XCTAssertTrue(html.contains("シーン変化を抽出中"))
    }
}
