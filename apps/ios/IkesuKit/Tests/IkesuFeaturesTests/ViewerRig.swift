import Foundation
import CryptoKit
import os
import IkesuProtocol
import IkesuCore
import IkesuLink
import IkesuFeatures

// ビューアの試験の材料。偽の動画の確かめ・偽の時計つきの今・取得の流し込み。アプリの側の試験（AppTests）も使うので、公開の口だけを使う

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

/// connected が false（既定）なら、取得の状態をビューアが直接受けるつなぎ目を外す。試験は mediaStateChanged を自分で呼び、その終わりを待つ
/// （つないだままだと、同じ知らせを先に本物の道が受けて、試験の呼び出しは何もせずに戻る = 「出ない」を見る試験が、待たずに通ってしまう）
@MainActor func makeRig(probe: FakeVideoProbe = FakeVideoProbe(), connected: Bool = false) async throws -> ViewerRig {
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
    if !connected { app.media.onState = nil }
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
