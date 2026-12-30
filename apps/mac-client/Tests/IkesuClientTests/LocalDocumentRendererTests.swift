import Foundation
import XCTest
import WebKit
@testable import IkesuClientCore
@testable import IkesuClientUI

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
        XCTAssertTrue(html.contains("preload=\"metadata\""))
        XCTAssertTrue(html.contains("__ikesuSetVideoPoster"))
        XCTAssertTrue(html.contains("file:///tmp/demo.mp4"))
        XCTAssertTrue(html.contains("__ikesuSetVideoScenes"))
        XCTAssertTrue(html.contains("シーン変化を抽出中"))
        XCTAssertTrue(html.contains("id=\"ikesu-fullscreen\""))
        XCTAssertTrue(html.contains("id=\"ikesu-speed\""))
    }

    /// The viewer runs in WebKit: scenes follow the playback position, the
    /// speed buttons set the rate, and full screen keeps the scene strip.
    @MainActor
    func testVideoViewerFollowsPlaybackSetsSpeedAndKeepsStripInFullScreen() async throws {
        let html = LocalDocumentRenderer.renderVideoViewerHTML(videoURL: URL(fileURLWithPath: "/tmp/missing.mp4"), title: "demo.mp4")
        let config = WKWebViewConfiguration()
        config.preferences.isElementFullscreenEnabled = true
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 700), configuration: config)
        webView.loadHTMLString(html, baseURL: nil)
        func js(_ source: String) async throws -> Any? {
            try await webView.evaluateJavaScript(source)
        }
        struct Timeout: Error { let what: String }
        func waitUntil(_ what: String, seconds: TimeInterval, _ ready: () async -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !(await ready()) {
                if Date() >= deadline { throw Timeout(what: what) }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        try await waitUntil("the viewer script to load", seconds: 10) {
            (try? await js("typeof window.__ikesuSceneAt")) as? String == "function"
        }
        _ = try await js("""
            window.__ikesuSetVideoScenes([0, 2, 4, 6].map(function(t) {
              return { time: t, label: '0:0' + t, dataUrl: 'data:image/gif;base64,R0lGODlhAQABAAAAACw=' };
            })); 1
            """)
        let got1 = try await js("window.__ikesuSceneAt(0)") as? Int
        XCTAssertEqual(got1, 0)
        let got2 = try await js("window.__ikesuSceneAt(4.9)") as? Int
        XCTAssertEqual(got2, 2)
        let got3 = try await js("window.__ikesuSceneAt(6)") as? Int
        XCTAssertEqual(got3, 3)

        let got4 = try await js("document.querySelectorAll('.speed-btn').length") as? Int

        XCTAssertEqual(got4, 6)
        _ = try await js("document.querySelector('.speed-btn[data-rate=\"2\"]').click(); 1")
        let got5 = try await js("document.getElementById('ikesu-video').playbackRate") as? Double
        XCTAssertEqual(got5, 2)
        let got6 = try await js("document.querySelector('.speed-btn.active').dataset.rate") as? String
        XCTAssertEqual(got6, "2")

        _ = try await js("document.getElementById('ikesu-fullscreen').click(); 1")
        try await waitUntil("the viewer to enter full screen", seconds: 5) {
            (try? await js("document.getElementById('ikesu-viewer').classList.contains('is-full')")) as? Bool == true
        }
        // The scene strip stays inside the full screen box.
        let got7 = try await js("document.getElementById('ikesu-viewer').contains(document.getElementById('timeline-strip'))") as? Bool
        XCTAssertEqual(got7, true)
        let got8 = try await js("getComputedStyle(document.querySelector('.timeline-box')).display") as? String
        XCTAssertEqual(got8, "block")
    }

    /// A portrait video gets portrait thumbnails; a landscape one keeps 120x68.
    @MainActor
    func testVideoViewerShowsPortraitThumbnailsForAPortraitVideo() async throws {
        let html = LocalDocumentRenderer.renderVideoViewerHTML(videoURL: URL(fileURLWithPath: "/tmp/missing.mp4"), title: "tall.mp4")
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
        webView.loadHTMLString(html, baseURL: nil)
        func js(_ source: String) async throws -> Any? {
            try await webView.evaluateJavaScript(source)
        }
        struct Timeout: Error { let what: String }
        func waitUntil(_ what: String, seconds: TimeInterval, _ ready: () async -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !(await ready()) {
                if Date() >= deadline { throw Timeout(what: what) }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        try await waitUntil("the viewer script to load", seconds: 10) {
            (try? await js("typeof window.__ikesuSetVideoScenes")) as? String == "function"
        }
        // One portrait frame (9x16) and one landscape frame (16x9).
        _ = try await js("""
            function frame(w, h) {
              var c = document.createElement('canvas'); c.width = w; c.height = h;
              return c.toDataURL('image/png');
            }
            window.__ikesuSetVideoScenes([
              { time: 0, label: '0:00', dataUrl: frame(9, 16) },
              { time: 2, label: '0:02', dataUrl: frame(16, 9) }
            ]); 1
            """)
        try await waitUntil("the thumbnails to load", seconds: 5) {
            (try? await js("Array.from(document.querySelectorAll('.thumb-img')).every(function(i) { return i.complete && i.naturalWidth > 0; })")) as? Bool == true
        }
        let size = "(function(i) { var r = document.querySelectorAll('.thumb-img')[i].getBoundingClientRect(); return r.width + 'x' + r.height; })"
        let tall = try await js("\(size)(0)") as? String
        let wide = try await js("\(size)(1)") as? String
        // Borders are 2px on each side.
        XCTAssertEqual(tall, "72x124")
        XCTAssertEqual(wide, "124x72")
    }

    func testMarkdownRendersInlineImagesInParagraphsAndTablesWithRelativeResolution() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ikesu-md-img-\(UUID().uuidString)", isDirectory: true)
        let subDir = dir.appendingPathComponent("outputs_r4", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let mdURL = dir.appendingPathComponent("RESULT_R4.md")
        let md = """
        # 画像テスト

        ![比較図を見る](outputs_r4/grid_r4.png)。段落内の画像と [通常リンク](outputs_r4/audit.json) と `![コード内](ignored.png)`。

        [![サムネ](outputs_r4/thumb.png)](outputs_r4/full.png)

        | 元画像 | 変換後の画像 |
        | --- | --- |
        | R3-3a | ![輝度版](outputs_r4/R3-3a_luma.png) |
        | 危険 | ![xss](javascript:alert(1)) |
        """
        try Data(md.utf8).write(to: mdURL)

        let html = try XCTUnwrap(LocalDocumentRenderer.renderFile(at: mdURL))
        let expectedGrid = subDir.appendingPathComponent("grid_r4.png").standardizedFileURL.absoluteString
        let expectedLuma = subDir.appendingPathComponent("R3-3a_luma.png").standardizedFileURL.absoluteString
        let expectedThumb = subDir.appendingPathComponent("thumb.png").standardizedFileURL.absoluteString

        // Paragraph & table images render as <img>, NOT !<a href=...>.
        XCTAssertTrue(html.contains("<img src=\"\(expectedGrid)\" alt=\"比較図を見る\">"))
        XCTAssertTrue(html.contains("<td><img src=\"\(expectedLuma)\" alt=\"輝度版\"></td>"))
        XCTAssertFalse(html.contains("!<a href="))

        // Normal links, linked images, and inline code spans still work cleanly.
        XCTAssertTrue(html.contains("<a href=\"outputs_r4/audit.json\">通常リンク</a>"))
        XCTAssertTrue(html.contains("<a href=\"outputs_r4/full.png\"><img src=\"\(expectedThumb)\" alt=\"サムネ\"></a>"))
        XCTAssertTrue(html.contains("<code>![コード内](ignored.png)</code>"))

        // Dangerous javascript: image src is blocked.
        XCTAssertFalse(html.contains("javascript:alert"))
        XCTAssertTrue(html.contains("<base href=\"\(dir.standardizedFileURL.absoluteString)"))
    }

    @MainActor
    func testMarkdownImagesActuallyLoadInBrowserPaneWebView() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ikesu-md-wkimg-\(UUID().uuidString)", isDirectory: true)
        let subDir = dir.appendingPathComponent("outputs_r4", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Minimal valid 1x1 red PNG.
        let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
        let pngData = try XCTUnwrap(Data(base64Encoded: pngBase64))
        let imgURL = subDir.appendingPathComponent("R3-3a_luma.png")
        try pngData.write(to: imgURL)

        let mdURL = dir.appendingPathComponent("RESULT_R4.md")
        let md = """
        ![見出し図](outputs_r4/R3-3a_luma.png)

        | 元画像 | 変換後の画像 |
        | --- | --- |
        | R3-3a | ![輝度版](outputs_r4/R3-3a_luma.png) |
        """
        try Data(md.utf8).write(to: mdURL)

        let pane = BrowserPaneViewController(urlStore: WorkspaceURLStore(), initialURLString: nil)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = pane
        pane.view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        window.layoutIfNeeded()
        pane.loadURLString(mdURL.absoluteString, persistToWorkspace: false)

        let exp = expectation(description: "WKWebView loads local markdown images")
        func poll(_ remaining: Int) {
            pane.webView.evaluateJavaScript(
                "Array.from(document.images).map(i => ({alt: i.alt, ok: i.complete && i.naturalWidth > 0}))"
            ) { value, _ in
                if let list = value as? [[String: Any]],
                   list.count == 2,
                   list.allSatisfy({ ($0["ok"] as? Bool) == true }) {
                    exp.fulfill()
                    return
                }
                if remaining > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        poll(remaining - 1)
                    }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { poll(60) }
        wait(for: [exp], timeout: 5.0)
        XCTAssertEqual(pane.urlField.stringValue, mdURL.absoluteString)
    }
}
