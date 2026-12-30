import AVFoundation
import AppKit
import Darwin
import WebKit
import XCTest
@testable import IkesuClientCore
@testable import IkesuClientUI

@MainActor
final class VideoFirstFrameTests: XCTestCase {
    private struct RGB {
        let r: Double
        let g: Double
        let b: Double

        var description: String {
            String(format: "RGB(%.3f, %.3f, %.3f)", r, g, b)
        }

        var isRed: Bool { r > 0.45 && r > g * 2.0 && r > b * 2.0 }
        var isGreen: Bool { g > 0.45 && g > r * 1.8 && g > b * 1.8 }
        var isBlue: Bool { b > 0.45 && b > r * 2.0 }
        var isBlack: Bool { r < 0.12 && g < 0.12 && b < 0.12 }
    }

    private var shotDir: URL? {
        ProcessInfo.processInfo.environment["IKESU_VIDEO_FIRST_FRAME_SHOT_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private var shotPrefix: String {
        ProcessInfo.processInfo.environment["IKESU_VIDEO_FIRST_FRAME_SHOT_PREFIX"] ?? ""
    }

    /// Creates a short real video with a solid first-half color and optional
    /// different second-half color. Uses silent PCM when audio is enabled.
    private nonisolated func makeColorVideo(
        width: Int = 320,
        height: Int = 180,
        seconds: Double = 1.0,
        fileType: AVFileType = .mp4,
        codec: AVVideoCodecType = .h264,
        withAudio: Bool = true,
        turned: Bool = false,
        firstColor: (r: UInt8, g: UInt8, b: UInt8) = (230, 35, 35),
        laterColor: (r: UInt8, g: UInt8, b: UInt8)? = (30, 90, 230),
        splitAtSeconds: Double = 0.5
    ) async throws -> URL {
        let ext = fileType == .mov ? "mov" : "mp4"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ikesu-vff-\(UUID().uuidString).\(ext)")
        await MainActor.run {
            addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        }

        let writer = try AVAssetWriter(outputURL: url, fileType: fileType)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        if turned {
            video.transform = CGAffineTransform(rotationAngle: .pi / 2)
        }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: video,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        writer.add(video)

        let audio: AVAssetWriterInput?
        if withAudio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1,
            ])
            writer.add(input)
            audio = input
        } else {
            audio = nil
        }

        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        let totalFrames = max(1, Int((seconds * 30.0).rounded()))
        let splitFrame = Int((splitAtSeconds * 30.0).rounded())

        final class InputFeedBox: @unchecked Sendable {
            let input: AVAssetWriterInput
            let append: (Int) -> Bool
            let totalFrames: Int
            var index = 0
            init(_ input: AVAssetWriterInput, totalFrames: Int, _ append: @escaping (Int) -> Bool) {
                self.input = input
                self.totalFrames = totalFrames
                self.append = append
            }
        }

        let feed: @Sendable (InputFeedBox) async -> Void = { box in
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                box.input.requestMediaDataWhenReady(on: DispatchQueue(label: "ikesu.vff.feed.\(UUID().uuidString)")) {
                    while box.input.isReadyForMoreMediaData {
                        guard box.index < box.totalFrames, box.append(box.index) else {
                            box.input.markAsFinished()
                            done.resume()
                            return
                        }
                        box.index += 1
                    }
                }
            }
        }

        let videoBox = InputFeedBox(video, totalFrames: totalFrames) { i in
            var pixels: CVPixelBuffer?
            guard let pool = adaptor.pixelBufferPool,
                  CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixels) == 0,
                  let buffer = pixels else { return false }
            let color = (laterColor != nil && i >= splitFrame) ? laterColor! : firstColor
            var bgra: [UInt8] = [color.b, color.g, color.r, 255]
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
                memset_pattern4(base, &bgra, bytesPerRow * height)
            }
            return adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 30))
        }

        if let audio {
            let sound = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: true)!
            let audioBox = InputFeedBox(audio, totalFrames: totalFrames) { i in
                var block: CMBlockBuffer?
                var sample: CMSampleBuffer?
                CMBlockBufferCreateWithMemoryBlock(
                    allocator: nil, memoryBlock: nil, blockLength: 3200,
                    blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                    dataLength: 3200, flags: kCMBlockBufferAssureMemoryNowFlag,
                    blockBufferOut: &block
                )
                CMBlockBufferFillDataBytes(with: 0, blockBuffer: block!, offsetIntoDestination: 0, dataLength: 3200)
                CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                    allocator: nil, dataBuffer: block!,
                    formatDescription: sound.formatDescription,
                    sampleCount: 1600,
                    presentationTimeStamp: CMTime(value: CMTimeValue(i * 1600), timescale: 48_000),
                    packetDescriptions: nil, sampleBufferOut: &sample
                )
                return audio.append(sample!)
            }
            async let vDone: Void = feed(videoBox)
            async let aDone: Void = feed(audioBox)
            _ = await (vDone, aDone)
        } else {
            await feed(videoBox)
        }

        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "writer error: \(String(describing: writer.error))")
        return url
    }

    private func openOffscreen(_ urlString: String, size: CGSize = CGSize(width: 900, height: 700)) -> (BrowserPaneViewController, NSWindow) {
        let browser = BrowserPaneViewController(urlStore: WorkspaceURLStore(), initialURLString: urlString)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: size.width, height: size.height),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = browser
        window.setContentSize(size)
        window.layoutIfNeeded()
        addTeardownBlock { @MainActor in window.close() }
        return (browser, window)
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 6.0, _ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTFail("timed out waiting for \(what)")
        throw CancellationError()
    }

    private func sampleVideoRegionColor(
        in webView: WKWebView,
        selector: String = "video",
        saveShotName: String? = nil
    ) async throws -> (color: RGB, readyState: Int, paused: Bool, currentTime: Double, videoWidth: Int, videoHeight: Int, hasPoster: Bool) {
        let rawInfo = try await webView.evaluateJavaScript("""
            (() => {
              const v = document.querySelector('\(selector)');
              if (!v) return null;
              const r = v.getBoundingClientRect();
              return {
                left: r.left, top: r.top, width: r.width, height: r.height,
                vw: window.innerWidth, vh: window.innerHeight,
                videoWidth: v.videoWidth, videoHeight: v.videoHeight,
                readyState: v.readyState, paused: v.paused, currentTime: v.currentTime,
                hasPoster: v.hasAttribute('poster')
              };
            })()
            """)
        let info = try XCTUnwrap(rawInfo as? [String: Any], "missing video element")
        let left = try XCTUnwrap(info["left"] as? Double)
        let top = try XCTUnwrap(info["top"] as? Double)
        let width = try XCTUnwrap(info["width"] as? Double)
        let height = try XCTUnwrap(info["height"] as? Double)
        let vw = try XCTUnwrap(info["vw"] as? Double)
        let vh = try XCTUnwrap(info["vh"] as? Double)
        let videoWidth = try XCTUnwrap(info["videoWidth"] as? Int)
        let videoHeight = try XCTUnwrap(info["videoHeight"] as? Int)
        let readyState = try XCTUnwrap(info["readyState"] as? Int)
        let paused = try XCTUnwrap(info["paused"] as? Bool)
        let currentTime = try XCTUnwrap(info["currentTime"] as? Double)
        let hasPoster = try XCTUnwrap(info["hasPoster"] as? Bool)

        let image = try await webView.takeSnapshot(configuration: nil)
        if let saveShotName, let shotDir {
            try FileManager.default.createDirectory(at: shotDir, withIntermediateDirectories: true)
            let data = try XCTUnwrap(ReviewImage.pngData(image))
            try data.write(to: shotDir.appendingPathComponent("\(shotPrefix)\(saveShotName).png"))
        }

        var rect = CGRect(origin: .zero, size: image.size)
        let cg = try XCTUnwrap(image.cgImage(forProposedRect: &rect, context: nil, hints: nil))
        let rep = NSBitmapImageRep(cgImage: cg)
        let pxW = Double(rep.pixelsWide)
        let pxH = Double(rep.pixelsHigh)
        XCTAssertGreaterThan(width, 20)
        XCTAssertGreaterThan(height, 20)

        var contentLeft = left
        var contentTop = top
        var contentWidth = width
        var contentHeight = height
        if videoWidth > 0 && videoHeight > 0 {
            let scale = min(width / Double(videoWidth), height / Double(videoHeight))
            contentWidth = Double(videoWidth) * scale
            contentHeight = Double(videoHeight) * scale
            contentLeft = left + (width - contentWidth) / 2.0
            contentTop = top + (height - contentHeight) / 2.0
        }

        let points: [(Double, Double)] = [
            (contentLeft + contentWidth * 0.25, contentTop + contentHeight * 0.25),
            (contentLeft + contentWidth * 0.75, contentTop + contentHeight * 0.25),
            (contentLeft + contentWidth * 0.50, contentTop + contentHeight * 0.20),
        ]
        var sumR = 0.0, sumG = 0.0, sumB = 0.0
        for (x, y) in points {
            let px = max(0, min(rep.pixelsWide - 1, Int((x / vw * pxW).rounded())))
            let py = max(0, min(rep.pixelsHigh - 1, Int((y / vh * pxH).rounded())))
            let color = try XCTUnwrap(rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB))
            sumR += Double(color.redComponent)
            sumG += Double(color.greenComponent)
            sumB += Double(color.blueComponent)
        }
        let n = Double(points.count)
        return (RGB(r: sumR / n, g: sumG / n, b: sumB / n), readyState, paused, currentTime, videoWidth, videoHeight, hasPoster)
    }

    private func waitForVideoFirstFrame(
        in webView: WKWebView,
        selector: String = "#ikesu-video",
        timeout: TimeInterval = 5.0
    ) async throws {
        try await waitUntil("video metadata", timeout: timeout) {
            (try? await webView.evaluateJavaScript("(document.querySelector('\(selector)') || {}).readyState || 0") as? Int) ?? 0 >= 1
        }
        try await waitUntil("poster attribute or decoded frame", timeout: timeout) {
            let ok = try? await webView.evaluateJavaScript("""
                (() => {
                  const v = document.querySelector('\(selector)');
                  return !!v && (v.hasAttribute('poster') || v.readyState >= 2);
                })()
                """) as? Bool
            return ok == true
        }
        // Let WebKit decode and composite the poster image / video frame.
        try await Task.sleep(nanoseconds: 250_000_000)
    }

    private func waitForSampleColor(
        in webView: WKWebView,
        selector: String = "#ikesu-video",
        timeout: TimeInterval = 5.0,
        matching predicate: (RGB) -> Bool
    ) async throws -> RGB {
        let deadline = Date().addingTimeInterval(timeout)
        var last = RGB(r: 0, g: 0, b: 0)
        while Date() < deadline {
            let s = try await sampleVideoRegionColor(in: webView, selector: selector)
            last = s.color
            if predicate(s.color) { return s.color }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        return last
    }

    private func decodePosterDataURL(_ dataURL: String) throws -> NSBitmapImageRep {
        let prefix = "data:image/jpeg;base64,"
        XCTAssertTrue(dataURL.hasPrefix(prefix))
        let data = try XCTUnwrap(Data(base64Encoded: String(dataURL.dropFirst(prefix.count))))
        return try XCTUnwrap(NSBitmapImageRep(data: data))
    }

    private func centerColor(of rep: NSBitmapImageRep) throws -> RGB {
        let c = try XCTUnwrap(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        return RGB(r: c.redComponent, g: c.greenComponent, b: c.blueComponent)
    }

    private func firstSceneColor(from payloadJSON: String) throws -> RGB {
        let items = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(payloadJSON.utf8)) as? [[String: Any]])
        let firstDataURL = try XCTUnwrap(items.first?["dataUrl"] as? String)
        return try centerColor(of: decodePosterDataURL(firstDataURL))
    }

    // MARK: - Core first-frame rendering tests

    func testVideoViewerShowsFirstFrameOnOpenWithoutAutoplay() async throws {
        let video = try await makeColorVideo(
            width: 640, height: 360, seconds: 1.5,
            fileType: .mp4, codec: .h264, withAudio: true,
            firstColor: (230, 35, 35), laterColor: (30, 90, 230), splitAtSeconds: 0.8
        )
        let (browser, _) = openOffscreen(video.absoluteString)
        try await waitForVideoFirstFrame(in: browser.webView, selector: "#ikesu-video")

        let sample = try await sampleVideoRegionColor(
            in: browser.webView,
            selector: "#ikesu-video",
            saveShotName: "browser-video-landscape-mp4"
        )
        XCTAssertTrue(sample.hasPoster, "poster attribute should supply the first frame under preload=metadata")
        XCTAssertTrue(sample.paused, "opening a video must not autoplay")
        XCTAssertEqual(sample.currentTime, 0, accuracy: 0.01, "opening a video must stay at t=0")
        XCTAssertTrue(sample.color.isRed, "expected red first frame, got \(sample.color.description)")

        try await Task.sleep(nanoseconds: 400_000_000)
        let rawAfterWait = try await browser.webView.evaluateJavaScript("(() => { const v = document.getElementById('ikesu-video'); return [v.paused, v.currentTime]; })()")
        let afterWait = try XCTUnwrap(rawAfterWait as? [Any])
        XCTAssertEqual(afterWait[0] as? Bool, true)
        XCTAssertEqual(afterWait[1] as? Double ?? -1, 0, accuracy: 0.01)
    }

    func testVideoViewerShowsFirstFrameForPortraitAndRotatedVideos() async throws {
        for (name, width, height, turned) in [
            ("portrait-mp4", 180, 320, false),
            ("turned-portrait-mp4", 320, 180, true),
        ] {
            let video = try await makeColorVideo(
                width: width, height: height, seconds: 1.0,
                fileType: .mp4, codec: .h264, withAudio: true, turned: turned,
                firstColor: (230, 35, 35), laterColor: (30, 90, 230), splitAtSeconds: 0.5
            )
            let dataURL = try XCTUnwrap(BrowserVideoScenes.posterDataURL(for: video), name)
            let rep = try decodePosterDataURL(dataURL)
            XCTAssertLessThan(rep.pixelsWide, rep.pixelsHigh, "\(name): poster must respect portrait orientation")

            let (browser, window) = openOffscreen(video.absoluteString)
            defer { window.close() }
            try await waitForVideoFirstFrame(in: browser.webView, selector: "#ikesu-video")
            let sample = try await sampleVideoRegionColor(
                in: browser.webView,
                selector: "#ikesu-video",
                saveShotName: name == "portrait-mp4" ? "browser-video-portrait-mp4" : nil
            )
            XCTAssertTrue(sample.hasPoster, name)
            XCTAssertTrue(sample.paused, name)
            XCTAssertEqual(sample.currentTime, 0, accuracy: 0.01, name)
            XCTAssertLessThan(sample.videoWidth, sample.videoHeight, name)
            XCTAssertTrue(sample.color.isRed, "\(name): expected red first frame, got \(sample.color.description)")
        }
    }

    func testVideoViewerShowsFirstFrameForMovSilentAndHevc() async throws {
        let cases: [(String, AVFileType, AVVideoCodecType, Bool)] = [
            ("landscape-mov", .mov, .h264, true),
            ("silent-mp4", .mp4, .h264, false),
            ("hevc-mp4", .mp4, .hevc, true),
        ]
        for (name, fileType, codec, withAudio) in cases {
            let video = try await makeColorVideo(
                width: 320, height: 180, seconds: 1.0,
                fileType: fileType, codec: codec, withAudio: withAudio,
                firstColor: (230, 35, 35), laterColor: (30, 90, 230), splitAtSeconds: 0.5
            )
            let (browser, window) = openOffscreen(video.absoluteString)
            defer { window.close() }
            try await waitForVideoFirstFrame(in: browser.webView, selector: "#ikesu-video")
            let sample = try await sampleVideoRegionColor(in: browser.webView, selector: "#ikesu-video")
            XCTAssertTrue(sample.hasPoster, name)
            XCTAssertTrue(sample.paused, name)
            XCTAssertEqual(sample.currentTime, 0, accuracy: 0.01, name)
            XCTAssertGreaterThan(sample.videoWidth, sample.videoHeight, name)
            XCTAssertTrue(sample.color.isRed, "\(name): expected red first frame, got \(sample.color.description)")
        }
    }

    func testBlackFirstFrameStaysBlack() async throws {
        let video = try await makeColorVideo(
            width: 320, height: 180, seconds: 1.5,
            fileType: .mp4, codec: .h264, withAudio: true,
            firstColor: (0, 0, 0), laterColor: (30, 220, 40), splitAtSeconds: 0.7
        )
        let (browser, _) = openOffscreen(video.absoluteString)
        try await waitForVideoFirstFrame(in: browser.webView, selector: "#ikesu-video")
        let sample = try await sampleVideoRegionColor(in: browser.webView, selector: "#ikesu-video")
        XCTAssertTrue(sample.hasPoster)
        XCTAssertTrue(sample.paused)
        XCTAssertEqual(sample.currentTime, 0, accuracy: 0.01)
        XCTAssertTrue(sample.color.isBlack, "black first frame must stay black, got \(sample.color.description)")
    }

    func testImmediateSeekShowsTargetFrameWithoutKeepingPoster() async throws {
        let video = try await makeColorVideo(
            width: 320, height: 180, seconds: 2.0,
            fileType: .mp4, codec: .h264, withAudio: true,
            firstColor: (230, 35, 35), laterColor: (30, 90, 230), splitAtSeconds: 1.0
        )
        let (browser, _) = openOffscreen(video.absoluteString)
        try await waitUntil("video metadata") {
            (try? await browser.webView.evaluateJavaScript("(document.getElementById('ikesu-video') || {}).readyState || 0") as? Int) ?? 0 >= 1
        }
        // Move immediately on open, before or right as the poster arrives.
        _ = try await browser.webView.evaluateJavaScript("document.getElementById('ikesu-video').currentTime = 1.5; true")
        try await waitUntil("immediate seek finishes") {
            let ok = try? await browser.webView.evaluateJavaScript("(() => { const v = document.getElementById('ikesu-video'); return !v.seeking && Math.abs(v.currentTime - 1.5) < 0.2; })()") as? Bool
            return ok == true
        }
        // Even if a late poster arrives, the page must ignore it.
        _ = try await browser.webView.evaluateJavaScript("window.__ikesuSetVideoPoster('data:image/jpeg;base64,/9j/4AAQ'); true")
        try await Task.sleep(nanoseconds: 250_000_000)

        let color = try await waitForSampleColor(in: browser.webView, matching: \.isBlue)
        let hasPoster = try await browser.webView.evaluateJavaScript("document.getElementById('ikesu-video').hasAttribute('poster')") as? Bool
        XCTAssertEqual(hasPoster, false, "poster must be cleared and not re-applied after seeking")
        XCTAssertTrue(color.isBlue, "seek target frame must be blue, not the red poster, got \(color.description)")
    }

    func testThreeTimesSpeedSwapAtMidpointNeverShowsFirstFramePoster() async throws {
        // 10s video: first 1s red, remaining 9s blue.
        let video = try await makeColorVideo(
            width: 320, height: 180, seconds: 10.0,
            fileType: .mp4, codec: .h264, withAudio: true,
            firstColor: (230, 35, 35), laterColor: (30, 90, 230), splitAtSeconds: 1.0
        )
        let (browser, _) = openOffscreen(video.absoluteString)
        try await waitForVideoFirstFrame(in: browser.webView, selector: "#ikesu-video")

        let initial = try await sampleVideoRegionColor(in: browser.webView, selector: "#ikesu-video")
        XCTAssertTrue(initial.hasPoster)
        XCTAssertTrue(initial.color.isRed, "initial poster should be red, got \(initial.color.description)")

        // Move to 1.5s, confirm poster is cleared, and observe that poster is
        // never re-added across 3x (MediaSource swap) -> 1x (file src swap).
        _ = try await browser.webView.evaluateJavaScript("""
            (() => {
              const v = document.getElementById('ikesu-video');
              v.muted = true;
              window.__posterReadded = 0;
              new MutationObserver(() => { if (v.hasAttribute('poster')) window.__posterReadded++; })
                .observe(v, { attributes: true, attributeFilter: ['poster'] });
              v.currentTime = 1.5;
              return true;
            })()
            """)
        try await waitUntil("seek to 1.5s completes") {
            let ok = try? await browser.webView.evaluateJavaScript("(() => { const v = document.getElementById('ikesu-video'); return !v.seeking && Math.abs(v.currentTime - 1.5) < 0.2; })()") as? Bool
            return ok == true
        }
        let beforeSwapColor = try await waitForSampleColor(in: browser.webView, matching: \.isBlue)
        XCTAssertTrue(beforeSwapColor.isBlue, "at 1.5s before 3x swap, got \(beforeSwapColor.description)")

        // Switch to 3x (MediaSource) and verify no poster and frame stays blue.
        _ = try await browser.webView.evaluateJavaScript("document.querySelector('.speed-btn[data-rate=\"3\"]').click(); true")
        try await waitUntil("fast 3x MediaSource active") {
            let ok = try? await browser.webView.evaluateJavaScript("(() => { const v = document.getElementById('ikesu-video'); return !!v.srcObject && v.readyState >= 2 && !v.seeking; })()") as? Bool
            return ok == true
        }
        let at3xColor = try await waitForSampleColor(in: browser.webView, matching: \.isBlue)
        let rawTimeAt3x = try await browser.webView.evaluateJavaScript("document.getElementById('ikesu-video').currentTime")
        let timeAt3x = try XCTUnwrap(rawTimeAt3x as? Double)
        XCTAssertEqual(timeAt3x, 1.5, accuracy: 0.25, "3x swap must keep playback position near 1.5s")
        XCTAssertFalse(at3xColor.isRed, "3x swap must never flash the red first-frame poster, got \(at3xColor.description)")
        if ProcessInfo.processInfo.environment["CI"] == nil {
            XCTAssertTrue(at3xColor.isBlue, "at 1.5s after switching to 3x, got \(at3xColor.description)")
        } else {
            // Headless macOS CI VMs lack a display scaler and may snapshot a paused MediaSource layer as black.
            XCTAssertTrue(at3xColor.isBlue || at3xColor.isBlack, "at 1.5s after switching to 3x on headless CI, got \(at3xColor.description)")
        }
        let hasPosterAt3x = try await browser.webView.evaluateJavaScript("document.getElementById('ikesu-video').hasAttribute('poster')") as? Bool
        XCTAssertEqual(hasPosterAt3x, false)

        // Switch back to 1x (file src swap) and verify no poster and frame stays blue.
        _ = try await browser.webView.evaluateJavaScript("document.querySelector('.speed-btn[data-rate=\"1\"]').click(); true")
        try await waitUntil("ordinary 1x file src active") {
            let ok = try? await browser.webView.evaluateJavaScript("(() => { const v = document.getElementById('ikesu-video'); return !v.srcObject && v.readyState >= 2 && !v.seeking; })()") as? Bool
            return ok == true
        }
        let backAt1xColor = try await waitForSampleColor(in: browser.webView, matching: \.isBlue)
        XCTAssertTrue(backAt1xColor.isBlue, "at 1.5s after returning to 1x, got \(backAt1xColor.description)")
        let hasPosterAt1x = try await browser.webView.evaluateJavaScript("document.getElementById('ikesu-video').hasAttribute('poster')") as? Bool
        let readded = try await browser.webView.evaluateJavaScript("window.__posterReadded") as? Int
        XCTAssertEqual(hasPosterAt1x, false)
        XCTAssertEqual(readded, 0, "poster must never be re-attached during speed swaps")
    }

    func testRapidSwitchBetweenTwoVideosNeverShowsPreviousPoster() async throws {
        let videoA = try await makeColorVideo(
            width: 320, height: 180, seconds: 1.0,
            firstColor: (30, 220, 40), laterColor: nil
        )
        let videoB = try await makeColorVideo(
            width: 320, height: 180, seconds: 1.0,
            firstColor: (30, 90, 230), laterColor: nil
        )
        final class SwitchState: @unchecked Sendable {
            let lock = NSLock()
            var startedA = false
            var finishedA = false
            let releaseA = DispatchSemaphore(value: 0)
        }
        let state = SwitchState()
        let originalExtractor = BrowserVideoScenes.posterExtractor
        BrowserVideoScenes.posterExtractor = { url in
            if url == videoA {
                state.lock.withLock { state.startedA = true }
                _ = state.releaseA.wait(timeout: .now() + 5)
                let data = originalExtractor(url)
                state.lock.withLock { state.finishedA = true }
                return data
            }
            return originalExtractor(url)
        }
        addTeardownBlock {
            state.releaseA.signal()
            BrowserVideoScenes.posterExtractor = originalExtractor
        }

        let (browser, _) = openOffscreen(videoA.absoluteString)
        // Wait until video A's page finished loading and poster extraction has actually started.
        try await waitUntil("video A poster extraction started", timeout: 6.0) {
            state.lock.withLock { state.startedA }
        }
        // Switch to video B while video A's extraction is still in flight.
        browser.loadURLString(videoB.absoluteString, persistToWorkspace: false)

        try await waitUntil("video B loaded with poster", timeout: 6.0) {
            let ok = try? await browser.webView.evaluateJavaScript("""
                (() => {
                  const v = document.getElementById('ikesu-video');
                  return !!v && v.getAttribute('src') === '\(videoB.absoluteString)' && v.hasAttribute('poster');
                })()
                """) as? Bool
            return ok == true
        }
        let colorBeforeRelease = try await waitForSampleColor(in: browser.webView, matching: \.isBlue)
        XCTAssertTrue(colorBeforeRelease.isBlue, "video B should show blue poster, got \(colorBeforeRelease.description)")

        // Let video A's green poster finish AFTER video B is already displayed.
        state.releaseA.signal()
        try await waitUntil("video A poster extraction finished", timeout: 6.0) {
            state.lock.withLock { state.finishedA }
        }
        try await Task.sleep(nanoseconds: 250_000_000)
        let colorAfterRelease = try await sampleVideoRegionColor(in: browser.webView, selector: "#ikesu-video")
        XCTAssertTrue(colorAfterRelease.color.isBlue, "late green poster from video A must not overwrite video B, got \(colorAfterRelease.color.description)")
        XCTAssertFalse(colorAfterRelease.color.isGreen)
    }

    func testSymlinkTargetReplacementRefreshesPosterAndSceneThumbnails() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ikesu-vff-symlink-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let target = dir.appendingPathComponent("output.mp4")
        let link = dir.appendingPathComponent("preview.mp4")

        let videoA = try await makeColorVideo(
            width: 320, height: 180, seconds: 1.5,
            withAudio: false, firstColor: (230, 35, 35), laterColor: (30, 220, 40), splitAtSeconds: 0.8
        )
        try FileManager.default.copyItem(at: videoA, to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        // Open symlink once to warm any caches and confirm initial red poster + scene thumbnail.
        let (browser1, _) = openOffscreen(link.absoluteString)
        try await waitForVideoFirstFrame(in: browser1.webView, selector: "#ikesu-video")
        let colorA = try await waitForSampleColor(in: browser1.webView, matching: \.isRed)
        XCTAssertTrue(colorA.isRed, "initial symlink poster should be red, got \(colorA.description)")
        let sceneColorA = try firstSceneColor(from: BrowserVideoScenes.payload(for: link))
        XCTAssertTrue(sceneColorA.isRed, "initial symlink scene thumbnail should be red, got \(sceneColorA.description)")

        // Replace target content WITHOUT recreating the symlink itself.
        let videoB = try await makeColorVideo(
            width: 320, height: 180, seconds: 1.5,
            withAudio: false, firstColor: (30, 90, 230), laterColor: (230, 210, 30), splitAtSeconds: 0.8
        )
        _ = try FileManager.default.replaceItemAt(target, withItemAt: videoB)

        // Open the exact same untouched symlink in a new browser view: both poster and scenes must be blue.
        let (browser2, _) = openOffscreen(link.absoluteString)
        try await waitForVideoFirstFrame(in: browser2.webView, selector: "#ikesu-video")
        let colorB = try await waitForSampleColor(in: browser2.webView, matching: \.isBlue)
        XCTAssertTrue(colorB.isBlue, "replaced symlink target poster should be blue, got \(colorB.description)")
        XCTAssertFalse(colorB.isRed, "must not show stale cached red poster")
        let sceneColorB = try firstSceneColor(from: BrowserVideoScenes.payload(for: link))
        XCTAssertTrue(sceneColorB.isBlue, "replaced symlink target scene thumbnail should be blue, got \(sceneColorB.description)")
        XCTAssertFalse(sceneColorB.isRed, "must not show stale cached red scene thumbnail")
    }

    func testPosterSizingAndUnreadableVideoFallback() async throws {
        // 2000x1000 video must be scaled down so its longer edge is at most 1600px.
        let big = try await makeColorVideo(
            width: 2000, height: 1000, seconds: 0.2,
            withAudio: false, firstColor: (230, 35, 35), laterColor: nil
        )
        let dataURL = try XCTUnwrap(BrowserVideoScenes.posterDataURL(for: big))
        let rep = try decodePosterDataURL(dataURL)
        XCTAssertLessThanOrEqual(max(rep.pixelsWide, rep.pixelsHigh), 1600)
        XCTAssertGreaterThan(rep.pixelsWide, rep.pixelsHigh)

        // An unreadable/corrupt video returns nil without throwing or breaking viewer load.
        let broken = FileManager.default.temporaryDirectory
            .appendingPathComponent("ikesu-vff-broken-\(UUID().uuidString).mp4")
        try Data("not a valid video".utf8).write(to: broken)
        addTeardownBlock { try? FileManager.default.removeItem(at: broken) }
        XCTAssertNil(BrowserVideoScenes.posterDataURL(for: broken))

        let (browser, _) = openOffscreen(broken.absoluteString)
        try await waitUntil("viewer page loads for unreadable video") {
            (try? await browser.webView.evaluateJavaScript("!!document.getElementById('ikesu-video')") as? Bool) == true
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        let hasPoster = try await browser.webView.evaluateJavaScript("document.getElementById('ikesu-video').hasAttribute('poster')") as? Bool
        XCTAssertEqual(hasPoster, false)
    }

    // Plays, pauses, seeks across scenes, uses thumbnails, and replays from end.
    func testPlaybackPauseSeekSceneThumbnailsAndReplayStillWork() async throws {
        let video = try await makeColorVideo(
            width: 320, height: 180, seconds: 2.0,
            fileType: .mp4, codec: .h264, withAudio: true,
            firstColor: (230, 35, 35), laterColor: (30, 90, 230), splitAtSeconds: 1.0
        )
        let (browser, _) = openOffscreen(video.absoluteString)
        try await waitForVideoFirstFrame(in: browser.webView, selector: "#ikesu-video")

        let initial = try await sampleVideoRegionColor(in: browser.webView, selector: "#ikesu-video")
        XCTAssertTrue(initial.hasPoster)
        XCTAssertTrue(initial.color.isRed, "initial frame should be red, got \(initial.color.description)")

        // Play and verify time advances, poster clears on playing, then pause stops it.
        _ = try await browser.webView.evaluateJavaScript("""
            (() => { const v = document.getElementById('ikesu-video'); v.muted = true; v.play(); return true; })()
            """)
        try await waitUntil("video plays past 0.2s") {
            let t = (try? await browser.webView.evaluateJavaScript("document.getElementById('ikesu-video').currentTime") as? Double) ?? 0
            return t > 0.2
        }
        let hasPosterWhilePlaying = try await browser.webView.evaluateJavaScript("document.getElementById('ikesu-video').hasAttribute('poster')") as? Bool
        XCTAssertEqual(hasPosterWhilePlaying, false, "poster must clear once playback starts")

        _ = try await browser.webView.evaluateJavaScript("document.getElementById('ikesu-video').pause(); true")
        let rawPausedAt = try await browser.webView.evaluateJavaScript("document.getElementById('ikesu-video').currentTime")
        let pausedAt = try XCTUnwrap(rawPausedAt as? Double)
        try await Task.sleep(nanoseconds: 250_000_000)
        let rawStillAt = try await browser.webView.evaluateJavaScript("document.getElementById('ikesu-video').currentTime")
        let stillAt = try XCTUnwrap(rawStillAt as? Double)
        XCTAssertEqual(stillAt, pausedAt, accuracy: 0.05, "paused video must not advance")

        // Seek into the second half (blue) and confirm rendered frame turns blue.
        _ = try await browser.webView.evaluateJavaScript("document.getElementById('ikesu-video').currentTime = 1.5; true")
        try await waitUntil("seek to 1.5s completes") {
            let res = try? await browser.webView.evaluateJavaScript("(() => { const v = document.getElementById('ikesu-video'); return !v.seeking && Math.abs(v.currentTime - 1.5) < 0.2; })()") as? Bool
            return res == true
        }
        let seekedColor = try await waitForSampleColor(in: browser.webView, matching: \.isBlue)
        XCTAssertTrue(seekedColor.isBlue, "after seeking to blue half, got \(seekedColor.description)")

        // Scene thumbnails load on a .utility queue via ffmpeg, which can take
        // longer under heavy host load; still require all thumbnails and clicks.
        try await waitUntil("scene thumbnails populated", timeout: 30.0) {
            let n = (try? await browser.webView.evaluateJavaScript("document.querySelectorAll('.thumb-btn').length") as? Int) ?? 0
            return n >= 2
        }
        _ = try await browser.webView.evaluateJavaScript("document.querySelectorAll('.thumb-btn')[0].click(); true")
        try await waitUntil("clicking first scene seeks to start") {
            let res = try? await browser.webView.evaluateJavaScript("""
                (() => {
                  const v = document.getElementById('ikesu-video');
                  const active = document.querySelector('.thumb-btn.active .thumb-time')?.textContent;
                  return !v.seeking && v.currentTime < 0.2 && active === '0:00';
                })()
                """) as? Bool
            return res == true
        }
        // With ffmpeg, scene detection finds the 1.0s color cut ('0:01'); without ffmpeg,
        // AVFoundation evenly spaces 2 frames across the 2.0s video ('0:00' and '0:02').
        let expectedSecondSceneLabel = VideoSceneExtractor.findFFmpegPath() != nil ? "0:01" : "0:02"
        _ = try await browser.webView.evaluateJavaScript("document.querySelectorAll('.thumb-btn')[1].click(); true")
        try await waitUntil("clicking second scene seeks to scene cut") {
            let res = try? await browser.webView.evaluateJavaScript("""
                (() => {
                  const v = document.getElementById('ikesu-video');
                  const active = document.querySelector('.thumb-btn.active .thumb-time')?.textContent;
                  return !v.seeking && v.currentTime >= 0.9 && active === '\(expectedSecondSceneLabel)';
                })()
                """) as? Bool
            return res == true
        }

        // Play to end and replay from the beginning.
        _ = try await browser.webView.evaluateJavaScript("""
            (() => { const v = document.getElementById('ikesu-video'); v.currentTime = 1.85; v.play(); return true; })()
            """)
        try await waitUntil("video reaches ended") {
            (try? await browser.webView.evaluateJavaScript("document.getElementById('ikesu-video').ended") as? Bool) == true
        }
        _ = try await browser.webView.evaluateJavaScript("document.getElementById('ikesu-video').play(); true")
        try await waitUntil("replay advances from start") {
            let res = try? await browser.webView.evaluateJavaScript("(() => { const v = document.getElementById('ikesu-video'); return !v.paused && !v.ended && v.currentTime > 0.1 && v.currentTime < 1.2; })()") as? Bool
            return res == true
        }
        _ = try await browser.webView.evaluateJavaScript("document.getElementById('ikesu-video').pause(); true")
    }

    func testDialogWebVideoShowsFirstFrameAndSeeks() async throws {
        let dummyURL = URL(fileURLWithPath: "/tmp/demo.webm")
        let html = webVideoDocument(dummyURL)
        XCTAssertTrue(html.contains("preload=\"auto\""), "webVideoDocument must preload first frame")
        XCTAssertFalse(html.contains("autoplay"))
        XCTAssertFalse(html.contains("muted"))

        guard let ffmpeg = VideoSceneExtractor.findFFmpegPath() else {
            throw XCTSkip("ffmpeg is not available to generate a WebM fixture")
        }
        let webmURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ikesu-vff-\(UUID().uuidString).webm")
        addTeardownBlock { try? FileManager.default.removeItem(at: webmURL) }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpeg)
        proc.arguments = [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "color=c=#e62323:s=320x180:d=1:r=30",
            "-f", "lavfi", "-i", "color=c=#1e5ae6:s=320x180:d=1:r=30",
            "-filter_complex", "[0:v][1:v]concat=n=2:v=1:a=0[v]", "-map", "[v]",
            "-c:v", "libvpx", "-b:v", "400k", webmURL.path
        ]
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw XCTSkip("ffmpeg could not encode WebM fixture (status \(proc.terminationStatus))")
        }

        let tmpHTML = FileManager.default.temporaryDirectory
            .appendingPathComponent("ikesu-vff-dialog-webm-\(UUID().uuidString).html")
        try webVideoDocument(webmURL).write(to: tmpHTML, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: tmpHTML) }

        // Match production dialog.swift configuration (mediaTypesRequiringUserActionForPlayback = []).
        let cfg = WKWebViewConfiguration()
        cfg.mediaTypesRequiringUserActionForPlayback = []
        let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 360), configuration: cfg)
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 360), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = wv
        win.layoutIfNeeded()
        addTeardownBlock { @MainActor in win.close() }
        wv.loadFileURL(tmpHTML, allowingReadAccessTo: URL(fileURLWithPath: "/"))
        try await waitForVideoFirstFrame(in: wv, selector: "video")
        let s = try await sampleVideoRegionColor(in: wv, selector: "video", saveShotName: "dialog-webm")
        XCTAssertGreaterThanOrEqual(s.readyState, 2)
        XCTAssertTrue(s.paused)
        XCTAssertEqual(s.currentTime, 0, accuracy: 0.01)
        XCTAssertTrue(s.color.isRed, "dialog webm first frame should be red, got \(s.color.description)")

        // First seek BEFORE playing must fire seeked and render the blue frame.
        let seekJS = "const v = document.querySelector('video'); return await new Promise(resolve => { const timer = setTimeout(() => resolve('timeout'), 3000); v.addEventListener('seeked', () => { clearTimeout(timer); resolve('ok'); }, { once: true }); v.currentTime = target; });"
        let prePlaySeek = try await wv.callAsyncJavaScript(seekJS, arguments: ["target": 1.5], contentWorld: .page) as? String
        XCTAssertEqual(prePlaySeek, "ok", "pre-play initial seek on dialog webm must finish with seeked")
        let prePlayColor = try await waitForSampleColor(in: wv, selector: "video", matching: \.isBlue)
        XCTAssertTrue(prePlayColor.isBlue, "pre-play seek to 1.5s should show blue, got \(prePlayColor.description)")

        // Confirm play, pause, and repeated seeks complete with seeked events.
        _ = try await wv.evaluateJavaScript("(() => { const v = document.querySelector('video'); v.currentTime = 0; v.muted = true; v.play(); return true; })()")
        try await waitUntil("webm plays past 0.2s") {
            ((try? await wv.evaluateJavaScript("document.querySelector('video').currentTime") as? Double) ?? 0) > 0.2
        }
        _ = try await wv.evaluateJavaScript("document.querySelector('video').pause(); true")
        for target in [1.5, 0.3, 1.2] {
            let ok = try await wv.callAsyncJavaScript(seekJS, arguments: ["target": target], contentWorld: .page) as? String
            XCTAssertEqual(ok, "ok", "webm seek to \(target) must finish with seeked")
        }
    }
}
