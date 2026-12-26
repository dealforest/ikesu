import XCTest
import CryptoKit
import IkesuProtocol
@testable import IkesuCore
import IkesuLink

/// MediaFetcher（設計 7.7・7.6 の番号と実体の表・メディアの取得の行）の試験。
/// 偽の接続・偽の署名・偽の時計は LinkFakes.swift・FakeClock.swift を使い、土台（Rig・handshake・makeOperable）は ConnectionManagerTests.swift のものを使う。
/// 置き場は、試験ごとに一時のフォルダを作って、終わりに消す（SecureMediaStoreTests と同じ作り）。
@MainActor
final class MediaFetcherTests: XCTestCase {
    private var root: URL!
    private var rig: Rig!
    private var store: SecureMediaStore!
    private var fetcher: MediaFetcher!
    private var ids: [String] = []

    private let decA = MediaLocator.decision(remoteId: "r1", key: "m0")
    private let decB = MediaLocator.decision(remoteId: "r2", key: "m0")   // 同じ PC・同じ key "m0" の別の判断待ち
    private let pathP = MediaLocator.path("/tmp/x/a.png")

    /// 置き場のフォルダ。試験ごとに1つ作り、終わったら消す（XCTest は試験ごとに新しいインスタンスを作る）
    private func ensureRoot() -> URL {
        if let root { return root }
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("ikesu-t15-\(UUID().uuidString)", isDirectory: true)
        root = made
        addTeardownBlock { try? FileManager.default.removeItem(at: made) }
        return made
    }

    // MARK: 土台

    /// 登録した PC を並べ、`operable` の PC だけ握手して操作できる状態にする（署名は1回で、全部の見出しだけの PC にまとめて送る）
    private func boot(_ all: [String] = ["A"], operable: [String] = ["A"], protect: ((URL) throws -> Void)? = nil) async throws {
        ids = all
        rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines(all.map { rig.mach($0) })
        if let protect {
            store = SecureMediaStore(root: ensureRoot(), now: Date.init, protect: protect)
        } else {
            store = SecureMediaStore(root: ensureRoot())
        }
        fetcher = MediaFetcher(connections: rig.cm, store: store)
        for id in operable { try await handshake(rig, id, link(id)) }
        if !operable.isEmpty {
            _ = await rig.cm.unlock(signer: FakeSigner(), includeSuppressed: true)
            for id in operable { link(id).emit(.message(cmsg("operate_ok"))) }
            for id in operable { try await rig.until { rig.cm.sources[id]?.auth == .operable } }
        }
    }

    private func link(_ id: String) -> FakeLink { rig.links.made[ids.firstIndex(of: id)!] }

    private func entries() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: ensureRoot().path)) ?? [] }

    private func sha(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

    private func sent(_ l: FakeLink) -> [JSONValue] {
        l.calls.compactMap { c in if case .send(let m) = c { return m }; return nil }
    }

    private func requestIDs(_ l: FakeLink, type: String) -> [String] {
        sent(l).compactMap { $0.string("type") == type ? $0.string("request_id") : nil }
    }

    private func fetchIDs(_ l: FakeLink) -> [String] { requestIDs(l, type: "media_fetch") }
    private func cancelIDs(_ l: FakeLink) -> [String] { requestIDs(l, type: "media_cancel") }
    private func lastRID(_ l: FakeLink) -> String { fetchIDs(l).last ?? "" }

    private func originOf(_ s: MediaState) -> MediaOrigin? {
        switch s {
        case .idle: return nil
        case .fetching(let o, _, _), .done(let o, _, _, _, _), .startFailed(let o), .failed(let o, _): return o
        }
    }

    private func failedMessage(_ s: MediaState) -> String? {
        if case .failed(_, let m) = s { return m }
        return nil
    }

    /// 送られてきた media_* を、今の取得の PC・世代で渡す（PC から届いたものとして）
    private func feed(_ msg: JSONValue, from source: String = "A", generation: Int? = nil) {
        let gen = generation ?? originOf(fetcher.state)?.generation ?? -1
        fetcher.handle(message: msg, source: source, generation: gen)
    }

    private func meta(_ rid: String, size: JSONValue?, kind: JSONValue? = .string("image"), name: String = "a.png", mime: String = "image/png") -> JSONValue {
        var o: [String: JSONValue] = ["type": .string("media_meta"), "request_id": .string(rid), "name": .string(name), "mime": .string(mime)]
        if let kind { o["kind"] = kind }
        if let size { o["size"] = size }
        return .object(o)
    }

    private func chunk(_ rid: String, index: JSONValue?, data: JSONValue?) -> JSONValue {
        var o: [String: JSONValue] = ["type": .string("media_chunk"), "request_id": .string(rid)]
        if let index { o["index"] = index }
        if let data { o["data"] = data }
        return .object(o)
    }

    private func chunk(_ rid: String, _ index: Int64, _ bytes: Data) -> JSONValue {
        chunk(rid, index: .int(index), data: .string(bytes.base64EncodedString()))
    }

    private func end(_ rid: String, sha: JSONValue?) -> JSONValue {
        var o: [String: JSONValue] = ["type": .string("media_end"), "request_id": .string(rid)]
        if let sha { o["sha256"] = sha }
        return .object(o)
    }

    private func mediaError(_ rid: String, message: JSONValue?) -> JSONValue {
        var o: [String: JSONValue] = ["type": .string("media_error"), "request_id": .string(rid)]
        if let message { o["message"] = message }
        return .object(o)
    }

    @discardableResult
    private func open(_ loc: MediaLocator? = nil, source: String = "A", kind: MediaKind = .image, name: String = "a.png", decisionId: String? = "A~1") -> Bool {
        fetcher.open(source: source, locator: loc ?? decA, kind: kind, name: name, decisionId: decisionId)
    }

    /// 3片（4・1000・1 バイト）の正しい取得を最後まで流す。戻り値は、流した全部のバイト
    private func streamThreePieces(_ rid: String) -> Data {
        let p1 = Data([1, 2, 3, 4]), p2 = Data(repeating: 9, count: 1000), p3 = Data([0xFF])
        let all = p1 + p2 + p3
        feed(meta(rid, size: .int(Int64(all.count))))
        feed(chunk(rid, 0, p1))
        feed(chunk(rid, 1, p2))
        feed(chunk(rid, 2, p3))
        feed(end(rid, sha: .string(sha(all))))
        return all
    }

    private func assertOrigin(_ o: MediaOrigin, source: String = "A", locator: MediaLocator, kind: MediaKind, name: String, decisionId: String?, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(o.source, source, file: file, line: line)
        XCTAssertEqual(o.locator, locator, file: file, line: line)
        XCTAssertEqual(o.kind, kind, file: file, line: line)
        XCTAssertEqual(o.name, name, file: file, line: line)
        XCTAssertEqual(o.decisionId, decisionId, file: file, line: line)
    }

    // MARK: 取り終えるまで（3片・順・ハッシュ・大きさ）

    /// 3片で成功: 置き場に `<ID>.png` と情報だけが残り、中身は3片を続けたもの。状態の取得元は、取得中のものと同じ
    func testThreePiecesSucceedAndCommitsOneFile() async throws {
        try await boot()
        XCTAssertTrue(open())
        let rid = lastRID(link("A"))
        guard case .fetching(let fo, _, _) = fetcher.state else { return XCTFail("取得中でない: \(fetcher.state)") }
        let all = streamThreePieces(rid)
        guard case .done(let o, let url, let name, let mime, let kind) = fetcher.state else { return XCTFail("done でない: \(fetcher.state)") }
        XCTAssertEqual(o, fo)
        XCTAssertEqual(try Data(contentsOf: url), all)
        XCTAssertEqual(url.pathExtension, "png")
        XCTAssertEqual(name, "a.png")
        XCTAssertEqual(mime, "image/png")
        XCTAssertEqual(kind, .image)
        XCTAssertEqual(Set(entries()), Set([o.cacheId + ".json", o.cacheId + ".png"]))
        XCTAssertEqual(cancelIDs(link("A")), [])
    }

    /// 順が飛ぶ（0 の前に 1 が来る）と失敗し、作りかけが残らない（置き場の中身は0個）
    func testOutOfOrderChunkFailsAndLeavesNothing() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        feed(meta(rid, size: .int(4)))
        XCTAssertEqual(entries().count, 1, "作りかけの .part が1つある")
        feed(chunk(rid, 1, Data([1])))
        XCTAssertEqual(failedMessage(fetcher.state), "受信順序が一致しません")
        XCTAssertEqual(entries(), [])
        XCTAssertEqual(cancelIDs(link("A")), [rid], "PC は送り続けるので、media_cancel を1通送る")
    }

    /// 同じ番号が2回来る（index 0 のあと、また 0）も、順が違うので失敗
    func testRepeatedChunkIndexFails() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        feed(meta(rid, size: .int(8)))
        feed(chunk(rid, 0, Data([1, 2, 3, 4])))
        feed(chunk(rid, 0, Data([5, 6, 7, 8])))
        XCTAssertEqual(failedMessage(fetcher.state), "受信順序が一致しません")
        XCTAssertEqual(entries(), [])
    }

    /// ハッシュ違いで失敗し、作りかけも置き場のものも残らない。状態は取得の失敗（done ではない）
    func testHashMismatchFailsAndLeavesNothing() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        let data = Data([1, 2, 3, 4])
        feed(meta(rid, size: .int(4)))
        feed(chunk(rid, 0, data))
        feed(end(rid, sha: .string(sha(Data([9, 9, 9, 9])))))
        XCTAssertEqual(failedMessage(fetcher.state), "ハッシュが一致しません")
        XCTAssertEqual(entries(), [])
        XCTAssertEqual(cancelIDs(link("A")), [], "PC の送りは終わっている（end の後）ので、media_cancel は送らない")
    }

    /// ハッシュの表し方が違えば、正しい中身でも「違う」として失敗: 大文字の16進・base64・null・数・文字列でない・空
    func testHashNotLowercaseHexIsRejected() async throws {
        try await boot()
        let data = Data([1, 2, 3, 4])
        let hex = sha(data)
        let b64 = Data(SHA256.hash(data: data)).base64EncodedString()
        let variants: [JSONValue?] = [.string(hex.uppercased()), .string(b64), .null, .int(0), .bool(true), .string(""), nil]
        for v in variants {
            open()
            let rid = lastRID(link("A"))
            feed(meta(rid, size: .int(4)))
            feed(chunk(rid, 0, data))
            feed(end(rid, sha: v))
            XCTAssertEqual(failedMessage(fetcher.state), "ハッシュが一致しません", "表し方 \(String(describing: v))")
            XCTAssertEqual(entries(), [], "表し方 \(String(describing: v))")
        }
    }

    /// 合計が size より1バイト少ない media_end は失敗（ちょうどの時だけ保存する）
    func testEndOneByteShortFails() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        let data = Data(repeating: 7, count: 10)
        feed(meta(rid, size: .int(10)))
        feed(chunk(rid, 0, data.prefix(9)))
        feed(end(rid, sha: .string(sha(data.prefix(9)))))
        XCTAssertEqual(failedMessage(fetcher.state), "サイズが一致しません")
        XCTAssertEqual(entries(), [])
    }

    /// 1バイト多い片は、受けた合計が size を超えた時点で失敗（media_cancel を1通送る）
    func testChunkOneByteOverSizeFails() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        feed(meta(rid, size: .int(10)))
        feed(chunk(rid, 0, Data(repeating: 7, count: 9)))
        feed(chunk(rid, 1, Data(repeating: 7, count: 2)))
        XCTAssertEqual(failedMessage(fetcher.state), "サイズが一致しません")
        XCTAssertEqual(entries(), [])
        XCTAssertEqual(cancelIDs(link("A")), [rid])
    }

    /// 空の片も、ちょうど size と合えば通る（片の大きさは決めない）。合計が size でも、ハッシュが同じなら保存
    func testEmptyChunkIsAcceptedAndCountsIndex() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        let data = Data([1, 2])
        feed(meta(rid, size: .int(2)))
        feed(chunk(rid, 0, Data()))
        feed(chunk(rid, 1, data))
        feed(end(rid, sha: .string(sha(data))))
        guard case .done = fetcher.state else { return XCTFail("done でない: \(fetcher.state)") }
    }

    /// 上限: 画像 20 MiB・動画 50 MiB・HTML 15 MiB は、ちょうどは通り、1バイト超えの media_meta は断る（media_cancel を送る）
    func testLimitExactPassesAndOneOverFails() async throws {
        try await boot()
        let cases: [(kind: String, mk: MediaKind, limit: Int64, mime: String)] = [
            ("image", .image, 20 * 1024 * 1024, "image/png"),
            ("video", .video, 50 * 1024 * 1024, "video/mp4"),
            ("html", .html, 15 * 1024 * 1024, "text/html"),
        ]
        for c in cases {
            open(kind: c.mk)
            let rid = lastRID(link("A"))
            feed(meta(rid, size: .int(c.limit), kind: .string(c.kind), mime: c.mime))
            guard case .fetching(_, let received, let total) = fetcher.state else { return XCTFail("\(c.kind): ちょうどは通るはず: \(fetcher.state)") }
            XCTAssertEqual(received, 0)
            XCTAssertEqual(total, c.limit)

            open(kind: c.mk)
            let rid2 = lastRID(link("A"))
            feed(meta(rid2, size: .int(c.limit + 1), kind: .string(c.kind), mime: c.mime))
            XCTAssertEqual(failedMessage(fetcher.state), "サイズが上限を超えています", "\(c.kind)")
            XCTAssertEqual(cancelIDs(link("A")).last, rid2, "\(c.kind): 断ったら media_cancel を送る")
            XCTAssertEqual(entries(), [], "\(c.kind)")
        }
    }

    /// PC の大きさの値の型違い・欠け・null・0 以下・文字列・小数・大きすぎる数は、どれも断る（上限の判定の前に、正しい数かを見る）
    func testMetaSizeWrongTypesAndOutOfRangeAreRejected() async throws {
        try await boot()
        let wrong: [(String, JSONValue?)] = [
            ("欠け", nil), ("null", .null), ("文字列", .string("10")), ("0", .int(0)), ("負", .int(-1)),
            ("Int64 の最小", .int(Int64.min)), ("小数", .double(10.5)), ("1e30", .double(1e30)), ("真偽", .bool(true)),
            ("配列", .array([.int(4)])),
        ]
        for (label, size) in wrong {
            open()
            let rid = lastRID(link("A"))
            feed(meta(rid, size: size))
            XCTAssertEqual(failedMessage(fetcher.state), "サイズが正しくありません", label)
            XCTAssertEqual(entries(), [], label)
        }
        // Int64 の最大は整数として正しいが、上限を超える
        open()
        let rid = lastRID(link("A"))
        feed(meta(rid, size: .int(Int64.max)))
        XCTAssertEqual(failedMessage(fetcher.state), "サイズが上限を超えています")
        // 10.0 のように、小数部が 0 の値は整数として受ける
        open()
        let rid2 = lastRID(link("A"))
        feed(meta(rid2, size: .double(4.0)))
        guard case .fetching(_, _, let total) = fetcher.state else { return XCTFail("10.0 相当は受けるはず") }
        XCTAssertEqual(total, 4)
    }

    /// 種類は届いた media_meta.kind で決める。知らない値・欠け・null は、取得の前に断る（「対応していない種類です」）
    func testUnknownMetaKindFails() async throws {
        try await boot()
        for k: JSONValue? in [.string("zip"), .string("Image"), .string(""), .null, nil, .int(1)] {
            open()
            let rid = lastRID(link("A"))
            feed(meta(rid, size: .int(4), kind: k))
            XCTAssertEqual(failedMessage(fetcher.state), "対応していない種類です", "kind=\(String(describing: k))")
            XCTAssertEqual(entries(), [])
        }
    }

    /// 上限の種類は、押す前の種類（origin.kind = image）ではなく、届いた media_meta.kind で決まる（html は 15 MiB まで）
    func testHtmlLimitAppliesWhenMetaSaysHtmlEvenIfOriginSaysImage() async throws {
        try await boot()
        let pathLocator = MediaLocator.path("/x.png")
        open(pathLocator, kind: .image, name: "x.png")
        let rid = lastRID(link("A"))
        feed(meta(rid, size: .int(15 * 1024 * 1024 + 1), kind: .string("html"), mime: "text/html"))
        XCTAssertEqual(failedMessage(fetcher.state), "サイズが上限を超えています")
        open(pathLocator, kind: .image, name: "x.png")
        let rid2 = lastRID(link("A"))
        feed(meta(rid2, size: .int(4), kind: .string("html"), mime: "text/html"))
        guard case .fetching(let o, _, _) = fetcher.state else { return XCTFail("html は通るはず") }
        XCTAssertEqual(o.kind, .image, "取得元の種類は、押した時の値のまま（行の絵だけに使う）")
    }

    /// 完了のとき、種類は届いた値（html）で、ビューアへ渡る done の kind もそれになる
    func testDoneKindIsTheMetaKind() async throws {
        try await boot()
        open(.path("/x.png"), kind: .image, name: "x.png")
        let rid = lastRID(link("A"))
        let data = Data("<p>x</p>".utf8)
        feed(meta(rid, size: .int(Int64(data.count)), kind: .string("html"), mime: "text/html"))
        feed(chunk(rid, 0, data))
        feed(end(rid, sha: .string(sha(data))))
        guard case .done(_, let url, _, _, let kind) = fetcher.state else { return XCTFail("done でない") }
        XCTAssertEqual(kind, .html)
        XCTAssertEqual(url.pathExtension, "html")
    }

    /// 片の番号の型違い・欠け・null・負・大きすぎる数は、どれも順の違いとして失敗する
    func testChunkIndexWrongTypesFail() async throws {
        try await boot()
        let wrong: [(String, JSONValue?)] = [
            ("文字列", .string("0")), ("null", .null), ("負", .int(-1)), ("大きすぎ", .int(Int64.max)),
            ("欠け", nil), ("1e30", .double(1e30)), ("0.5", .double(0.5)),
        ]
        for (label, index) in wrong {
            open()
            let rid = lastRID(link("A"))
            feed(meta(rid, size: .int(4)))
            feed(chunk(rid, index: index, data: .string(Data([1]).base64EncodedString())))
            XCTAssertEqual(failedMessage(fetcher.state), "受信順序が一致しません", label)
            XCTAssertEqual(entries(), [], label)
        }
    }

    /// 片の中身は標準の base64 だけ。型違い・null・欠け・URL 用の文字（- _）・記号は失敗する
    func testChunkDataMustBeStandardBase64() async throws {
        try await boot()
        let bytes = Data([0xFB, 0xFF])   // 標準の base64 は "+/8="、URL 用は "-_8="
        XCTAssertEqual(bytes.base64EncodedString(), "+/8=")
        let wrong: [(String, JSONValue?)] = [
            ("URL 用", .string("-_8=")), ("null", .null), ("数", .int(5)), ("欠け", nil),
            ("記号", .string("!!!!")), ("空白入り", .string("+/8 =")), ("改行入り", .string("+/8=\n")),
        ]
        for (label, data) in wrong {
            open()
            let rid = lastRID(link("A"))
            feed(meta(rid, size: .int(2)))
            feed(chunk(rid, index: .int(0), data: data))
            XCTAssertEqual(failedMessage(fetcher.state), "受信データが正しくありません", label)
            XCTAssertEqual(entries(), [], label)
        }
        open()
        let rid = lastRID(link("A"))
        feed(meta(rid, size: .int(2)))
        feed(chunk(rid, 0, bytes))
        feed(end(rid, sha: .string(sha(bytes))))
        guard case .done = fetcher.state else { return XCTFail("標準の base64 は通るはず: \(fetcher.state)") }
    }

    /// 片が media_meta の前に来た・media_meta が2回来た、は順の違いとして失敗する
    func testChunkBeforeMetaAndMetaTwiceFail() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        feed(chunk(rid, 0, Data([1])))
        XCTAssertEqual(failedMessage(fetcher.state), "受信順序が一致しません")
        XCTAssertEqual(entries(), [])

        open()
        let rid2 = lastRID(link("A"))
        feed(meta(rid2, size: .int(4)))
        feed(meta(rid2, size: .int(4)))
        XCTAssertEqual(failedMessage(fetcher.state), "受信順序が一致しません")
        XCTAssertEqual(entries(), [])
    }

    /// media_end が、片が1つも来ないうちに来た（media_meta の後）: 合計が違うので失敗。media_meta の前なら「受信データがありません」
    func testEndWithoutMetaFails() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        feed(end(rid, sha: .string(sha(Data()))))
        XCTAssertEqual(failedMessage(fetcher.state), "受信データがありません")
        XCTAssertEqual(entries(), [])
    }

    /// 終わった後の同じ media_end（同じ番号）は、もう何もしない（done は1回だけ）
    /// 状態の知らせは、一気に変わっても1つも抜けず、変わった順に届く。知らせの中で読んだ state は、もう新しい値
    func testStateNoticeArrivesForEveryChangeInOrder() async throws {
        try await boot()
        var seen: [String] = []
        var stale = 0
        fetcher.onState = { [unowned self] state in
            if self.fetcher.state != state { stale += 1 }
            switch state {
            case .idle: seen.append("idle")
            case .fetching(_, let received, let total): seen.append("fetching \(received)/\(total)")
            case .done: seen.append("done")
            case .startFailed: seen.append("startFailed")
            case .failed: seen.append("failed")
            }
        }
        open()
        _ = streamThreePieces(lastRID(link("A")))
        fetcher.cancelCurrent()
        XCTAssertEqual(seen, ["fetching 0/0", "fetching 0/1005", "fetching 4/1005", "fetching 1004/1005", "fetching 1005/1005", "done", "idle"])
        XCTAssertEqual(stale, 0)
    }

    func testSecondEndAfterDoneDoesNothing() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        let all = streamThreePieces(rid)
        guard case .done(_, let url1, _, _, _) = fetcher.state else { return XCTFail("done でない") }
        feed(end(rid, sha: .string(sha(all))))
        guard case .done(_, let url2, _, _, _) = fetcher.state else { return XCTFail("done が消えた") }
        XCTAssertEqual(url1, url2)
        XCTAssertEqual(Set(entries()).count, 2)
    }

    /// media_error は、PC の文をそのまま失敗の文にする。文が無い・空・文字列でないときは既定の文
    func testMediaErrorUsesPCMessageOrDefault() async throws {
        try await boot()
        let cases: [(JSONValue?, String)] = [
            (.string("取れません"), "取れません"), (nil, "取得できませんでした"), (.string(""), "取得できませんでした"),
            (.null, "取得できませんでした"), (.int(3), "取得できませんでした"),
        ]
        for (message, expected) in cases {
            open()
            let rid = lastRID(link("A"))
            feed(meta(rid, size: .int(4)))
            feed(mediaError(rid, message: message))
            XCTAssertEqual(failedMessage(fetcher.state), expected)
            XCTAssertEqual(entries(), [])
            XCTAssertEqual(cancelIDs(link("A")), [], "media_error のあとは media_cancel を送らない")
        }
    }

    /// 置き場の保存（commit）が投げたら、失敗にして作りかけを消す（ここでは、作りかけを先に消して、commit が投げる状態にする）
    func testCommitThrowingBecomesFailedAndLeavesNothing() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        let data = Data([1, 2, 3, 4])
        feed(meta(rid, size: .int(4)))
        feed(chunk(rid, 0, data))
        guard case .fetching(let o, _, _) = fetcher.state else { return XCTFail("取得中でない") }
        try FileManager.default.removeItem(at: store.tempURL(for: o.cacheId))
        feed(end(rid, sha: .string(sha(data))))
        XCTAssertEqual(failedMessage(fetcher.state), "保存に失敗しました")
        XCTAssertEqual(entries(), [])
    }

    // 保護の設定だけが失敗する時: 最初の1片も保存されず、作りかけ（.part）は残らず、取得は失敗になる（フォルダ・ファイルの2通り）
    private struct ProtectFailure: Error {}

    /// 保護の設定を失敗させて、取得を始め、最初の片まで流す。結果（失敗の文・置き場の中身・取り消しの送り）だけを返す
    private func runWithProtectionFailure(_ fail: @escaping (URL) -> Bool) async throws -> (message: String?, entries: [String], cancels: [String], rid: String) {
        try await boot(protect: { url in if fail(url) { throw ProtectFailure() } })
        let opened = open()
        let rid = lastRID(link("A"))
        feed(meta(rid, size: .int(4)))
        let message = failedMessage(fetcher.state)
        // 失敗の後で片が届いても、何も書かない（作りかけのハンドルは無い）
        feed(chunk(rid, 0, Data([1, 2, 3, 4])))
        XCTAssertTrue(opened)
        return (failedMessage(fetcher.state) ?? message, entries(), cancelIDs(link("A")), rid)
    }

    func testFolderProtectionFailureWritesNoFirstPieceAndFailsFetch() async throws {
        let root = ensureRoot()
        let r = try await runWithProtectionFailure { $0 == root }
        XCTAssertEqual(r.message, "一時ファイルを開けませんでした", "取得が失敗になる")
        XCTAssertEqual(r.entries, [], "作りかけ（.part）も、最初の1片の中身も、置き場に残らない")
        XCTAssertEqual(r.cancels, [r.rid], "取り消しを1通送る")
    }

    func testFileProtectionFailureWritesNoFirstPieceAndFailsFetch() async throws {
        let r = try await runWithProtectionFailure { $0.pathExtension == "part" }
        XCTAssertEqual(r.message, "一時ファイルを開けませんでした", "取得が失敗になる")
        XCTAssertEqual(r.entries, [], "作りかけ（.part）も、最初の1片の中身も、置き場に残らない")
        XCTAssertEqual(r.cancels, [r.rid], "取り消しを1通送る")
    }

    /// 作りかけのファイルが作れない（置き場の場所にファイルがあって、フォルダにできない）なら、失敗にする
    func testPartialFileCannotBeCreatedFailsCleanly() async throws {
        try Data().write(to: ensureRoot())   // 置き場のフォルダの代わりに、ファイルを置く
        try await boot()
        open()
        let rid = lastRID(link("A"))
        feed(meta(rid, size: .int(4)))
        XCTAssertEqual(failedMessage(fetcher.state), "一時ファイルを開けませんでした")
        XCTAssertEqual(cancelIDs(link("A")), [rid])
    }

    // MARK: 番号と照合（request_id・PC・世代）

    /// 違う request_id の片は捨てる（状態も置き場も変わらない）。正しい番号の片は、そのまま進む
    func testChunksWithOtherRequestIDAreIgnored() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        feed(meta(rid, size: .int(4)))
        feed(chunk("other", 0, Data([1, 2])))
        feed(meta("other", size: .int(4)))
        feed(end("other", sha: .string(sha(Data([1, 2, 3, 4])))))
        guard case .fetching(_, let received, let total) = fetcher.state else { return XCTFail("取得中のままのはず") }
        XCTAssertEqual(received, 0)
        XCTAssertEqual(total, 4)
        feed(chunk(rid, 0, Data([1, 2, 3, 4])))
        feed(end(rid, sha: .string(sha(Data([1, 2, 3, 4])))))
        guard case .done = fetcher.state else { return XCTFail("正しい番号は done になるはず") }
    }

    /// 違う PC・違う世代から来た media_* は捨てる（取得の状態は変わらない）
    func testMediaFromOtherSourceOrGenerationIsIgnored() async throws {
        try await boot(["A", "B"], operable: ["A", "B"])
        open()
        let rid = lastRID(link("A"))
        let gen = originOf(fetcher.state)!.generation
        fetcher.handle(message: meta(rid, size: .int(4)), source: "B", generation: gen)
        fetcher.handle(message: meta(rid, size: .int(4)), source: "A", generation: gen + 1)
        guard case .fetching(_, _, let total) = fetcher.state else { return XCTFail("取得中のままのはず") }
        XCTAssertEqual(total, 0, "media_meta がまだ届いていない")
        fetcher.handle(message: meta(rid, size: .int(4)), source: "A", generation: gen)
        guard case .fetching(_, _, let total2) = fetcher.state else { return XCTFail("正しい PC・世代なら進む") }
        XCTAssertEqual(total2, 4)
    }

    // MARK: 送るメッセージ・番号・取り消し

    /// 送った media_fetch のキーは、設計 8.1 の表の2つの形と同じ（判断待ち: type・request_id・decision_id・key ／ パス: type・request_id・path）
    func testFetchKeysMatchDesignTable() async throws {
        try await boot()
        open(decA)
        let decisionMessage = sent(link("A")).last!
        XCTAssertEqual(Set(decisionMessage.objectKeys), ["type", "request_id", "decision_id", "key"])
        XCTAssertEqual(decisionMessage.string("decision_id"), "r1")
        XCTAssertEqual(decisionMessage.string("key"), "m0")
        XCTAssertEqual(decisionMessage.string("type"), "media_fetch")
        XCTAssertNotEqual(decisionMessage.string("request_id"), "")

        open(pathP, name: "a.png", decisionId: nil)
        let pathMessage = sent(link("A")).last!
        XCTAssertEqual(Set(pathMessage.objectKeys), ["type", "request_id", "path"])
        XCTAssertEqual(pathMessage.string("path"), "/tmp/x/a.png")
    }

    /// request_id は取り始めるたびに新しい UUID。同じ行を2回押すと、2つ目は新しい番号で、1つ目は media_cancel で取り消す
    func testSameRowTwiceUsesNewRequestIDAndCancelsFirst() async throws {
        try await boot()
        open()
        let rid1 = lastRID(link("A"))
        let origin1 = originOf(fetcher.state)!
        feed(meta(rid1, size: .int(4)))
        feed(chunk(rid1, 0, Data([1, 2])))
        XCTAssertEqual(entries().count, 1)

        XCTAssertTrue(open())
        let rid2 = lastRID(link("A"))
        XCTAssertNotEqual(rid1, rid2)
        XCTAssertEqual(fetchIDs(link("A")), [rid1, rid2])
        XCTAssertEqual(cancelIDs(link("A")), [rid1])
        XCTAssertFalse(fetcher.isCurrent(origin1))
        XCTAssertEqual(entries(), [], "1つ目の作りかけは消えている")

        // 1つ目の番号で遅れて届いた片は、新しい取得に影響しない
        feed(meta(rid1, size: .int(4)))
        feed(chunk(rid1, 0, Data([1, 2])))
        guard case .fetching(let o2, let received, let total) = fetcher.state else { return XCTFail("取得中のままのはず") }
        XCTAssertEqual(received, 0)
        XCTAssertEqual(total, 0)
        XCTAssertNotEqual(o2.openToken, origin1.openToken)

        let all = Data([1, 2, 3, 4])
        feed(meta(rid2, size: .int(4)))
        feed(chunk(rid2, 0, all))
        feed(end(rid2, sha: .string(sha(all))))
        guard case .done(let od, _, _, _, _) = fetcher.state else { return XCTFail("2つ目が done のはず") }
        XCTAssertEqual(od, o2)
        XCTAssertEqual(cancelIDs(link("A")), [rid1], "取り消しは、この1通だけ")
    }

    /// 取っている途中に、別の行（別の取得元）を開くと、前の取得を取り消してから新しいものを始める。前の取得元は無効になる
    func testOpeningAnotherRowCancelsFirstAndInvalidatesIt() async throws {
        try await boot()
        open(decA)
        let rid1 = lastRID(link("A"))
        let origin1 = originOf(fetcher.state)!
        feed(meta(rid1, size: .int(4)))
        XCTAssertTrue(open(pathP, name: "a.png", decisionId: nil))
        let rid2 = lastRID(link("A"))
        XCTAssertEqual(cancelIDs(link("A")), [rid1])
        XCTAssertFalse(fetcher.isCurrent(origin1))
        guard case .fetching(let o2, _, _) = fetcher.state else { return XCTFail("新しい取得が始まっているはず") }
        assertOrigin(o2, locator: pathP, kind: .image, name: "a.png", decisionId: nil)
        XCTAssertTrue(fetcher.isCurrent(o2))
        XCTAssertNotEqual(rid1, rid2)
    }

    /// 取り消す（cancelCurrent）: 取っている途中なら media_cancel を1通送り、作りかけを消し、状態を .idle にする。番号も進む
    func testCancelCurrentSendsOneCancelAndRemovesPartial() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        let o = originOf(fetcher.state)!
        feed(meta(rid, size: .int(4)))
        feed(chunk(rid, 0, Data([1, 2])))
        XCTAssertEqual(entries().count, 1)
        fetcher.cancelCurrent()
        guard case .idle = fetcher.state else { return XCTFail("idle のはず") }
        XCTAssertEqual(cancelIDs(link("A")), [rid])
        XCTAssertEqual(entries(), [])
        XCTAssertFalse(fetcher.isCurrent(o))
        fetcher.cancelCurrent()
        XCTAssertEqual(cancelIDs(link("A")), [rid], "2回目は送らない")
    }

    /// 出す前の取り消しで、終わって表示の前（done）のものは media_cancel を送らない（番号と状態だけ変える）
    func testCancelCurrentWhenDoneSendsNothing() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        _ = streamThreePieces(rid)
        guard case .done(let o, _, _, _, _) = fetcher.state else { return XCTFail("done でない") }
        fetcher.cancelCurrent()
        guard case .idle = fetcher.state else { return XCTFail("idle のはず") }
        XCTAssertEqual(cancelIDs(link("A")), [])
        XCTAssertFalse(fetcher.isCurrent(o))
    }

    /// 送れなかった（connections.send が false）: 取得を始めず .startFailed。open は true（開けなかった = false ではない）。PC は操作できるまま
    func testSendRejectedGivesStartFailedAndOpenStillTrue() async throws {
        try await boot()
        link("A").setAccepts(false)
        XCTAssertTrue(open(decA, kind: .video, name: "v.mp4"))
        guard case .startFailed(let o) = fetcher.state else { return XCTFail("startFailed のはず: \(fetcher.state)") }
        assertOrigin(o, locator: decA, kind: .video, name: "v.mp4", decisionId: "A~1")
        XCTAssertTrue(fetcher.isCurrent(o))
        XCTAssertEqual(rig.cm.sources["A"]?.auth, .operable, "操作できるまま")
        XCTAssertEqual(fetchIDs(link("A")).count, 1, "送ろうとした通は1つ（断られた）")
        XCTAssertTrue(link("A").accepted.allSatisfy { $0.string("type") != "media_fetch" }, "受け付けられた media_fetch は無い")
        link("A").setAccepts(true)
        XCTAssertTrue(open())
        guard case .fetching = fetcher.state else { return XCTFail("次は始まるはず") }
    }

    /// 開けない（閲覧のみ・置き場に無い・操作できない・未知の PC）は false。番号も状態も進行中の取得も変えない
    func testUnopenableRequestsReturnFalseAndTouchNothing() async throws {
        try await boot(["A", "B"], operable: ["A"])
        open()
        let rid = lastRID(link("A"))
        let o = originOf(fetcher.state)!
        feed(meta(rid, size: .int(4)))
        feed(chunk(rid, 0, Data([1, 2])))
        for _ in 0..<3 {
            XCTAssertFalse(open(source: "B"), "B は操作できない（canReadBody が偽）")
            XCTAssertFalse(open(source: "Z"), "知らない PC")
        }
        guard case .fetching(let now, let received, _) = fetcher.state else { return XCTFail("取得中のままのはず") }
        XCTAssertEqual(now, o)
        XCTAssertEqual(received, 2)
        XCTAssertTrue(fetcher.isCurrent(o))
        XCTAssertEqual(cancelIDs(link("A")), [])
        XCTAssertEqual(fetchIDs(link("B")), [])
    }

    /// 閲覧のみ（操作できる間に切れた）の PC で、置き場に無い物は開けない。状態・番号は変わらない
    func testReadOnlyPCCannotFetchNewItem() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        _ = streamThreePieces(rid)
        let done = fetcher.state
        link("A").finish(LinkClose(kind: .timeout))
        try await rig.until { rig.cm.sources["A"]?.auth == .disconnected }
        XCTAssertTrue(rig.cm.canReadBody(source: "A"))
        let fetchCount = fetchIDs(link("A")).count
        XCTAssertFalse(open(decB))
        XCTAssertEqual(fetcher.state, done)
        XCTAssertEqual(fetchIDs(link("A")).count, fetchCount)
    }

    // MARK: 置き場にあるもの（閲覧のみでも開く・鍵では開かない）

    /// 置き場にあれば、接続の状態を見る前に開く。閲覧のみ（切れて本文を残している）でも、media_fetch は出ない。取得元は渡した値のまま
    func testCachedItemOpensWhileOnlyReadableWithoutFetching() async throws {
        try await boot()
        open(decA, name: "a.png")
        let rid = lastRID(link("A"))
        _ = streamThreePieces(rid)
        guard case .done(let o1, let url1, _, _, _) = fetcher.state else { return XCTFail("done でない") }
        link("A").finish(LinkClose(kind: .timeout))
        try await rig.until { rig.cm.sources["A"]?.auth == .disconnected }
        let before = sent(link("A")).count

        XCTAssertTrue(open(decA, kind: .image, name: "a.png", decisionId: "A~1"))
        XCTAssertEqual(sent(link("A")).count, before, "置き場から開く時は、送らない")
        guard case .done(let o2, let url2, _, _, let kind) = fetcher.state else { return XCTFail("done のはず") }
        XCTAssertEqual(url2, url1)
        XCTAssertEqual(kind, .image)
        assertOrigin(o2, locator: decA, kind: .image, name: "a.png", decisionId: "A~1")
        XCTAssertGreaterThan(o2.openToken, o1.openToken)
        XCTAssertTrue(fetcher.isCurrent(o2))
        XCTAssertFalse(fetcher.isCurrent(o1))
    }

    /// 置き場から開くときも、同じ取得元を作る。通信で取った時の取得元と同じ値（同じ行なら、番号以外が同じ）
    func testDoneFromCacheCarriesSameFieldsAsFetchingOrigin() async throws {
        try await boot()
        open(decA, name: "a.png")
        let rid = lastRID(link("A"))
        let data = Data([1, 2, 3, 4])
        feed(meta(rid, size: .int(4)))
        feed(chunk(rid, 0, data))
        guard case .fetching(let fo, _, _) = fetcher.state else { return XCTFail() }
        feed(end(rid, sha: .string(sha(data))))
        guard case .done(let dO, _, _, _, _) = fetcher.state else { return XCTFail() }
        XCTAssertEqual(dO, fo)
        XCTAssertTrue(open(decA, name: "a.png"))
        guard case .done(let cO, _, _, _, _) = fetcher.state else { return XCTFail() }
        XCTAssertEqual(cO.source, fo.source)
        XCTAssertEqual(cO.generation, fo.generation)
        XCTAssertEqual(cO.locator, fo.locator)
        XCTAssertEqual(cO.kind, fo.kind)
        XCTAssertEqual(cO.name, fo.name)
        XCTAssertEqual(cO.decisionId, fo.decisionId)
    }

    /// 鍵がかかった（②）PC の置き場のものは、開けない。前の取得元も無効
    func testLockedPCCannotOpenCachedItem() async throws {
        try await boot()
        open(decA)
        let rid = lastRID(link("A"))
        _ = streamThreePieces(rid)
        guard case .done(let o1, _, _, _, _) = fetcher.state else { return XCTFail() }
        rig.cm.lock(source: "A", reason: .operateRejected)
        XCTAssertFalse(open(decA))
        XCTAssertFalse(fetcher.isCurrent(o1))
    }

    /// 同じ PC の2件の判断待ち（どちらも key "m0"）は、置き場が別々。片方だけ置き場にあり、もう片方は開けない（取りに行く＝操作できる時だけ）
    func testTwoDecisionsWithSameKeyHaveSeparateCache() async throws {
        try await boot()
        open(decA)
        let rid = lastRID(link("A"))
        _ = streamThreePieces(rid)
        XCTAssertNotNil(fetcher.cachedExpiry(source: "A", locator: decA))
        XCTAssertNil(fetcher.cachedExpiry(source: "A", locator: decB), "同じ key でも、判断待ちの id が違えば別の置き場")
        XCTAssertNil(fetcher.cachedExpiry(source: "B", locator: decA), "PC が違えば別の置き場")
        XCTAssertNil(fetcher.cachedExpiry(source: "A", locator: pathP))

        XCTAssertTrue(open(decB), "置き場に無いので、取りに行く")
        guard case .fetching(let o, _, _) = fetcher.state else { return XCTFail("取りに行くはず") }
        XCTAssertEqual(o.locator, decB)
        XCTAssertEqual(fetchIDs(link("A")).count, 2)
    }

    /// 期限は、判断待ちの id を含む鍵で引く（期限の値は、保存した時刻 + 24時間）
    func testCachedExpiryIsAboutTwentyFourHoursAfterStore() async throws {
        try await boot()
        open(decA)
        let rid = lastRID(link("A"))
        _ = streamThreePieces(rid)
        let expiry = try XCTUnwrap(fetcher.cachedExpiry(source: "A", locator: decA))
        let diff = expiry.timeIntervalSinceNow
        XCTAssertLessThanOrEqual(diff, SecureMediaStore.ttl)
        XCTAssertGreaterThan(diff, SecureMediaStore.ttl - 120)
    }

    // MARK: 進行中の取得の扱い（開けない・無効化・PC の切れ・鍵）

    /// 取っている途中の PC の通信が切れた（①）: 作りかけを消し、状態は「接続が切れました」の失敗。media_cancel は送らない。取得元は、取り終えたものを除き、無効にしない
    func testTransportLostFailsFetchAndRemovesPartial() async throws {
        try await boot()
        open(decA)
        let rid = lastRID(link("A"))
        let o = originOf(fetcher.state)!
        feed(meta(rid, size: .int(4)))
        feed(chunk(rid, 0, Data([1, 2])))
        fetcher.transportLost(source: "A")
        XCTAssertEqual(failedMessage(fetcher.state), "接続が切れました")
        XCTAssertEqual(entries(), [])
        XCTAssertEqual(cancelIDs(link("A")), [])
        guard case .failed(let fo, _) = fetcher.state else { return XCTFail() }
        XCTAssertEqual(fo, o)
    }

    /// ① の後の取り終えたもの（done）は、取得元が有効のまま開ける（閲覧のみ）。番号は変わらない
    func testTransportLostKeepsDoneOriginCurrent() async throws {
        try await boot()
        open(decA)
        let rid = lastRID(link("A"))
        _ = streamThreePieces(rid)
        guard case .done(let o, _, _, _, _) = fetcher.state else { return XCTFail() }
        fetcher.transportLost(source: "A")
        guard case .done(let after, _, _, _, _) = fetcher.state else { return XCTFail("done のまま") }
        XCTAssertEqual(after, o)
        XCTAssertTrue(fetcher.isCurrent(o))
    }

    /// ① が別の PC のとき、取っている途中のものは続く（その PC だけを失敗にする）
    func testTransportLostOfOtherPCKeepsFetch() async throws {
        try await boot(["A", "B"], operable: ["A", "B"])
        open(decA, source: "A")
        let rid = lastRID(link("A"))
        fetcher.transportLost(source: "B")
        guard case .fetching = fetcher.state else { return XCTFail("A の取得は続くはず") }
        _ = rid
    }

    /// invalidateOpen（ビューアを閉じた）は取得を取り消さない（media_cancel も出ない）。取り終えたものは、番号が進んだので開けない
    func testInvalidateOpenDoesNotCancelFetch() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        let o = originOf(fetcher.state)!
        feed(meta(rid, size: .int(4)))
        fetcher.invalidateOpen(o)
        guard case .fetching = fetcher.state else { return XCTFail("取得は続くはず") }
        XCTAssertEqual(cancelIDs(link("A")), [])
        XCTAssertFalse(fetcher.isCurrent(o))
        feed(chunk(rid, 0, Data([1, 2, 3, 4])))
        feed(end(rid, sha: .string(sha(Data([1, 2, 3, 4])))))
        guard case .done(let d, _, _, _, _) = fetcher.state else { return XCTFail("取り終えるはず") }
        XCTAssertEqual(d, o)
        XCTAssertFalse(fetcher.isCurrent(d))
    }

    /// 前の物のビューアを閉じても、後から開き始めた物は有効のまま
    func testInvalidateOpenOfAnOlderOriginKeepsTheNewerOne() async throws {
        try await boot()
        open()
        let older = originOf(fetcher.state)!
        open(decB, source: "A")
        let newer = originOf(fetcher.state)!
        XCTAssertNotEqual(older.openToken, newer.openToken)
        fetcher.invalidateOpen(older)
        XCTAssertTrue(fetcher.isCurrent(newer))
        fetcher.invalidateOpen(newer)
        XCTAssertFalse(fetcher.isCurrent(newer))
    }

    /// 取り終えたときに、PC が操作できなくなっていれば（②の後）、作りかけを消し、done にせず idle にする
    func testMediaEndWhenNotOperableGoesIdleAndRemovesFile() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        let data = Data([1, 2, 3, 4])
        feed(meta(rid, size: .int(4)))
        feed(chunk(rid, 0, data))
        rig.cm.lock(source: "A", reason: .operateRejected)
        feed(end(rid, sha: .string(sha(data))))
        guard case .idle = fetcher.state else { return XCTFail("idle のはず: \(fetcher.state)") }
        XCTAssertEqual(entries(), [])
    }

    /// 最後の片の直前に操作できなくなり、そのあと media_end が来ても、done にならず置き場に何も残らない
    func testLastPieceThenLockThenEndLeavesNothing() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        let all = Data([1, 2, 3, 4, 5, 6])
        feed(meta(rid, size: .int(6)))
        feed(chunk(rid, 0, all.prefix(3)))
        rig.cm.lock(source: "A", reason: .operateRejected)
        feed(chunk(rid, 1, all.suffix(3)))
        feed(end(rid, sha: .string(sha(all))))
        guard case .idle = fetcher.state else { return XCTFail("done にならず idle のはず: \(fetcher.state)") }
        XCTAssertEqual(entries(), [])
    }

    // MARK: 詳細と端末の取り消し（cancel(decisionId:)・cancelFromTerminal・cancel(source:)）

    /// 詳細を離れた（cancel(decisionId:)）: その詳細から始めた取得だけ止める。違う判断待ち・端末からのものは続く
    func testCancelDecisionIdOnlyStopsMatchingFetch() async throws {
        try await boot()
        open(decA, decisionId: "A~1")
        let rid = lastRID(link("A"))
        feed(meta(rid, size: .int(4)))
        fetcher.cancel(decisionId: "A~2")
        guard case .fetching = fetcher.state else { return XCTFail("違う判断待ちなので続く") }
        XCTAssertEqual(cancelIDs(link("A")), [])
        fetcher.cancel(decisionId: "A~1")
        guard case .idle = fetcher.state else { return XCTFail("同じ判断待ちなので止まる") }
        XCTAssertEqual(cancelIDs(link("A")), [rid])
        XCTAssertEqual(entries(), [])
    }

    /// 端末の長押しから始めた取得は、詳細を離れても続く（decisionId が nil なので、どの判断待ちとも一致しない）
    func testTerminalFetchSurvivesDetailLeave() async throws {
        try await boot()
        open(decA, decisionId: nil)
        fetcher.cancel(decisionId: "A~1")
        guard case .fetching = fetcher.state else { return XCTFail("続くはず") }
        XCTAssertEqual(cancelIDs(link("A")), [])
    }

    /// 取り終えて表示の前（done）でも、詳細を離れたら番号と状態は変わる。media_cancel は送らない
    func testCancelDecisionIdWhenDoneChangesStateOnly() async throws {
        try await boot()
        open(decA, decisionId: "A~1")
        let rid = lastRID(link("A"))
        _ = streamThreePieces(rid)
        guard case .done(let o, _, _, _, _) = fetcher.state else { return XCTFail() }
        fetcher.cancel(decisionId: "A~1")
        guard case .idle = fetcher.state else { return XCTFail("idle のはず") }
        XCTAssertEqual(cancelIDs(link("A")), [])
        XCTAssertFalse(fetcher.isCurrent(o))
    }

    /// 今見ている PC を替えた（cancelFromTerminal）: 端末から始めた取得だけ止める。判断待ちから始めた取得は続く（番号も進まない）
    func testCancelFromTerminalOnlyStopsTerminalFetch() async throws {
        try await boot()
        open(decA, decisionId: "A~1")
        let rid = lastRID(link("A"))
        let ridDecision = rid
        let o = originOf(fetcher.state)!
        fetcher.cancelFromTerminal()
        guard case .fetching = fetcher.state else { return XCTFail("判断待ちからの取得は続くはず") }
        XCTAssertTrue(fetcher.isCurrent(o))
        XCTAssertEqual(cancelIDs(link("A")), [])
        _ = rid

        open(pathP, decisionId: nil)   // 新しく開くと、前の判断待ちの取得は、ここで取り消される
        let rid2 = lastRID(link("A"))
        fetcher.cancelFromTerminal()
        guard case .idle = fetcher.state else { return XCTFail("端末からの取得は止まるはず") }
        XCTAssertEqual(cancelIDs(link("A")), [ridDecision, rid2], "前の取得は新しく開いた時に1通、端末からの取得は cancelFromTerminal で1通")
    }

    /// 二重に止めても同じ: 止めた後の cancel(source:)・cancel(decisionId:)・cancelFromTerminal・cancelCurrent は、media_cancel を増やさない
    func testRepeatedCancelsSendOneCancel() async throws {
        try await boot()
        open(decA, decisionId: "A~1")
        let rid = lastRID(link("A"))
        feed(meta(rid, size: .int(4)))
        fetcher.cancel(source: "A")
        fetcher.cancel(decisionId: "A~1")
        fetcher.cancelFromTerminal()
        fetcher.cancelCurrent()
        guard case .idle = fetcher.state else { return XCTFail("idle のはず") }
        XCTAssertEqual(cancelIDs(link("A")), [rid])
        XCTAssertEqual(entries(), [])
    }

    /// cancel(source: B) は、A から取っている途中のものを止めない（取得元 A は有効のまま）
    func testCancelOtherSourceDoesNotStopFetch() async throws {
        try await boot(["A", "B"], operable: ["A", "B"])
        open(decA, source: "A")
        let rid = lastRID(link("A"))
        let o = originOf(fetcher.state)!
        fetcher.cancel(source: "B")
        guard case .fetching = fetcher.state else { return XCTFail("A の取得は続くはず") }
        XCTAssertTrue(fetcher.isCurrent(o))
        XCTAssertEqual(cancelIDs(link("A")), [])
        XCTAssertEqual(cancelIDs(link("B")), [])
        feed(meta(rid, size: .int(4)))
        feed(chunk(rid, 0, Data([1, 2, 3, 4])))
        feed(end(rid, sha: .string(sha(Data([1, 2, 3, 4])))))
        guard case .done = fetcher.state else { return XCTFail("A の取得は最後まで続くはず") }
    }

    /// cancel(source: A) は、A の取得元を無効にする（done の後でも）。B の done は、cancel(source: B) では無効にならない
    func testCancelSourceInvalidatesOnlyThatSourcesOrigin() async throws {
        try await boot(["A", "B"], operable: ["A", "B"])
        open(decA, source: "A")
        let rid = lastRID(link("A"))
        _ = streamThreePieces(rid)
        guard case .done(let o, _, _, _, _) = fetcher.state else { return XCTFail() }
        fetcher.cancel(source: "B")
        XCTAssertTrue(fetcher.isCurrent(o), "B の取り消しは、A の取得元を無効にしない")
        guard case .done = fetcher.state else { return XCTFail("done のまま") }
        fetcher.cancel(source: "A")
        guard case .idle = fetcher.state else { return XCTFail("idle のはず") }
        XCTAssertFalse(fetcher.isCurrent(o))
    }

    // MARK: 試験の表（時間のかかる処理 × 出来事）: メディアの取得の行 ア〜サ

    /// 行「メディアの取得」× ア: 同じ PC の状態を下げないメッセージ・古い世代は、取得を止めない（media_* 以外も続く）
    func testMatrix_media_a() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        feed(meta(rid, size: .int(4)))
        link("A").emit(.message(cmsg("beat", ["n": .int(3)])))
        link("A").emit(.message(cmsg("notice", decisionsPayload(["d9"]))))
        rig.cm.setForeground(true)
        guard case .fetching(_, _, let total) = fetcher.state else { return XCTFail("続くはず") }
        XCTAssertEqual(total, 4)
        feed(chunk(rid, 0, Data([1, 2, 3, 4])), from: "A", generation: -5)
        guard case .fetching(_, let r0, _) = fetcher.state else { return XCTFail() }
        XCTAssertEqual(r0, 0, "古い世代の片は捨てる")
        feed(chunk(rid, 0, Data([1, 2, 3, 4])))
        feed(end(rid, sha: .string(sha(Data([1, 2, 3, 4])))))
        guard case .done = fetcher.state else { return XCTFail("done のはず") }
    }

    /// 行「メディアの取得」× イ: 同じ PC の操作の認証（E4・E5）では、取得は起きない（止まらない・番号も進まない）
    func testMatrix_media_i() async throws {
        try await boot(["A", "B"], operable: ["A"])
        open()
        let rid = lastRID(link("A"))
        let o = originOf(fetcher.state)!
        feed(meta(rid, size: .int(4)))
        // B（同じ画面に見出しだけで居る PC）を、認証して操作できるようにする。A の取得は、この間も続く
        try await handshake(rig, "B", link("B"), byte: 2)
        _ = await rig.cm.unlock(signer: FakeSigner(), includeSuppressed: true)
        link("B").emit(.message(cmsg("operate_ok")))
        try await rig.until { rig.cm.sources["B"]?.auth == .operable }
        guard case .fetching(let now, _, _) = fetcher.state else { return XCTFail("続くはず") }
        XCTAssertEqual(now, o)
        XCTAssertTrue(fetcher.isCurrent(o))
        XCTAssertEqual(cancelIDs(link("A")), [])
    }

    /// 行「メディアの取得」× ウ: 画面を開けなかった（E14）は、取得に触らない
    func testMatrix_media_u() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        feed(meta(rid, size: .int(4)))
        link("A").emit(.message(cmsg("screen_opened_failed", ["screen": .int(1)])))
        guard case .fetching = fetcher.state else { return XCTFail("続くはず") }
        feed(chunk(rid, 0, Data([1, 2, 3, 4])))
        feed(end(rid, sha: .string(sha(Data([1, 2, 3, 4])))))
        guard case .done = fetcher.state else { return XCTFail("done のはず") }
    }

    /// 行「メディアの取得」× エ: 通信断（①）で、作りかけを消し「接続が切れました」（取り消しの知らせは送らない）
    func testMatrix_media_e() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        feed(meta(rid, size: .int(4)))
        feed(chunk(rid, 0, Data([1, 2])))
        link("A").finish(LinkClose(kind: .timeout))
        try await rig.until { rig.cm.sources["A"]?.auth == .disconnected }
        fetcher.transportLost(source: "A")
        XCTAssertEqual(failedMessage(fetcher.state), "接続が切れました")
        XCTAssertEqual(entries(), [])
        XCTAssertEqual(cancelIDs(link("A")), [])
    }

    /// 行「メディアの取得」× オ: 1台の鍵（E20 など）→ 止めて作りかけを消す（知らせは出さない）
    func testMatrix_media_o() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        feed(meta(rid, size: .int(4)))
        feed(chunk(rid, 0, Data([1, 2])))
        rig.cm.lock(source: "A", reason: .operateRejected)
        fetcher.cancel(source: "A")
        guard case .idle = fetcher.state else { return XCTFail("知らせは出さず idle のはず: \(fetcher.state)") }
        XCTAssertEqual(entries(), [])
        XCTAssertEqual(cancelIDs(link("A")), [rid], "鍵がかかっても、まだ接続は残っているので1通送る")
    }

    /// 行「メディアの取得」× カ: 別の PC の通信断・鍵は、この PC の取得に影響しない
    func testMatrix_media_ka() async throws {
        try await boot(["A", "B"], operable: ["A", "B"])
        open(decA, source: "A")
        let rid = lastRID(link("A"))
        link("B").finish(LinkClose(kind: .timeout))
        try await rig.until { rig.cm.sources["B"]?.auth == .disconnected }
        fetcher.transportLost(source: "B")
        rig.cm.lock(source: "B", reason: .revoked)
        fetcher.cancel(source: "B")
        guard case .fetching = fetcher.state else { return XCTFail("A の取得は続くはず") }
        feed(meta(rid, size: .int(4)))
        feed(chunk(rid, 0, Data([1, 2, 3, 4])))
        feed(end(rid, sha: .string(sha(Data([1, 2, 3, 4])))))
        guard case .done = fetcher.state else { return XCTFail("A は done のはず") }
    }

    /// 行「メディアの取得」× キ: 裏へ回った（E22）→ 全部の PC について cancel(source:)。止めて作りかけを消す
    func testMatrix_media_ki() async throws {
        try await boot(["A", "B"], operable: ["A"])
        open()
        let rid = lastRID(link("A"))
        let o = originOf(fetcher.state)!
        feed(meta(rid, size: .int(4)))
        feed(chunk(rid, 0, Data([1, 2])))
        let targets = rig.cm.beginShutdown()
        XCTAssertEqual(targets.map(\.source).sorted(), ["A", "B"])
        rig.cm.lockAllStores()
        for t in targets { fetcher.cancel(source: t.source) }
        guard case .idle = fetcher.state else { return XCTFail("idle のはず") }
        XCTAssertEqual(entries(), [])
        XCTAssertFalse(fetcher.isCurrent(o))
        rig.cm.expireShutdown()
    }

    /// 行「メディアの取得」× ク: 鍵を作り直した（E23）→ 作りかけを消して idle（同じ手順）
    func testMatrix_media_ku() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        feed(meta(rid, size: .int(4)))
        feed(chunk(rid, 0, Data([1, 2])))
        rig.cm.resetForKeyChange()
        fetcher.cancel(source: "A")
        guard case .idle = fetcher.state else { return XCTFail("idle のはず") }
        XCTAssertEqual(entries(), [])
    }

    /// 行「メディアの取得」× ケ: 表示できる大きさの変化は、取得に影響しない（続ける）
    func testMatrix_media_ke() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        feed(meta(rid, size: .int(4)))
        // 画面の大きさの変化に当たる出来事（端末の大きさ）は、取得の口へは来ない。ここでは、同じ PC の大きさの知らせを送るだけ
        link("A").emit(.message(cmsg("screen_resize_ack", ["screen": .int(1), "cols": .int(80), "rows": .int(24)])))
        guard case .fetching = fetcher.state else { return XCTFail("続くはず") }
        feed(chunk(rid, 0, Data([1, 2, 3, 4])))
        feed(end(rid, sha: .string(sha(Data([1, 2, 3, 4])))))
        guard case .done = fetcher.state else { return XCTFail("done のはず") }
    }

    /// 行「メディアの取得」× コ（PC を替えた）: 端末から始めた取得だけ止め、判断待ちから始めた取得は続く。判断待ちを替えたときは、その判断待ちの取得だけ止まる
    func testMatrix_media_ko() async throws {
        try await boot()
        // 端末から始めた取得: PC を替えると止まる
        open(pathP, decisionId: nil)
        let ridT = lastRID(link("A"))
        fetcher.cancelFromTerminal()
        guard case .idle = fetcher.state else { return XCTFail("端末からは止まるはず") }
        XCTAssertEqual(cancelIDs(link("A")), [ridT])

        // 判断待ちから始めた取得: PC を替えても続く。詳細を離れると止まる
        open(decA, decisionId: "A~1")
        let ridD = lastRID(link("A"))
        fetcher.cancelFromTerminal()
        guard case .fetching = fetcher.state else { return XCTFail("判断待ちからは続くはず") }
        fetcher.cancel(decisionId: "A~2")
        guard case .fetching = fetcher.state else { return XCTFail("違う判断待ちを離れても続くはず") }
        fetcher.cancel(decisionId: "A~1")
        guard case .idle = fetcher.state else { return XCTFail("その判断待ちを離れたら止まるはず") }
        XCTAssertEqual(cancelIDs(link("A")), [ridT, ridD])
    }

    /// 行「メディアの取得」× サ（前面へ戻った・回線が戻った）: 取得は続く
    func testMatrix_media_sa() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        feed(meta(rid, size: .int(4)))
        rig.cm.setForeground(false)
        rig.cm.setForeground(true)
        rig.cm.connectDisconnected()
        guard case .fetching = fetcher.state else { return XCTFail("続くはず") }
        feed(chunk(rid, 0, Data([1, 2, 3, 4])))
        feed(end(rid, sha: .string(sha(Data([1, 2, 3, 4])))))
        guard case .done = fetcher.state else { return XCTFail("done のはず") }
    }

    // MARK: 開く・見る（isCurrent・startFailed・番号）

    /// 見えない PC・知らない取得元の値を入れても、開く口は1つで、取得の状態が壊れない（開けたら、取り消して新しく始める）
    func testOpenUnknownSourceReturnsFalse() async throws {
        try await boot()
        XCTAssertFalse(open(source: "nope"))
        guard case .idle = fetcher.state else { return XCTFail("idle のまま") }
    }

    /// 鍵がかかった PC は、取得を始めない（操作できない）。操作できる PC は始まる
    func testOpenWithoutOperableStartsNothing() async throws {
        try await boot(["A"], operable: [])
        XCTAssertFalse(open())
        guard case .idle = fetcher.state else { return XCTFail() }
        XCTAssertEqual(fetchIDs(link("A")), [])
    }

    /// 開く操作の番号は、開けた時だけ進む（断った時は進まない）
    func testOpenTokenAdvancesOnlyWhenOpened() async throws {
        try await boot(["A", "B"], operable: ["A"])
        open()
        guard let o1 = originOf(fetcher.state) else { return XCTFail() }
        XCTAssertFalse(open(source: "B"))
        XCTAssertTrue(fetcher.isCurrent(o1), "断ったので、前の取得元は今のまま")
        XCTAssertTrue(open(pathP, decisionId: nil))
        XCTAssertFalse(fetcher.isCurrent(o1))
    }

    /// 取得元の値（MediaOrigin）は、PC の鍵（cacheId）の組み立てを1か所で持つ: 判断待ちの鍵とパスの鍵は別で、同じ文字列の key でも衝突しない
    func testCacheIdSeparatesDecisionAndPath() async throws {
        try await boot()
        open(decA)
        let oDec = originOf(fetcher.state)!
        open(.path("m0"), decisionId: nil)
        let oPath = originOf(fetcher.state)!
        XCTAssertNotEqual(oDec.cacheId, oPath.cacheId)
        XCTAssertEqual(oDec.cacheId.count, 64)
        XCTAssertEqual(oDec.cacheId, SecureMediaStore.cacheId(source: "A", key: "d\0r1\0m0"))
        XCTAssertEqual(oPath.cacheId, SecureMediaStore.cacheId(source: "A", key: "p\0m0"))
    }

    /// 取得中の状態は、取得元の受け渡し（同じ値）を保つ: 取り終えた知らせ・失敗・取得中のどれでも、渡した値と同じ
    func testStatesCarryOriginValues() async throws {
        try await boot()
        open(decA, kind: .video, name: "v.mp4", decisionId: "A~7")
        let rid = lastRID(link("A"))
        guard case .fetching(let o, _, _) = fetcher.state else { return XCTFail() }
        assertOrigin(o, locator: decA, kind: .video, name: "v.mp4", decisionId: "A~7")
        feed(mediaError(rid, message: .string("x")))
        guard case .failed(let f, _) = fetcher.state else { return XCTFail() }
        assertOrigin(f, locator: decA, kind: .video, name: "v.mp4", decisionId: "A~7")
    }

    // MARK: 試験用の確認（停止の手段が、待ちを使わない）

    /// 期限（24時間）を過ぎたファイルは開けない。開こうとすると、置き場から消えて、取りに行く（操作できる時）
    func testExpiredItemIsNotOpenedAndIsFetchedAgain() async throws {
        try await boot()
        open(decA)
        let rid = lastRID(link("A"))
        _ = streamThreePieces(rid)
        let later = SecureMediaStore(root: ensureRoot(), now: { Date().addingTimeInterval(SecureMediaStore.ttl + 60) })
        let laterFetcher = MediaFetcher(connections: rig.cm, store: later)
        XCTAssertNil(laterFetcher.cachedExpiry(source: "A", locator: decA), "期限を過ぎたものは、期限も返さない")
        let before = fetchIDs(link("A")).count
        XCTAssertTrue(laterFetcher.open(source: "A", locator: decA, kind: .image, name: "a.png", decisionId: "A~1"))
        guard case .fetching = laterFetcher.state else { return XCTFail("期限切れは開かず、取りに行くはず: \(laterFetcher.state)") }
        XCTAssertEqual(fetchIDs(link("A")).count, before + 1)
    }

    /// cancelCurrent の後、置き場にあるものは、取りに行かずに開く（番号は新しく進む）
    func testCacheHitAfterCancelCurrentOpensWithoutFetch() async throws {
        try await boot()
        open(decA)
        let rid = lastRID(link("A"))
        _ = streamThreePieces(rid)
        guard case .done(let o1, let url1, _, _, _) = fetcher.state else { return XCTFail() }
        fetcher.cancelCurrent()
        guard case .idle = fetcher.state else { return XCTFail("idle のはず") }
        let before = sent(link("A")).count
        XCTAssertTrue(open(decA, name: "a.png"))
        XCTAssertEqual(sent(link("A")).count, before, "置き場から開くので送らない")
        guard case .done(let o2, let url2, _, _, _) = fetcher.state else { return XCTFail("done のはず") }
        XCTAssertEqual(url2, url1)
        XCTAssertGreaterThan(o2.openToken, o1.openToken)
        XCTAssertTrue(fetcher.isCurrent(o2))
    }

    /// 保存（commit）が投げたら、作りかけ（.part）は残らない。置き場に同じ名前のフォルダがあって、移せない場合
    func testCommitThrowingRemovesPartialFile() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        let data = Data([1, 2, 3, 4])
        feed(meta(rid, size: .int(4)))
        feed(chunk(rid, 0, data))
        guard case .fetching(let o, _, _) = fetcher.state else { return XCTFail("取得中でない") }
        let blocker = ensureRoot().appendingPathComponent(o.cacheId + ".png", isDirectory: true)
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
        try Data([0]).write(to: blocker.appendingPathComponent("x"))
        feed(end(rid, sha: .string(sha(data))))
        XCTAssertEqual(failedMessage(fetcher.state), "保存に失敗しました")
        XCTAssertFalse(entries().contains { $0.hasSuffix(".part") }, "作りかけは残らない: \(entries())")
    }

    /// 切れてつなぎ直し、新しい世代で操作できるようになった後に、古い世代の「取り終えた」知らせが来ても、保存しない（作りかけも消す）
    func testEndFromOldGenerationAfterReconnectIsNotCommitted() async throws {
        try await boot()
        open()
        let rid = lastRID(link("A"))
        let oldOrigin = originOf(fetcher.state)!
        let data = Data([1, 2, 3, 4])
        feed(meta(rid, size: .int(4)))
        feed(chunk(rid, 0, data))
        link("A").finish(LinkClose(kind: .timeout))
        try await rig.clock.untilWaiting(1)
        rig.clock.advance(by: .seconds(3600))
        try await rig.until { rig.links.made.count == 2 }
        let newLink = rig.links.made[1]
        try await handshake(rig, "A", newLink, byte: 3)
        _ = await rig.cm.unlock(signer: FakeSigner(), includeSuppressed: true)
        newLink.emit(.message(cmsg("operate_ok")))
        try await rig.until { rig.cm.sources["A"]?.auth == .operable }
        XCTAssertGreaterThan(rig.cm.sources["A"]!.generation, oldOrigin.generation)

        fetcher.handle(message: end(rid, sha: .string(sha(data))), source: "A", generation: oldOrigin.generation)
        guard case .idle = fetcher.state else { return XCTFail("idle のはず: \(fetcher.state)") }
        XCTAssertEqual(entries(), [])
    }

    /// 上限の確認: 送っていないのに media_* を受けても、状態は動かない（idle のまま、番号も進まない）
    func testMediaWhileIdleDoesNothing() async throws {
        try await boot()
        feed(meta("x", size: .int(4)))
        feed(end("x", sha: .string("")))
        guard case .idle = fetcher.state else { return XCTFail() }
        XCTAssertEqual(entries(), [])
    }

    // MARK: 補助

}

private extension JSONValue {
    var objectKeys: [String] {
        if case .object(let o) = self { return Array(o.keys) }
        return []
    }
}
