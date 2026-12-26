import AppKit
import WebKit
import XCTest
@testable import IkesuClientCore
@testable import IkesuClientUI

@MainActor
final class BrowserFolderViewTests: XCTestCase {
    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("ikesu 一覧+\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func writeImage(_ url: URL, _ width: Int, _ height: Int, _ color: NSColor = .systemTeal, type: NSBitmapImageRep.FileType = .png) throws {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        color.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: NSRect(x: width / 4, y: height / 4, width: width / 2, height: height / 2)).fill()
        NSGraphicsContext.restoreGraphicsState()
        try XCTUnwrap(rep.representation(using: type, properties: [:])).write(to: url)
    }

    private func open(_ url: URL, _ size: CGSize = CGSize(width: 900, height: 700)) -> (BrowserPaneViewController, NSWindow) {
        let browser = BrowserPaneViewController(urlStore: WorkspaceURLStore(), initialURLString: url.absoluteString)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = browser
        resize(window, size)
        addTeardownBlock { @MainActor in window.close() }
        return (browser, window)
    }

    private func resize(_ window: NSWindow, _ size: CGSize) {
        window.setContentSize(size)
        window.layoutIfNeeded()
    }

    private func wait(_ what: String, _ condition: () async throws -> Bool) async throws {
        for _ in 0..<250 {
            if try await condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("timed out: \(what)")
        throw CancellationError()
    }

    private func names(_ browser: BrowserPaneViewController) async throws -> [String] {
        try await browser.webView.evaluateJavaScript("[...document.querySelectorAll('.card .name')].map(e => e.textContent)") as? [String] ?? []
    }

    private func screenshot(_ browser: BrowserPaneViewController, _ name: String) async throws {
        guard let folder = ProcessInfo.processInfo.environment["IKESU_FOLDER_SCREENSHOTS"] else { return }
        let image: NSImage
        if let viewer = browser.markup, !viewer.isHidden {
            let rep = try XCTUnwrap(viewer.bitmapImageRepForCachingDisplay(in: viewer.bounds))
            viewer.cacheDisplay(in: viewer.bounds, to: rep)
            image = NSImage(size: viewer.bounds.size)
            image.addRepresentation(rep)
        } else {
            image = try await browser.webView.takeSnapshot(configuration: nil)
        }
        try ReviewImage.pngData(image)?.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }

    func testPictureFollowsThePaneUntilZoomedByHand() async throws {
        let folder = try makeFolder()
        let file = folder.appendingPathComponent("wide.png")
        try writeImage(file, 400, 200)
        let (browser, window) = open(file)
        try await wait("picture") { browser.markup != nil }
        let viewer = try XCTUnwrap(browser.markup)
        for size in [CGSize(width: 900, height: 700), CGSize(width: 1300, height: 800), CGSize(width: 500, height: 600), CGSize(width: 1300, height: 420)] {
            resize(window, size)
            let pane = viewer.scroll.frame.size
            XCTAssertEqual(viewer.zoom, min((pane.width - 2) / 400, (pane.height - 2) / 200), accuracy: 0.001, "\(size)")
            let shown = viewer.canvas.convert(viewer.canvas.bounds, to: viewer.scroll)
            XCTAssertEqual(shown.midX, pane.width / 2, accuracy: 2, "\(size)")
            XCTAssertEqual(shown.midY, pane.height / 2, accuracy: 2, "\(size)")
            try await screenshot(browser, "image-\(Int(size.width))x\(Int(size.height))")
        }
        viewer.setZoom(5)
        resize(window, CGSize(width: 800, height: 600))
        XCTAssertEqual(viewer.zoom, 5, accuracy: 0.001)
        browser.resetBrowserZoom()
        resize(window, CGSize(width: 1000, height: 900))
        XCTAssertEqual(viewer.zoom, viewer.fit, accuracy: 0.001)
        XCTAssertGreaterThan(viewer.zoom, 1)
    }

    func testTallPictureFillsTheWidthAndAnimationFollowsThePane() async throws {
        let folder = try makeFolder()
        let tall = folder.appendingPathComponent("tall.png")
        try writeImage(tall, 200, 1600)
        let (browser, window) = open(tall)
        try await wait("tall picture") { browser.markup != nil }
        window.layoutIfNeeded()
        let viewer = try XCTUnwrap(browser.markup)
        XCTAssertEqual(viewer.canvas.frame.width * viewer.zoom, viewer.scroll.frame.width, accuracy: 20)
        XCTAssertEqual(viewer.scroll.contentView.bounds.minY, 0, accuracy: 1)

        let gif = folder.appendingPathComponent("move.gif")
        try writeImage(gif, 300, 100, type: .gif)
        browser.loadURLString(gif.absoluteString)
        func width() async throws -> Double {
            // CSS pixels, so times the page zoom for the size on screen.
            let css = try await browser.webView.evaluateJavaScript("document.querySelector('img')?.getBoundingClientRect().width ?? 0") as? Double ?? 0
            return css * Double(browser.webView.pageZoom)
        }
        for size in [CGSize(width: 900, height: 700), CGSize(width: 1200, height: 700)] {
            resize(window, size)
            try await wait("animation at \(size)") { abs(try await width() - Double(browser.webView.bounds.width)) < 2 }
        }
        browser.zoomInBrowser()
        try await wait("zoomed animation") { try await width() > Double(browser.webView.bounds.width) * 1.02 }
        let zoomed = try await width()
        resize(window, CGSize(width: 700, height: 700))
        try await Task.sleep(nanoseconds: 200_000_000)
        let kept = try await width()
        XCTAssertEqual(kept, zoomed, accuracy: 1)
        browser.zoomInBrowser()
        try await wait("zoomed further after the resize") { try await width() > zoomed * 1.02 }
        browser.resetBrowserZoom()
        try await wait("animation fitted again") { abs(try await width() - Double(browser.webView.bounds.width)) < 2 }

        let tallGIF = folder.appendingPathComponent("tall.gif")
        try writeImage(tallGIF, 100, 900, type: .gif)
        browser.loadURLString(tallGIF.absoluteString)
        try await wait("tall animation") {
            guard browser.webView.url?.lastPathComponent == "tall.gif" else { return false }
            return abs(try await width() - Double(browser.webView.bounds.width)) < 2
        }

        let tiny = folder.appendingPathComponent("tiny.png")
        try writeImage(tiny, 16, 16)
        browser.loadURLString(tiny.absoluteString)
        try await wait("tiny picture") { browser.markup?.document.url.lastPathComponent == "tiny.png" }
        window.layoutIfNeeded()
        let small = try XCTUnwrap(browser.markup)
        XCTAssertEqual(small.zoom, (min(small.scroll.frame.width, small.scroll.frame.height) - 2) / 16, accuracy: 0.01)
        XCTAssertGreaterThan(small.zoom, 12)
        let fitted = small.zoom
        browser.zoomInBrowser()
        XCTAssertGreaterThan(small.zoom, fitted * 1.2)
    }

    // The view's URL is already that of the next page while the last one still
    // finishes: the next picture must not be taken for the GIF before it.
    func testAGIFThatFinishesLateDoesNotShowTheNextPicture() async throws {
        let folder = try makeFolder()
        let gif = folder.appendingPathComponent("move.gif")
        try writeImage(gif, 300, 100, type: .gif)
        let (browser, window) = open(gif)
        for round in 0..<6 {
            try await wait("animation") { browser.markup?.document.url.lastPathComponent == "move.gif" }
            // A new one each time: the type of one seen before is known.
            let tiny = folder.appendingPathComponent("tiny-\(round).png")
            try writeImage(tiny, 16, 16)
            browser.loadURLString(tiny.absoluteString)
            // Every other time the GIF is only now shown, too.
            if round % 2 == 1 { browser.webView(browser.webView, didCommit: nil) }
            browser.webView(browser.webView, didFinish: nil)
            try await wait("tiny picture") { browser.markup?.document.url.lastPathComponent == tiny.lastPathComponent }
            window.layoutIfNeeded()
            let viewer = try XCTUnwrap(browser.markup)
            XCTAssertFalse(viewer.isHidden, "round \(round)")
            let before = viewer.zoom
            browser.zoomInBrowser()
            XCTAssertGreaterThan(viewer.zoom, before * 1.2, "round \(round)")
            browser.resetBrowserZoom()
            browser.loadURLString(gif.absoluteString)
        }
    }

    /// Stands in for WebKit's. Never freed: the real one's teardown expects
    /// WebKit to have made it.
    private final class PictureResponse: WKNavigationResponse {
        let url: URL
        init(_ url: URL) {
            self.url = url
            super.init()
            _ = Unmanaged.passRetained(self)
        }
        override var response: URLResponse { URLResponse(url: url, mimeType: "image/png", expectedContentLength: 1, textEncodingName: nil) }
        override var isForMainFrame: Bool { true }
        override var canShowMIMEType: Bool { true }
    }

    // The next picture answers while the GIF's viewer is still being made: the
    // GIF, still shown, keeps moving instead of being covered by a still.
    func testAGIFKeepsMovingWhenTheNextPictureAnswers() async throws {
        let folder = try makeFolder()
        let gif = folder.appendingPathComponent("move.gif")
        try writeImage(gif, 300, 100, type: .gif)
        let (browser, _) = open(gif)
        try await wait("animation") { browser.markup != nil }
        XCTAssertEqual(browser.markup?.isHidden, true)
        // Shown once more, so that nothing is left from the first time.
        browser.webView(browser.webView, didCommit: nil)
        XCTAssertNil(browser.markup)
        browser.webView(browser.webView, didFinish: nil)
        browser.webView(browser.webView, decidePolicyFor: PictureResponse(folder.appendingPathComponent("next.png"))) { _ in }
        try await wait("viewer made again") { browser.markup != nil }
        XCTAssertEqual(browser.markup?.isHidden, true)
        XCTAssertFalse(browser.webView.isHidden)
    }

    func testFolderListsPreviewsAndKeepsUp() async throws {
        let folder = try makeFolder()
        try writeImage(folder.appendingPathComponent("a 1#?&<b>.png"), 600, 900)
        try writeImage(folder.appendingPathComponent("b.jpg"), 900, 500, .systemOrange, type: .jpeg)
        try Data("# メモ".utf8).write(to: folder.appendingPathComponent("memo.md"))
        try Data([0, 1, 2]).write(to: folder.appendingPathComponent("data.zzz"))
        try Data().write(to: folder.appendingPathComponent(".hidden"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: false)
        let (browser, _) = open(folder)
        try await wait("list") { try await self.names(browser).count == 5 }
        let first = try await names(browser)
        XCTAssertEqual(Set(first), ["a 1#?&<b>.png", "b.jpg", "memo.md", "data.zzz", "sub"])
        XCTAssertEqual(browser.browserTabURLs, [URL(fileURLWithPath: folder.path, isDirectory: false).absoluteString])
        func previews() async throws {
            try await wait("previews") {
                try await browser.webView.evaluateJavaScript("[...document.images].every(i => i.complete && i.naturalWidth > 0)") as? Bool == true
            }
        }
        try await previews()
        let ratio = try await browser.webView.evaluateJavaScript("(() => { const i = document.querySelector('.card[title^=\"a 1\"] img'); return i.naturalWidth / i.naturalHeight; })()") as? Double
        XCTAssertEqual(try XCTUnwrap(ratio), 600.0 / 900.0, accuracy: 0.01)
        try await screenshot(browser, "folder-5")

        // Files that come, change and go while the folder is open.
        let added = folder.appendingPathComponent("c.png")
        try writeImage(added, 500, 500, .systemPink)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: added.path)
        func refresh() async throws { _ = try await browser.webView.callAsyncJavaScript("await window.__ikesuFolderRefresh()", contentWorld: .page) }
        try await wait("added file first") { try await refresh(); return try await self.names(browser).first == "c.png" }
        try FileManager.default.removeItem(at: folder.appendingPathComponent("b.jpg"))
        try await wait("removed file") { try await refresh(); return try await !self.names(browser).contains("b.jpg") }
        try await previews()
        try await screenshot(browser, "folder-added")

        // Open a picture, then go back to the list.
        _ = try await browser.webView.evaluateJavaScript("document.querySelector('.card[title^=\"a 1\"]').click()")
        try await wait("picture") { browser.markup != nil }
        XCTAssertEqual(browser.markup?.document.url.lastPathComponent, "a 1#?&<b>.png")
        browser.webView.goBack()
        try await wait("back to the list") { browser.markup == nil && BrowserFolder.folder(ofPage: browser.webView.url) != nil && !browser.webView.isLoading }
        try await wait("list after back") { try await self.names(browser).count == 5 }
        XCTAssertNil(browser.markup)
        XCTAssertFalse(browser.webView.isHidden)

        _ = try await browser.webView.evaluateJavaScript("document.querySelector('.card[title=\"sub\"]').click()")
        try await wait("subfolder") { browser.browserTabURLs.first?.hasSuffix("/sub") == true }
    }

    // A page that is not the folder view must not read folders through it.
    func testOtherPagesCannotReadFolders() async throws {
        let folder = try makeFolder()
        try writeImage(folder.appendingPathComponent("secret.png"), 10, 10)
        let page = folder.appendingPathComponent("page.html")
        try Data("<html><body>page</body></html>".utf8).write(to: page)
        let (browser, _) = open(page)
        try await wait("page") { browser.webView.title != nil && !browser.webView.isLoading && browser.webView.url?.lastPathComponent == "page.html" }
        let result = try await browser.webView.callAsyncJavaScript("""
        const q = '?path=' + encodeURIComponent(path);
        const list = await fetch('ikesu-folder://local/list' + q).then(r => r.text(), () => 'refused');
        const thumb = await new Promise(done => {
          const i = new Image(); i.onload = () => done('shown'); i.onerror = () => done('refused');
          i.src = 'ikesu-folder://local/thumb' + q + encodeURIComponent('/secret.png');
        });
        return [list, thumb];
        """, arguments: ["path": folder.path], contentWorld: .page) as? [String]
        XCTAssertEqual(result, ["refused", "refused"])

        // Nor may a page make the pane show a list or a folder by its address.
        for action in ["list", "open"] {
            var parts = URLComponents(url: BrowserFolder.pageURL(for: folder), resolvingAgainstBaseURL: false)!
            parts.path = "/" + action
            browser.webView.load(URLRequest(url: parts.url!))
            try await Task.sleep(nanoseconds: 300_000_000)
            let text = try await browser.webView.evaluateJavaScript("document.body?.innerText ?? ''") as? String ?? ""
            XCTAssertFalse(text.contains("secret.png"), action)
        }

        // The page of one folder reads only that folder.
        let inner = folder.appendingPathComponent("inner")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: false)
        browser.loadURLString(inner.absoluteString)
        try await wait("inner folder") { BrowserFolder.folder(ofPage: browser.webView.url)?.lastPathComponent == "inner" && !browser.webView.isLoading }
        let outer = try await browser.webView.callAsyncJavaScript("""
        const read = p => fetch('ikesu-folder://local/list?path=' + encodeURIComponent(p)).then(r => r.text(), () => 'refused');
        return [await read(outer), await read(inner)];
        """, arguments: ["outer": folder.path, "inner": inner.path], contentWorld: .page) as? [String]
        XCTAssertEqual(outer, ["refused", "[]"])
    }

    func testKinds() throws {
        let folder = try makeFolder()
        let app = folder.appendingPathComponent("Tool.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
        XCTAssertEqual(BrowserFolder.kind(of: folder), .folder)
        XCTAssertEqual(BrowserFolder.kind(of: app), .other)
        for (name, kind) in [("a.PNG", BrowserFolder.Kind.image), ("a.mp4", .video), ("a.wav", .audio), ("a.pdf", .document), ("a.html", .document), ("a.md", .document), ("a.zip", .other)] {
            XCTAssertEqual(BrowserFolder.kind(of: folder.appendingPathComponent(name)), kind, name)
        }
        XCTAssertNil(BrowserFolder.request(URL(string: "https://local/list?path=/")!)?.path)
        XCTAssertThrowsError(try BrowserFolder.entries(of: folder.appendingPathComponent("gone")))
    }
}
