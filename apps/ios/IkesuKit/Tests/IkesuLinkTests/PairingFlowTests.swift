import XCTest
import IkesuProtocol
import IkesuLink

/// 登録の流れ（設計 8.4・6.7・PROTOCOL 3.2・K/Pairing.kt）の試験。偽の接続（LinkFakes の FakeLinks）だけを使う。
/// 待つ所は、すべて withDeadline（上限つき）か、状態を見て待つ（上限つき）。時計は使わない（登録に期限は無い）。
@MainActor
final class PairingFlowTests: XCTestCase {
    // 試験の材料。鍵・秘密・ハッシュは固定の値（6桁と proof は RelayMath で作る。RelayMath は RelayMathTests で確かめてある）
    private let secret = Data(repeating: 0x09, count: 32)
    private let handshake = Data(repeating: 0x07, count: 32)
    private let operateSPKI = Data(repeating: 0xFB, count: 91)   // base64 に + と / が出る（pair の operate は base64url）
    private let noiseKey = Data(repeating: 0x11, count: 32)
    private let roomB64 = B64.urlEncode(Data(repeating: 0x21, count: 32))
    private let bridgeB64 = B64.urlEncode(Data(repeating: 0x22, count: 32))
    private let codeTag = String(repeating: "e", count: 64)
    private let knownDevice = B64.urlEncode(Data(repeating: 0x01, count: 16))   // 16 バイト（最後の字は Q）
    private let knownTag = String(repeating: "0123456789abcdef", count: 4)
    private let allPerms = ["notify", "answer", "screen", "input"]
    private let deviceName = "iPhone (iPhone18,1)"

    private let dataFailed = "登録できませんでした: PC の返事を読めませんでした"
    private let cutFailed = "登録できませんでした: 接続が切れました"
    private let prepareFailed = "登録できませんでした: 接続を準備できませんでした"

    /// 作った ID の数（newMachineId が呼ばれた回数）
    final class Counter {
        var n = 0
        func next() -> String { n += 1; return "uuid-\(n)" }
    }

    struct Rig {
        let flow: PairingFlow
        let links: FakeLinks
        let ids: Counter
    }

    private func makeCode(name: String = "q", secretText: String? = nil) -> PairingCode {
        PairingCode(relay: "wss://relay.example", room: roomB64, bridge: bridgeB64,
                    pairing: B64.urlEncode(Data(repeating: 0x23, count: 16)),
                    secret: secretText ?? B64.urlEncode(secret), tag: codeTag, name: name, exp: 1_900_000_000)
    }

    private func makeRig(code: PairingCode? = nil) -> Rig {
        let links = FakeLinks()
        let ids = Counter()
        let flow = PairingFlow(code: code ?? makeCode(), deviceName: deviceName, noisePrivateKey: noiseKey,
                               operateSPKI: operateSPKI, links: links, newMachineId: { ids.next() })
        return Rig(flow: flow, links: links, ids: ids)
    }

    private func machine(id: String = "uuid-1", name: String, permissions: [String]? = nil) -> Machine {
        Machine(id: id, name: name, relay: "wss://relay.example", room: roomB64, bridge: bridgeB64,
                device: knownDevice, tag: knownTag, permissions: permissions ?? allPerms)
    }

    /// 状態が条件を満たすまで待つ（上限5秒。満たさない時は、待ちの本体を 50,000 回までで止めて失敗にする）
    private func waitState(_ f: PairingFlow, _ ok: @escaping @Sendable (PairingState) -> Bool) async throws {
        let hit = try await withDeadline { @MainActor () async -> Bool in
            for _ in 0..<50_000 {
                if ok(f.state) { return true }
                await Task.yield()
            }
            return ok(f.state)
        }
        XCTAssertTrue(hit, "状態が条件を満たさなかった")
    }

    /// 起きない事を見るため、ほかの Task に順を譲る（数が変わるのを待つ道具ではない）
    private func settle() async {
        for _ in 0..<1000 { await Task.yield() }
    }

    /// start → ready まで進め、6桁の画面（confirm）になるまで待つ
    private func toConfirm(_ rig: Rig) async throws -> FakeLink {
        rig.flow.start()
        let link = try XCTUnwrap(rig.links.made.first)
        link.emit(.ready(handshakeHash: handshake))
        let sas = RelayMath.sas(secret: secret, hash: handshake)
        try await waitState(rig.flow) { $0 == .confirm(sas: sas) }
        return link
    }

    /// PC から1通（paired・error など）を受けた後、状態が confirm を出なくなるまで待つ
    private func outcome(of msg: JSONValue, code: PairingCode? = nil) async throws -> (flow: PairingFlow, link: FakeLink, ids: Counter) {
        let rig = makeRig(code: code)
        let link = try await toConfirm(rig)
        link.emit(.message(msg))
        try await waitState(rig.flow) { s in
            if case .confirm = s { return false }
            return true
        }
        return (rig.flow, link, rig.ids)
    }

    /// paired の中身。引数に nil を渡すと、その項目は無い（欠け）。.null を渡すと null
    private func paired(device: JSONValue? = .string(B64.urlEncode(Data(repeating: 0x01, count: 16))),
                        tag: JSONValue? = .string(String(repeating: "0123456789abcdef", count: 4)),
                        name: JSONValue? = .string("p"),
                        permissions: JSONValue? = .array([.string("notify"), .string("answer"), .string("screen"), .string("input")])) -> JSONValue {
        var o: [String: JSONValue] = ["type": .string("paired")]
        if let device { o["device"] = device }
        if let tag { o["tag"] = tag }
        if let name { o["name"] = name }
        if let permissions { o["permissions"] = permissions }
        return .object(o)
    }

    /// 断られた paired の結果の食い違い（空なら合っている）。断った時は、状態・ID・送った通・閉じたこと
    private func rejectionProblem(_ msg: JSONValue) async throws -> String {
        let o = try await outcome(of: msg)
        var problems: [String] = []
        if o.flow.state != .failed(dataFailed) { problems.append("状態が「PC の返事を読めませんでした」の失敗でない") }
        if o.ids.n != 0 { problems.append("断った paired で ID を作った") }
        if o.link.accepted.count != 1 { problems.append("pair 以外を送った") }
        if !o.link.calls.contains(.close) { problems.append("接続を閉じていない") }
        return problems.joined(separator: ", ")
    }

    /// 受け入れられた paired の結果の食い違い（空なら合っている）
    private func acceptanceProblem(_ msg: JSONValue, expected: Machine) async throws -> String {
        let o = try await outcome(of: msg)
        var problems: [String] = []
        if o.flow.state != .done(expected) { problems.append("登録の中身が違う") }
        if o.ids.n != 1 { problems.append("ID を作った回数が 1 でない") }
        if !o.link.calls.contains(.close) { problems.append("登録の後に接続を閉じていない") }
        return problems.joined(separator: ", ")
    }

    // MARK: - 始まり・pair の中身（設計 8.1・PROTOCOL 3.2 の 4〜6）

    func testStartCreatesPairingLinkAndSendsNothingBeforeReady() throws {
        let rig = makeRig()
        rig.flow.start()
        XCTAssertEqual(rig.links.attempts, 1)
        let link = try XCTUnwrap(rig.links.made.first)
        XCTAssertEqual(link.calls, [.start], "start の後、ready が来るまで何も送らない")
        XCTAssertEqual(rig.flow.state, .connecting)
    }

    func testStartTwiceMakesOneLink() {
        let rig = makeRig()
        rig.flow.start()
        rig.flow.start()
        XCTAssertEqual(rig.links.attempts, 1)
        XCTAssertEqual(rig.links.made.count, 1)
    }

    func testReadySendsPairWithDesignKeysAndShowsSixDigits() async throws {
        let rig = makeRig()
        let link = try await toConfirm(rig)
        let expected: JSONValue = .object([
            "type": .string("pair"),
            "proof": .string(B64.urlEncode(RelayMath.pairProof(secret: secret, hash: handshake))),
            "name": .string(deviceName),
            "operate": .string(B64.urlEncode(operateSPKI)),
        ])
        XCTAssertEqual(link.accepted, [expected])
        let sas = RelayMath.sas(secret: secret, hash: handshake)
        XCTAssertEqual(rig.flow.state, .confirm(sas: sas))
        XCTAssertEqual(sas.count, 6)
        XCTAssertTrue(sas.allSatisfy { $0.isASCII && $0.isNumber }, "6桁は ASCII の数字だけ")
        XCTAssertEqual(link.calls.filter { $0 == .close }.count, 0, "6桁の画面では閉じない")
    }

    func testSendRefusedFailsAndCloses() async throws {
        let rig = makeRig()
        rig.flow.start()
        let link = try XCTUnwrap(rig.links.made.first)
        link.setAccepts(false)   // pair を送る列に積めない
        link.emit(.ready(handshakeHash: handshake))
        let cut = cutFailed
        try await waitState(rig.flow) { $0 == .failed(cut) }
        XCTAssertTrue(link.accepted.isEmpty)
        XCTAssertTrue(link.calls.contains(.close))
    }

    // MARK: - 接続を作れなかった・秘密を読めなかった

    func testMakeLinkErrorFailsWithoutCreatingAnyLink() {
        for error in [LinkMakeError.badURL, LinkMakeError.keyUnavailable("x")] {
            let rig = makeRig()
            rig.links.failNext = error
            rig.flow.start()
            XCTAssertEqual(rig.flow.state, .failed(prepareFailed), "\(error)")
            XCTAssertTrue(rig.links.made.isEmpty, "偽の接続が1つも作られていない")
            XCTAssertEqual(rig.links.attempts, 1)
        }
    }

    func testUnreadableSecretFailsBeforeMakingLink() {
        let rig = makeRig(code: makeCode(secretText: "!!"))
        rig.flow.start()
        XCTAssertEqual(rig.flow.state, .failed(prepareFailed))
        XCTAssertEqual(rig.links.attempts, 0, "秘密が読めないなら、接続を作る前に失敗する")
    }

    // MARK: - paired の受け入れ（PROTOCOL 3.2 の 7・設計 8.4）

    func testPairedRegistersMachineWithPCValues() async throws {
        let p = try await acceptanceProblem(paired(), expected: machine(name: "p"))
        XCTAssertEqual(p, "")
    }

    func testPairedNameUsesPCNameThenQRName() async throws {
        let cases: [(JSONValue?, String)] = [(.string("p"), "p"), (nil, "q"), (.string(""), "q")]
        for (pcName, want) in cases {
            let p = try await acceptanceProblem(paired(name: pcName), expected: machine(name: want))
            XCTAssertEqual(p, "", "PC の名前 \(String(describing: pcName)) の時")
        }
    }

    func testPairedPermissionsAbsentOrEmptyAreEmptyList() async throws {
        for perms in [nil, JSONValue.array([])] as [JSONValue?] {
            let p = try await acceptanceProblem(paired(permissions: perms), expected: machine(name: "p", permissions: []))
            XCTAssertEqual(p, "")
        }
    }

    func testPairedPermissionsKeepFirstOrderOfTenEntriesAndDropRepeats() async throws {
        // 同じ権限は1つにする（最初に出た順）。10個は、偶然そろわない数
        let order = ["input", "notify", "input", "screen", "answer", "notify", "screen", "answer", "input", "notify"]
        let p = try await acceptanceProblem(paired(permissions: .array(order.map { .string($0) })),
                                            expected: machine(name: "p", permissions: ["input", "notify", "screen", "answer"]))
        XCTAssertEqual(p, "")
    }

    func testPairedWithHundredThousandRepeatsStoresOneOfEachAndReadsBack() async throws {
        // 既知の権限を10万個並べても、保存する一覧は4つ。保存して読み戻せる（一覧全体が読めなくなる事故の試験）
        let known = ["notify", "answer", "screen", "input"]
        let many = (0..<100_000).map { JSONValue.string(known[$0 % 4]) }
        let o = try await outcome(of: paired(permissions: .array(many)))
        guard case .done(let m) = o.flow.state else { return XCTFail("登録できなかった: \(o.flow.state)") }
        XCTAssertEqual(m.permissions, known)
        let list = [m, machine(id: "uuid-2", name: "二台目")]
        XCTAssertEqual(MachineList.decode(MachineList.encode(list)), list, "保存した一覧は、全部読み戻せる")
    }

    // MARK: - PC 名の上限（128 個の Unicode スカラー。判断待ちの行は PC 名を複製するので、長い名前を入れない）

    private func scalars(_ n: Int) -> String { String(repeating: "a", count: n) }

    func testPairedNameOfExactlyLimitIsKept() async throws {
        let o = try await outcome(of: paired(name: .string(scalars(128))))
        XCTAssertEqual(o.flow.state, .done(machine(name: scalars(128))))
    }

    func testPairedNameOneOverLimitIsClippedToLimit() async throws {
        let o = try await outcome(of: paired(name: .string(scalars(129))))
        XCTAssertEqual(o.flow.state, .done(machine(name: scalars(128))), "129 個は先頭 128 個に切る（落ちない・断らない）")
    }

    func testPairedNameCutInsideCombiningSequenceDoesNotCrash() async throws {
        // 127 個の a、e、結合のアクセント、x の順で 130 スカラー。128 個目の e で切れて、結合のアクセントは落ちる（落ちない・正しい文字列）
        let name = scalars(127) + "e\u{0301}x"
        let o = try await outcome(of: paired(name: .string(name)))
        guard case .done(let m) = o.flow.state else { return XCTFail("登録できなかった") }
        XCTAssertEqual(m.name.unicodeScalars.count, 128)
        XCTAssertEqual(m.name, scalars(127) + "e")
    }

    func testVeryLongPairedNameIsClippedNotDuplicated() async throws {
        let o = try await outcome(of: paired(name: .string(scalars(20_000))))
        guard case .done(let m) = o.flow.state else { return XCTFail("登録できなかった") }
        XCTAssertEqual(m.name.unicodeScalars.count, Machine.maxNameScalars)
    }

    func testLongQRNameIsClippedWhenPairedHasNoName() async throws {
        // paired に名前が無いので、QR の名前を使う。その名前も同じ上限に切る
        let o = try await outcome(of: paired(name: nil), code: makeCode(name: scalars(300)))
        XCTAssertEqual(o.flow.state, .done(machine(name: scalars(128))))
    }

    func testLongPairedNameDoesNotDependOnCodeName() async throws {
        let o = try await outcome(of: paired(name: .string(scalars(200))), code: makeCode(name: scalars(300)))
        XCTAssertEqual(o.flow.state, .done(machine(name: scalars(128))))
    }

    func testPairedBeforeReadyIsIgnored() async throws {
        // paired は 6 桁の画面（confirm）の後にだけ受ける。ready の前の paired は、握手が済んでいないので使わない
        let rig = makeRig()
        rig.flow.start()
        let link = try XCTUnwrap(rig.links.made.first)
        link.emit(.message(paired()))
        await settle()
        XCTAssertEqual(rig.flow.state, .connecting)
        XCTAssertEqual(rig.ids.n, 0)
        XCTAssertTrue(link.accepted.isEmpty)
    }

    // device：16 バイトの base64url（正規の形）だけ。15・17 バイトは、上限の両側を試す
    func testDeviceLengthBoundaries() async throws {
        let ok = try await acceptanceProblem(paired(device: .string(B64.urlEncode(Data(repeating: 0x01, count: 16)))),
                                             expected: machine(name: "p"))
        XCTAssertEqual(ok, "")
        for count in [15, 17] {
            let p = try await rejectionProblem(paired(device: .string(B64.urlEncode(Data(repeating: 0x01, count: count)))))
            XCTAssertEqual(p, "", "device が \(count) バイトの時")
        }
    }

    func testDeviceRejectsMalformedText() async throws {
        let std = Data(repeating: 0xFB, count: 16).base64EncodedString()
        XCTAssertTrue(std.contains("+") || std.contains("/"), "試験の材料は、標準の base64 の + か / を含む")
        XCTAssertEqual(knownDevice.last, "Q", "試験の材料の最後の字（余りのビットが 0 でない字に変える）")
        let values: [String] = [
            B64.urlEncode(Data(repeating: 0x01, count: 16)) + "==",        // 詰めの = が付いている
            std,                                                            // 標準の base64（+ / を含む）
            "",                                                             // 空
            "!" + knownDevice.dropFirst(),                                  // 記号
            String(knownDevice.dropLast()) + "R",                           // 余りのビットが 0 でない（同じ 16 バイトに読める）
            knownDevice + "\u{0301}",                                       // 直後に結合文字（見落とさない）
            knownDevice + " ",                                              // 空白
        ]
        for v in values {
            let p = try await rejectionProblem(paired(device: .string(v)))
            XCTAssertEqual(p, "", "device \(v) の時")
        }
    }

    func testDeviceRejectsWrongJSONType() async throws {
        let values: [JSONValue] = [.null, .int(Int64.max), .int(-1), .double(1e300), .bool(true), .array([]), .object([:])]
        for v in values {
            let p = try await rejectionProblem(paired(device: v))
            XCTAssertEqual(p, "")
        }
        let missing = try await rejectionProblem(paired(device: nil))   // 欠け
        XCTAssertEqual(missing, "")
    }

    // tag：小文字の16進 64 桁（バイト数で数える。64 と、その前後を試す）
    func testTagLengthBoundaries() async throws {
        let ok = try await acceptanceProblem(paired(tag: .string(knownTag)), expected: machine(name: "p"))
        XCTAssertEqual(ok, "")
        for count in [63, 65] {
            let p = try await rejectionProblem(paired(tag: .string(String(repeating: "e", count: count))))
            XCTAssertEqual(p, "", "tag が \(count) 文字の時")
        }
    }

    func testTagRejectsWrongCharactersAndTypes() async throws {
        let values: [JSONValue] = [
            .string(String(repeating: "E", count: 64)),                      // 大文字
            .string(String(repeating: "g", count: 64)),                      // 16進でない字
            .string(String(repeating: "e", count: 63) + "\u{0301}"),        // 64 文字に見えるが、バイトは 66
            .string("０" + String(repeating: "e", count: 63)),               // 全角の数字（バイトは多い）
            .string(String(repeating: "e", count: 64) + "\n"),               // 末尾の改行
            .string(""),
            .null, .int(7), .array([]),
        ]
        for v in values {
            let p = try await rejectionProblem(paired(tag: v))
            XCTAssertEqual(p, "")
        }
        let missing = try await rejectionProblem(paired(tag: nil))   // 欠け
        XCTAssertEqual(missing, "")
    }

    func testPermissionsRejectUnknownAndWrongValues() async throws {
        let values: [JSONValue] = [
            .array([.string("notify"), .string("bogus")]),
            .array([.string("Notify")]),
            .array([.string("")]),
            .array([.string("notify ")]),
            .array([.string("notify\u{0301}")]),
            .array([.int(1)]),
            .array([.null]),
            .array([.string("notify"), .null]),
            .string("notify"),   // 配列でない
            .null,
        ]
        for v in values {
            let p = try await rejectionProblem(paired(permissions: v))
            XCTAssertEqual(p, "")
        }
    }

    func testPairedNameWrongTypeIsRejected() async throws {
        for v in [JSONValue.int(5), .null, .array([])] {
            let p = try await rejectionProblem(paired(name: v))
            XCTAssertEqual(p, "")
        }
    }

    // MARK: - error・接続が閉じた（PROTOCOL・設計 6.7 の文言）

    func testErrorFailsWithPCMessageOrCutText() async throws {
        let cases: [(JSONValue?, String)] = [
            (.string("x"), "登録できませんでした: x"),
            (nil, cutFailed),
            (.null, cutFailed),
            (.string(""), cutFailed),
            (.int(5), cutFailed),
        ]
        for (text, want) in cases {
            var msg: [String: JSONValue] = ["type": .string("error")]
            if let text { msg["message"] = text }
            let o = try await outcome(of: .object(msg))
            XCTAssertEqual(o.flow.state, .failed(want))
            XCTAssertEqual(o.ids.n, 0)
            XCTAssertTrue(o.link.calls.contains(.close))
        }
    }

    func testLinkClosedWhileWaitingFailsWithReason() async throws {
        let cases: [(LinkClose, String)] = [
            (LinkClose(kind: .timeout), "PC から返事がありません"),
            (LinkClose(kind: .unauthorized, httpStatus: 401), "この QR は使えません。PC でもう一度出してください"),
            (LinkClose(kind: .unauthorized), "この QR は使えません。PC でもう一度出してください"),
            (LinkClose(kind: .closedByBridge, code: 1000), "PC が登録を終わらせました。QR をもう一度出してください"),
            (LinkClose(kind: .bridgeAway), "接続が切れました"),
            (LinkClose(kind: .revoked), "接続が切れました"),
            (LinkClose(kind: .other), "接続が切れました"),
        ]
        for (close, text) in cases {
            for beforeReady in [true, false] {
                let rig = makeRig()
                rig.flow.start()
                let link = try XCTUnwrap(rig.links.made.first)
                if !beforeReady {
                    link.emit(.ready(handshakeHash: handshake))
                    let sas = RelayMath.sas(secret: secret, hash: handshake)
                    try await waitState(rig.flow) { $0 == .confirm(sas: sas) }
                }
                link.finish(close)
                let want = "登録できませんでした: " + text
                try await waitState(rig.flow) { $0 == .failed(want) }
                XCTAssertEqual(rig.ids.n, 0)
            }
        }
    }

    func testClosedAfterPairedKeepsDone() async throws {
        let o = try await outcome(of: paired())
        XCTAssertEqual(o.flow.state, .done(machine(name: "p")))
        o.link.finish(LinkClose(kind: .other))
        await settle()
        XCTAssertEqual(o.flow.state, .done(machine(name: "p")), "登録の後の終わりは何も変えない")
    }

    func testSecondReadyIsIgnored() async throws {
        let rig = makeRig()
        let link = try await toConfirm(rig)
        let sas = RelayMath.sas(secret: secret, hash: handshake)
        link.emit(.ready(handshakeHash: Data(repeating: 0x55, count: 32)))
        await settle()
        XCTAssertEqual(link.accepted.count, 1, "2回目の ready で pair を送り直さない")
        XCTAssertEqual(rig.flow.state, .confirm(sas: sas), "2回目の ready で 6桁を変えない")
    }

    func testUnknownMessagesAfterConfirmAreIgnored() async throws {
        let rig = makeRig()
        let link = try await toConfirm(rig)
        let sas = RelayMath.sas(secret: secret, hash: handshake)
        link.emit(.message(.object(["type": .string("beat")])))
        link.emit(.message(.string("x")))
        link.emit(.message(.object([:])))
        await settle()
        XCTAssertEqual(rig.flow.state, .confirm(sas: sas))
        XCTAssertEqual(link.accepted.count, 1)
        XCTAssertEqual(rig.ids.n, 0)
    }

    // MARK: - cancel()（設計 8.4・K/Pairing.kt。cancel の後は、古い回の知らせを全部捨てる）

    func testCancelBeforeReadyIgnoresLaterReady() async throws {
        let rig = makeRig()
        rig.flow.start()
        let link = try XCTUnwrap(rig.links.made.first)
        rig.flow.cancel()
        XCTAssertEqual(rig.flow.state, .connecting)
        XCTAssertTrue(link.calls.contains(.close), "やめたら接続を閉じる")
        link.emit(.ready(handshakeHash: handshake))
        await settle()
        XCTAssertEqual(rig.flow.state, .connecting, "やめた後の ready で 6桁を出さない")
        XCTAssertTrue(link.accepted.isEmpty, "やめた後の ready で pair を送らない")
        XCTAssertFalse(link.calls.contains { if case .send = $0 { return true } else { return false } })
    }

    func testCancelAfterConfirmIgnoresLaterPaired() async throws {
        let rig = makeRig()
        let link = try await toConfirm(rig)
        rig.flow.cancel()
        XCTAssertEqual(rig.flow.state, .connecting, "6桁の後の取り消しは、connecting に戻る（6桁を持たない）")
        link.emit(.message(paired()))
        await settle()
        XCTAssertEqual(rig.flow.state, .connecting, "やめた後の paired は、登録に変えない")
        XCTAssertEqual(rig.ids.n, 0, "やめた後の paired で ID を作らない")
        XCTAssertEqual(link.accepted.count, 1, "送ったのは、やめる前の pair だけ")
    }

    func testCancelAfterConfirmIgnoresLaterError() async throws {
        let rig = makeRig()
        let link = try await toConfirm(rig)
        rig.flow.cancel()
        link.emit(.message(.object(["type": .string("error"), "message": .string("x")])))
        await settle()
        XCTAssertEqual(rig.flow.state, .connecting, "やめた後の error で失敗にしない")
        XCTAssertEqual(link.accepted.count, 1)
    }

    func testCancelIgnoresLaterClose() async throws {
        let rig = makeRig()
        let link = try await toConfirm(rig)
        rig.flow.cancel()
        link.finish(LinkClose(kind: .timeout))
        await settle()
        XCTAssertEqual(rig.flow.state, .connecting, "やめた後の終わりで失敗にしない")
        XCTAssertEqual(rig.ids.n, 0)
    }

    func testCancelTwiceIsSameAndStillIgnoresLaterReady() async throws {
        let rig = makeRig()
        rig.flow.start()
        let link = try XCTUnwrap(rig.links.made.first)
        rig.flow.cancel()
        rig.flow.cancel()
        XCTAssertEqual(rig.flow.state, .connecting)
        link.emit(.ready(handshakeHash: handshake))
        await settle()
        XCTAssertEqual(rig.flow.state, .connecting)
        XCTAssertTrue(link.accepted.isEmpty)
    }

    func testCancelAfterDoneChangesNothing() async throws {
        let o = try await outcome(of: paired())
        let before = o.link.calls
        o.flow.cancel()
        XCTAssertEqual(o.flow.state, .done(machine(name: "p")), "登録の後の cancel は何も変えない")
        XCTAssertEqual(o.link.calls, before, "登録の後の cancel は接続に何もしない")
    }

    func testCancelAfterFailedChangesNothing() async throws {
        let o = try await outcome(of: .object(["type": .string("error"), "message": .string("x")]))
        o.flow.cancel()
        XCTAssertEqual(o.flow.state, .failed("登録できませんでした: x"), "失敗の後の cancel は何も変えない")
    }
}
