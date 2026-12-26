import XCTest
import CryptoKit
import os
import IkesuProtocol
import IkesuCore
import IkesuLink
@testable import IkesuFeatures

// 試験の材料（この試験ファイルだけが使う）。偽の動画の確かめ・偽の時計つきの今・取得の流し込み

/// 偽の動画の確かめ（VideoProbing）。hold のあいだは、試験が release で返すまで返らない。呼ばれた回数は calls
final class FakeVideoProbe: VideoProbing {
    private struct State: Sendable {
        var calls = 0
        var hold: Bool
        var answer: (playable: Bool, seconds: Double) = (true, 3)
        var waiter: CheckedContinuation<(playable: Bool, seconds: Double), Never>?
    }
    private let state: OSAllocatedUnfairLock<State>
    init(hold: Bool = false) { state = OSAllocatedUnfairLock(initialState: State(hold: hold)) }
    var calls: Int { state.withLock { $0.calls } }
    func setAnswer(playable: Bool, seconds: Double) { state.withLock { $0.answer = (playable, seconds) } }
    func probe(url: URL) async -> (playable: Bool, seconds: Double) {
        await withCheckedContinuation { (c: CheckedContinuation<(playable: Bool, seconds: Double), Never>) in
            let immediate: (playable: Bool, seconds: Double)? = state.withLock { (s: inout State) -> (playable: Bool, seconds: Double)? in
                s.calls += 1
                if s.hold {
                    s.waiter = c
                    return nil
                }
                return s.answer
            }
            if let immediate { c.resume(returning: immediate) }
        }
    }
    /// 止めていた確かめを、この答えで返す（以後は止めない）
    func release(playable: Bool, seconds: Double) {
        let waiter: CheckedContinuation<(playable: Bool, seconds: Double), Never>? = state.withLock { (s: inout State) -> CheckedContinuation<(playable: Bool, seconds: Double), Never>? in
            s.hold = false
            s.answer = (playable, seconds)
            let w = s.waiter
            s.waiter = nil
            return w
        }
        waiter?.resume(returning: (playable, seconds))
    }
}

/// 試験の「今」。保存の期限を、試験から進める（AppModel の deps.now と、置き場の SecureMediaStore が同じ物を見る）
@MainActor final class TestNow {
    var date = Date(timeIntervalSince1970: 1_800_000_000)
}

/// 試験1つぶんの組。PC「A」は操作できる状態で、ビューアは1つ
@MainActor struct ViewerRig {
    let w: World
    let app: AppModel
    let now: TestNow
    let link: FakeLink
    let probe: FakeVideoProbe
    let viewer: ViewerModel
}

@MainActor func makeRig(probe: FakeVideoProbe = FakeVideoProbe()) async throws -> ViewerRig {
    let w = World()
    let now = TestNow()
    var d = w.deps()
    d.now = { now.date }
    let app = AppModel(d)
    try? w.key.reset()
    w.key.signing.setOutcome(.signed(Data([1])))
    app.start()
    let link = try await addOperable(app, w, machineOf("A"))
    let viewer = ViewerModel(app: app, probe: probe)
    return ViewerRig(w: w, app: app, now: now, link: link, probe: probe, viewer: viewer)
}

/// 取得を始めて、メッセージを流し、取り終えるまで進める。取り終えた後の状態を返す（.done・.failed など）。
/// 最初の1片だけを流して止めたい時は、begin と deliver を別々に呼ぶ
@MainActor func begin(_ rig: ViewerRig, kind: String, mime: String, name: String, bytes: Data, asked: MediaKind = .image,
                      locator: MediaLocator = .path("/x"), decisionId: String? = nil) throws -> String {
    guard rig.app.media.open(source: "A", locator: locator, kind: asked, name: name, decisionId: decisionId) else { throw FakeFailure() }
    guard let sent = rig.link.sent.last(where: { $0["type"]?.stringValue == "media_fetch" }),
          let rid = sent["request_id"]?.stringValue else { throw FakeFailure() }
    rig.link.emit(.message(jmsg("media_meta", ["request_id": .string(rid), "kind": .string(kind), "size": .int(Int64(bytes.count)),
                                              "mime": .string(mime), "name": .string(name)])))
    return rid
}

@MainActor func deliver(_ rig: ViewerRig, rid: String, index: Int64, bytes: Data) {
    rig.link.emit(.message(jmsg("media_chunk", ["request_id": .string(rid), "index": .int(index),
                                               "data": .string(bytes.base64EncodedString())])))
}

@MainActor func endFetch(_ rig: ViewerRig, rid: String, bytes: Data) throws {
    let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    rig.link.emit(.message(jmsg("media_end", ["request_id": .string(rid), "sha256": .string(sha)])))
}

/// 取り終える（meta・1片・end）まで進め、取り終えた後の状態が出るまで待つ
@MainActor func fetch(_ rig: ViewerRig, kind: String, mime: String, name: String, bytes: Data, asked: MediaKind = .image,
                      locator: MediaLocator = .path("/x"), decisionId: String? = nil) async throws -> MediaState {
    let rid = try begin(rig, kind: kind, mime: mime, name: name, bytes: bytes, asked: asked, locator: locator, decisionId: decisionId)
    deliver(rig, rid: rid, index: 0, bytes: bytes)
    try endFetch(rig, rid: rid, bytes: bytes)
    try await waitFor { if case .fetching = rig.app.media.state { return false }; return true }
    return rig.app.media.state
}

/// 1x1 の PNG（画像として読める）
let pngBytes = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")!
let htmlBytes = Data("<!doctype html><html><head><meta charset=utf-8></head><body><p>こんにちは</p></body></html>".utf8)
let videoBytes = Data(repeating: 7, count: 64)
let expiredText = "ファイルの期限が切れました。もう一度開いてください"

@MainActor final class ViewerModelTests: XCTestCase {
    // MARK: 種類ごとの出し方

    func testImageOpensWhenReadable() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes)
        await rig.viewer.mediaStateChanged(state)
        guard case .image(let item)? = rig.viewer.presented else { return XCTFail("画像のビューアが出ていない") }
        XCTAssertEqual(item.name, "a.png")
        XCTAssertEqual(item.kind, .image)
        XCTAssertNil(rig.viewer.message)
        XCTAssertFalse(rig.app.ui.showDecisions, "パネルを閉じていても開く")
        XCTAssertTrue(rig.viewer.hasContent)
    }

    func testBrokenImageShowsMessageAndNoPresentation() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "image", mime: "image/png", name: "bad.png", bytes: Data("not an image".utf8))
        await rig.viewer.mediaStateChanged(state)
        XCTAssertNil(rig.viewer.presented)
        XCTAssertEqual(rig.viewer.message, "画像を開けませんでした")
        XCTAssertTrue(rig.viewer.hasContent, "文と閉じるボタンを出すため、hasContent は true")
        XCTAssertNil(rig.viewer.shareURL(), "文だけの時は、共有のボタンの元が無い")
    }

    func testHTMLOpensAsHTMLEvenIfAskedAsImage() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "html", mime: "text/html", name: "a.png", bytes: htmlBytes, asked: .image)
        await rig.viewer.mediaStateChanged(state)
        guard case .html(let item)? = rig.viewer.presented else { return XCTFail("HTML のビューアが出ていない") }
        XCTAssertEqual(item.kind, .html, "届いた kind で選ぶ（押す前の名前の種類では選ばない）")
        XCTAssertEqual(rig.probe.calls, 0, "HTML は動画の確かめを通らない")
    }

    func testVideoPlayableOpensAfterProbeOnce() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "video", mime: "video/mp4", name: "v.mp4", bytes: videoBytes, asked: .video)
        await rig.viewer.mediaStateChanged(state)
        await rig.viewer.mediaStateChanged(state)   // 同じ番号の .done がもう一度来ても、開くのは1回
        guard case .video(let item)? = rig.viewer.presented else { return XCTFail("動画のビューアが出ていない") }
        XCTAssertEqual(item.kind, .video)
        XCTAssertEqual(rig.probe.calls, 1, "確かめは1回")
    }

    func testVideoNotPlayableOrZeroLengthIsExportOnly() async throws {
        let rig = try await makeRig()
        let note = "この動画はこの端末で再生できません"
        let cases: [(Bool, Double)] = [(false, 3), (true, 0), (false, 0)]
        var results: [String] = []
        for (i, (playable, seconds)) in cases.enumerated() {
            rig.probe.setAnswer(playable: playable, seconds: seconds)
            rig.viewer.close()
            let state = try await fetch(rig, kind: "video", mime: "video/mp4", name: "v.mp4", bytes: videoBytes, asked: .video, locator: .path("/v\(i)"))
            await rig.viewer.mediaStateChanged(state)
            switch rig.viewer.presented {
            case .exportOnly(_, let n)?: results.append("export:\(n == note)")
            case .video?: results.append("video")
            default: results.append("other")
            }
        }
        XCTAssertEqual(results, ["export:true", "export:true", "export:true"], "再生できない・長さ 0・壊れた動画は、文と共有のボタンだけ")
    }

    func testExpiredBeforeOpenShowsExpiryMessage() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes)
        rig.now.date.addTimeInterval(25 * 3600)   // 24時間を過ぎた
        await rig.viewer.mediaStateChanged(state)
        XCTAssertNil(rig.viewer.presented)
        XCTAssertEqual(rig.viewer.message, expiredText)
    }

    func testExpiredHTMLBeforeOpenShowsExpiryMessage() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "html", mime: "text/html", name: "h.html", bytes: htmlBytes, asked: .html)
        rig.now.date.addTimeInterval(25 * 3600)
        await rig.viewer.mediaStateChanged(state)
        XCTAssertNil(rig.viewer.presented, "期限が過ぎた HTML は、読み込む前に出さない")
        XCTAssertEqual(rig.viewer.message, expiredText)
    }

    func testSameDoneTokenOpensOnceAndNotAgainAfterClose() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "video", mime: "video/mp4", name: "v.mp4", bytes: videoBytes, asked: .video)
        await rig.viewer.mediaStateChanged(state)
        rig.viewer.close()
        await rig.viewer.mediaStateChanged(state)
        XCTAssertEqual(rig.probe.calls, 1, "同じ番号の .done は、閉じた後でも開かない")
        XCTAssertNil(rig.viewer.presented)
    }

    func testIdleAndFetchingChangeNothing() async throws {
        let rig = try await makeRig()
        await rig.viewer.mediaStateChanged(.idle)
        let rid = try begin(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes)
        await rig.viewer.mediaStateChanged(rig.app.media.state)
        XCTAssertFalse(rig.viewer.hasContent)
        XCTAssertNil(rig.app.ui.toast)
        XCTAssertFalse(rid.isEmpty)
    }

    func testStaleOriginDoesNothing() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes)
        guard case .done(let origin, _, _, _, _) = state else { return XCTFail("取り終えていない") }
        rig.app.media.cancelCurrent()   // 番号が進んだ（取り消した）
        await rig.viewer.open(origin)
        XCTAssertNil(rig.viewer.presented)
        XCTAssertNil(rig.viewer.message, "番号が古い時は、理由の文も出さない")
    }

    func testRemainingTextFromRecordedExpiry() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes)
        await rig.viewer.mediaStateChanged(state)
        guard case .image(let item)? = rig.viewer.presented else { return XCTFail("画像が出ていない") }
        XCTAssertEqual(item.remaining, "あと24時間で自動削除")
    }

    func testMessageClearedByNextOpen() async throws {
        let rig = try await makeRig()
        let bad = try await fetch(rig, kind: "image", mime: "image/png", name: "bad.png", bytes: Data("x".utf8))
        await rig.viewer.mediaStateChanged(bad)
        XCTAssertNotNil(rig.viewer.message)
        let html = try await fetch(rig, kind: "html", mime: "text/html", name: "h.html", bytes: htmlBytes, asked: .html, locator: .path("/h"))
        await rig.viewer.mediaStateChanged(html)
        XCTAssertNil(rig.viewer.message)
        guard case .html? = rig.viewer.presented else { return XCTFail("次の HTML が出ていない") }
    }

    func testRegisteredOnceWithAppSweepers() throws {
        let rig = makeRigWithoutFetch()
        XCTAssertEqual(rig.app.sweepers.filter { $0 === rig.viewer }.count, 1, "init で1回だけ登録する")
        let second = ViewerModel(app: rig.app, probe: FakeVideoProbe())
        XCTAssertEqual(rig.app.sweepers.filter { $0 === second }.count, 1)
    }

    // MARK: 出す直前の確認（await の後）

    func testProbeReturnAfterCloseShowsNothing() async throws {
        let probe = FakeVideoProbe(hold: true)
        let rig = try await makeRig(probe: probe)
        let state = try await fetch(rig, kind: "video", mime: "video/mp4", name: "v.mp4", bytes: videoBytes, asked: .video)
        let viewer = rig.viewer
        let t = Task { await viewer.mediaStateChanged(state) }
        try await until { probe.calls >= 1 }
        viewer.close()
        probe.release(playable: true, seconds: 3)
        await t.value
        XCTAssertNil(viewer.presented, "確かめの間に閉じたら、後から出さない")
    }

    func testProbeReturnAfterAllSweepShowsNothing() async throws {
        let probe = FakeVideoProbe(hold: true)
        let rig = try await makeRig(probe: probe)
        let state = try await fetch(rig, kind: "video", mime: "video/mp4", name: "v.mp4", bytes: videoBytes, asked: .video)
        let viewer = rig.viewer
        let t = Task { await viewer.mediaStateChanged(state) }
        try await until { probe.calls >= 1 }
        rig.app.media.cancel(source: nil)   // ③ の取り消し（裏へ回った）
        viewer.sweep(.all)
        probe.release(playable: true, seconds: 3)
        await t.value
        XCTAssertNil(viewer.presented)
        XCTAssertNil(viewer.message)
    }

    func testProbeReturnAfterDecisionLeftShowsNothing() async throws {
        let probe = FakeVideoProbe(hold: true)
        let rig = try await makeRig(probe: probe)
        let state = try await fetch(rig, kind: "video", mime: "video/mp4", name: "v.mp4", bytes: videoBytes, asked: .video,
                                    locator: .decision(remoteId: "r1", key: "m0"), decisionId: "d1")
        let viewer = rig.viewer
        let t = Task { await viewer.mediaStateChanged(state) }
        try await until { probe.calls >= 1 }
        rig.app.media.cancel(decisionId: "d1")   // 詳細を離れた（その詳細から始めた取得）
        probe.release(playable: true, seconds: 3)
        await t.value
        XCTAssertNil(viewer.presented, "離れた詳細の動画は出ない")
    }

    func testProbeReturnAfterOtherDecisionLeftStillOpens() async throws {
        let probe = FakeVideoProbe(hold: true)
        let rig = try await makeRig(probe: probe)
        let state = try await fetch(rig, kind: "video", mime: "video/mp4", name: "v.mp4", bytes: videoBytes, asked: .video,
                                    locator: .decision(remoteId: "r1", key: "m0"), decisionId: "d1")
        let viewer = rig.viewer
        let t = Task { await viewer.mediaStateChanged(state) }
        try await until { probe.calls >= 1 }
        rig.app.media.cancel(decisionId: "d2")   // 別の判断待ちの詳細を離れた（影響しない）
        probe.release(playable: true, seconds: 3)
        await t.value
        guard case .video(let item)? = viewer.presented else { return XCTFail("別の判断待ちでは、動画は出る") }
        XCTAssertEqual(item.origin.decisionId, "d1")
    }

    func testProbeReturnAfterLockOfThatPCShowsNothing() async throws {
        let probe = FakeVideoProbe(hold: true)
        let rig = try await makeRig(probe: probe)
        let state = try await fetch(rig, kind: "video", mime: "video/mp4", name: "v.mp4", bytes: videoBytes, asked: .video)
        let viewer = rig.viewer
        let t = Task { await viewer.mediaStateChanged(state) }
        try await until { probe.calls >= 1 }
        rig.link.emit(.message(jmsg("operate_expired")))   // A が鍵をかけられた（②）
        let o = try XCTUnwrap(origin(of: state))
        try await waitFor { !rig.app.media.isCurrent(o) }
        probe.release(playable: true, seconds: 3)
        await t.value
        XCTAssertNil(viewer.presented, "鍵がかかった PC の動画は、確かめが終わっても出ない")
    }

    func testProbeReturnAfterLockOfOtherPCStillOpens() async throws {
        let probe = FakeVideoProbe(hold: true)
        let rig = try await makeRig(probe: probe)
        let other = try await addOperable(rig.app, rig.w, machineOf("B"))
        let state = try await fetch(rig, kind: "video", mime: "video/mp4", name: "v.mp4", bytes: videoBytes, asked: .video)
        let viewer = rig.viewer
        let t = Task { await viewer.mediaStateChanged(state) }
        try await until { probe.calls >= 1 }
        other.emit(.message(jmsg("operate_expired")))   // B の鍵。A は変わらない
        try await waitFor { rig.app.connections.sources["B"]?.auth != .operable }
        probe.release(playable: true, seconds: 3)
        await t.value
        guard case .video? = viewer.presented else { return XCTFail("別の PC の鍵では、A の動画は出る") }
    }

    func testProbeReturnAfterExpiryShowsExpiryMessage() async throws {
        let probe = FakeVideoProbe(hold: true)
        let rig = try await makeRig(probe: probe)
        let state = try await fetch(rig, kind: "video", mime: "video/mp4", name: "v.mp4", bytes: videoBytes, asked: .video)
        let viewer = rig.viewer
        let t = Task { await viewer.mediaStateChanged(state) }
        try await until { probe.calls >= 1 }
        rig.now.date.addTimeInterval(25 * 3600)   // 確かめの間に期限が過ぎた
        probe.release(playable: true, seconds: 3)
        await t.value
        XCTAssertNil(viewer.presented)
        XCTAssertEqual(viewer.message, expiredText)
    }

    func testProbeReturnUnplayableAfterExpiryShowsNoExportOnly() async throws {
        let probe = FakeVideoProbe(hold: true)
        let rig = try await makeRig(probe: probe)
        let state = try await fetch(rig, kind: "video", mime: "video/mp4", name: "v.mp4", bytes: videoBytes, asked: .video)
        let viewer = rig.viewer
        let t = Task { await viewer.mediaStateChanged(state) }
        try await until { probe.calls >= 1 }
        rig.now.date.addTimeInterval(25 * 3600)
        probe.release(playable: false, seconds: 0)
        await t.value
        XCTAssertNil(viewer.presented, "期限切れの後は、再生できない答えでも文と共有は出ない")
        XCTAssertEqual(viewer.message, expiredText)
    }

    func testTransportLostDuringProbeStillOpens() async throws {
        let probe = FakeVideoProbe(hold: true)
        let rig = try await makeRig(probe: probe)
        let state = try await fetch(rig, kind: "video", mime: "video/mp4", name: "v.mp4", bytes: videoBytes, asked: .video)
        let viewer = rig.viewer
        let t = Task { await viewer.mediaStateChanged(state) }
        try await until { probe.calls >= 1 }
        viewer.sweep(.transportLost(source: "A"))   // ① 切れた（取り終えて置き場にあるので、閲覧のみでも開く）
        probe.release(playable: true, seconds: 3)
        await t.value
        guard case .video? = viewer.presented else { return XCTFail("切れても確かめは続き、動画は開く") }
    }

    func testProbeAcrossRealReconnectOpensVideo() async throws {
        let probe = FakeVideoProbe(hold: true)
        let rig = try await makeRig(probe: probe)
        let state = try await fetch(rig, kind: "video", mime: "video/mp4", name: "v.mp4", bytes: videoBytes, asked: .video)
        let viewer = rig.viewer
        let t = Task { await viewer.mediaStateChanged(state) }
        try await until { probe.calls >= 1 }
        let before = rig.w.links.made.count
        rig.link.finish(LinkClose(kind: .timeout))   // 確かめの途中で切れた（①）
        try await waitFor { rig.app.connections.sources["A"]?.auth != .operable }
        await settle()
        rig.w.clock.advance(by: .seconds(2))   // つなぎ直し（初回の待ち）
        try await waitFor { rig.w.links.made.count > before }
        let again = rig.w.links.made[before]
        again.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
        try await waitFor { rig.app.connections.sources["A"]?.auth == .headingsOnly || rig.app.connections.sources["A"]?.auth == .awaitingOperateOK }
        rig.app.unlockTapped()   // 認証が通る
        try await waitFor { again.sent.contains { $0["type"]?.stringValue == "operate" } }
        again.emit(.message(jmsg("operate_ok")))
        try await waitFor { rig.app.connections.sources["A"]?.auth == .operable }
        probe.release(playable: true, seconds: 3)   // 確かめが終わる（つなぎ直しの後）
        await t.value
        guard case .video? = viewer.presented else { return XCTFail("つなぎ直して認証が通った後に、動画が開く") }
    }

    func testViewerEntriesDoNotSendOrAskAuth() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes)
        let sentBefore = rig.link.sent.count
        let signedBefore = rig.w.key.signing.calls
        await rig.viewer.mediaStateChanged(state)
        rig.viewer.linkBlocked()
        _ = rig.viewer.shareURL()
        rig.viewer.sweep(.transportLost(source: "A"))
        rig.viewer.close()
        rig.viewer.sweep(.all)
        XCTAssertEqual(rig.link.sent.count, sentBefore, "ビューアの入口は、PC へ何も送らない（表に無い入口）")
        XCTAssertEqual(rig.w.key.signing.calls, signedBefore, "認証は出さない")
        XCTAssertNil(rig.app.ui.toast, "知らせも出さない")
    }

    func testFetchingVideoOpenedAfterOtherOpenRefused() async throws {
        let rig = try await makeRig()
        let rid = try begin(rig, kind: "video", mime: "video/mp4", name: "v.mp4", bytes: videoBytes, asked: .video)
        deliver(rig, rid: rid, index: 0, bytes: videoBytes)
        XCTAssertFalse(rig.app.media.open(source: "B", locator: .path("/z"), kind: .image, name: "z.png", decisionId: nil), "開けない行は断られ、進行中の取得に触らない")
        try endFetch(rig, rid: rid, bytes: videoBytes)
        try await waitFor { if case .fetching = rig.app.media.state { return false }; return true }
        await rig.viewer.mediaStateChanged(rig.app.media.state)
        guard case .video(let item)? = rig.viewer.presented else { return XCTFail("進行中の動画が、取り終えた後に開く") }
        XCTAssertEqual(item.name, "v.mp4")
    }

    func testProbeNotCalledForImage() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes)
        await rig.viewer.mediaStateChanged(state)
        XCTAssertEqual(rig.probe.calls, 0)
        XCTAssertTrue(rig.viewer.hasContent)
    }

    // MARK: 取得元の受け渡し

    func testOriginFromCacheHitIsSameAsStarted() async throws {
        let rig = try await makeRig()
        _ = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes)
        XCTAssertTrue(rig.app.media.open(source: "A", locator: .path("/x"), kind: .image, name: "a.png", decisionId: nil))
        let state = rig.app.media.state
        guard case .done(let origin, _, _, _, _) = state else { return XCTFail("置き場から .done になっていない") }
        await rig.viewer.mediaStateChanged(state)
        guard case .image(let item)? = rig.viewer.presented else { return XCTFail("画像が出ていない") }
        XCTAssertEqual(item.origin, origin, "置き場にあった場合も、同じ取得元が渡る")
    }

    func testOriginFromNetworkIsSameAsStarted() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes, locator: .decision(remoteId: "r1", key: "m0"), decisionId: "d1")
        guard case .done(let origin, _, _, _, _) = state else { return XCTFail("取り終えていない") }
        await rig.viewer.mediaStateChanged(state)
        guard case .image(let item)? = rig.viewer.presented else { return XCTFail("画像が出ていない") }
        XCTAssertEqual(item.origin, origin)
        XCTAssertEqual(item.origin.decisionId, "d1")
    }

    func testSameKeyOtherDecisionDoesNotShowFileOrTime() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes, locator: .decision(remoteId: "r1", key: "m0"), decisionId: "d1")
        await rig.viewer.mediaStateChanged(state)
        let other = MediaLocator.decision(remoteId: "r2", key: "m0")   // 同じ key（m0）でも、判断待ちが違う
        XCTAssertNil(rig.app.media.cachedExpiry(source: "A", locator: other), "もう片方の判断待ちには、残り時間が出ない")
        guard case .image(let item)? = rig.viewer.presented else { return XCTFail("d1 の画像が出ている") }
        XCTAssertEqual(item.origin.decisionId, "d1")
    }

    // MARK: 一時の知らせ（取り終えた・始められなかった）

    func testFailedToastOnceForSameToken() async throws {
        let rig = try await makeRig()
        let origin = try failedOrigin(rig)
        await rig.viewer.mediaStateChanged(.failed(origin: origin, message: "ハッシュが一致しません"))
        XCTAssertEqual(rig.app.ui.toast, "開けませんでした: ハッシュが一致しません")
        await settle()
        rig.w.clock.advance(by: .seconds(3))
        await settle()
        XCTAssertNil(rig.app.ui.toast)
        await rig.viewer.mediaStateChanged(.failed(origin: origin, message: "ハッシュが一致しません"))
        await settle()
        XCTAssertNil(rig.app.ui.toast, "同じ番号の失敗は、もう一度来ても出さない")
    }

    /// 片付けの後に遅れて来た失敗は、文を出さない（裏にいる間に、戻った時の知らせとしても残さない）
    func testLateFailureAfterLockIsSilent() async throws {
        let rig = try await makeRig()
        let origin = try failedOrigin(rig)
        rig.app.connections.lock(source: "A", reason: .operateExpired)
        try await waitFor { !rig.app.media.isCurrent(origin) }
        await rig.viewer.mediaStateChanged(.failed(origin: origin, message: "PC の文"))
        await rig.viewer.mediaStateChanged(.startFailed(origin: origin))
        XCTAssertNil(rig.app.ui.toast)
    }

    /// 新しい物 → 古い物 → 新しい物の順に知らせが来ても、新しい物の確かめは1回だけ
    func testOlderDoneBetweenDoesNotReopenTheNewerOne() async throws {
        let rig = try await makeRig()
        let older = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes, locator: .path("/a"))
        let newer = try await fetch(rig, kind: "video", mime: "video/mp4", name: "v.mp4", bytes: videoBytes, asked: .video, locator: .path("/v"))
        await rig.viewer.mediaStateChanged(newer)
        await rig.viewer.mediaStateChanged(older)
        await rig.viewer.mediaStateChanged(newer)
        XCTAssertEqual(rig.probe.calls, 1)
        guard case .video? = rig.viewer.presented else { return XCTFail("動画が出たまま") }
    }

    /// A の物を出している間に B の取得が始まり、A に鍵がかかる → A は閉じ、B は取り終えたら開く
    func testLockingTheShownPCKeepsTheNewerFetchOfAnotherPC() async throws {
        let rig = try await makeRig()
        let linkB = try await addOperable(rig.app, rig.w, machineOf("B"))
        await rig.viewer.mediaStateChanged(try await fetch(rig, kind: "html", mime: "text/html", name: "a.html", bytes: htmlBytes))
        XCTAssertNotNil(rig.viewer.presented)
        XCTAssertTrue(rig.app.media.open(source: "B", locator: .path("/b"), kind: .image, name: "b.png", decisionId: "B~d1"))
        let rid = try XCTUnwrap(linkB.sent.last { $0.string("type") == "media_fetch" }).string("request_id")
        rig.app.connections.lock(source: "A", reason: .operateExpired)
        try await waitFor { rig.viewer.presented == nil }
        linkB.emit(.message(jmsg("media_meta", ["request_id": .string(rid), "kind": .string("image"), "size": .int(Int64(pngBytes.count)),
                                               "mime": .string("image/png"), "name": .string("b.png")])))
        linkB.emit(.message(jmsg("media_chunk", ["request_id": .string(rid), "index": .int(0), "data": .string(pngBytes.base64EncodedString())])))
        let sha = SHA256.hash(data: pngBytes).map { String(format: "%02x", $0) }.joined()
        linkB.emit(.message(jmsg("media_end", ["request_id": .string(rid), "sha256": .string(sha)])))
        try await waitFor { if case .done = rig.app.media.state { return true }; return false }
        await rig.viewer.mediaStateChanged(rig.app.media.state)
        guard case .image(let item)? = rig.viewer.presented else { return XCTFail("B の画像が開いていない") }
        XCTAssertEqual(item.name, "b.png")
    }

    /// HTML の規則の失敗が、次の物の取得が始まった後に返る → その HTML だけを閉じ、次の物は開く
    func testLateRulesFailureKeepsTheNewerFetch() async throws {
        let rig = try await makeRig()
        let html = try await fetch(rig, kind: "html", mime: "text/html", name: "a.html", bytes: htmlBytes, locator: .path("/a"))
        guard case .done(let origin, _, _, _, _) = html else { return XCTFail("取り終えていない") }
        await rig.viewer.mediaStateChanged(html)
        let rid = try begin(rig, kind: "image", mime: "image/png", name: "b.png", bytes: pngBytes, locator: .path("/b"))
        rig.viewer.htmlRulesFailed(for: origin)
        XCTAssertEqual(rig.viewer.message, "表示できません")
        deliver(rig, rid: rid, index: 0, bytes: pngBytes)
        try endFetch(rig, rid: rid, bytes: pngBytes)
        try await waitFor { if case .done = rig.app.media.state { return true }; return false }
        await rig.viewer.mediaStateChanged(rig.app.media.state)
        guard case .image? = rig.viewer.presented else { return XCTFail("次の画像が開いていない") }
        XCTAssertNil(rig.viewer.message)
    }

    func testStartFailedToastOnce() async throws {
        let rig = try await makeRig()
        rig.link.setAccepts(false)   // 送る列に積めない
        XCTAssertTrue(rig.app.media.open(source: "A", locator: .path("/x"), kind: .image, name: "a.png", decisionId: nil))
        let state = rig.app.media.state
        guard case .startFailed = state else { return XCTFail(".startFailed になっていない") }
        await rig.viewer.mediaStateChanged(state)
        XCTAssertEqual(rig.app.ui.toast, "通信中のPCに接続できませんでした")
        await settle()
        rig.w.clock.advance(by: .seconds(3))
        await settle()
        await rig.viewer.mediaStateChanged(state)
        await settle()
        XCTAssertNil(rig.app.ui.toast, "同じ番号は1回だけ")
    }

    func testHugeFailureTextClippedWithinOneSecond() async throws {
        let rig = try await makeRig()
        let origin = try failedOrigin(rig)
        let huge = String(repeating: "あ", count: 1_000_000)   // 1 MB 近い
        let started = ContinuousClock.now
        await rig.viewer.mediaStateChanged(.failed(origin: origin, message: huge))
        let elapsed = started.duration(to: ContinuousClock.now)
        let text = try XCTUnwrap(rig.app.ui.toast)
        XCTAssertLessThan(elapsed, .seconds(1), "1 MB の文でも、1秒以内に戻る")
        XCTAssertLessThanOrEqual(text.unicodeScalars.count, 1100, "知らせは先頭 1,000 スカラーまで")
    }

    // MARK: 共有・閉じる・片付け

    func testShareCopyKeepsOriginalNameAndSecondShareKeepsOneCopy() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "image", mime: "image/png", name: "元の名前.png", bytes: pngBytes)
        await rig.viewer.mediaStateChanged(state)
        let first = try XCTUnwrap(rig.viewer.shareURL())
        XCTAssertEqual(first.lastPathComponent, "元の名前.png")
        let second = try XCTUnwrap(rig.viewer.shareURL())
        XCTAssertEqual(second.lastPathComponent, "元の名前.png")
        let share = rig.w.mediaRoot.appendingPathComponent("share", isDirectory: true)
        let dirs = try FileManager.default.contentsOfDirectory(atPath: share.path)
        XCTAssertEqual(dirs.count, 1, "前の写しを消してから作るので、写しは1つだけ")
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path), "前の写しは消えている")
    }

    /// 別の物を開いても、前の物の共有の写しは残る（共有の途中かもしれない）。消えるのは、次に共有する時・閉じる時・起動時
    func testOpeningAnotherItemKeepsTheSharedCopyUntilTheNextShare() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes)
        guard case .done(let origin, _, _, _, _) = state else { return XCTFail("取り終えていない") }
        await rig.viewer.mediaStateChanged(state)
        let first = try XCTUnwrap(rig.viewer.shareURL())
        rig.viewer.linkBlocked()
        await rig.viewer.open(origin)
        XCTAssertNotNil(rig.viewer.presented)
        XCTAssertNil(rig.viewer.notice, "前の物の知らせは残さない")
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path), "開いただけでは、写しを消さない")
        _ = try XCTUnwrap(rig.viewer.shareURL())
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
    }

    /// 出している間に、次の物が開けなかった時は、前の物を残さずに理由だけを出す。次に開けたら、理由は消える
    func testOpeningBrokenItemHidesThePreviousOneAndShowsOnlyTheReason() async throws {
        let rig = try await makeRig()
        await rig.viewer.mediaStateChanged(try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes, locator: .path("/a")))
        XCTAssertNotNil(rig.viewer.presented)
        await rig.viewer.mediaStateChanged(try await fetch(rig, kind: "image", mime: "image/png", name: "b.png", bytes: Data("x".utf8), locator: .path("/b")))
        XCTAssertNil(rig.viewer.presented)
        XCTAssertEqual(rig.viewer.message, "画像を開けませんでした")
        await rig.viewer.mediaStateChanged(try await fetch(rig, kind: "image", mime: "image/png", name: "c.png", bytes: pngBytes, locator: .path("/c")))
        XCTAssertNotNil(rig.viewer.presented)
        XCTAssertNil(rig.viewer.message)
    }

    func testShareNilWithoutViewer() {
        let rig = makeRigWithoutFetch()
        XCTAssertNil(rig.viewer.shareURL())
    }

    @MainActor private func makeRigWithoutFetch() -> ViewerRig {
        let w = World()
        let now = TestNow()
        var d = w.deps()
        d.now = { now.date }
        let app = AppModel(d)
        return ViewerRig(w: w, app: app, now: now, link: FakeLink(), probe: FakeVideoProbe(), viewer: ViewerModel(app: app, probe: FakeVideoProbe()))
    }

    func testCloseRemovesCopyAndInvalidatesOrigin() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes)
        guard case .done(let origin, _, _, _, _) = state else { return XCTFail("取り終えていない") }
        await rig.viewer.mediaStateChanged(state)
        let copy = try XCTUnwrap(rig.viewer.shareURL())
        rig.viewer.close()
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path), "閉じたら写しを消す")
        XCTAssertFalse(rig.app.media.isCurrent(origin), "閉じた後は、取得元が今のものでない")
        XCTAssertNil(rig.viewer.presented)
        XCTAssertNil(rig.viewer.message)
    }

    func testSweepTransportLostKeepsViewerAndCopy() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes)
        await rig.viewer.mediaStateChanged(state)
        let copy = try XCTUnwrap(rig.viewer.shareURL())
        rig.viewer.sweep(.transportLost(source: "A"))
        XCTAssertNotNil(rig.viewer.presented)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
    }

    func testSweepMachineSameSourceClosesViewerAndCopy() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes)
        await rig.viewer.mediaStateChanged(state)
        let copy = try XCTUnwrap(rig.viewer.shareURL())
        rig.viewer.sweep(.machine(source: "A", reason: .operateExpired))
        XCTAssertNil(rig.viewer.presented)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    }

    func testSweepMachineOtherSourceKeepsViewerAndCopy() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes)
        await rig.viewer.mediaStateChanged(state)
        let copy = try XCTUnwrap(rig.viewer.shareURL())
        rig.viewer.sweep(.machine(source: "B", reason: .operateExpired))
        XCTAssertNotNil(rig.viewer.presented)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
    }

    func testSweepAllClosesViewerAndCopy() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes)
        await rig.viewer.mediaStateChanged(state)
        let copy = try XCTUnwrap(rig.viewer.shareURL())
        rig.viewer.sweep(.all)
        XCTAssertNil(rig.viewer.presented)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    }

    func testSweepAllWithoutViewerDoesNotRemoveShareFolder() throws {
        let rig = makeRigWithoutFetch()
        let keep = rig.w.mediaRoot.appendingPathComponent("share/keep", isDirectory: true)
        try FileManager.default.createDirectory(at: keep, withIntermediateDirectories: true)
        let file = keep.appendingPathComponent("keep.txt")
        try Data("k".utf8).write(to: file)
        rig.viewer.sweep(.all)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "開いていなければ、写しの削除は呼ばない")
    }

    func testSweepMachineKeepsMessageOnly() async throws {
        let rig = try await makeRig()
        let bad = try await fetch(rig, kind: "image", mime: "image/png", name: "bad.png", bytes: Data("x".utf8))
        await rig.viewer.mediaStateChanged(bad)
        rig.viewer.sweep(.machine(source: "A", reason: .operateExpired))
        XCTAssertEqual(rig.viewer.message, "画像を開けませんでした", "文だけのビューアは、② では消さない（決めてある細部）")
        rig.viewer.sweep(.all)
        XCTAssertNil(rig.viewer.message, "③ では閉じる")
    }

    // MARK: 外部リンクの知らせ（ビューアの中の3秒）

    func testLinkBlockedNoticeLastsThreeSecondsAndLeavesToast() async throws {
        let rig = try await makeRig()
        rig.viewer.linkBlocked()
        XCTAssertEqual(rig.viewer.notice, "安全表示のため外部リンクは開きません")
        XCTAssertNil(rig.app.ui.toast, "ビューアの中の知らせは、一時の知らせを使わない")
        await settle()
        rig.w.clock.advance(by: .milliseconds(2900))
        await settle()
        XCTAssertNotNil(rig.viewer.notice, "2.9秒では、まだ出ている")
        rig.w.clock.advance(by: .milliseconds(100))
        await settle()
        XCTAssertNil(rig.viewer.notice, "3秒で消える")
        XCTAssertNil(rig.app.ui.toast)
    }

    func testLinkBlockedAgainRestartsThreeSecondsFromThatCall() async throws {
        let rig = try await makeRig()
        rig.viewer.linkBlocked()
        await settle()
        rig.w.clock.advance(by: .seconds(2))
        await settle()
        rig.viewer.linkBlocked()   // 2秒目に、数え直す
        await settle()
        rig.w.clock.advance(by: .seconds(2))   // 最初から4秒
        await settle()
        XCTAssertNotNil(rig.viewer.notice, "最初の呼び出しから4秒でも、2回目から2秒なので出ている")
        rig.w.clock.advance(by: .seconds(1))   // 2回目から3秒
        await settle()
        XCTAssertNil(rig.viewer.notice)
    }

    func testCloseClearsNoticeAndItsClock() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "html", mime: "text/html", name: "h.html", bytes: htmlBytes, asked: .html)
        await rig.viewer.mediaStateChanged(state)
        rig.viewer.linkBlocked()
        await settle()
        rig.viewer.close()
        XCTAssertNil(rig.viewer.notice)
        let next = try await fetch(rig, kind: "html", mime: "text/html", name: "h2.html", bytes: htmlBytes, asked: .html, locator: .path("/h2"))
        await rig.viewer.mediaStateChanged(next)
        rig.w.clock.advance(by: .seconds(2))   // 前の時計の期限（閉じる前の3秒）を越えた
        await settle()
        XCTAssertNil(rig.viewer.notice, "前の知らせは残らない")
        guard case .html? = rig.viewer.presented else { return XCTFail("次の HTML が出ていない") }
    }

    // MARK: HTML の規則の結果（取得元で照合）

    func testHtmlRulesFailedClosesCurrentAndShowsMessage() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "html", mime: "text/html", name: "h.html", bytes: htmlBytes, asked: .html)
        await rig.viewer.mediaStateChanged(state)
        guard case .done(let origin, _, _, _, _) = state else { return XCTFail("取り終えていない") }
        rig.viewer.htmlRulesFailed(for: origin)
        XCTAssertNil(rig.viewer.presented)
        XCTAssertEqual(rig.viewer.message, "表示できません")
    }

    func testHtmlRulesFailedForOtherOriginIsNoop() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "html", mime: "text/html", name: "h.html", bytes: htmlBytes, asked: .html)
        await rig.viewer.mediaStateChanged(state)
        let other = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes, locator: .path("/a"))
        guard case .done(let otherOrigin, _, _, _, _) = other else { return XCTFail("取り終えていない") }
        rig.viewer.htmlRulesFailed(for: otherOrigin)
        guard case .html? = rig.viewer.presented else { return XCTFail("違う取得元の失敗では、閉じない") }
        XCTAssertNil(rig.viewer.message)
    }

    func testRulesFailureOfClosedViewerDoesNotCloseNextViewer() async throws {
        let rig = try await makeRig()
        let a = try await fetch(rig, kind: "html", mime: "text/html", name: "a.html", bytes: htmlBytes, asked: .html)
        await rig.viewer.mediaStateChanged(a)
        guard case .done(let originA, _, _, _, _) = a else { return XCTFail("取り終えていない") }
        rig.viewer.close()   // A を閉じ、
        let b = try await fetch(rig, kind: "html", mime: "text/html", name: "b.html", bytes: htmlBytes, asked: .html, locator: .path("/b"))
        await rig.viewer.mediaStateChanged(b)
        rig.viewer.htmlRulesFailed(for: originA)   // A の規則の結果が、後で返った
        guard case .html(let item)? = rig.viewer.presented else { return XCTFail("B は閉じない") }
        XCTAssertEqual(item.name, "b.html")
        XCTAssertNil(rig.viewer.message)
    }

    func testShouldLoadHTMLOnlyForCurrentOrigin() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "html", mime: "text/html", name: "h.html", bytes: htmlBytes, asked: .html)
        guard case .done(let origin, _, _, _, _) = state else { return XCTFail("取り終えていない") }
        XCTAssertFalse(rig.viewer.shouldLoadHTML(for: origin), "出していなければ読み込まない")
        await rig.viewer.mediaStateChanged(state)
        XCTAssertTrue(rig.viewer.shouldLoadHTML(for: origin))
        let image = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes, locator: .path("/a"))
        guard case .done(let imageOrigin, _, _, _, _) = image else { return XCTFail("取り終えていない") }
        XCTAssertFalse(rig.viewer.shouldLoadHTML(for: imageOrigin))
    }

    // MARK: 大きさ・上限（持つ物が大きくなりうる所）

    func testCloseWithoutOpenIsSafe() {
        let rig = makeRigWithoutFetch()
        rig.viewer.close()
        XCTAssertFalse(rig.viewer.hasContent)
        XCTAssertNil(rig.viewer.notice)
    }

    func testStaleOpenDoesNotCloseCurrentViewer() async throws {
        let rig = try await makeRig()
        let first = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes)
        await rig.viewer.mediaStateChanged(first)
        let stale = try await fetch(rig, kind: "image", mime: "image/png", name: "old.png", bytes: pngBytes, locator: .path("/old"))
        guard case .done(let staleOrigin, _, _, _, _) = stale else { return XCTFail("取り終えていない") }
        rig.app.media.cancelCurrent()   // 番号が進んだ
        await rig.viewer.open(staleOrigin)
        guard case .image(let item)? = rig.viewer.presented else { return XCTFail("今出している画像は、古い取得元の開く操作で閉じない") }
        XCTAssertEqual(item.name, "a.png")
    }

    func testUnknownKindInStoreShowsNotShowable() async throws {
        let rig = try await makeRig()
        let key = SecureMediaStore.cacheId(source: "A", key: "p\0/other.bin")   // MediaFetcher と同じ置き場の鍵（パスから）
        let handle = try rig.app.mediaStore.openTemp(for: key).handle
        try handle.write(contentsOf: Data("data".utf8))
        try handle.close()
        _ = try rig.app.mediaStore.commit(id: key, name: "other.bin", mime: "application/x-unknown", kind: "other")
        XCTAssertTrue(rig.app.media.open(source: "A", locator: .path("/other.bin"), kind: .other, name: "other.bin", decisionId: nil))
        let state = rig.app.media.state
        guard case .done(_, _, _, _, let kind) = state else { return XCTFail("置き場から .done になっていない") }
        XCTAssertEqual(kind, .other)
        await rig.viewer.mediaStateChanged(state)
        XCTAssertNil(rig.viewer.presented)
        XCTAssertEqual(rig.viewer.message, "表示できません")
    }

    func testOldNoticeClockDoesNotClearNewNotice() async throws {
        let rig = try await makeRig()
        rig.viewer.linkBlocked()   // 最初の知らせ（期限 t0+3）
        await settle()
        rig.w.clock.advance(by: .seconds(1))   // t0+1
        await settle()
        rig.viewer.close()   // 前の時計は取り消されるはず
        rig.viewer.linkBlocked()   // 新しい知らせ（期限 t0+4）
        await settle()
        rig.w.clock.advance(by: .seconds(2))   // t0+3: 前の知らせの期限は過ぎたが、今の知らせはまだ
        await settle()
        XCTAssertNotNil(rig.viewer.notice, "前の時計が、今の知らせを消さない")
        rig.w.clock.advance(by: .seconds(1))   // t0+4
        await settle()
        XCTAssertNil(rig.viewer.notice)
    }

    func testNoticeDeadlineFixedAtCallEvenWhenClockMovesBeforeTaskRuns() async throws {
        let rig = try await makeRig()
        rig.viewer.linkBlocked()   // 張った直後。まだどの Task も走っていない
        rig.w.clock.advance(by: .milliseconds(2900))
        await settle()
        XCTAssertNotNil(rig.viewer.notice, "期限（3秒）は呼んだ時に決まる。2.9秒では、まだ出ている")
        rig.w.clock.advance(by: .milliseconds(100))
        await settle()
        XCTAssertNil(rig.viewer.notice, "3秒で消える（待ちが走り出す前に進めても、期限は変わらない）")
    }

    func testNoticeWokenBeforeRunIsNotClearedByOldClock() async throws {
        let rig = try await makeRig()
        rig.viewer.linkBlocked()
        await settle()
        rig.w.clock.advance(by: .seconds(3))   // 前の時計の期限が来た（まだ走っていない）
        rig.viewer.linkBlocked()               // 同じ瞬間に、数え直す（前の時計を取り消す）
        await settle()
        XCTAssertNotNil(rig.viewer.notice, "走る前に取り消された時計は、今の知らせを消さない")
    }

    func testCachedItemOpensAfterRealDisconnectReadOnly() async throws {
        let rig = try await makeRig()
        let state = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes)
        await rig.viewer.mediaStateChanged(state)
        rig.viewer.close()
        rig.link.finish(LinkClose(kind: .timeout))   // 本当に切れた（取り終えて置き場にあるものは、閲覧のみで残す）
        try await waitFor { rig.app.connections.sources["A"]?.auth != .operable }
        XCTAssertFalse(rig.app.media.open(source: "A", locator: .path("/new"), kind: .image, name: "n.png", decisionId: nil), "取っていないものは、切れた後は取れない")
        XCTAssertTrue(rig.app.media.open(source: "A", locator: .path("/x"), kind: .image, name: "a.png", decisionId: nil), "置き場のものは、閲覧のみで開く")
        await rig.viewer.mediaStateChanged(rig.app.media.state)
        guard case .image? = rig.viewer.presented else { return XCTFail("閲覧のみで画像が出ていない") }
    }

    func testCachedItemNotOpenedAfterLock() async throws {
        let rig = try await makeRig()
        _ = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes)
        rig.link.emit(.message(jmsg("operate_expired")))   // 鍵がかかった（②）
        try await waitFor { rig.app.connections.sources["A"]?.auth != .operable }
        XCTAssertFalse(rig.app.media.open(source: "A", locator: .path("/x"), kind: .image, name: "a.png", decisionId: nil), "鍵の後は、置き場のものも開かない")
        XCTAssertNil(rig.viewer.presented)
    }

    func testTerminalStartedVideoStopsWhenTerminalPCChanges() async throws {
        let probe = FakeVideoProbe(hold: true)
        let rig = try await makeRig(probe: probe)
        _ = try await addOperable(rig.app, rig.w, machineOf("B"))
        let state = try await fetch(rig, kind: "video", mime: "video/mp4", name: "v.mp4", bytes: videoBytes, asked: .video)   // 端末の長押しから（decisionId は nil）
        let viewer = rig.viewer
        let t = Task { await viewer.mediaStateChanged(state) }
        try await until { probe.calls >= 1 }
        rig.app.selectMachine(id: "B")   // 今見ている PC を替えた
        probe.release(playable: true, seconds: 3)
        await t.value
        XCTAssertNil(viewer.presented, "端末から始めた確かめ中の動画は、PC を替えたら出ない")
    }

    func testDecisionStartedVideoContinuesWhenTerminalPCChanges() async throws {
        let probe = FakeVideoProbe(hold: true)
        let rig = try await makeRig(probe: probe)
        _ = try await addOperable(rig.app, rig.w, machineOf("B"))
        let state = try await fetch(rig, kind: "video", mime: "video/mp4", name: "v.mp4", bytes: videoBytes, asked: .video,
                                    locator: .decision(remoteId: "r1", key: "m0"), decisionId: "d1")
        let viewer = rig.viewer
        let t = Task { await viewer.mediaStateChanged(state) }
        try await until { probe.calls >= 1 }
        rig.app.selectMachine(id: "B")
        probe.release(playable: true, seconds: 3)
        await t.value
        guard case .video? = viewer.presented else { return XCTFail("判断待ちから始めた動画は、PC を替えても続き、開く") }
    }

    // MARK: 試験の補助

    /// 失敗の知らせに使う取得元（取り終えた状態から作る）
    @MainActor func failedOrigin(_ rig: ViewerRig) throws -> MediaOrigin {
        guard rig.app.media.open(source: "A", locator: .path("/fail"), kind: .image, name: "f.png", decisionId: nil) else { throw FakeFailure() }
        guard case .fetching(let o, _, _) = rig.app.media.state else { throw FakeFailure() }
        return o
    }
}

/// 取得元を、今の状態から取り出す（取り終えた・取っている途中のどちらでも。待っていない時は nil）
func origin(of state: MediaState) -> MediaOrigin? {
    switch state {
    case .idle: return nil
    case .fetching(let o, _, _), .done(let o, _, _, _, _), .startFailed(let o), .failed(let o, _): return o
    }
}

final class LocalContentPolicyTests: XCTestCase {
    func testStatusOnlyEntryIs200() {
        XCTAssertEqual(LocalContentPolicy.status(for: LocalContentPolicy.entryURL), 200)
        XCTAssertEqual(LocalContentPolicy.status(for: URL(string: "ikesu-local://local/other.html")!), 403)
        XCTAssertEqual(LocalContentPolicy.status(for: URL(string: "ikesu-local://other/index.html")!), 403)
        XCTAssertEqual(LocalContentPolicy.status(for: URL(string: "https://local/index.html")!), 403)
        for other in ["ikesu-local://local/index.html?x=1", "ikesu-local://local/index.html#a", "ikesu-local://local/index.html#",
                      "ikesu-local://local:1234/index.html", "ikesu-local://user@local/index.html", "ikesu-local://user:pw@local/index.html",
                      "ikesu-local://local/", "ikesu-local://local/index.html/"] {
            let url = URL(string: other)!
            XCTAssertEqual(LocalContentPolicy.status(for: url), 403, other)
            XCTAssertFalse(LocalContentPolicy.allowsNavigation(to: url, isInitialLoad: true, isMainFrame: true), other)
            XCTAssertFalse(LocalContentPolicy.allowsResponse(url: url, isMainFrame: true, mimeType: "text/html"), other)
        }
    }

    func testResponseHeadersHaveContentTypeAndCSP() {
        let h = LocalContentPolicy.responseHeaders
        XCTAssertEqual(h.count, 2)
        XCTAssertEqual(h["Content-Type"], "text/html; charset=utf-8")
        let csp = h["Content-Security-Policy"] ?? ""
        XCTAssertEqual(csp, "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; media-src data:; font-src data:; form-action 'none'; base-uri 'none'")
        XCTAssertTrue(csp.contains("form-action 'none'"))
        XCTAssertTrue(csp.contains("base-uri 'none'"))
    }

    func testAllowsNavigationOnlyInitialMainFrameEntry() {
        let e = LocalContentPolicy.entryURL
        XCTAssertTrue(LocalContentPolicy.allowsNavigation(to: e, isInitialLoad: true, isMainFrame: true))
        XCTAssertFalse(LocalContentPolicy.allowsNavigation(to: e, isInitialLoad: false, isMainFrame: true), "リンク・2回目以降は断る")
        XCTAssertFalse(LocalContentPolicy.allowsNavigation(to: e, isInitialLoad: true, isMainFrame: false), "サブフレームは断る")
        XCTAssertFalse(LocalContentPolicy.allowsNavigation(to: URL(string: "https://example.com/")!, isInitialLoad: true, isMainFrame: true))
    }

    /// 目次のリンク（`#…`）は、同じページの中の移動なので使える。読み込みが起きる移動は、断片が付いていても断る
    func testAllowsNavigationInsideThePage() {
        func allows(_ text: String, initial: Bool = false, main: Bool = true) -> Bool {
            LocalContentPolicy.allowsNavigation(to: URL(string: text)!, isInitialLoad: initial, isMainFrame: main)
        }
        XCTAssertTrue(allows("ikesu-local://local/index.html#section-2"))
        XCTAssertTrue(allows("ikesu-local://local/index.html#"))
        XCTAssertTrue(allows("ikesu-local://local/index.html#%E7%AB%A0"))
        XCTAssertFalse(allows("ikesu-local://local/index.html#a", main: false), "サブフレーム")
        XCTAssertFalse(allows("ikesu-local://local/index.html?x=1#a"), "問い合わせが付くと、読み込みになる")
        XCTAssertFalse(allows("ikesu-local://local/other.html#a"))
        XCTAssertFalse(allows("ikesu-local://user@local/index.html#a"))
        XCTAssertFalse(allows("https://example.com/#ikesu-local://local/index.html"))
        XCTAssertFalse(allows("https://example.com/index.html#a"))
    }

    func testAllowsResponseOnlyEntryMainFrameHTML() {
        let e = LocalContentPolicy.entryURL
        XCTAssertTrue(LocalContentPolicy.allowsResponse(url: e, isMainFrame: true, mimeType: "text/html"))
        XCTAssertTrue(LocalContentPolicy.allowsResponse(url: e, isMainFrame: true, mimeType: "Text/HTML"))
        XCTAssertFalse(LocalContentPolicy.allowsResponse(url: URL(string: "ikesu-local://local/x.png")!, isMainFrame: true, mimeType: "text/html"))
        XCTAssertFalse(LocalContentPolicy.allowsResponse(url: e, isMainFrame: false, mimeType: "text/html"))
        XCTAssertFalse(LocalContentPolicy.allowsResponse(url: e, isMainFrame: true, mimeType: "application/octet-stream"))
        XCTAssertFalse(LocalContentPolicy.allowsResponse(url: e, isMainFrame: true, mimeType: nil))
    }

    func testBlockRulesJSONHasTwoRules() throws {
        let data = Data(LocalContentPolicy.blockRulesJSON.utf8)
        let rules = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertEqual(rules.count, 2)
        let block = try XCTUnwrap(rules[0]["action"] as? [String: String])
        XCTAssertEqual(block["type"], "block")
        XCTAssertEqual((rules[0]["trigger"] as? [String: String])?["url-filter"], ".*")
        let ignore = try XCTUnwrap(rules[1]["action"] as? [String: String])
        XCTAssertEqual(ignore["type"], "ignore-previous-rules")
        XCTAssertEqual((rules[1]["trigger"] as? [String: String])?["url-filter"], "^ikesu-local:")
    }
}
