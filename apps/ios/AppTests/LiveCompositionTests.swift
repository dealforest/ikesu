import XCTest
import Darwin
import IkesuProtocol
import IkesuLink
@testable import Ikesu
import IkesuFeatures

/// 本物の組み立て（Live）と、接続の作り方（LiveLinks）。接続は始めない（URL と鍵を作るまで）
@MainActor final class LiveCompositionTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = try makeTempFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func b64(_ byte: UInt8, count: Int = 32) -> String {
        B64.urlEncode(Data(repeating: byte, count: count))
    }

    private func machine(relay: String = "wss://relay.example", room: String? = nil, bridge: String? = nil) -> Machine {
        Machine(id: "M1", name: "PC", relay: relay, room: room ?? b64(1), bridge: bridge ?? b64(2),
                device: B64.urlEncode(Data(repeating: 3, count: 16)), tag: String(repeating: "a", count: 64),
                permissions: ["screen"])
    }

    // MARK: 保存先

    /// base の下に、登録の一覧のファイルの場所と、メディアの置き場（フォルダ）を用意する
    func testStorageCreatesMediaFolderUnderBase() throws {
        let storage = try Live.storage(base: folder)
        XCTAssertEqual(storage.machinesFile, folder.appendingPathComponent("machines.json"))
        var isFolder: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: storage.mediaRoot.path, isDirectory: &isFolder))
        XCTAssertTrue(isFolder.boolValue)
    }

    /// base に、ふつうのファイルのパス（その下にフォルダを作れない）を渡すと投げる
    func testStorageThrowsWhenBaseIsAFile() throws {
        let file = folder.appendingPathComponent("ただのファイル")
        try Data([1]).write(to: file)
        XCTAssertThrowsError(try Live.storage(base: file))
    }

    // MARK: 接続の作り方

    private func links(secrets: MemorySecrets = MemorySecrets(), policy: RelayURLPolicy = RelayURLPolicy()) -> LiveLinks {
        LiveLinks(identity: DeviceIdentity(secrets: secrets), policy: policy)
    }

    /// 保存済みの登録の中継が ws・余計な物つきなら、接続を作らない（一覧のファイルの中身は信じない）。QR の登録の接続も同じ。試験用に許した時だけ、この Mac の中の ws を通す
    func testMakeLinkRefusesRelaysOutsideThePolicy() throws {
        let code = { (relay: String) in
            PairingCode(relay: relay, room: self.b64(1), bridge: self.b64(2), pairing: self.b64(3, count: 16), secret: self.b64(4), tag: String(repeating: "a", count: 64), name: "PC", exp: 4_000_000_000)
        }
        for relay in ["ws://127.0.0.1:8791", "ws://relay.example", "https://relay.example", "wss://user@relay.example", "wss://relay.example/?q=1", "wss://relay.example/path"] {
            XCTAssertThrowsError(try links().makeLink(for: machine(relay: relay)), relay) { XCTAssertEqual($0 as? LinkMakeError, .badURL, relay) }
            XCTAssertThrowsError(try links().makePairingLink(code: code(relay), noisePrivateKey: Data(repeating: 9, count: 32)), relay) { XCTAssertEqual($0 as? LinkMakeError, .badURL, relay) }
        }
        let hooked = links(policy: RelayURLPolicy(allowInsecureLoopback: true))
        XCTAssertNoThrow(try hooked.makeLink(for: machine(relay: "ws://127.0.0.1:8791")))
        XCTAssertThrowsError(try hooked.makeLink(for: machine(relay: "ws://relay.example")))
    }

    /// 接続を作っても、始めない: 1本を作っただけにして、後から作った2本を1本ずつ始めて届かせる。その間に、作っただけの接続は届かない
    func testMakeLinkDoesNotConnectToTheRelay() throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listener, 0)
        defer { close(listener) }
        var address = loopbackAddress(port: 0)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(listener, 8), 0)
        var named = sockaddr_in()
        var namedLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &named) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &namedLength) }
        }
        let port = UInt16(bigEndian: named.sin_port)
        XCTAssertNotEqual(port, 0)
        _ = fcntl(listener, F_SETFL, O_NONBLOCK)

        let relay = "ws://127.0.0.1:\(port)"
        let making = links(policy: RelayURLPolicy(allowInsecureLoopback: true))
        let idle = try making.makeLink(for: machine(relay: relay, room: b64(1)))
        defer { idle.close() }
        var requests: [String] = []
        for room in [b64(8), b64(9)] {
            let started = try making.makeLink(for: machine(relay: relay, room: room))
            started.start()
            defer { started.close() }
            // 始めた1本が届くまで、届いた接続の最初の行を集める（状態を見て待つ。上限は1回2秒）。
            // 混んでいると、何も書かずに閉じて、つなぎ直すことがある。それは飛ばす（8回まで）
            for _ in 0..<8 where !requests.contains(where: { $0.contains(room) }) {
                let text = try XCTUnwrap(nextRequest(listener), "始めた1本が届く")
                if !text.isEmpty { requests.append(text) }
            }
        }
        // 混んでいると、始めた1本が2回つなぐことがあるので、本数ではなく、誰が届いたかを見る
        for room in [b64(8), b64(9)] { XCTAssertTrue(requests.contains { $0.contains(room) }, "始めた1本が届いた") }
        XCTAssertTrue(requests.allSatisfy { $0.contains(b64(8)) || $0.contains(b64(9)) }, "始めた2本のほかは、届いていない: \(requests)")
        XCTAssertFalse(requests.contains { $0.contains(b64(1)) }, "作っただけの方は、始まっていない")
    }

    /// 次に届いた接続の、最初に届いた文字（2秒来なければ nil。何も書かずに閉じた接続は空）
    private func nextRequest(_ listener: Int32) -> String? {
        var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        guard poll(&ready, 1, 2_000) == 1 else { return nil }
        let arrived = accept(listener, nil, nil)
        guard arrived >= 0 else { return nil }
        defer { close(arrived) }
        var readable = pollfd(fd: arrived, events: Int16(POLLIN), revents: 0)
        guard poll(&readable, 1, 2_000) == 1 else { return nil }
        var buffer = [UInt8](repeating: 0, count: 4_096)
        let count = recv(arrived, &buffer, buffer.count, 0)
        return String(decoding: buffer.prefix(max(count, 0)), as: UTF8.self)
    }

    private func loopbackAddress(port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }

    /// 正しい Machine で、接続を作れる（投げない）。鍵は偽の Keychain から読む（本物の Keychain に書かない）
    func testMakeLinkWithValidMachineDoesNotThrow() throws {
        let link = try links().makeLink(for: machine())
        XCTAssertNotNil(link as AnyObject)
    }

    /// relay が空 → badURL
    func testMakeLinkWithEmptyRelayThrowsBadURL() {
        XCTAssertThrowsError(try links().makeLink(for: machine(relay: ""))) { error in
            XCTAssertEqual(error as? LinkMakeError, .badURL)
        }
    }

    /// room が base64url でない（+ は断る）→ badKey（URL の形は通る値で試す）
    func testMakeLinkWithNonBase64RoomThrowsBadKey() {
        XCTAssertThrowsError(try links().makeLink(for: machine(room: "++++"))) { error in
            XCTAssertEqual(error as? LinkMakeError, .badKey)
        }
    }

    /// bridge の長さが 32 バイトでない → badKey
    func testMakeLinkWithShortBridgeThrowsBadKey() {
        XCTAssertThrowsError(try links().makeLink(for: machine(bridge: b64(2, count: 31)))) { error in
            XCTAssertEqual(error as? LinkMakeError, .badKey)
        }
    }

    /// Noise の鍵を読めない（読み取りが投げる）→ keyUnavailable
    func testMakeLinkWithUnreadableNoiseKeyThrowsKeyUnavailable() {
        let secrets = MemorySecrets()
        secrets.readError = true
        XCTAssertThrowsError(try links(secrets: secrets).makeLink(for: machine())) { error in
            guard case .keyUnavailable = error as? LinkMakeError else {
                return XCTFail("keyUnavailable のはず: \(error)")
            }
        }
    }

    /// 登録用の接続: relay が空の PairingCode → badURL
    func testMakePairingLinkWithEmptyRelayThrowsBadURL() {
        let code = PairingCode(relay: "", room: b64(1), bridge: b64(2), pairing: "p", secret: b64(4), tag: String(repeating: "a", count: 64), name: "PC", exp: 4_102_444_800)
        XCTAssertThrowsError(try links().makePairingLink(code: code, noisePrivateKey: Data(repeating: 5, count: 32))) { error in
            XCTAssertEqual(error as? LinkMakeError, .badURL)
        }
    }

    /// 登録用の接続: Noise の鍵の長さが違う → keyUnavailable
    func testMakePairingLinkWithBadKeyLengthThrowsKeyUnavailable() {
        let code = PairingCode(relay: "wss://relay.example", room: b64(1), bridge: b64(2), pairing: "p", secret: b64(4), tag: String(repeating: "a", count: 64), name: "PC", exp: 4_102_444_800)
        XCTAssertThrowsError(try links().makePairingLink(code: code, noisePrivateKey: Data([1]))) { error in
            guard case .keyUnavailable = error as? LinkMakeError else {
                return XCTFail("keyUnavailable のはず: \(error)")
            }
        }
    }

    // MARK: 端末の名前

    /// 「<機種の種類> (<機種の識別子>)」。空でなく、「 (」と「)」を含む
    func testDeviceNameHasModelAndMachineIdentifier() {
        let name = Live.deviceName()
        XCTAssertFalse(name.isEmpty)
        XCTAssertTrue(name.contains(" ("))
        XCTAssertTrue(name.hasSuffix(")"))
        XCTAssertFalse(Live.machineIdentifier().isEmpty)
    }

    // MARK: 本物の組み立て

    /// 本物の組み立て（差し込み口なし・IKESU_HOOK_DIR 無し）: 操作用の鍵は Secure Enclave の本物。
    /// 接続先の方針は、ふつうの wss だけ: ws://127.0.0.1 の接続情報は ManualLink.parse が断る
    func testLiveDependenciesUseRealKeyAndRejectLoopbackWebSocket() throws {
        let cover = PrivacyCoverWindow()
        let deps = try Live.dependencies(cover: cover)
        XCTAssertTrue(deps.operateKey is SecureEnclaveOperateKey, "本物の鍵")
        XCTAssertFalse(deps.urlPolicy.accepts("ws://127.0.0.1:8791"))
        XCTAssertFalse(deps.urlPolicy.allowInsecureLoopback)
        XCTAssertTrue(deps.qr is DataScannerAdapter, "QR は読み取りのアダプター")
        // 音声は、本物の部品（OSAnalyzerPlatform）を持つ SpeechAnalyzerAdapter。差し込み口と取り違えない
        let speech = try XCTUnwrap(deps.speech as? SpeechAnalyzerAdapter, "音声は SpeechAnalyzerAdapter を使う")
        XCTAssertTrue(speech.platform is OSAnalyzerPlatform, "部品は本物の OSAnalyzerPlatform")
        let link = """
        {"v":1,"kind":"ikesu-link","relay":"ws://127.0.0.1:8791","room":"\(b64(1))","bridge":"\(b64(2))","device":"\(B64.urlEncode(Data(repeating: 3, count: 16)))","tag":"\(String(repeating: "a", count: 64))","name":"PC"}
        """
        XCTAssertThrowsError(try ManualLink.parse(link, policy: deps.urlPolicy, newId: "id")) { error in
            XCTAssertTrue(error is ParseRejection)
        }
        // 対照: 同じ文が、wss の接続情報なら、この方針で通る（文の形は正しいこと）
        let secure = link.replacingOccurrences(of: "ws://127.0.0.1:8791", with: "wss://relay.example")
        XCTAssertNoThrow(try ManualLink.parse(secure, policy: deps.urlPolicy, newId: "id"))
        XCTAssertEqual(deps.deviceName, Live.deviceName())
        // 保存済みの登録からの接続も、同じ方針で断る（鍵を読む前に断る）
        XCTAssertThrowsError(try deps.links.makeLink(for: machine(relay: "ws://127.0.0.1:8791"))) { error in
            XCTAssertEqual(error as? LinkMakeError, .badURL)
        }
    }

    /// 最後の組み立て: 読み取りは「使えない」実装ではなく、本物の読み取り（DataScannerAdapter）
    func testLiveQRIsTheScannerAdapter() {
        XCTAssertTrue(Live.qr() is DataScannerAdapter, "QR の読み取りは本物")
    }

    /// 最後の組み立て: 音声は「使えない」実装ではなく、本物の音声認識（SpeechAnalyzerAdapter の上の OSAnalyzerPlatform）
    func testLiveSpeechIsTheSpeechAdapter() {
        let speech = Live.speech() as? SpeechAnalyzerAdapter
        XCTAssertNotNil(speech, "音声の入力は本物")
        XCTAssertTrue(speech?.platform is OSAnalyzerPlatform, "部品は本物")
    }
}
