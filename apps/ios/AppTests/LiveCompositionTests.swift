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

    private func links(secrets: MemorySecrets = MemorySecrets()) -> LiveLinks {
        LiveLinks(identity: DeviceIdentity(secrets: secrets))
    }

    /// 接続を作っても、始めない: 待ち受けた口には、作った接続が届かない。
    /// 作った後で、こちらから1本つなぎ、待ちの列に届いた接続がその1本だけであることを見る（時間では待たない: 接続が済めば、待ちの列に入っている）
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

        let link = try links().makeLink(for: machine(relay: "ws://127.0.0.1:\(port)"))
        XCTAssertNotNil(link as AnyObject)

        let mine = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(mine) }
        var target = loopbackAddress(port: port)
        let connected = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(mine, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        XCTAssertEqual(connected, 0, "こちらからの1本はつながる")

        // こちらの1本が待ちの列に入るまで、状態を見て待つ（上限2秒）。入ったら、列を空になるまで数える
        var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&ready, 1, 2_000), 1, "こちらからの1本が待ちの列に入る")
        var waiting = 0
        while true {
            let accepted = accept(listener, nil, nil)
            if accepted < 0 { break }
            close(accepted)
            waiting += 1
        }
        XCTAssertEqual(waiting, 1, "作っただけの接続は、届いていない")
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

    // MARK: 「使えない」を返す仮の実装

    /// NoQRScanner: prepare は unsupported。start は始めず、失敗の知らせを1回返す（動いたふりをしない）
    func testNoQRScannerReportsUnsupportedAndFailsStart() async {
        let scanner = NoQRScanner()
        let readiness = await scanner.prepare()
        XCTAssertEqual(readiness, .unsupported)
        var failures = 0
        var texts: [String] = []
        scanner.start(onText: { texts.append($0) }, onFailure: { failures += 1 })
        XCTAssertEqual(failures, 1)
        XCTAssertEqual(texts, [])
        scanner.stop()
    }

    /// NoSpeech: isAvailable は false。許可は通らない。start は投げず、stop は空の文字、cancel は何もしない
    func testNoSpeechIsUnavailableAndReturnsEmpty() async throws {
        let speech = NoSpeech()
        XCTAssertFalse(speech.isAvailable)
        let granted = await speech.requestAccess()
        XCTAssertFalse(granted)
        XCTAssertNoThrow(try speech.start())
        let text = try await speech.stop()
        XCTAssertEqual(text, "")
        speech.cancel()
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
        XCTAssertTrue(deps.speech is NoSpeech, "音声の実装が入るまでは「使えない」")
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
    }
}
