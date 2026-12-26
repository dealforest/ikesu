import Foundation
import XCTest
import IkesuProtocol

// QR・接続情報の読み取りと、中継の URL の決まり（RelayURLPolicy）の試験。
// 断る入力は、見たい条件だけを外したものにし、理由の文（設計 6.7「QR・接続情報を断った理由」の表）まで比べる。
final class PairingCodeTests: XCTestCase {
    // 表の文（QR）
    private let qrNotOurs = "この QR は ikesu のペアリング用ではありません"
    private let relayShape = "中継の URL は wss:// で始まる必要があります"
    private let relayPolicy = "この中継の URL は使えません"
    private let qrLength = "QR の中身の長さが合いません"
    private let qrTag = "QR のタグが不正です"
    private let qrExpired = "この QR は期限が切れています。PC でもう一度出してください"
    // 表の文（接続情報）
    private let linkNotOurs = "ikesu の接続情報ではありません"
    private let linkLength = "接続情報の中身の長さが合いません"
    private let linkTag = "接続情報のタグが不正です"

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let nowSeconds: Int64 = 1_800_000_000
    private let loopback = RelayURLPolicy(allowInsecureLoopback: true)
    private let strict = RelayURLPolicy()

    private func b64(_ count: Int, fill: UInt8 = 1) -> String {
        B64.urlEncode(Data(repeating: fill, count: count))
    }

    private func qrBase() -> [String: Any] {
        ["v": 1, "relay": "wss://relay.example.com", "room": b64(32, fill: 1), "bridge": b64(32, fill: 2),
         "pairing": b64(16, fill: 3), "secret": b64(32, fill: 4), "tag": String(repeating: "a", count: 64),
         "name": "Mac mini", "exp": nowSeconds + 3600]
    }

    private func text(_ dict: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]), as: UTF8.self)
    }

    private func qr(_ change: (inout [String: Any]) -> Void = { _ in }) -> String {
        var d = qrBase()
        change(&d)
        return text(d)
    }

    private func rejection(_ body: () throws -> Any) -> String? {
        do {
            _ = try body()
            return nil
        } catch let e as ParseRejection {
            return e.message
        } catch {
            return "other: \(error)"
        }
    }

    private func parseQR(_ s: String, _ policy: RelayURLPolicy? = nil) -> String? {
        rejection { try PairingCode.parse(s, now: now, policy: policy ?? strict) }
    }

    // MARK: 正しい QR

    func testValidQRIsRead() throws {
        let code = try PairingCode.parse(qr(), now: now, policy: strict)
        XCTAssertEqual(code.relay, "wss://relay.example.com")
        XCTAssertEqual(code.room, b64(32, fill: 1))
        XCTAssertEqual(code.bridge, b64(32, fill: 2))
        XCTAssertEqual(code.pairing, b64(16, fill: 3))
        XCTAssertEqual(code.secret, b64(32, fill: 4))
        XCTAssertEqual(code.tag, String(repeating: "a", count: 64))
        XCTAssertEqual(code.name, "Mac mini")
        XCTAssertEqual(code.exp, nowSeconds + 3600)
    }

    func testEmptyNameIsKept() throws {
        let code = try PairingCode.parse(qr { $0["name"] = "" }, now: now, policy: strict)
        XCTAssertEqual(code.name, "")
    }

    func testRelayWithPortAndTrailingSlashIsAccepted() throws {
        XCTAssertEqual(try PairingCode.parse(qr { $0["relay"] = "wss://relay.example.com:8443/" }, now: now, policy: strict).relay,
                       "wss://relay.example.com:8443/")
    }

    func testExpiryOneSecondAfterNowIsAccepted() throws {
        XCTAssertEqual(try PairingCode.parse(qr { $0["exp"] = nowSeconds + 1 }, now: now, policy: strict).exp, nowSeconds + 1)
    }

    // MARK: 行1: 形・項目

    func testNotJSONIsRejectedAsNotOurs() {
        XCTAssertEqual(parseQR("not json"), qrNotOurs)
    }

    func testWrongVersionIsRejectedAsNotOurs() {
        XCTAssertEqual(parseQR(qr { $0["v"] = 2 }), qrNotOurs)
        XCTAssertEqual(parseQR(qr { $0["v"] = "1" }), qrNotOurs)
    }

    func testEveryRequiredFieldMissingIsRejectedAsNotOurs() {
        for key in ["relay", "room", "bridge", "pairing", "secret", "tag", "name", "exp"] {
            XCTAssertEqual(parseQR(qr { $0.removeValue(forKey: key) }), qrNotOurs, "missing \(key)")
        }
    }

    func testFieldOfWrongTypeIsRejectedAsNotOurs() {
        XCTAssertEqual(parseQR(qr { $0["name"] = 5 }), qrNotOurs)
        XCTAssertEqual(parseQR(qr { $0["exp"] = "soon" }), qrNotOurs)
    }

    // MARK: 行2・3: 中継の URL

    func testRelayWithoutWSSIsRejectedWithShapeText() {
        XCTAssertEqual(parseQR(qr { $0["relay"] = "ws://relay.example.com" }), relayShape)
        XCTAssertEqual(parseQR(qr { $0["relay"] = "https://relay.example.com" }), relayShape)
    }

    func testRelayWithUserinfoOrQueryOrNoHostIsRejectedWithShapeText() {
        XCTAssertEqual(parseQR(qr { $0["relay"] = "wss://user@relay.example.com" }), relayShape)
        XCTAssertEqual(parseQR(qr { $0["relay"] = "wss://relay.example.com?x=1" }), relayShape)
        XCTAssertEqual(parseQR(qr { $0["relay"] = "wss://relay.example.com?" }), relayShape)
        XCTAssertEqual(parseQR(qr { $0["relay"] = "wss://" }), relayShape)
    }

    func testRelayWithPathOrFragmentIsRejectedWithPolicyText() {
        XCTAssertEqual(parseQR(qr { $0["relay"] = "wss://relay.example.com/x" }), relayPolicy)
        XCTAssertEqual(parseQR(qr { $0["relay"] = "wss://relay.example.com#f" }), relayPolicy)
    }

    func testInsecureLoopbackIsRejectedUnlessAllowed() {
        XCTAssertEqual(parseQR(qr { $0["relay"] = "ws://127.0.0.1:8791" }), relayShape)
        XCTAssertNil(parseQR(qr { $0["relay"] = "ws://127.0.0.1:8791" }, loopback))
        XCTAssertNil(parseQR(qr { $0["relay"] = "ws://localhost:8791" }, loopback))
        XCTAssertNil(parseQR(qr { $0["relay"] = "ws://[::1]:8791" }, loopback))
    }

    func testInsecureNonLoopbackIsRejectedEvenWhenAllowed() {
        XCTAssertEqual(parseQR(qr { $0["relay"] = "ws://192.168.0.2:8791" }, loopback), relayShape)
        XCTAssertEqual(parseQR(qr { $0["relay"] = "ws://example.com" }, loopback), relayShape)
    }

    func testLoopbackWithPathIsRejectedWithPolicyText() {
        XCTAssertEqual(parseQR(qr { $0["relay"] = "ws://127.0.0.1:8791/x" }, loopback), relayPolicy)
    }

    func testRelayShapeIsCheckedBeforeExpiry() {
        // 上の行から順に調べる。期限切れでも、中継の形が先に当たれば、その文を出す。
        XCTAssertEqual(parseQR(qr { $0["relay"] = "ws://relay.example.com"; $0["exp"] = nowSeconds - 1 }), relayShape)
    }

    // MARK: 行4・5: 長さと tag

    func testRoomOf31BytesIsRejectedWithLengthText() {
        XCTAssertEqual(parseQR(qr { $0["room"] = b64(31) }), qrLength)
    }

    func testBridgeSecretAndPairingLengthsAreChecked() {
        XCTAssertEqual(parseQR(qr { $0["bridge"] = b64(33) }), qrLength)
        XCTAssertEqual(parseQR(qr { $0["pairing"] = b64(15) }), qrLength)
        XCTAssertEqual(parseQR(qr { $0["pairing"] = b64(17) }), qrLength)
        XCTAssertEqual(parseQR(qr { $0["secret"] = b64(31) }), qrLength)
    }

    func testPaddedBase64URLIsRejectedWithLengthText() {
        XCTAssertEqual(parseQR(qr { $0["room"] = b64(32) + "=" }), qrLength)
    }

    func testNonZeroPaddingBitsAreRejectedWithLengthText() {
        // 32 バイトの全部 0 は "A" が43個。最後の字の余りのビットを 1 にすると、正規の形ではない。
        let zeros = B64.urlEncode(Data(repeating: 0, count: 32))
        XCTAssertEqual(zeros, String(repeating: "A", count: 43))
        XCTAssertEqual(parseQR(qr { $0["room"] = String(repeating: "A", count: 42) + "B" }), qrLength)
    }

    func testUppercaseOrShortOrLongTagIsRejectedWithTagText() {
        XCTAssertEqual(parseQR(qr { $0["tag"] = String(repeating: "A", count: 64) }), qrTag)
        XCTAssertEqual(parseQR(qr { $0["tag"] = String(repeating: "a", count: 63) }), qrTag)
        XCTAssertEqual(parseQR(qr { $0["tag"] = String(repeating: "a", count: 65) }), qrTag)
        XCTAssertEqual(parseQR(qr { $0["tag"] = String(repeating: "g", count: 64) }), qrTag)
    }

    // MARK: 行6: 期限

    func testExpiredOrNowIsRejectedWithExpiryText() {
        XCTAssertEqual(parseQR(qr { $0["exp"] = nowSeconds }), qrExpired)
        XCTAssertEqual(parseQR(qr { $0["exp"] = nowSeconds - 1 }), qrExpired)
    }

    // MARK: 結合文字（記号の直後の U+0301）

    func testCombiningMarkAfterSymbolsInRelayURLStillCountsAsThatSymbol() {
        // 記号の直後に結合文字があっても、その記号として数える（見落として通すと、行2・3 の文が出ない）。
        XCTAssertEqual(parseQR(qr { $0["relay"] = "wss://relay.example.com?\u{301}" }), relayShape)
        XCTAssertEqual(parseQR(qr { $0["relay"] = "wss://user\u{301}@relay.example.com" }), relayShape)
        XCTAssertEqual(parseQR(qr { $0["relay"] = "wss://relay.example.com#\u{301}" }), relayPolicy)
        XCTAssertEqual(parseQR(qr { $0["relay"] = "wss://relay.example.com/\u{301}" }), relayPolicy)
        XCTAssertEqual(parseQR(qr { $0["relay"] = "wss:\u{301}//relay.example.com" }), relayShape)
        XCTAssertEqual(parseQR(qr { $0["relay"] = "ws\u{301}://127.0.0.1:8791" }, loopback), relayShape)
    }

    func testCombiningMarkAfterBase64OrTagIsRejected() {
        XCTAssertEqual(parseQR(qr { $0["room"] = b64(32) + "\u{301}" }), qrLength)
        XCTAssertEqual(parseQR(qr { $0["pairing"] = b64(16) + "+\u{301}" }), qrLength)
        XCTAssertEqual(parseQR(qr { $0["room"] = b64(32) + "=\u{301}" }), qrLength)
        XCTAssertEqual(parseQR(qr { $0["tag"] = String(repeating: "a", count: 64) + "\u{301}" }), qrTag)
    }

    func testCombiningMarkInNameIsKeptAsIs() throws {
        let code = try PairingCode.parse(qr { $0["name"] = "Mac\u{301}" }, now: now, policy: strict)
        XCTAssertEqual(code.name, "Mac\u{301}")
    }

    func testCombiningMarkAfterKindOrLinkValuesIsRejected() {
        XCTAssertEqual(parseLink(link { $0["kind"] = "ikesu-link\u{301}" }), linkNotOurs)
        XCTAssertEqual(parseLink(link { $0["room"] = b64(32) + "\u{301}" }), linkLength)
        XCTAssertEqual(parseLink(link { $0["tag"] = String(repeating: "b", count: 64) + "\u{301}" }), linkTag)
        XCTAssertEqual(parseLink(link { $0["relay"] = "wss://relay.example.com?\u{301}" }), relayShape)
    }

    // MARK: 接続情報

    private func linkBase() -> [String: Any] {
        ["v": 1, "kind": "ikesu-link", "name": "MacBook", "relay": "wss://relay.example.com",
         "room": b64(32, fill: 1), "bridge": b64(32, fill: 2), "device": b64(16, fill: 3),
         "tag": String(repeating: "b", count: 64)]
    }

    private func link(_ change: (inout [String: Any]) -> Void = { _ in }) -> String {
        var d = linkBase()
        change(&d)
        return text(d)
    }

    private func parseLink(_ s: String, _ policy: RelayURLPolicy? = nil) -> String? {
        rejection { try ManualLink.parse(s, policy: policy ?? strict, newId: "new-uuid") }
    }

    func testValidLinkIsReadAsAMachineWithTheFourPermissions() throws {
        let m = try ManualLink.parse("  \n" + link() + "\n\t ", policy: strict, newId: "new-uuid")
        XCTAssertEqual(m.id, "new-uuid")
        XCTAssertEqual(m.name, "MacBook")
        XCTAssertEqual(m.relay, "wss://relay.example.com")
        XCTAssertEqual(m.room, b64(32, fill: 1))
        XCTAssertEqual(m.bridge, b64(32, fill: 2))
        XCTAssertEqual(m.device, b64(16, fill: 3))
        XCTAssertEqual(m.tag, String(repeating: "b", count: 64))
        XCTAssertEqual(m.permissions, ["notify", "answer", "screen", "input"])
    }

    func testLinkTrimsWhitespaceThatJSONWouldNotAccept() throws {
        // JSON は ASCII の空白は読むが、全角の空白（U+3000）は読まない。前後は除いてから読むので、読める。
        let m = try ManualLink.parse("\u{3000}" + link() + "\u{3000}", policy: strict, newId: "new-uuid")
        XCTAssertEqual(m.room, b64(32, fill: 1))
    }

    func testLinkRejectsWrongKindOrVersionOrBrokenJSON() {
        XCTAssertEqual(parseLink("not json"), linkNotOurs)
        XCTAssertEqual(parseLink(link { $0["kind"] = "ikesu-device" }), linkNotOurs)
        XCTAssertEqual(parseLink(link { $0.removeValue(forKey: "kind") }), linkNotOurs)
        XCTAssertEqual(parseLink(link { $0["v"] = 2 }), linkNotOurs)
    }

    func testLinkMissingRequiredFieldIsRejectedAsNotOurs() {
        for key in ["relay", "room", "bridge", "device", "tag", "name"] {
            XCTAssertEqual(parseLink(link { $0.removeValue(forKey: key) }), linkNotOurs, "missing \(key)")
        }
    }

    func testLinkRelayRulesUseTheSameTexts() {
        XCTAssertEqual(parseLink(link { $0["relay"] = "ws://relay.example.com" }), relayShape)
        XCTAssertEqual(parseLink(link { $0["relay"] = "wss://user@relay.example.com" }), relayShape)
        XCTAssertEqual(parseLink(link { $0["relay"] = "wss://relay.example.com?x=1" }), relayShape)
        XCTAssertEqual(parseLink(link { $0["relay"] = "wss://relay.example.com/x" }), relayPolicy)
        XCTAssertEqual(parseLink(link { $0["relay"] = "ws://127.0.0.1:8791" }), relayShape)
        XCTAssertNil(parseLink(link { $0["relay"] = "ws://127.0.0.1:8791" }, loopback))
    }

    func testLinkLengthsAreChecked() {
        XCTAssertEqual(parseLink(link { $0["room"] = b64(31) }), linkLength)
        XCTAssertEqual(parseLink(link { $0["bridge"] = b64(33) }), linkLength)
        XCTAssertEqual(parseLink(link { $0["device"] = b64(15) }), linkLength)
        XCTAssertEqual(parseLink(link { $0["device"] = b64(17) }), linkLength)
        XCTAssertEqual(parseLink(link { $0["room"] = b64(32) + "=" }), linkLength)
    }

    func testLinkTagIsChecked() {
        XCTAssertEqual(parseLink(link { $0["tag"] = String(repeating: "B", count: 64) }), linkTag)
        XCTAssertEqual(parseLink(link { $0["tag"] = String(repeating: "b", count: 63) }), linkTag)
    }

    // MARK: 登録の記録の作り方（deviceLine）

    func testDeviceLineIsJSONWithTheKeysAndBase64URLValues() throws {
        let noise = Data(repeating: 7, count: 32)
        let spki = Data(repeating: 9, count: 91)
        let line = ManualLink.deviceLine(name: "iPhone (iPhone18,1)", noisePublicKey: noise, operateSPKI: spki)
        let json = try JSONValue(parsing: Data(line.utf8))
        XCTAssertEqual(json.int("v"), 1)
        XCTAssertEqual(json.string("kind"), "ikesu-device")
        XCTAssertEqual(json.string("name"), "iPhone (iPhone18,1)")
        XCTAssertEqual(json.string("noise"), B64.urlEncode(noise))
        XCTAssertEqual(json.string("operate"), B64.urlEncode(spki))
        if case .object(let o) = json {
            XCTAssertEqual(Set(o.keys), ["v", "kind", "name", "noise", "operate"])
        } else {
            XCTFail("deviceLine が JSON のオブジェクトではない")
        }
    }

    func testDeviceLineKeepsNameSlashesUnescaped() throws {
        let line = ManualLink.deviceLine(name: "a/b \"q\"", noisePublicKey: Data(), operateSPKI: Data())
        XCTAssertEqual(try JSONValue(parsing: Data(line.utf8)).string("name"), "a/b \"q\"")
        XCTAssertTrue(line.contains("a/b"))
    }

    // MARK: RelayURLPolicy

    func testPolicyAcceptsOnlyWSSByDefault() {
        XCTAssertTrue(strict.accepts("wss://relay.example.com"))
        XCTAssertTrue(strict.accepts("wss://relay.example.com/"))
        XCTAssertFalse(strict.accepts("wss://relay.example.com/x"))
        XCTAssertFalse(strict.accepts("wss://relay.example.com?x"))
        XCTAssertFalse(strict.accepts("wss://user@relay.example.com"))
        XCTAssertFalse(strict.accepts("ws://127.0.0.1:8791"))
        XCTAssertFalse(strict.accepts("http://relay.example.com"))
    }

    func testPolicyAllowsOnlyLoopbackWSWhenEnabled() {
        XCTAssertTrue(loopback.accepts("ws://127.0.0.1:8791"))
        XCTAssertTrue(loopback.accepts("ws://localhost"))
        XCTAssertTrue(loopback.accepts("ws://[::1]:8791"))
        XCTAssertFalse(loopback.accepts("ws://192.168.0.2"))
        XCTAssertFalse(loopback.accepts("ws://example.com"))
        XCTAssertTrue(loopback.accepts("wss://relay.example.com"))
    }
}
