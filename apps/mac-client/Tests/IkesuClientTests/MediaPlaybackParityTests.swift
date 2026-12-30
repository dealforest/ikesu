import AppKit
import AVFoundation
import AVKit
import JavaScriptCore
import WebKit
import XCTest
@testable import IkesuClientCore
@testable import IkesuClientUI

/// Speed buttons and scene following in the decision panel's videos, kept to
/// the browser viewer's rules, and the audio editor shared by both.
final class MediaPlaybackParityTests: XCTestCase {
    private var shotDir: URL? {
        ProcessInfo.processInfo.environment["IKESU_MEDIA_SHOT_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private func tempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ikesu-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 1 s of a 440 Hz tone, 1 s of silence, 1 s of tone (44.1 kHz mono WAV).
    private func makeToneSilenceTone(_ url: URL) throws {
        let rate = 44_100.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
        ])
        let frames = AVAudioFrameCount(rate * 3)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try XCTUnwrap(buffer.floatChannelData)[0]
        for i in 0..<Int(frames) {
            let t = Double(i) / rate
            samples[i] = (t >= 1 && t < 2) ? 0 : Float(0.5 * sin(2 * .pi * 440 * t))
        }
        try file.write(from: buffer)
    }

    private func duration(_ url: URL) async throws -> Double {
        try await AVURLAsset(url: url).load(.duration).seconds
    }

    private func sceneImage(_ color: NSColor) -> NSImage {
        let image = NSImage(size: NSSize(width: 160, height: 90))
        image.lockFocus()
        color.setFill()
        NSRect(x: 0, y: 0, width: 160, height: 90).fill()
        image.unlockFocus()
        return image
    }

    /// A PNG of a view drawn into a bitmap (offscreen, no window on screen).
    @MainActor
    private func picture(of view: NSView) throws -> Data {
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    // MARK: - Speed and scene rules

    func testSpeedButtonsMatchTheBrowserViewer() {
        XCTAssertEqual(MediaPlayback.speeds, [0.5, 1, 1.25, 1.5, 2, 3])
        XCTAssertEqual(MediaPlayback.defaultSpeed, 1)
        // The browser's list is the same list.
        let html = LocalDocumentRenderer.renderVideoViewerHTML(videoURL: URL(fileURLWithPath: "/tmp/a.mp4"), title: "a.mp4")
        XCTAssertTrue(html.contains("var speeds = [0.5, 1, 1.25, 1.5, 2, 3];"))
        XCTAssertEqual(MediaPlayback.speeds.map(MediaPlayback.label), ["0.5×", "1×", "1.25×", "1.5×", "2×", "3×"])
        // < and > as in the browser's stepRate.
        XCTAssertEqual(MediaPlayback.step(from: 1, 1), 1.25)
        XCTAssertEqual(MediaPlayback.step(from: 1, -1), 0.5)
        XCTAssertEqual(MediaPlayback.step(from: 0.5, -1), 0.5)
        XCTAssertEqual(MediaPlayback.step(from: 3, 1), 3)
        XCTAssertEqual(MediaPlayback.step(from: 1.1, -1), 1)
        XCTAssertEqual(MediaPlayback.step(from: 1.1, 1), 1.25)
    }

    func testSceneAtPlaybackPositionIsTheLatestStartedOne() {
        let starts = [0.0, 2.0, 5.0]
        XCTAssertNil(MediaPlayback.sceneIndex(at: 1, in: []))
        XCTAssertEqual(MediaPlayback.sceneIndex(at: -1, in: starts), 0)
        XCTAssertEqual(MediaPlayback.sceneIndex(at: 1.9, in: starts), 0)
        XCTAssertEqual(MediaPlayback.sceneIndex(at: 1.96, in: starts), 1, "0.05 s early counts, as in the browser")
        XCTAssertEqual(MediaPlayback.sceneIndex(at: 4.9, in: starts), 1)
        XCTAssertEqual(MediaPlayback.sceneIndex(at: 5, in: starts), 2)
        XCTAssertEqual(MediaPlayback.sceneIndex(at: 99, in: starts), 2)
        XCTAssertEqual(MediaPlayback.sceneIndex(at: 1, in: [3.0, 4.0]), 0)
    }

    // MARK: - Dialog video

    @MainActor
    func testDialogVideoHasSpeedButtonsFollowsPlaybackAndKeepsStripInFullScreen() throws {
        let dir = try tempDir("speed-video")
        defer { try? FileManager.default.removeItem(at: dir) }
        let video = dir.appendingPathComponent("demo.mp4")
        try Data([0x00, 0x00, 0x00, 0x18]).write(to: video)
        let specObj: [String: Any] = [
            "kind": "agent_prompt", "window_title": "Speed", "title": "動画の確認",
            "body": "見てください。", "media_sources": [video.path],
            "options": [["id": "1", "label": "OK"]], "multi_select": false, "allow_text": true,
        ]
        let spec = try JSONDecoder().decode(DialogSpec.self, from: JSONSerialization.data(withJSONObject: specObj))
        // Built in light mode: a bitmap of the views has a white ground.
        let appearance = NSApplication.shared.appearance
        NSApplication.shared.appearance = NSAppearance(named: .aqua)
        defer { NSApplication.shared.appearance = appearance }
        let controller = DialogController(spec: spec, specPath: dir.appendingPathComponent("spec.json").path)
        controller.onEmit = { _ in }
        controller.embeddedInHost = true
        controller.build()
        DecisionDialogWindowController.hydrateLocalRichMedia(controller: controller, isLocalMachine: true)
        let window = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: 1240, height: 820), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        let root = try XCTUnwrap(controller.rootView)
        window.contentView = root
        controller.hostWindow = window
        root.layoutSubtreeIfNeeded()
        controller.layoutMedia()

        let videoView = try XCTUnwrap(controller.videoViewsBySource[video.path])
        let player = try XCTUnwrap(controller.playersByVideo[ObjectIdentifier(videoView)])
        let speed = try XCTUnwrap(controller.videoSpeedControls[video.path]?.first)
        XCTAssertEqual(speed.segmentCount, 6)
        XCTAssertEqual((0..<6).map { speed.label(forSegment: $0) }, ["0.5×", "1×", "1.25×", "1.5×", "2×", "3×"])
        XCTAssertEqual(speed.rate, 1, "1× is pressed at first")
        XCTAssertTrue(speed.isDescendant(of: try XCTUnwrap(controller.mediaToolRows[video.path])))

        // Pressing a speed sets the player (and what play() uses) and the pressed button.
        speed.selectedSegment = 3
        _ = speed.sendAction(speed.action, to: speed.target)
        XCTAssertEqual(player.defaultRate, 1.5)
        XCTAssertEqual(controller.videoRates[video.path], 1.5)
        // > and < step through the same list, as in the browser.
        func key(_ ch: String, _ code: UInt16, _ mods: NSEvent.ModifierFlags = [.shift]) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: window.windowNumber,
                             context: nil, characters: ch, charactersIgnoringModifiers: ch, isARepeat: false, keyCode: code)!
        }
        XCTAssertNil(controller.handleKey(key(">", 47)))
        XCTAssertEqual(player.defaultRate, 2)
        XCTAssertEqual(speed.rate, 2)
        XCTAssertNil(controller.handleKey(key("<", 43)))
        XCTAssertNil(controller.handleKey(key("<", 43)))
        XCTAssertEqual(player.defaultRate, 1.25)
        XCTAssertEqual(speed.rate, 1.25)
        // Typing in the answer box keeps < > as text.
        if let text = controller.textView {
            window.makeFirstResponder(text)
            XCTAssertNotNil(controller.handleKey(key(">", 47)))
            XCTAssertEqual(player.defaultRate, 1.25)
            window.makeFirstResponder(nil)
        }

        // The strip follows the playback position without seeking.
        let timeline = try XCTUnwrap(controller.videoTimelines[ObjectIdentifier(videoView)])
        let colors: [NSColor] = [.systemRed, .systemOrange, .systemYellow, .systemGreen, .systemTeal, .systemBlue, .systemIndigo, .systemPurple, .systemPink, .systemBrown, .systemGray, .systemMint]
        timeline.setScenes(colors.enumerated().map { VideoSceneItem(time: Double($0.offset) * 2, image: sceneImage($0.element)) })
        var seeks: [Double] = []
        let original = timeline.onSelectTime
        timeline.onSelectTime = { seeks.append($0); original?($0) }
        root.layoutSubtreeIfNeeded()
        controller.videoTimeChanged(video.path, time: 2.1, rate: nil)
        XCTAssertEqual(timeline.selectedIndex, 1)
        controller.videoTimeChanged(video.path, time: 19.5, rate: nil)
        XCTAssertEqual(timeline.selectedIndex, 9)
        XCTAssertEqual(seeks, [], "following never seeks")
        root.layoutSubtreeIfNeeded()
        let strip = try XCTUnwrap(timeline.subviews.compactMap { $0 as? NSScrollView }.first)
        let visible = strip.contentView.bounds
        XCTAssertGreaterThan(visible.minX, 0, "the strip scrolled to the playing scene")
        // A speed chosen in the player's own controls shows on the buttons.
        controller.videoTimeChanged(video.path, time: 19.6, rate: 3)
        XCTAssertEqual(speed.rate, 3)

        if let shotDir {
            try FileManager.default.createDirectory(at: shotDir, withIntermediateDirectories: true)
            root.layoutSubtreeIfNeeded()
            try picture(of: root).write(to: shotDir.appendingPathComponent("dialog-video-speed-and-strip.png"))
        }

        // Full screen takes the strip and a second row of speed buttons along, then gives the strip back.
        let host = try XCTUnwrap(controller.videoTimelineHosts[video.path])
        XCTAssertTrue(timeline.superview === host)
        controller.presentFullscreen = { _ in }   // never on screen in a test
        controller.openVideoFullscreen(source: video.path)
        let session = try XCTUnwrap(controller.fullscreenVideoSession)
        XCTAssertTrue(timeline.isDescendant(of: try XCTUnwrap(session.window.contentView)))
        XCTAssertEqual(controller.videoSpeedControls[video.path]?.count, 2)
        XCTAssertEqual(session.speedControl?.rate, 3)
        // In full screen, → moves to the next scene, as in the browser.
        let right = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: session.window.windowNumber,
                                     context: nil, characters: "\u{F703}", charactersIgnoringModifiers: "\u{F703}", isARepeat: false, keyCode: 124)!
        XCTAssertEqual(session.window.onKeyDown?(right), true)
        XCTAssertEqual(timeline.selectedIndex, 10)
        XCTAssertEqual(seeks.last, 20)
        if let shotDir {
            let content = try XCTUnwrap(session.window.contentView)
            session.window.setContentSize(NSSize(width: 1280, height: 720))
            content.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: shotDir.appendingPathComponent("dialog-video-fullscreen.png"))
        }
        let esc = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: session.window.windowNumber,
                                   context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53)!
        XCTAssertEqual(session.window.onKeyDown?(esc), true)
        XCTAssertNil(controller.fullscreenVideoSession)
        XCTAssertTrue(timeline.superview === host, "the strip is back under the column")
        XCTAssertEqual(controller.videoSpeedControls[video.path]?.count, 1)

        controller.close()
        XCTAssertTrue(controller.playerTimeObservers.isEmpty, "the time observer is removed on close")
        window.contentView = nil
    }

    func testWebVideoPageReportsPlaybackPosition() throws {
        let html = webVideoDocument(URL(fileURLWithPath: "/tmp/a.webm"))
        XCTAssertTrue(html.contains("preload=\"auto\""))
        XCTAssertTrue(html.contains("script-src 'unsafe-inline'"))
        XCTAssertTrue(html.contains("messageHandlers.\(WebVideoTimeHandler.name).postMessage"))
        XCTAssertTrue(html.contains("'timeupdate','seeked','ratechange'"))
    }

    // MARK: - Audio edit rules (the page's own script)

    func testAudioEditRulesTrimCutStackAndMap() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript(audioEditLogicScript)
        func run(_ js: String) -> JSValue { context.evaluateScript(js) }
        func length(_ js: String) -> Double { run("IkesuAudioEdit.length(\(js))").toDouble() }
        XCTAssertEqual(run("JSON.stringify(IkesuAudioEdit.cut([[0,3]], 1, 2))").toString(), "[[0,1],[2,3]]")
        XCTAssertEqual(length("IkesuAudioEdit.cut([[0,3]], 1, 2)"), 2, accuracy: 1e-9)
        // Trim keeps the selection of the joined time, across the join.
        XCTAssertEqual(run("JSON.stringify(IkesuAudioEdit.trim([[0,1],[2,3]], 0.5, 1.5))").toString(), "[[0.5,1],[2,2.5]]")
        // Cuts stack.
        XCTAssertEqual(length("IkesuAudioEdit.cut(IkesuAudioEdit.cut([[0,3]], 1, 2), 0, 0.5)"), 1.5, accuracy: 1e-9)
        // Too short a selection, or one that would leave nothing, is refused.
        XCTAssertTrue(run("IkesuAudioEdit.cut([[0,3]], 0, 3)").isNull)
        XCTAssertTrue(run("IkesuAudioEdit.trim([[0,3]], 1, 1.01)").isNull)
        // Time in the joined result maps to the original and back.
        XCTAssertEqual(run("IkesuAudioEdit.toOriginal([[0,1],[2,3]], 1.25)").toDouble(), 2.25, accuracy: 1e-9)
        XCTAssertEqual(run("IkesuAudioEdit.toEdited([[0,1],[2,3]], 2.25)").toDouble(), 1.25, accuracy: 1e-9)
        XCTAssertEqual(run("IkesuAudioEdit.toEdited([[0,1],[2,3]], 1.5)").toDouble(), 1, accuracy: 1e-9, "a cut-out spot maps to the join")
        XCTAssertEqual(run("IkesuAudioEdit.playableFrom([[0,1],[2,3]], 1.5)").toDouble(), 2, accuracy: 1e-9)
        XCTAssertTrue(run("IkesuAudioEdit.playableFrom([[0,1],[2,3]], 3)").isNull)
        XCTAssertEqual(run("JSON.stringify(IkesuAudioEdit.joins([[0,1],[2,3]]))").toString(), "[1]")
    }

    func testSectionsFromThePageAreCheckedAsNumbers() {
        XCTAssertEqual(AudioEdit.normalize([[0, 1], [0.5, 2]], duration: 3), [0...2])
        XCTAssertEqual(AudioEdit.normalize([[2, 1]], duration: 3), [1...2])
        XCTAssertEqual(AudioEdit.normalize([[-5, 1], [2.5, 100]], duration: 3), [0...1, 2.5...3])
        XCTAssertNil(AudioEdit.normalize([["a", 1]], duration: 3))
        XCTAssertNil(AudioEdit.normalize([[true, 1]], duration: 3))
        XCTAssertNil(AudioEdit.normalize([[1]], duration: 3))
        XCTAssertNil(AudioEdit.normalize([], duration: 3))
        XCTAssertNil(AudioEdit.normalize([[1, 1]], duration: 3))
        XCTAssertNil(AudioEdit.normalize([[0, 1]], duration: 0))
        XCTAssertNil(AudioEdit.normalize("/etc/passwd", duration: 3))
        XCTAssertNil(AudioEdit.normalize([[Double.nan, 1]], duration: 3))
    }

    func testSaveNameAndPlaceNeverOverwrite() throws {
        let dir = try tempDir("audio-dest")
        defer { try? FileManager.default.removeItem(at: dir) }
        let downloads = dir.appendingPathComponent("Downloads", isDirectory: true)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: now)
        let first = AudioEdit.destination(originalName: "会議 録音.mp3", originalFolder: dir, downloads: downloads, now: now)
        XCTAssertEqual(first, dir.appendingPathComponent("会議 録音-edit-\(stamp).m4a"))
        try Data().write(to: first)
        XCTAssertEqual(AudioEdit.destination(originalName: "会議 録音.mp3", originalFolder: dir, downloads: downloads, now: now).lastPathComponent,
                       "会議 録音-edit-\(stamp)-2.m4a")
        // A copy from another machine (no folder of its own) goes to Downloads.
        XCTAssertEqual(AudioEdit.destination(originalName: "voice.wav", originalFolder: nil, downloads: downloads, now: now),
                       downloads.appendingPathComponent("voice-edit-\(stamp).m4a"))
        // A folder that cannot be written to also falls back to Downloads.
        XCTAssertEqual(AudioEdit.destination(originalName: "x.wav", originalFolder: URL(fileURLWithPath: "/System"), downloads: downloads, now: now).deletingLastPathComponent(), downloads)
    }

    // MARK: - Audio editor page: waveform, edits, undo, save

    @MainActor
    private func openEditor(_ audio: URL, folder: URL?, downloads: URL, size: NSSize) async throws -> (WKWebView, AudioEditorBridge, NSWindow, URL) {
        let bridge = AudioEditorBridge(playable: audio, originalName: audio.lastPathComponent, originalFolder: folder)
        bridge.downloads = downloads
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(WeakAudioMessageHandler(bridge), name: AudioEditorBridge.handlerName)
        let web = WKWebView(frame: NSRect(origin: .zero, size: size), configuration: configuration)
        bridge.webView = web
        let window = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: size.width, height: size.height), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = web
        let page = FileManager.default.temporaryDirectory.appendingPathComponent("ikesu-audio-test-\(UUID().uuidString).html")
        try audioEditorDocument(audioURL: audio, title: audio.lastPathComponent).write(to: page, atomically: true, encoding: .utf8)
        web.loadFileURL(page, allowingReadAccessTo: URL(fileURLWithPath: "/"))
        for _ in 0..<400 {
            if let peaks = try? await web.evaluateJavaScript("window.__ikesuAudioState ? __ikesuAudioState().peaks : 0") as? Int, peaks > 0 { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        return (web, bridge, window, page)
    }

    @MainActor
    private func state(_ web: WKWebView) async throws -> [String: Any] {
        let value = try await web.evaluateJavaScript("__ikesuAudioState()")
        return try XCTUnwrap(value as? [String: Any])
    }

    @MainActor
    private func waitSaved(_ web: WKWebView) async throws -> String {
        for _ in 0..<400 {
            let saved = try await state(web)["saved"] as? String ?? ""
            if saved.hasPrefix("保存しました: ") || saved.hasPrefix("保存できませんでした") { return saved }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTFail("no save result")
        return ""
    }

    @MainActor
    func testAudioEditorTrimsCutsUndoesAndSavesWithoutTouchingTheOriginal() async throws {
        let dir = try tempDir("audio-edit")
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = dir.appendingPathComponent("tone gap.wav")
        try makeToneSilenceTone(audio)
        let before = try Data(contentsOf: audio)
        let downloads = dir.appendingPathComponent("Downloads", isDirectory: true)
        let (web, bridge, window, page) = try await openEditor(audio, folder: dir, downloads: downloads, size: NSSize(width: 760, height: 330))
        defer { window.contentView = nil; try? FileManager.default.removeItem(at: page) }
        var saved: [String] = []
        bridge.onSaved = { saved.append($0) }

        var now = try await state(web)
        XCTAssertGreaterThan(now["peaks"] as? Int ?? 0, 100, "the waveform arrived from the app")
        XCTAssertEqual(now["duration"] as? Double ?? 0, 3, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(bridge.duration), 3, accuracy: 0.01)

        // Cut the silence, then trim, then undo both, then cut again and stack another cut.
        _ = try await web.evaluateJavaScript("__ikesuAudioSelect(1, 2)")
        if let shotDir {
            try FileManager.default.createDirectory(at: shotDir, withIntermediateDirectories: true)
            let image = try await web.takeSnapshot(configuration: nil)
            try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation))?.representation(using: .png, properties: [:]))
                .write(to: shotDir.appendingPathComponent("audio-editor-selection.png"))
        }
        _ = try await web.evaluateJavaScript("__ikesuAudioEdit('cut')")
        now = try await state(web)
        XCTAssertEqual(now["edited"] as? Double ?? 0, 2, accuracy: 0.001)
        XCTAssertEqual((now["segments"] as? [[Double]])?.count, 2)
        _ = try await web.evaluateJavaScript("__ikesuAudioSelect(0.5, 1.5)")
        _ = try await web.evaluateJavaScript("__ikesuAudioEdit('trim')")
        do { let v = try await state(web)["edited"] as? Double ?? 0; XCTAssertEqual(v, 1, accuracy: 0.001) }
        _ = try await web.evaluateJavaScript("__ikesuAudioEdit('undo')")
        do { let v = try await state(web)["edited"] as? Double ?? 0; XCTAssertEqual(v, 2, accuracy: 0.001) }
        _ = try await web.evaluateJavaScript("__ikesuAudioCommand('undo')")
        now = try await state(web)
        XCTAssertEqual(now["edited"] as? Double ?? 0, 3, accuracy: 0.001)
        XCTAssertEqual(now["history"] as? Int, 0)
        _ = try await web.evaluateJavaScript("__ikesuAudioSelect(1, 2)")
        _ = try await web.evaluateJavaScript("__ikesuAudioEdit('cut')")
        _ = try await web.evaluateJavaScript("__ikesuAudioSelect(0, 0.5)")
        _ = try await web.evaluateJavaScript("__ikesuAudioEdit('cut')")
        do { let v = try await state(web)["edited"] as? Double ?? 0; XCTAssertEqual(v, 1.5, accuracy: 0.001) }

        // Speed buttons on the page, the same list as the video viewer.
        _ = try await web.evaluateJavaScript("__ikesuAudioCommand('faster')")
        do { let v = try await state(web)["rate"] as? Double; XCTAssertEqual(v, 1.25) }
        _ = try await web.evaluateJavaScript("__ikesuAudioCommand('slower'); __ikesuAudioCommand('slower')")
        do { let v = try await state(web)["rate"] as? Double; XCTAssertEqual(v, 0.5) }
        let labels = try await web.evaluateJavaScript("Array.from(document.querySelectorAll('.speed-btn')).map(function(b){return b.textContent}).join(',')") as? String
        XCTAssertEqual(labels, "0.5×,1×,1.25×,1.5×,2×,3×")

        _ = try await web.evaluateJavaScript("__ikesuAudioSave()")
        let message = try await waitSaved(web)
        XCTAssertTrue(message.hasPrefix("保存しました: "), message)
        let written = try XCTUnwrap(saved.first)
        XCTAssertEqual(message, "保存しました: " + written)
        XCTAssertEqual(URL(fileURLWithPath: written).deletingLastPathComponent().standardizedFileURL, dir.standardizedFileURL, "beside the original")
        XCTAssertTrue(URL(fileURLWithPath: written).lastPathComponent.hasPrefix("tone gap-edit-"))
        XCTAssertEqual(URL(fileURLWithPath: written).pathExtension, "m4a")
        let length = try await duration(URL(fileURLWithPath: written))
        XCTAssertEqual(length, 1.5, accuracy: 0.05, "1 s cut and 0.5 s cut leave 1.5 s")
        XCTAssertEqual(try Data(contentsOf: audio), before, "the original is untouched")
        if let shotDir {
            let image = try await web.takeSnapshot(configuration: nil)
            try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation))?.representation(using: .png, properties: [:]))
                .write(to: shotDir.appendingPathComponent("audio-editor-saved.png"))
            try? FileManager.default.copyItem(at: URL(fileURLWithPath: written), to: shotDir.appendingPathComponent("stacked-cuts-1.5s.m4a"))
        }

        // Trim alone, from a copy that has no folder of its own: saved in Downloads.
        let (remoteWeb, remoteBridge, remoteWindow, remotePage) = try await openEditor(audio, folder: nil, downloads: downloads, size: NSSize(width: 600, height: 300))
        defer { remoteWindow.contentView = nil; try? FileManager.default.removeItem(at: remotePage) }
        _ = try await remoteWeb.evaluateJavaScript("__ikesuAudioSelect(0.25, 1.25)")
        _ = try await remoteWeb.evaluateJavaScript("__ikesuAudioEdit('trim')")
        _ = try await remoteWeb.evaluateJavaScript("__ikesuAudioSave()")
        let remoteMessage = try await waitSaved(remoteWeb)
        let remotePath = String(remoteMessage.dropFirst("保存しました: ".count))
        XCTAssertEqual(URL(fileURLWithPath: remotePath).deletingLastPathComponent().standardizedFileURL, downloads.standardizedFileURL)
        let trimmed = try await duration(URL(fileURLWithPath: remotePath))
        XCTAssertEqual(trimmed, 1, accuracy: 0.05)
        if let shotDir { try? FileManager.default.copyItem(at: URL(fileURLWithPath: remotePath), to: shotDir.appendingPathComponent("trim-1.0s.m4a")) }
        _ = remoteBridge
    }

    @MainActor
    func testAudioSaveRefusesSectionsOutsideNumbersAndAnswersThePage() async throws {
        let dir = try tempDir("audio-bad")
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = dir.appendingPathComponent("a.wav")
        try makeToneSilenceTone(audio)
        let (web, bridge, window, page) = try await openEditor(audio, folder: dir, downloads: dir, size: NSSize(width: 500, height: 260))
        defer { window.contentView = nil; try? FileManager.default.removeItem(at: page) }
        let refused = expectation(description: "refused")
        bridge.save(["../../etc/passwd"]) { result in
            if case .failure = result { refused.fulfill() }
        }
        await fulfillment(of: [refused], timeout: 5)
        let message = try await waitSaved(web)
        XCTAssertTrue(message.hasPrefix("保存できませんでした"), message)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".m4a") }
        XCTAssertEqual(files, [])
    }

    // MARK: - Dialog and browser open audio in the editor

    @MainActor
    func testDialogGivesAudioATabAndPutsTheSavedPathInTheAnswer() async throws {
        let dir = try tempDir("dialog-audio")
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = dir.appendingPathComponent("voice.wav")
        try makeToneSilenceTone(audio)
        let specObj: [String: Any] = [
            "kind": "agent_prompt", "window_title": "Audio", "title": "音声の確認",
            "body": "音声: \(audio.path)", "media_sources": [audio.path],
            "options": [["id": "1", "label": "OK"]], "multi_select": false, "allow_text": true,
        ]
        let spec = try JSONDecoder().decode(DialogSpec.self, from: JSONSerialization.data(withJSONObject: specObj))
        let appearance = NSApplication.shared.appearance
        NSApplication.shared.appearance = NSAppearance(named: .aqua)
        defer { NSApplication.shared.appearance = appearance }
        let controller = DialogController(spec: spec, specPath: dir.appendingPathComponent("spec.json").path)
        var emitted: [[String: Any]] = []
        controller.onEmit = { emitted.append($0) }
        controller.embeddedInHost = true
        controller.build()
        XCTAssertTrue(controller.hasAudio)
        XCTAssertEqual(controller.fillSources, [audio.path])
        DecisionDialogWindowController.hydrateLocalRichMedia(controller: controller, isLocalMachine: true)
        let web = try XCTUnwrap(controller.audioViewsBySource[audio.path])
        XCTAssertNotNil(controller.mediaFits[audio.path])
        XCTAssertEqual(controller.currentTab, audio.path)
        let bridge = try XCTUnwrap(controller.audioBridges[audio.path])
        XCTAssertTrue(bridge.webView === web)
        XCTAssertEqual(bridge.originalFolder?.standardizedFileURL, dir.standardizedFileURL)
        XCTAssertFalse(controller.submitButton.isEnabled)
        XCTAssertTrue(controller.openButtons[audio.path]?.isDescendant(of: try XCTUnwrap(controller.mediaToolRows[audio.path])) ?? false)

        let window = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: 1240, height: 760), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        let root = try XCTUnwrap(controller.rootView)
        window.contentView = root
        controller.hostWindow = window
        root.layoutSubtreeIfNeeded()
        controller.layoutMedia()
        root.layoutSubtreeIfNeeded()
        for _ in 0..<400 {
            if let peaks = try? await web.evaluateJavaScript("window.__ikesuAudioState ? __ikesuAudioState().peaks : 0") as? Int, peaks > 0 { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let dialogPeaks = try await state(web)["peaks"] as? Int ?? 0
        XCTAssertGreaterThan(dialogPeaks, 0, "the panel gave its page the waveform")
        // Space, ← → and ⌘Z reach the page from the panel's keys.
        func key(_ ch: String, _ code: UInt16, _ mods: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: window.windowNumber,
                             context: nil, characters: ch, charactersIgnoringModifiers: ch, isARepeat: false, keyCode: code)!
        }
        _ = try await web.evaluateJavaScript("__ikesuAudioSelect(1, 2); __ikesuAudioEdit('cut')")
        XCTAssertNil(controller.handleKey(key("z", 6, [.command])))
        XCTAssertNil(controller.handleKey(key(">", 47, [.shift])))
        let afterKeys = try await state(web)
        XCTAssertEqual(afterKeys["edited"] as? Double ?? 0, 3, accuracy: 0.001, "⌘Z undid the cut")
        XCTAssertEqual(afterKeys["rate"] as? Double, 1.25)
        _ = try await web.evaluateJavaScript("__ikesuAudioCommand('slower'); __ikesuAudioSelect(0.9, 2.1)")
        if let shotDir {
            try FileManager.default.createDirectory(at: shotDir, withIntermediateDirectories: true)
            let page = try await web.takeSnapshot(configuration: nil)
            let chrome = try XCTUnwrap(NSImage(data: try picture(of: root)))
            let size = root.bounds.size
            let image = NSImage(size: size)
            image.lockFocus()
            NSColor.windowBackgroundColor.setFill()
            NSRect(origin: .zero, size: size).fill()
            chrome.draw(in: NSRect(origin: .zero, size: size))
            var frame = web.convert(web.bounds, to: root)
            if root.isFlipped { frame.origin.y = size.height - frame.maxY }
            page.draw(in: frame)
            image.unlockFocus()
            try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation))?.representation(using: .png, properties: [:]))
                .write(to: shotDir.appendingPathComponent("dialog-audio-tab.png"))
        }

        let written = dir.appendingPathComponent("voice-edit-20261216-120000.m4a").path
        bridge.onSaved?(written)
        XCTAssertEqual(controller.answerText(), "編集した音声: \(written)")
        XCTAssertTrue(controller.submitButton.isEnabled)
        controller.submit()
        XCTAssertEqual(emitted.last?["text"] as? String, "編集した音声: \(written)")

        // A saved machine's audio cannot be shown from its path here; it is taken back out.
        let remote = DialogController(spec: spec, specPath: dir.appendingPathComponent("spec2.json").path)
        remote.onEmit = { _ in }
        remote.embeddedInHost = true
        remote.build()
        DecisionDialogWindowController.hydrateLocalRichMedia(controller: remote, isLocalMachine: false)
        XCTAssertTrue(remote.fillSources.isEmpty)
        XCTAssertTrue(remote.audioViewsBySource.isEmpty)
        remote.close()
        controller.close()
        window.contentView = nil
    }

    @MainActor
    func testDialogAudioFromASavedMachineSavesToDownloads() throws {
        let dir = try tempDir("dialog-audio-remote")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cached = dir.appendingPathComponent("0f3c9a.m4a")
        try makeToneSilenceTone(cached)
        let specObj: [String: Any] = [
            "kind": "agent_prompt", "window_title": "Audio", "title": "音声の確認", "machine": "mini",
            "body": "音声: /Users/someone/rec/meeting.mp3", "media_sources": ["/Users/someone/rec/meeting.mp3"],
            "options": [["id": "1", "label": "OK"]], "multi_select": false, "allow_text": true,
        ]
        let spec = try JSONDecoder().decode(DialogSpec.self, from: JSONSerialization.data(withJSONObject: specObj))
        let controller = DialogController(spec: spec, specPath: dir.appendingPathComponent("spec.json").path)
        controller.onEmit = { _ in }
        controller.embeddedInHost = true
        controller.build()
        controller.respond(["status": "rich_audio", "source": "/Users/someone/rec/meeting.mp3", "path": cached.path])
        let bridge = try XCTUnwrap(controller.audioBridges["/Users/someone/rec/meeting.mp3"])
        XCTAssertNil(bridge.originalFolder, "a copy from another machine is saved to Downloads")
        XCTAssertEqual(bridge.originalName, "meeting.mp3")
        XCTAssertEqual(bridge.playable, cached)
        XCTAssertTrue(controller.openButtons["/Users/someone/rec/meeting.mp3"]?.isEnabled ?? false)
        controller.close()
    }

    @MainActor
    func testBrowserOpensAudioInTheEditorAndAnswersOnlyThatPage() async throws {
        let folder = try tempDir("browser-audio")
        defer { try? FileManager.default.removeItem(at: folder) }
        let audio = folder.appendingPathComponent("clip.wav")
        try makeToneSilenceTone(audio)
        let browser = BrowserPaneViewController(urlStore: WorkspaceURLStore(fileURL: folder.appendingPathComponent("urls.json")), initialURLString: nil)
        let window = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: 760, height: 520), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = browser
        window.setContentSize(NSSize(width: 760, height: 520))
        window.layoutIfNeeded()
        browser.openURL(audio.absoluteString, inNewTab: false)
        let web: WKWebView = try XCTUnwrap(browser.webView)
        let bridge = try XCTUnwrap(browser.audioBridgesByWebView[ObjectIdentifier(web)])
        XCTAssertEqual(bridge.playable, audio)
        XCTAssertEqual(bridge.originalFolder?.standardizedFileURL, folder.standardizedFileURL)
        for _ in 0..<400 {
            if let peaks = try? await web.evaluateJavaScript("window.__ikesuAudioState ? __ikesuAudioState().peaks : 0") as? Int, peaks > 0 { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let browserPeaks = try await state(web)["peaks"] as? Int ?? 0
        XCTAssertGreaterThan(browserPeaks, 0, "the browser gave the page its waveform")
        XCTAssertEqual(browser.urlField.stringValue, audio.absoluteString, "the address bar shows the audio file, not the editor page")
        if let shotDir {
            try FileManager.default.createDirectory(at: shotDir, withIntermediateDirectories: true)
            _ = try await web.evaluateJavaScript("__ikesuAudioSelect(0.9, 2.1)")
            let image = try await web.takeSnapshot(configuration: nil)
            try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation))?.representation(using: .png, properties: [:]))
                .write(to: shotDir.appendingPathComponent("browser-audio-editor.png"))
        }
        // Another file in the same tab ends the editor's bridge.
        let page = folder.appendingPathComponent("p.html")
        try "<title>p</title>".write(to: page, atomically: true, encoding: .utf8)
        browser.openURL(page.absoluteString, inNewTab: false)
        XCTAssertNil(browser.audioBridgesByWebView[ObjectIdentifier(web)])
        window.contentViewController = nil
    }
}
