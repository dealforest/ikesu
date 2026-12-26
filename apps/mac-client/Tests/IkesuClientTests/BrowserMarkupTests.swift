import AppKit
import WebKit
import XCTest
@testable import IkesuClientCore
@testable import IkesuClientUI

final class BrowserMarkupTests: XCTestCase {
    private func makePDF() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).pdf")
        var box = CGRect(x: 0, y: 0, width: 700, height: 900)
        let pdf = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        for title in ["Cover", "Chapter 2"] {
            pdf.beginPDFPage(nil)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: pdf, flipped: false)
            (title as NSString).draw(at: CGPoint(x: 90, y: 600), withAttributes: [
                .font: NSFont.systemFont(ofSize: 44, weight: .bold), .foregroundColor: NSColor.black
            ])
            NSGraphicsContext.restoreGraphicsState()
            pdf.endPDFPage()
        }
        pdf.closePDF()
        return url
    }

    @MainActor
    func testDocumentInkSnapshotsAndImageAttachment() throws {
        let url = try makePDF()
        defer { try? FileManager.default.removeItem(at: url) }
        let original = try Data(contentsOf: url)
        let doc = try XCTUnwrap(ReviewDocument(url: url, data: original))
        let canvas = ReviewCanvas(document: doc)
        let page = doc.pages[1]
        let point = CGPoint(x: 210, y: page.frame.minY + 300)
        canvas.tool = .pen
        canvas.beginInk(at: point)
        canvas.extendInk(to: CGPoint(x: 390, y: point.y))
        canvas.endInk()
        XCTAssertTrue(doc.pages[0].strokes.isEmpty)
        XCTAssertEqual(page.strokes.count, 1)
        let loc = page.location(at: CGPoint(x: 200, y: 300), zoom: 2)
        XCTAssertEqual(loc.page, 2)
        XCTAssertEqual(loc.detail.width, 280)
        let captures = try page.capture(loc)
        XCTAssertEqual(captures.count, 2)
        canvas.tool = .eraser
        canvas.beginInk(at: CGPoint(x: point.x + 100, y: point.y))
        canvas.endInk()
        XCTAssertTrue(page.strokes.isEmpty)
        XCTAssertNotEqual(try page.capture(loc)[0].png, captures[0].png)
        canvas.undoInk()
        XCTAssertEqual(page.strokes.count, 1)
        canvas.redoInk()
        XCTAssertTrue(page.strokes.isEmpty)
        let imageURL = url.deletingPathExtension().appendingPathExtension("png")
        let image = try XCTUnwrap(ReviewDocument(url: imageURL, data: captures[0].png))
        let imageLoc = image.pages[0].location(at: .zero, zoom: 1)
        XCTAssertNil(imageLoc.page)
        XCTAssertEqual(imageLoc.size.width, 840)
        XCTAssertEqual(imageLoc.detail.origin, .zero)
        XCTAssertEqual(try Data(contentsOf: url), original)
        let vc = BrowserCommentPopoverViewController(selection: BrowserSelectionContext(
            quote: "", pageURL: url.absoluteString, pageTitle: "PDF", location: loc
        ), tabPanes: [], selectedPaneID: nil)
        vc.contextImages = captures
        _ = vc.view
        XCTAssertTrue(vc.addButton.isEnabled)
        XCTAssertEqual(vc.images.count, 2)
        vc.addReference(captures[0].png)
        XCTAssertEqual(vc.images.count, 3)
    }

    @MainActor
    func testPDFNavigationPinsZoomAndDelivery() async throws {
        let url = try makePDF()
        defer { try? FileManager.default.removeItem(at: url) }
        let browser = BrowserPaneViewController(urlStore: WorkspaceURLStore(), initialURLString: url.absoluteString)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 870, height: 700),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentViewController = browser
        window.setContentSize(CGSize(width: 870, height: 700))
        window.layoutIfNeeded()
        for _ in 0..<200 where browser.markup == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        let viewer = try XCTUnwrap(browser.markup)
        XCTAssertTrue(browser.pencilButton.isEnabled)
        browser.togglePencil()
        window.layoutIfNeeded()
        XCTAssertTrue(viewer.isDrawing)
        let page = viewer.document.pages[1]
        let y = page.frame.minY + 312
        viewer.canvas.beginInk(at: CGPoint(x: 92, y: y))
        viewer.canvas.extendInk(to: CGPoint(x: 295, y: y))
        viewer.canvas.endInk()
        let loc = page.location(at: CGPoint(x: 295, y: 312), zoom: 1)
        let attachments = try ReviewImage.save(page.capture(loc))
        defer { if let file = attachments.first?.file { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) } }
        let item = BrowserReviewComment(selection: BrowserSelectionContext(
            quote: "", pageURL: url.absoluteString, pageTitle: "Draft", location: loc
        ), comment: "見出しを少し上に", attachments: attachments)
        browser.addQueuedComment(item)
        window.layoutIfNeeded()
        for zoom: CGFloat in [1, 2, 1.25] {
            viewer.setZoom(zoom)
            viewer.scroll.contentView.scroll(to: CGPoint(x: 60, y: page.frame.minY + 45))
            viewer.canvas.reveal(item.id)
            let button = try XCTUnwrap(viewer.canvas.subviews.compactMap { $0 as? NSButton }.first)
            XCTAssertEqual(button.frame.midX, 295, accuracy: 1)
            XCTAssertEqual(button.frame.midY, y, accuracy: 1)
            XCTAssertTrue(viewer.canvas.visibleRect.intersects(button.frame))
        }
        if let path = ProcessInfo.processInfo.environment["IKESU_MARKUP_SCREENSHOT"] {
            browser.view.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(browser.view.bitmapImageRepForCachingDisplay(in: browser.view.bounds))
            browser.view.cacheDisplay(in: browser.view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
        browser.updateActiveTabPanes([TabPaneTarget(paneID: "p1", workspaceID: "s1", tabID: "t1", focused: true, agent: "codex")])
        var completion: ((Bool, String) -> Void)?
        browser.onSendReviewTextToPane = { pane, text, finish in
            XCTAssertEqual(pane, "p1")
            XCTAssertTrue(text.contains("PDF 2ページ目"))
            XCTAssertTrue(text.contains("(295, 312)"))
            XCTAssertTrue(text.contains(item.comment))
            for attachment in attachments {
                XCTAssertTrue(text.contains(attachment.file.path))
                XCTAssertNotNil(NSImage(contentsOf: attachment.file))
            }
            completion = finish
        }
        browser.sendComments([item], to: "p1")
        XCTAssertNotNil(completion)
        completion?(false, "busy")
        XCTAssertFalse(browser.pinnedComments[0].isSent)
        XCTAssertEqual(browser.queuedComments, [item])
        browser.sendComments([item], to: "p1")
        let later = BrowserReviewComment(selection: item.selection, comment: "別の指摘")
        browser.addQueuedComment(later)
        completion?(true, "")
        XCTAssertEqual(browser.queuedComments, [later])
        XCTAssertTrue(browser.pinnedComments[0].isSent)
        let batch = BrowserCommentPromptFormatter.format(comments: [item, later])
        XCTAssertTrue(batch.contains("別の指摘"))
        XCTAssertEqual(batch.components(separatedBy: attachments[0].file.path).count, 2)
    }

    @MainActor
    func testMediaControlsBypassCommentCapture() async throws {
        let browser = BrowserPaneViewController(urlStore: WorkspaceURLStore(), initialURLString: nil)
        _ = browser.view
        let html = LocalDocumentRenderer.renderVideoViewerHTML(videoURL: URL(fileURLWithPath: "/dev/null"), title: "test")
        browser.webView.loadHTMLString(html, baseURL: nil)
        for _ in 0..<200 where browser.webView.isLoading { try await Task.sleep(nanoseconds: 20_000_000) }
        browser.setCommentModeEnabled(true)
        let result = try await browser.webView.evaluateJavaScript("""
            (() => {
              window.__ikesuSetVideoScenes([{time:0,label:'start',dataUrl:''},{time:5,label:'next',dataUrl:''}]);
              const video = document.querySelector('video');
              const button = document.querySelectorAll('.thumb-btn')[1];
              let hits = 0;
              const click = node => {
                node.addEventListener('click', () => hits++);
                return node.dispatchEvent(new MouseEvent('click', {bubbles:true, cancelable:true}));
              };
              return click(video) && click(button.querySelector('img')) && button.classList.contains('active') && hits === 2;
            })()
            """)
        XCTAssertEqual(result as? Bool, true)
        XCTAssertFalse(browser.isCommentPopoverOpen)
    }

    /// A comment on one scene thumbnail: a double click opens it with comment
    /// mode off, it is queued, edited, sent and marked on that thumbnail.
    @MainActor
    func testVideoSceneThumbnailTakesAComment() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ikesu-scene-comment-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let video = dir.appendingPathComponent("clip.mp4")
        try Data("not a video".utf8).write(to: video)
        let browser = BrowserPaneViewController(urlStore: WorkspaceURLStore(fileURL: dir.appendingPathComponent("urls.json")),
                                                initialURLString: nil)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 900),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentViewController = browser
        window.setContentSize(NSSize(width: 900, height: 900))
        window.layoutIfNeeded()
        let context = BrowserTabContext(workspaceID: "s1", workspaceLabel: "A", tabID: "t1")
        browser.activateContext(context, savedURL: nil, pageZoom: 1, isVisible: true)
        browser.updateActiveTabPanes([TabPaneTarget(paneID: "p1", workspaceID: "s1", tabID: "t1", focused: true, agent: "codex")])

        struct Timeout: Error { let what: String }
        func js(_ source: String) async -> Any? { try? await browser.webView.evaluateJavaScript(source) }
        func waitUntil(_ what: String, _ ready: () async -> Bool) async throws {
            let deadline = Date().addingTimeInterval(20)
            while !(await ready()) {
                if Date() >= deadline { throw Timeout(what: what) }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        let setScenes = """
            window.__ikesuSetVideoScenes([0, 0.4, 8.03].map((time, i) => ({time, label: ['0:00', '0:00', '0:08'][i], dataUrl: ''}))); 1
            """
        // This file has no scenes; the page says so before the test gives it some.
        let settled = "document.getElementById('timeline-text')?.textContent.includes('取得できません') === true"
        browser.loadURLString(video.absoluteString)
        try await waitUntil("the viewer") { await js(settled) as? Bool == true }
        _ = await js(setScenes)
        func badges() async -> [String]? {
            await js("Array.from(document.querySelectorAll('.thumb-btn')).map(b => b.querySelector('.thumb-badge')?.textContent ?? '')") as? [String]
        }
        // A click moves; the strip then scrolls, and the second click lands on
        // the next thumbnail. The comment is still for the one clicked first.
        func press(_ index: Int, detail: Int) async {
            _ = await js("document.querySelectorAll('.thumb-btn')[\(index)].dispatchEvent(new MouseEvent('click', {bubbles: true, detail: \(detail)})); 1")
        }
        XCTAssertFalse(browser.isCommentModeEnabled)
        await press(1, detail: 1)
        let label = await js("document.getElementById('ikesu-scene-comment').textContent") as? String
        XCTAssertEqual(label, "💬 0:00 にコメント")
        XCTAssertFalse(browser.isCommentPopoverOpen)
        await press(2, detail: 2)
        try await waitUntil("the comment box") { browser.isCommentPopoverOpen }
        var box = try XCTUnwrap(browser.activePopoverVC)
        XCTAssertEqual(box.titleLabel.stringValue, "シーン 0:00 にコメント")
        XCTAssertTrue(box.deleteButton.isHidden)
        box.setDraftText("文字を大きく")
        box.addButton.performClick(nil)
        XCTAssertEqual(browser.queuedComments.map(\.selection.sceneTime), [0.4])
        XCTAssertEqual(browser.queuedComments.first?.selection.resolvedFilePath, video.path)
        XCTAssertEqual(browser.commentCountBadge.label.stringValue, "1")
        try await waitUntil("the mark") { await badges() == ["", "💬", ""] }

        // The button opens the same comment again: saving replaces it.
        _ = await js("document.getElementById('ikesu-scene-comment').click(); 1")
        try await waitUntil("the box to edit") { browser.isCommentPopoverOpen }
        box = try XCTUnwrap(browser.activePopoverVC)
        XCTAssertEqual(box.commentTextView.string, "文字を大きく")
        XCTAssertFalse(box.deleteButton.isHidden)
        box.setDraftText("文字を2倍に")
        box.addButton.performClick(nil)
        XCTAssertEqual(browser.queuedComments.map(\.comment), ["文字を2倍に"])
        XCTAssertEqual(browser.pinnedComments.map(\.number), [1])

        // Marks come back after a reload, once the scenes are there.
        browser.loadURLString(video.absoluteString)
        try await waitUntil("the reload") {
            let empty = await js("document.querySelectorAll('.thumb-btn').length") as? Int == 0
            guard empty else { return false }
            return await js(settled) as? Bool == true
        }
        _ = await js(setScenes)
        try await waitUntil("the mark after a reload") { await badges() == ["", "💬", ""] }

        // While it is on its way a comment cannot be deleted: a failed send keeps it.
        var finishSend: ((Bool, String) -> Void)?
        browser.onSendReviewTextToPane = { _, _, finish in finishSend = finish }
        browser.sendComments(browser.queuedComments, to: "p1")
        let id = browser.queuedComments[0].id
        browser.handleBridgeMessage(type: "delete_pin", body: ["type": "delete_pin", "commentId": id.uuidString])
        finishSend?(false, "busy")
        XCTAssertEqual(browser.queuedComments.map(\.id), [id])

        // Another comment on its way does not stop this one from being edited in place.
        let other = BrowserReviewComment(selection: BrowserSelectionContext(quote: "x", pageURL: "about:blank", pageTitle: ""), comment: "別件")
        browser.addQueuedComment(other)
        browser.sendComments([other], to: "p1")
        _ = await js("document.querySelector('.thumb-badge').click(); 1")
        try await waitUntil("the box during another send") { browser.isCommentPopoverOpen }
        box = try XCTUnwrap(browser.activePopoverVC)
        box.setDraftText("文字を3倍に")
        box.addButton.performClick(nil)
        finishSend?(true, "")
        XCTAssertEqual(browser.queuedComments.map(\.id), [id])
        XCTAssertEqual(browser.queuedComments.map(\.comment), ["文字を3倍に"])

        var sent = ""
        browser.onSendReviewTextToPane = { _, text, finish in sent = text; finish(true, "") }
        browser.sendComments(browser.queuedComments, to: "p1")
        XCTAssertTrue(sent.contains("対象ファイル: \(video.path)"), sent)
        XCTAssertTrue(sent.contains("箇所: シーン 0:00\n再生位置: 0.40秒"), sent)
        XCTAssertFalse(sent.contains("位置: 画面の"), sent)
        XCTAssertTrue(sent.hasSuffix("コメント:\n文字を3倍に"), sent)
        try await waitUntil("the sent mark") { await badges() == ["", "✔", ""] }
        _ = await js("document.querySelector('.thumb-badge').click(); 1")
        try await waitUntil("the mark to go") { await badges() == ["", "", ""] }
        XCTAssertFalse(browser.pinnedComments.contains { $0.comment.id == id })
        XCTAssertTrue(browser.commentCountBadge.isHidden)

        // Another page cannot open a comment on the video by naming it.
        browser.webView.loadHTMLString("<html><body>other</body></html>", baseURL: URL(string: "https://example.com/"))
        try await waitUntil("another page") { browser.webView.url?.host == "example.com" && !browser.webView.isLoading }
        browser.handleBridgeMessage(type: "scene_comment", body: [
            "type": "scene_comment", "sceneTime": 0.4, "pageURL": video.absoluteString
        ])
        XCTAssertFalse(browser.isCommentPopoverOpen)
    }

    @MainActor
    func testWorkspaceChangeIsolatesPendingDelivery() {
        let browser = BrowserPaneViewController(urlStore: WorkspaceURLStore(), initialURLString: nil)
        _ = browser.view
        let a = BrowserTabContext(workspaceID: "s1", workspaceLabel: "A", tabID: "t1")
        let b = BrowserTabContext(workspaceID: "s2", workspaceLabel: "B", tabID: "t2")
        let pane = TabPaneTarget(paneID: "p1", workspaceID: "s1", tabID: "t1", focused: true, agent: "codex")
        browser.activateContext(a, savedURL: nil, pageZoom: 1, isVisible: true)
        browser.updateActiveTabPanes([pane])
        let selection = BrowserSelectionContext(quote: "draft", pageURL: "about:blank", pageTitle: "")
        let first = BrowserReviewComment(selection: selection, comment: "A")
        var completion: ((Bool, String) -> Void)?
        browser.onSendReviewTextToPane = { _, _, finish in completion = finish }
        browser.addQueuedComment(first)
        browser.sendComments([first], to: "p1")
        XCTAssertNotNil(completion)
        browser.activateContext(b, savedURL: nil, pageZoom: 1, isVisible: true)
        browser.updateActiveTabPanes([pane])
        XCTAssertTrue(browser.activeTabPanes.isEmpty)
        XCTAssertTrue(browser.queuedComments.isEmpty)
        XCTAssertTrue(browser.pinnedComments.isEmpty)
        let second = BrowserReviewComment(selection: selection, comment: "B")
        browser.addQueuedComment(second)
        completion?(true, "")
        XCTAssertEqual(browser.queuedComments, [second])
        browser.activateContext(a, savedURL: nil, pageZoom: 1, isVisible: true)
        XCTAssertTrue(browser.queuedComments.isEmpty)
        XCTAssertEqual(browser.pinnedComments.map(\.isSent), [true])
    }

    func testVideoSceneThresholdAndTimeMapping() {
        let low = "pts_time:0\nlavfi.scene_score=0.0\npts_time:2.1\nlavfi.scene_score=0.02\n"
        XCTAssertEqual(BrowserVideoScenes.candidates(low).map(\.time), [0, 2.1])
        let both = low + "pts_time:9\nlavfi.scene_score=0.1\n"
        XCTAssertEqual(BrowserVideoScenes.candidates(both).map(\.value), [1, 3])
        XCTAssertTrue(BrowserVideoScenes.candidates(both + "pts_time:12").isEmpty)
    }

    /// Red and green have nearly the same brightness. Comparing brightness
    /// alone scored the red-to-green cut 0 and dropped the green scene.
    func testVideoScenesCatchCutsBetweenColorsOfTheSameBrightness() throws {
        guard let ffmpeg = VideoSceneExtractor.findFFmpegPath() else {
            throw XCTSkip("ffmpeg is not installed")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ikesu-scene-color-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let video = dir.appendingPathComponent("colors.mp4")
        var args = ["-hide_banner", "-nostdin", "-y"]
        for color in ["0xFE0000", "0x018001", "0x0000FF", "0xFFFF00"] {
            args += ["-f", "lavfi", "-i", "color=c=\(color):s=160x90:r=10:d=2"]
        }
        args += ["-filter_complex", "concat=n=4:v=1:a=0", "-pix_fmt", "yuv420p", video.path]
        let (status, _) = VideoSceneExtractor.runFFmpeg(ffmpeg, args: args, registerProcess: { _ in })
        XCTAssertEqual(status, 0)
        XCTAssertEqual(BrowserVideoScenes.extract(video).map(\.time), [0, 2, 4, 6])
        XCTAssertEqual(VideoSceneExtractor.extract(videoURL: video) { _ in }.map(\.time), [0, 2, 4, 6])
    }
}
