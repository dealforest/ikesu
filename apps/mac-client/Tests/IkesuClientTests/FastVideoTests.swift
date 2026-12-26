import AVFoundation
import AppKit
import WebKit
import XCTest
@testable import IkesuClientUI
import IkesuClientCore

@MainActor
final class FastVideoTests: XCTestCase {
    /// A video whose key frames are 8 seconds apart, with a tone. `late` is
    /// how many frames after the start the first picture comes.
    private func makeVideo(seconds: Int = 40, late: Int = 0, codec: AVVideoCodecType = .h264, turned: Bool = false, plainSound: Bool = false) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ikesu-fast-\(UUID().uuidString).\(plainSound ? "mov" : "mp4")")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: plainSound ? .mov : .mp4)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec, AVVideoWidthKey: 320, AVVideoHeightKey: 180,
            AVVideoCompressionPropertiesKey: [AVVideoMaxKeyFrameIntervalKey: 240, AVVideoMaxKeyFrameIntervalDurationKey: 8]])
        if turned { video.transform = CGAffineTransform(rotationAngle: .pi / 2) }
        let frames = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 180])
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: plainSound ? nil : [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1])
        writer.add(video)
        writer.add(audio)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let sound = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: true)!
        // Each input is fed on its own: the writer holds one back until the
        // other catches up.
        func feed(_ input: AVAssetWriterInput, _ append: @escaping (Int) -> Bool) async {
            var i = 0
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                input.requestMediaDataWhenReady(on: DispatchQueue(label: "ikesu.test.feed")) {
                    while input.isReadyForMoreMediaData {
                        guard i < seconds * 30, append(i) else {
                            input.markAsFinished()
                            done.resume()
                            return
                        }
                        i += 1
                    }
                }
            }
        }
        async let pictures: Void = feed(video) { i in
            var pixels: CVPixelBuffer?
            guard let pool = frames.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixels) == 0, let buffer = pixels else { return false }
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), Int32(i * 3 % 256), CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            return frames.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i + late), timescale: 30))
        }
        async let sounds: Void = feed(audio) { i in
            var block: CMBlockBuffer?, sample: CMSampleBuffer?
            CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: 3200, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: 3200, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
            CMBlockBufferFillDataBytes(with: 0, blockBuffer: block!, offsetIntoDestination: 0, dataLength: 3200)
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: sound.formatDescription, sampleCount: 1600, presentationTimeStamp: CMTime(value: CMTimeValue(i * 1600), timescale: 48_000), packetDescriptions: nil, sampleBufferOut: &sample)
            return audio.append(sample!)
        }
        _ = await (pictures, sounds)
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    private func open(_ url: URL) async throws -> (BrowserPaneViewController, NSWindow) {
        let browser = BrowserPaneViewController(urlStore: WorkspaceURLStore(), initialURLString: url.absoluteString)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = browser
        window.layoutIfNeeded()
        addTeardownBlock { @MainActor in window.close() }
        for _ in 0..<250 {
            if try await browser.webView.evaluateJavaScript("(document.querySelector('video') || {}).readyState || 0") as? Int ?? 0 >= 1 { return (browser, window) }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("the video did not load")
        throw CancellationError()
    }

    private static let helpers = """
    const v = document.querySelector('video');
    v.muted = true;
    // What the player did last, for a failure on a system not at hand.
    const events = [];
    for (const name of ['loadedmetadata', 'loadeddata', 'canplay', 'seeking', 'seeked', 'timeupdate', 'emptied'])
      v.addEventListener(name, () => { events.push(name + ' ' + v.currentTime.toFixed(2) + (v.seeking ? ' seeking' : '')); });
    const speed = r => [...document.querySelectorAll('.speed-btn')].find(b => b.dataset.rate == r).click();
    const sleep = ms => new Promise(r => setTimeout(r, ms));
    const until = async (what, test) => { for (const end = performance.now() + 6000; performance.now() < end; await sleep(20)) if (test()) return; throw new Error('timed out: ' + what + ' ' + JSON.stringify([v.currentTime, v.readyState, v.paused, v.seeking, !!v.srcObject, v.playbackRate, v.dataset.fastRefused, v.error?.message, events.slice(-25), [...Array(v.buffered.length).keys()].map(i => [v.buffered.start(i), v.buffered.end(i)])])); };
    const play = async () => { v.play().catch(() => {}); await until('play', () => !v.paused && v.readyState >= 3); };
    let frames = 0, shown = [];
    const tick = (now, m) => { frames++; shown.push(m.mediaTime); v.requestVideoFrameCallback(tick); };
    v.requestVideoFrameCallback(tick);
    // Per second, by the clock: a hidden page's timers run late.
    const count = async () => {
      const n = frames, t = v.currentTime, at = performance.now();
      await sleep(1000);
      const s = (performance.now() - at) / 1000;
      return [(frames - n) / s, (v.currentTime - t) / s];
    };
    """

    func testEveryFrameShowsAtThreeTimesSpeed() async throws {
        for codec in [AVVideoCodecType.h264, .hevc] {
            let (browser, _) = try await open(try await makeVideo(codec: codec))
            let result = try await browser.webView.callAsyncJavaScript(Self.helpers + """
            const out = {};
            v.currentTime = 5;
            await play();
            speed(3);
            await until('fast', () => v.srcObject && v.readyState >= 3 && !v.paused);
            out.kept = v.currentTime;
            out.sound = v.srcObject.sourceBuffers[0].audioTracks.length;
            // The new source stands still for a moment before it runs, longer on
            // a slow machine: that is no part of the speed.
            await until('running', () => v.currentTime > out.kept + 0.3);
            shown = [];
            const before = v.getVideoPlaybackQuality(), from = v.currentTime;
            out.fast = await count();
            // Every frame of the file reaches the screen's layer: 30 for each
            // second of video, none dropped. (The callbacks above run no more
            // often than the page is drawn.)
            const after = v.getVideoPlaybackQuality();
            out.used = (after.totalVideoFrames - before.totalVideoFrames) / (v.currentTime - from);
            out.dropped = after.droppedVideoFrames - before.droppedVideoFrames;
            // The longest stretch of the video without a new picture.
            out.gap = Math.max(...shown.slice(1).map((t, i) => t - shown[i]));
            out.duration = v.duration;
            v.currentTime = 30;
            await until('seek', () => !v.seeking && v.currentTime > 30.3);
            out.seek = v.currentTime;
            v.currentTime = 2;
            await until('seek back', () => !v.seeking && v.currentTime > 2.3 && v.currentTime < 10);
            speed(2);
            await until('ordinary', () => !v.srcObject && v.readyState >= 3 && !v.paused);
            out.back = v.currentTime;
            await until('running at 2x', () => v.currentTime > out.back + 0.3);
            out.ordinary = await count();
            speed(3);
            await until('fast again', () => v.srcObject && v.readyState >= 3);
            v.currentTime = 38;
            await until('end', () => v.ended);
            v.play();
            await until('again from the start', () => v.srcObject && !v.paused && v.currentTime > 0.5 && v.currentTime < 20);
            // Seeks that overtake each other: the last one counts.
            v.currentTime = 33; await sleep(1); v.currentTime = 20; await sleep(1); v.currentTime = 10;
            await until('last seek', () => !v.seeking && v.currentTime > 10.3 && v.currentTime < 19);
            // Away and at once back into what is ready.
            v.currentTime = 36; await sleep(1); v.currentTime = 12;
            await until('back at once', () => !v.seeking && v.currentTime > 12.5 && v.currentTime < 22);
            // Speeds that overtake each other.
            speed(2); speed(3); speed(2); speed(3);
            await until('last speed', () => v.srcObject && v.readyState >= 3 && !v.paused);
            const late = v.currentTime;
            await until('still playing', () => v.currentTime > late + 2);
            // The video's own controls change the rate directly.
            v.playbackRate = 1.5;
            await until('own controls', () => !v.srcObject && v.readyState >= 3 && v.playbackRate === 1.5);
            if (v.dataset.fastRefused) throw new Error(v.dataset.fastRefused);
            return out;
            """, contentWorld: .page) as? [String: Any]
            let out = try XCTUnwrap(result, "\(codec)")
            let fast = try XCTUnwrap(out["fast"] as? [Double]), ordinary = try XCTUnwrap(out["ordinary"] as? [Double])
            // Key frames alone would be one picture in 8 seconds of video.
            let used = out["used"] as? Double ?? 0
            // A virtual machine without a display draws next to nothing even
            // at the ordinary 2x; there is no frame rate to check there.
            if ordinary[0] > 15 {
                XCTAssertLessThan(out["gap"] as? Double ?? 99, 0.5, "\(codec) \(out)")
                XCTAssertGreaterThan(used, 25, "\(codec) \(out)")
                XCTAssertLessThan(out["dropped"] as? Double ?? 99, 5, "\(codec) \(out)")
                XCTAssertGreaterThan(fast[0], 15, "\(codec) \(out)")
            } else {
                print("no display to measure on: 2x drew \(ordinary[0]) pictures a second")
            }
            XCTAssertEqual(fast[1], 3, accuracy: 0.7, "\(codec) \(out)")
            XCTAssertEqual(ordinary[1], 2, accuracy: 0.6, "\(codec) \(out)")
            XCTAssertEqual(out["duration"] as? Double ?? 0, 40, accuracy: 0.2)
            XCTAssertEqual(out["sound"] as? Int, 1)
            XCTAssertEqual(out["kept"] as? Double ?? 0, 6, accuracy: 2)
            XCTAssertEqual(out["back"] as? Double ?? 0, 4, accuracy: 3)
        }
    }

    // On some systems every video looks so to MediaSource: nothing to show at
    // 0, and a seek to 0 never ends by itself.
    func testStartsOverBeforeALateFirstPicture() async throws {
        let (browser, _) = try await open(try await makeVideo(seconds: 40, late: 3))
        let started = try await browser.webView.callAsyncJavaScript(Self.helpers + """
        await play();
        speed(3);
        await until('fast', () => v.srcObject && v.readyState >= 3 && !v.paused && v.currentTime > 0.5);
        const from = [];
        for (let i = 0; i < 2; i++) {
          v.currentTime = 38;
          await until('end ' + i, () => v.ended);
          v.play();
          await until('again from the start ' + i, () => v.srcObject && !v.paused && !v.seeking && v.currentTime > 0.5 && v.currentTime < 20);
          from.push(v.buffered.start(0));
        }
        // Moved to the start while it plays, right after another move.
        v.currentTime = 20; await sleep(1); v.currentTime = 0;
        await until('back to the start', () => !v.seeking && v.currentTime > 0.5 && v.currentTime < 10);
        // And while paused.
        v.pause();
        v.currentTime = 30;
        await until('paused away', () => !v.seeking && v.currentTime > 29);
        v.currentTime = 0;
        await until('paused at the start', () => !v.seeking && v.readyState >= 2 && v.currentTime < 0.25);
        return from;
        """, contentWorld: .page) as? [Double]
        for start in try XCTUnwrap(started) { XCTAssertEqual(start, 0.1, accuracy: 0.05) }
    }

    // The player now and then leaves a move unfinished with everything ready.
    // Made to happen here: the video says it is moving until `hung` is over.
    func testAMoveThatNeverEndsIsMadeAgain() async throws {
        let (browser, _) = try await open(try await makeVideo())
        let result = try await browser.webView.callAsyncJavaScript(Self.helpers + """
        await play();
        speed(3);
        await until('fast', () => v.srcObject && v.readyState >= 3 && !v.seeking && v.currentTime > 0.5);
        const real = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'currentTime');
        const seeking = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'seeking');
        const moves = [], times = [];
        let hung = true;
        v.pause();
        Object.defineProperty(v, 'seeking', { configurable: true, get: () => hung || seeking.get.call(v) });
        Object.defineProperty(v, 'currentTime', { configurable: true, get: () => real.get.call(v), set: t => { moves.push(t); times.push(performance.now()); if (moves.length === 5) hung = false; real.set.call(v, t); } });
        v.addEventListener('seeked', ev => { if (hung) ev.stopImmediatePropagation(); }, { capture: true });
        v.currentTime = 12;
        await until('moved once more', () => moves.length === 2);
        await until('moved twice more', () => moves.length === 3);
        // The next wait there is four seconds; somewhere else it is one again.
        v.currentTime = 20;
        await until('moved at the new place', () => moves.length === 5 && !v.seeking);
        await sleep(2500);
        return [times[2] - times[1], times[4] - times[3], ...moves];
        """, contentWorld: .page) as? [Double]
        let values = try XCTUnwrap(result)
        XCTAssertGreaterThan(values[0], 1900, "\(values)")
        XCTAssertLessThan(values[1], 3900, "\(values)")
        XCTAssertEqual(values.count, 7, "\(values)")
        for (move, place) in zip(values.dropFirst(2), [12, 12.01, 12.02, 20, 20.01]) {
            XCTAssertEqual(move, place, accuracy: 0.004, "\(values)")
        }
    }

    // A paused video stays paused, and a turned one is never shown on its side.
    func testPausedAndTurnedVideos() async throws {
        let (browser, _) = try await open(try await makeVideo(seconds: 10, turned: true))
        let result = try await browser.webView.callAsyncJavaScript(Self.helpers + """
        const size = [v.videoWidth, v.videoHeight];
        v.currentTime = 4;
        await until('seek', () => !v.seeking && Math.abs(v.currentTime - 4) < 0.1);
        speed(3);
        await until('refusal', () => v.dataset.fastRefused);
        return [v.paused, Math.abs(v.currentTime - 4) < 0.1, v.playbackRate === 3, !v.srcObject, v.videoWidth === size[0], size[0] < size[1]];
        """, contentWorld: .page) as? [Bool]
        XCTAssertEqual(result, [true, true, true, true, true, true])

        let (plain, _) = try await open(try await makeVideo(seconds: 10))
        let paused = try await plain.webView.callAsyncJavaScript(Self.helpers + """
        // The first move of a video just opened, lost as older systems do.
        v.addEventListener('seeking', () => setTimeout(() => { v.currentTime = 0; }, 0), { once: true });
        v.currentTime = 4;
        await until('first move', () => v.readyState >= 2 && !v.seeking && Math.abs(v.currentTime - 4) < 0.1);
        await sleep(200);
        // More than once: on some systems the place was lost only now and then.
        // The later rounds lose it every time.
        for (let i = 0; i < 8; i++) {
          if (i === 4) v.addEventListener('loadedmetadata', () => setTimeout(() => { v.currentTime = 0; }, 0));
          speed(3);
          await until('fast at the same place ' + i, () => v.srcObject && v.readyState >= 2 && !v.seeking && Math.abs(v.currentTime - 4) < 0.1);
          await sleep(200);
          if (i < 7) {
            speed(1);
            await until('ordinary at the same place ' + i, () => !v.srcObject && v.readyState >= 2 && !v.seeking && Math.abs(v.currentTime - 4) < 0.1);
            await sleep(200);
          }
        }
        return [v.paused, Math.abs(v.currentTime - 4) < 0.1];
        """, contentWorld: .page) as? [Bool]
        XCTAssertEqual(paused, [true, true])
    }

    func testReaderHandsOverTheRestInPieces() async throws {
        let reader = try await FastVideoReader(url: try await makeVideo(seconds: 20), from: 9)
        XCTAssertTrue(reader.type.hasPrefix("video/mp4; codecs=\"avc1.") && reader.type.hasSuffix(",mp4a.40.2\""), reader.type)
        XCTAssertEqual(reader.duration, 20, accuracy: 0.1)
        var pieces = 0
        while let piece = try reader.next() {
            XCTAssertEqual(piece.range(of: Data("ftyp".utf8)) != nil, pieces == 0)
            XCTAssertNotNil(piece.range(of: Data("moof".utf8)))
            pieces += 1
        }
        // Key frames at 8 and 16 seconds.
        XCTAssertEqual(pieces, 2)
        XCTAssertNil(try reader.next())

        // A picture that starts after the sound shifts the key frames too.
        let late = try await makeVideo(seconds: 20, late: 3)
        for (from, count) in [(0.0, 3), (0.05, 3), (8.05, 3), (9, 2), (19, 1)] {
            let reader = try await FastVideoReader(url: late, from: from)
            var pieces = 0
            while try reader.next() != nil { pieces += 1 }
            XCTAssertEqual(pieces, count, "from \(from)")
        }

        // Other sound keeps the ordinary player.
        let plain = try await makeVideo(seconds: 2, plainSound: true)
        do {
            _ = try await FastVideoReader(url: plain, from: 0)
            XCTFail("uncompressed sound was accepted")
        } catch {}
    }
}
