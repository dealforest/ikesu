import XCTest
import AVFoundation
import IkesuFeatures
import IkesuLink
import AVKit
import Observation
import SwiftUI
@testable import Ikesu

/// 動画の確かめ（AVVideoProbe）。壊れたファイルで落ちず、再生できる動画だけを「再生できる」と返す
@MainActor final class VideoProbeTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = try makeTempFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// 0 バイトの .mp4 は、再生できず、長さも 0
    func testZeroByteMP4IsNotPlayableAndDoesNotCrash() async throws {
        let url = folder.appendingPathComponent("empty.mp4")
        try Data().write(to: url)
        let answer = await AVVideoProbe().probe(url: url)
        XCTAssertFalse(answer.playable)
        XCTAssertEqual(answer.seconds, 0)
    }

    /// でたらめな 1 KB の .mp4 も、再生できず、長さも 0（落ちない）
    func testGarbageMP4IsNotPlayableAndDoesNotCrash() async throws {
        let url = folder.appendingPathComponent("garbage.mp4")
        var bytes = [UInt8](repeating: 0, count: 1024)
        for index in bytes.indices { bytes[index] = UInt8((index * 131 + 17) % 251) }
        try Data(bytes).write(to: url)
        let answer = await AVVideoProbe().probe(url: url)
        XCTAssertFalse(answer.playable)
        XCTAssertEqual(answer.seconds, 0)
    }

    /// 本物の短い .mp4（拡張子を付けた URL をそのまま渡す）は、再生できて長さが 0 より大きい
    func testWrittenMP4IsPlayableWithDuration() async throws {
        let url = folder.appendingPathComponent("clip.mp4")
        try writeSmallMP4(to: url)
        let answer = await AVVideoProbe().probe(url: url)
        XCTAssertTrue(answer.playable)
        XCTAssertGreaterThan(answer.seconds, 0)
    }

    /// 64×64 の黒い画面、1秒・10コマの .mp4 を置く（作り置き。試験の中で圧縮すると、Mac が混んでいる時に、圧縮の始まりだけで数秒かかる）
    private func writeSmallMP4(to url: URL) throws {
        try XCTUnwrap(Data(base64Encoded: Self.smallMP4)).write(to: url)
    }

    /// 0.3 秒の作り置きの .mp4 を置く（一周を短くして、くり返しを見る）
    private func writeShortMP4(to url: URL) throws {
        try XCTUnwrap(Data(base64Encoded: Self.shortMP4)).write(to: url)
    }

    /// 64×64 の黒い画面、0.3 秒・3コマの .mp4（作り置き。ffmpeg の lavfi の color で作り、libx264 の baseline・yuv420p・faststart）。一周が短いので、くり返しを試験で見られる
    private static let shortMP4 = """
        AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAMxbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAASwAAQAAAQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAA\
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAlx0cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAABAAAAAAAAASwAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAA\
        AEAAAABAAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAEsAAAAAAABAAAAAAHUbWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAAAoAAAADABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRl\
        b0hhbmRsZXIAAAABf21pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAAT9zdGJsAAAAu3N0c2QAAAAAAAAAAQAAAKthdmMxAAAAAAAAAAEAAAAAAAAA\
        AAAAAAAAAAAAAEAAQABIAAAASAAAAAAAAAABFExhdmM2My4xLjEwMiBsaWJ4MjY0AAAAAAAAAAAAAAAAGP//AAAAMWF2Y0MBQsAK/+EAGGdCwAqmERCbARAAAAMAEAAAAwFA8SJhGAEABmjIQg8sgAAAABBwYXNw\
        AAAAAQAAAAEAAAAUYnRydAAAAAAAAEaFAAAAAAAAABhzdHRzAAAAAAAAAAEAAAADAAAEAAAAABRzdHNzAAAAAAAAAAEAAAABAAAAHHN0c2MAAAAAAAAAAQAAAAEAAAADAAAAAQAAACBzdHN6AAAAAAAAAAAAAAAD\
        AAACkQAAAAoAAAAKAAAAFHN0Y28AAAAAAAAAAQAAA2EAAABhdWR0YQAAAFltZXRhAAAAAAAAACFoZGxyAAAAAAAAAABtZGlyYXBwbAAAAAAAAAAAAAAAACxpbHN0AAAAJKl0b28AAAAcZGF0YQAAAAEAAAAATGF2\
        ZjYzLjEuMTAyAAAACGZyZWUAAAKtbWRhdAAAAnMGBf//b9xF6b3m2Ui3lizYINkj7u94MjY0IC0gY29yZSAxNjUgcjMyMjIgYjM1NjA1YSAtIEguMjY0L01QRUctNCBBVkMgY29kZWMgLSBDb3B5bGVmdCAyMDAz\
        LTIwMjUgLSBodHRwOi8vd3d3LnZpZGVvbGFuLm9yZy94MjY0Lmh0bWwgLSBvcHRpb25zOiBjYWJhYz0wIHJlZj0xNiBkZWJsb2NrPTE6MDowIGFuYWx5c2U9MHgxOjB4MTMxIG1lPXVtaCBzdWJtZT0xMCBwc3k9\
        MSBwc3lfcmQ9MS4wMDowLjAwIG1peGVkX3JlZj0xIG1lX3JhbmdlPTI0IGNocm9tYV9tZT0xIHRyZWxsaXM9MiA4eDhkY3Q9MCBjcW09MCBkZWFkem9uZT0yMSwxMSBmYXN0X3Bza2lwPTEgY2hyb21hX3FwX29m\
        ZnNldD0tMiB0aHJlYWRzPTIgbG9va2FoZWFkX3RocmVhZHM9MSBzbGljZWRfdGhyZWFkcz0wIG5yPTAgZGVjaW1hdGU9MSBpbnRlcmxhY2VkPTAgYmx1cmF5X2NvbXBhdD0wIGNvbnN0cmFpbmVkX2ludHJhPTAg\
        YmZyYW1lcz0wIHdlaWdodHA9MCBrZXlpbnQ9MjUwIGtleWludF9taW49MTAgc2NlbmVjdXQ9NDAgaW50cmFfcmVmcmVzaD0wIHJjX2xvb2thaGVhZD02MCByYz1jcmYgbWJ0cmVlPTEgY3JmPTIzLjAgcWNvbXA9\
        MC42MCBxcG1pbj0wIHFwbWF4PTY5IHFwc3RlcD00IGlwX3JhdGlvPTEuNDAgYXE9MToxLjAwAIAAAAAWZYiCB/kxQABh9vvvrrrrrrrrrrrrwAAAAAZBmhwO8IwAAAAGQZoqA3wj
        """

    private static let smallMP4 = """
        AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAANnbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAA+gAAQAAAQAAAAAAAAAAAAAAAAEAAAAA\
        AAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAArZ0cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAAB\
        AAAAAAAAA+gAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAEAAAABAAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAA\
        AAEAAAPoAAAIAAABAAAAAAIubWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAAAoAAAAKABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRl\
        b0hhbmRsZXIAAAAB2W1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAAZlzdGJsAAAAwXN0c2QA\
        AAAAAAAAAQAAALFhdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAEAAQABIAAAASAAAAAAAAAABDExhdmMgbGlieDI2NAAAAAAAAAAAAAAAAAAAAAAAAAAA\
        GP//AAAAN2F2Y0MBZAAK/+EAGmdkAAqscgREJsBEAAADAAQAAAMAUDxIlhGAAQAGaOhDjyyL/fj4AAAAABBwYXNwAAAAAQAAAAEAAAAUYnRydAAAAAAAABqA\
        AAAAAAAAABhzdHRzAAAAAAAAAAEAAAAKAAAEAAAAABRzdHNzAAAAAAAAAAEAAAABAAAAOGN0dHMAAAAAAAAABQAAAAEAAAgAAAAAAQAAKAAAAAABAAAQAAAA\
        AAMAAAAAAAAABAAABAAAAAAcc3RzYwAAAAAAAAABAAAAAQAAAAoAAAABAAAAPHN0c3oAAAAAAAAAAAAAAAoAAALZAAAADwAAAA0AAAANAAAADQAAAA0AAAAN\
        AAAADQAAAA0AAAANAAAAFHN0Y28AAAAAAAAAAQAAA5cAAAA9dWR0YQAAADVtZXRhAAAAAAAAACFoZGxyAAAAAAAAAABtZGlyYXBwbAAAAAAAAAAAAAAAAAhp\
        bHN0AAAACGZyZWUAAANYbWRhdAAAArAGBf//rNxF6b3m2Ui3lizYINkj7u94MjY0IC0gY29yZSAxNjUgcjMyMjIgYjM1NjA1YSAtIEguMjY0L01QRUctNCBB\
        VkMgY29kZWMgLSBDb3B5bGVmdCAyMDAzLTIwMjUgLSBodHRwOi8vd3d3LnZpZGVvbGFuLm9yZy94MjY0Lmh0bWwgLSBvcHRpb25zOiBjYWJhYz0xIHJlZj0x\
        NiBkZWJsb2NrPTE6MDowIGFuYWx5c2U9MHgzOjB4MTMzIG1lPXVtaCBzdWJtZT0xMCBwc3k9MSBwc3lfcmQ9MS4wMDowLjAwIG1peGVkX3JlZj0xIG1lX3Jh\
        bmdlPTI0IGNocm9tYV9tZT0xIHRyZWxsaXM9MiA4eDhkY3Q9MSBjcW09MCBkZWFkem9uZT0yMSwxMSBmYXN0X3Bza2lwPTEgY2hyb21hX3FwX29mZnNldD0t\
        MiB0aHJlYWRzPTIgbG9va2FoZWFkX3RocmVhZHM9MSBzbGljZWRfdGhyZWFkcz0wIG5yPTAgZGVjaW1hdGU9MSBpbnRlcmxhY2VkPTAgYmx1cmF5X2NvbXBh\
        dD0wIGNvbnN0cmFpbmVkX2ludHJhPTAgYmZyYW1lcz04IGJfcHlyYW1pZD0yIGJfYWRhcHQ9MiBiX2JpYXM9MCBkaXJlY3Q9MyB3ZWlnaHRiPTEgb3Blbl9n\
        b3A9MCB3ZWlnaHRwPTIga2V5aW50PTI1MCBrZXlpbnRfbWluPTEwIHNjZW5lY3V0PTQwIGludHJhX3JlZnJlc2g9MCByY19sb29rYWhlYWQ9NjAgcmM9Y3Jm\
        IG1idHJlZT0xIGNyZj0yMy4wIHFjb21wPTAuNjAgcXBtaW49MCBxcG1heD02OSBxcHN0ZXA9NCBpcF9yYXRpbz0xLjQwIGFxPTE6MS4wMACAAAAAIWWIgQAC\
        P/73iB8yy2+catdyEeesVP1GIxltc+dmuhineQAAAAtBmgktiG///qePiAAAAAlBnhCHEEP/AscAAAAJAZ4YJohv/wd8AAAACQGeGEaIb/8HfQAAAAkBnhhm\
        iG//B30AAAAJAZ4YrUhv/wd9AAAACQGeGM1Ib/8HfQAAAAkBnhjtSG//B3wAAAAJAZ4ZDUhv/wd8
        """

    /// 長さは、数として読めて、有限で 0 より大きい時だけ使う。不定・無効・0・無限は 0 になる
    func testSecondsOfDurationIsZeroUnlessFinitePositive() {
        XCTAssertEqual(AVVideoProbe.seconds(of: .indefinite), 0)
        XCTAssertEqual(AVVideoProbe.seconds(of: .invalid), 0)
        XCTAssertEqual(AVVideoProbe.seconds(of: .positiveInfinity), 0)
        XCTAssertEqual(AVVideoProbe.seconds(of: .zero), 0)
        XCTAssertEqual(AVVideoProbe.seconds(of: CMTime(value: 3, timescale: 2)), 1.5)
    }

    /// 動画のビューアは、外部の再生を許さず、閉じると止まる（プレイヤーは手放す）
    @MainActor func testVideoPlayerDisallowsExternalPlaybackAndStopsOnClose() async throws {
        let rig = try await makeRig()
        let realMP4 = try XCTUnwrap(Data(base64Encoded: Self.smallMP4))
        let state = try await fetch(rig, kind: "video", mime: "video/mp4", name: "v.mp4", bytes: realMP4, asked: .video, locator: .path("/v"))
        await rig.viewer.mediaStateChanged(state)
        guard case .video = rig.viewer.presented else { return XCTFail("動画のビューアが出ていない") }
        let window = try mountForTest(ViewerHost(viewer: rig.viewer))
        defer { window.isHidden = true }
        var controller: AVPlayerViewController?
        let shown = await waitUntilTrue { controller = playerController(in: window); return controller != nil }
        XCTAssertTrue(shown, "AVPlayerViewController が載る")
        let shownController = try XCTUnwrap(controller)
        let player = try XCTUnwrap(shownController.player)
        XCTAssertFalse(player.allowsExternalPlayback, "外部の再生（AirPlay）は許さない")
        XCTAssertFalse(shownController.allowsPictureInPicturePlayback)
        let moved = await waitUntilTrue { player.currentTime().seconds > 0.05 }
        XCTAssertTrue(moved, "閉じる前に、再生の位置が進んでいる")
        XCTAssertNotEqual(player.rate, 0, "閉じる前は再生している")
        rig.viewer.close()
        let released = await waitUntilTrue { shownController.player == nil }
        XCTAssertTrue(released, "閉じると、プレイヤーを手放す")
        let stopped = await waitUntilTrue { player.rate == 0 }
        XCTAssertTrue(stopped, "閉じた後は止まっている")
    }

    /// 本物の短い mp4 を載せた動画の画面は、PiP と外部の再生を切り、音を出さず（音なし）で始め、画面を外すと止めて手放す
    @MainActor func testVideoPlayerViewUsesSafeSettingsAndStopsWhenRemoved() async throws {
        let file = folder.appendingPathComponent("short.mp4")
        try writeSmallMP4(to: file)
        let stage = PlayerStage()
        let window = try mountForTest(PlayerStageView(stage: stage, url: file))
        defer { window.isHidden = true }
        var found: AVPlayerViewController?
        let shown = await waitUntilTrue { found = playerController(in: window); return found != nil }
        XCTAssertTrue(shown, "AVPlayerViewController が載る")
        let controller = try XCTUnwrap(found)
        XCTAssertFalse(controller.allowsPictureInPicturePlayback)
        let player = try XCTUnwrap(controller.player)
        XCTAssertFalse(player.allowsExternalPlayback)
        XCTAssertTrue(player.isMuted, "音なしで始める")
        let moved = await waitUntilTrue { player.currentTime().seconds > 0.05 }
        XCTAssertTrue(moved, "画面を外す前に、再生の位置が進んでいる")
        stage.showPlayer = false
        let released = await waitUntilTrue { controller.player == nil }
        XCTAssertTrue(released, "画面を外すと、プレイヤーを手放す")
        let stopped = await waitUntilTrue { player.rate == 0 }
        XCTAssertTrue(stopped, "画面を外すと止まる")
    }

    /// 0.3 秒の動画は、一周した後も再生が続く（位置が戻って、また進み、rate が 0 にならない）。閉じると止まって手放す
    @MainActor func testShortVideoKeepsPlayingAfterLooping() async throws {
        let file = folder.appendingPathComponent("loop.mp4")
        try writeShortMP4(to: file)
        let stage = PlayerStage()
        let window = try mountForTest(PlayerStageView(stage: stage, url: file))
        defer { window.isHidden = true }
        var found: AVPlayerViewController?
        let shown = await waitUntilTrue { found = playerController(in: window); return found != nil }
        XCTAssertTrue(shown, "AVPlayerViewController が載る")
        let controller = try XCTUnwrap(found)
        let player = try XCTUnwrap(controller.player)
        let started = await waitUntilTrue { player.currentTime().seconds > 0.05 }
        XCTAssertTrue(started, "再生の位置が進む（play が呼ばれている）")
        // 0.2 秒を越えた後に 0.1 秒未満へ戻ったら、一周した
        var passedLate = false
        var wrapAt: Double?
        let wrapped = await waitUntilTrue {
            let now = player.currentTime().seconds
            if now > 0.2 { passedLate = true }
            if passedLate && now < 0.1 { wrapAt = now }
            return wrapAt != nil
        }
        XCTAssertTrue(wrapped, "一周して、位置が先頭へ戻る")
        let base = wrapAt ?? 0
        let advanced = await waitUntilTrue { player.currentTime().seconds > base + 0.05 }
        XCTAssertTrue(advanced, "一周した後も、位置が進む")
        XCTAssertGreaterThan(player.rate, 0, "一周した後も再生が続く")
        stage.showPlayer = false
        let released = await waitUntilTrue { controller.player == nil }
        XCTAssertTrue(released, "画面を外すと、プレイヤーを手放す")
        let stopped = await waitUntilTrue { player.rate == 0 }
        XCTAssertTrue(stopped, "画面を外すと止まる")
    }

    /// 窓の中の AVPlayerViewController を、responder の鎖をたどって探す
    @MainActor private func playerController(in window: UIWindow) -> AVPlayerViewController? {
        var stack: [UIView] = [window]
        while let view = stack.popLast() {
            var responder: UIResponder? = view
            while let current = responder {
                if let player = current as? AVPlayerViewController { return player }
                responder = current.next
            }
            stack.append(contentsOf: view.subviews)
        }
        return nil
    }

    /// 条件が成り立つまで、最大3秒待つ（状態を見て待つ）
    @MainActor private func waitUntilTrue(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while true {
            if condition() { return true }
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// 動画の画面を出したり消したりするための箱（試験が外から、画面を外す）
@MainActor @Observable final class PlayerStage {
    var showPlayer = true
}

/// 箱の状態で、動画の画面を出すか決める
struct PlayerStageView: View {
    let stage: PlayerStage
    let url: URL
    var body: some View {
        if stage.showPlayer {
            VideoPlayerView(url: url)
        } else {
            Text("")
        }
    }
}
