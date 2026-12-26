import Foundation
import CryptoKit
import XCTest
@testable import IkesuProtocol

// NoiseSession の試験。握手は、仕様のとおりに書いた試験用の応答側（SpecResponder）と行う。
// 握手の後の seal・open は、鍵とカウンタを直接入れた2つの NoiseSession（testSend・testReceive）で行う。
// Go の相手との握手は IkesuLinkTestsが受け持つ。
final class NoiseSessionTests: XCTestCase {

    // MARK: - 試験の材料

    private let room = Data((0..<32).map { UInt8(0x40 + $0) })
    private let maxPlain = NoiseSession.maxPlain
    private let chunkBody = NoiseSession.maxPlain - 6          // 59,994
    private let rekeyLimit: UInt64 = 1 << 31

    private func randomKey() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    /// 向きが逆の2つの試験用の session（a が送ると b が受ける）
    private func pair(sentStart: UInt64 = 0) -> (NoiseSession, NoiseSession) {
        let k1 = randomKey(), k2 = randomKey()
        let h = randomKey()
        let a = NoiseSession(testSend: k1, testReceive: k2, handshakeHash: h, sentStart: sentStart)
        let b = NoiseSession(testSend: k2, testReceive: k1, handshakeHash: h)
        return (a, b)
    }

    /// 合わせて size バイトの JSON のオブジェクト（{"s":"…"}）
    private func jsonObject(size: Int) -> Data {
        precondition(size >= 8)
        return Data(#"{"s":""#.utf8) + Data(repeating: 0x61, count: size - 8) + Data(#""}"#.utf8)
    }

    /// 分割の1片の平文（0x01・ID（ビッグエンディアン）・最後の印・本体）
    private func chunkPlain(id: UInt32, last: Bool, body: [UInt8]) -> Data {
        var plain: [UInt8] = [0x01]
        plain += [UInt8(id >> 24), UInt8((id >> 16) & 0xff), UInt8((id >> 8) & 0xff), UInt8(id & 0xff)]
        plain.append(last ? 1 : 0)
        plain += body
        return Data(plain)
    }

    /// open が返した失敗の理由（成功なら nil）
    private func openError(_ b: NoiseSession, _ frame: Data) -> NoiseError? {
        var b = b
        do {
            _ = try b.open(frame)
            return nil
        } catch {
            return error as? NoiseError
        }
    }

    // MARK: - 握手

    func testHandshakeWithSpecResponderAndTransport() throws {
        let bridge = Curve25519.KeyAgreement.PrivateKey()
        let staticKey = Curve25519.KeyAgreement.PrivateKey()
        var initiator = try NoiseSession(
            room: room,
            bridgePublicKey: bridge.publicKey.rawRepresentation,
            staticPrivateKey: staticKey.rawRepresentation,
            ephemeralPrivateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)

        XCTAssertEqual(initiator.localPublicKey, staticKey.publicKey.rawRepresentation)
        let msg1 = try initiator.first()
        XCTAssertEqual(msg1.count, 96)

        let responder = try SpecResponder(room: room, bridge: bridge)
        let (msg2, rs) = try responder.respond(msg1)
        XCTAssertEqual(rs, initiator.localPublicKey, "応答側は、アプリの静的な公開鍵を正しく受け取る")
        XCTAssertEqual(msg2.count, 48)
        try initiator.finish(msg2)
        XCTAssertEqual(initiator.handshakeHash, Data(responder.hash))

        // アプリ → 応答側
        let body = Data(#"{"type":"operate"}"#.utf8)
        let frames = try initiator.seal(json: body)
        XCTAssertEqual(frames.count, 1)
        let plainAtResponder = try responder.receive(frames[0])
        XCTAssertEqual(plainAtResponder, Data([0x00]) + body, "先頭の 0x00 は seal が付けたもの（呼ぶ側は付けていない）")

        // 応答側 → アプリ
        let reply = Data([0x00]) + Data(#"{"type":"beat","n":1}"#.utf8)
        let opened = try initiator.open(try responder.send(reply))
        XCTAssertEqual(opened, Data(#"{"type":"beat","n":1}"#.utf8))

        // 番号が 1 以上の通も、応答側（別に書いた nonce）と合う（nonce の作り方の向き・番号の並びを確かめる）
        for i in 1...3 {
            let next = Data(#"{"type":"operate","n":\#(i)}"#.utf8)
            let got = try responder.receive(try initiator.seal(json: next)[0])
            XCTAssertEqual(got, Data([0x00]) + next)
            let back = Data([0x00]) + Data(#"{"type":"beat","n":\#(i)}"#.utf8)
            XCTAssertEqual(try initiator.open(try responder.send(back)), Data(#"{"type":"beat","n":\#(i)}"#.utf8))
        }
    }

    func testFirstMessageAndSecondCallIsRefused() throws {
        var s = try NoiseSession(room: room,
                                 bridgePublicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
                                 staticPrivateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
        XCTAssertEqual(try s.first().count, 96)
        XCTAssertThrowsError(try s.first()) { XCTAssertEqual($0 as? NoiseError, .badHandshake) }
    }

    func testFinishBeforeFirstIsBadHandshake() throws {
        var s = try NoiseSession(room: room,
                                 bridgePublicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
                                 staticPrivateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
        XCTAssertThrowsError(try s.finish(Data(count: 48))) { XCTAssertEqual($0 as? NoiseError, .badHandshake) }
    }

    // 応答が 47 バイト（長さだけが違う）は断る。ほかの入力の欠点は混ぜない（48 バイトの正しい形は、この後の試験で通す）
    func testFinishWithWrongLengthIsBadHandshake() throws {
        var s = try NoiseSession(room: room,
                                 bridgePublicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
                                 staticPrivateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
        _ = try s.first()
        XCTAssertThrowsError(try s.finish(Data(count: 47))) { XCTAssertEqual($0 as? NoiseError, .badHandshake) }
    }

    // 長さは正しいが、タグが合わない応答は断る
    func testFinishWithForgedReplyIsBadHandshake() throws {
        var s = try NoiseSession(room: room,
                                 bridgePublicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
                                 staticPrivateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
        _ = try s.first()
        XCTAssertThrowsError(try s.finish(Data(count: 48))) { XCTAssertEqual($0 as? NoiseError, .badHandshake) }
    }

    // 正しい応答の後ろに1バイト余っているだけでも断る（余りを黙って捨てない）
    func testFinishWithOneExtraByteIsBadHandshake() throws {
        let bridge = Curve25519.KeyAgreement.PrivateKey()
        var s = try NoiseSession(room: room, bridgePublicKey: bridge.publicKey.rawRepresentation,
                                 staticPrivateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
        let (reply, _) = try SpecResponder(room: room, bridge: bridge).respond(try s.first())
        XCTAssertThrowsError(try s.finish(reply + Data([0]))) { XCTAssertEqual($0 as? NoiseError, .badHandshake) }
        XCTAssertNoThrow(try s.finish(reply), "同じ応答も、余りが無ければ通る")
    }

    func testInitRejectsBadKeyAndRoomSizes() {
        let pub = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let priv = Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        XCTAssertThrowsError(try NoiseSession(room: Data(count: 31), bridgePublicKey: pub, staticPrivateKey: priv)) {
            XCTAssertEqual($0 as? NoiseError, .badHandshake)
        }
        XCTAssertThrowsError(try NoiseSession(room: room, bridgePublicKey: Data(count: 31), staticPrivateKey: priv)) {
            XCTAssertEqual($0 as? NoiseError, .badHandshake)
        }
        XCTAssertThrowsError(try NoiseSession(room: room, bridgePublicKey: pub, staticPrivateKey: Data(count: 31))) {
            XCTAssertEqual($0 as? NoiseError, .badHandshake)
        }
    }

    // 握手が済む前の seal・open・encrypt・decrypt は notReady
    func testTransportBeforeHandshakeIsNotReady() throws {
        var s = try NoiseSession(room: room,
                                 bridgePublicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
                                 staticPrivateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
        XCTAssertThrowsError(try s.seal(json: Data("{}".utf8))) { XCTAssertEqual($0 as? NoiseError, .notReady) }
        XCTAssertThrowsError(try s.open(Data(count: 16))) { XCTAssertEqual($0 as? NoiseError, .notReady) }
        XCTAssertThrowsError(try s.encrypt(Data())) { XCTAssertEqual($0 as? NoiseError, .notReady) }
        XCTAssertThrowsError(try s.decrypt(Data(count: 16))) { XCTAssertEqual($0 as? NoiseError, .notReady) }
    }

    // MARK: - 暗号の層（encrypt・decrypt は中身を見ない）

    func testEncryptDecryptRoundTripIgnoresHeadByte() throws {
        var (a, b) = pair()
        for head: UInt8 in [0x00, 0x01, 0x05] {
            let plain = Data([head]) + Data(repeating: 0x42, count: 99)
            let frame = try a.encrypt(plain)
            XCTAssertEqual(frame.count, plain.count + 16)
            XCTAssertEqual(try b.decrypt(frame), plain)
        }
        XCTAssertEqual(a.sentCount, 3)
        XCTAssertEqual(b.receivedCount, 3)
    }

    func testTamperedFrameIsDecryptFailedAndDoesNotAdvanceCounter() throws {
        var (a, b) = pair()
        let good = try a.encrypt(Data("abc".utf8))
        var bad = Data(good)
        bad[bad.startIndex] ^= 0x01
        XCTAssertThrowsError(try b.decrypt(bad)) { XCTAssertEqual($0 as? NoiseError, .decryptFailed) }
        XCTAssertEqual(b.receivedCount, 0, "失敗した復号では、カウンタを進めない")
        XCTAssertEqual(try b.decrypt(good), Data("abc".utf8), "失敗の後も、同じ番号の通は開く")
        XCTAssertEqual(b.receivedCount, 1)
    }

    func testFrameShorterThanTagIsDecryptFailed() throws {
        var (_, b) = pair()
        XCTAssertThrowsError(try b.decrypt(Data(count: 15))) { XCTAssertEqual($0 as? NoiseError, .decryptFailed) }
    }

    // MARK: - seal の枠（境目の表 8.3）

    func testBodyOf59999BytesIsOneFrameWithPlainOf60000() throws {
        var (a, b) = pair()
        let body = jsonObject(size: 59_999)
        let frames = try a.seal(json: body)
        XCTAssertEqual(frames.count, 1)
        let plain = try b.decrypt(frames[0])
        XCTAssertEqual(plain.count, 60_000)
        XCTAssertEqual(plain[plain.startIndex], 0x00)
        XCTAssertEqual(plain[plain.startIndex + 1], UInt8(ascii: "{"), "先頭の 0x00 は1つだけ（二重に付いていない）")
    }

    func testBodyOf60000BytesIsTwoFramesWithIDAndLastFlag() throws {
        var (a, b) = pair()
        let body = jsonObject(size: 60_000)
        let frames = try a.seal(json: body)
        XCTAssertEqual(frames.count, 2)
        let first = try b.decrypt(frames[0])
        let second = try b.decrypt(frames[1])
        XCTAssertEqual(first.count, 6 + 59_994)
        XCTAssertEqual(second.count, 6 + 6)
        XCTAssertEqual(Array(first[(first.startIndex + 1)..<(first.startIndex + 5)]), [0, 0, 0, 1], "ID は1から、ビッグエンディアン")
        XCTAssertEqual(first[first.startIndex + 5], 0, "途中の片の印は 0")
        XCTAssertEqual(second[second.startIndex + 5], 1, "最後の片の印は 1")
    }

    func testBody119988BytesIsTwoFullFrames() throws {
        var (a, b) = pair()
        let body = jsonObject(size: 2 * 59_994)
        let frames = try a.seal(json: body)
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(try b.decrypt(frames[0]).count, 6 + 59_994)
        let last = try b.decrypt(frames[1])
        XCTAssertEqual(last.count, 6 + 59_994)
        XCTAssertEqual(last[last.startIndex + 5], 1)
    }

    func testBody119989BytesIsThreeFrames() throws {
        var (a, b) = pair()
        let body = jsonObject(size: 2 * 59_994 + 1)
        let frames = try a.seal(json: body)
        XCTAssertEqual(frames.count, 3, "1バイト超えると片が1つ増える")
        XCTAssertEqual(try b.decrypt(frames[0]).count, 6 + 59_994)
        XCTAssertEqual(try b.decrypt(frames[1]).count, 6 + 59_994)
        XCTAssertEqual(try b.decrypt(frames[2]).count, 6 + 1)
    }

    func testIDCountsUpAcrossSplitMessages() throws {
        var (a, b) = pair()
        let first = try a.seal(json: jsonObject(size: 60_000))
        let second = try a.seal(json: jsonObject(size: 60_000))
        _ = try b.decrypt(first[0])
        _ = try b.decrypt(first[1])
        let head = try b.decrypt(second[0])  // 2回目の分割の先頭の片
        XCTAssertEqual(Array(head[(head.startIndex + 1)..<(head.startIndex + 5)]), [0, 0, 0, 2], "2回目の分割の ID は 2")
    }

    // 10 片の分割を、送る側で seal し、受ける側で順に open して元に戻る
    func testTenPartRoundTripKeepsOrder() throws {
        var (a, b) = pair()
        let body = jsonObject(size: 9 * 59_994 + 7)
        let frames = try a.seal(json: body)
        XCTAssertEqual(frames.count, 10)
        for frame in frames.dropLast() {
            XCTAssertNil(try b.open(frame))
        }
        XCTAssertEqual(try b.open(frames[9]), body)
        XCTAssertEqual(b.receivedCount, 10)
    }

    func testSealRefusesBodyOverMaxMessage() throws {
        var (a, _) = pair()
        let big = Data(count: NoiseSession.maxMessage + 1)
        XCTAssertThrowsError(try a.seal(json: big)) { XCTAssertEqual($0 as? NoiseError, .tooLarge) }
        XCTAssertEqual(a.sentCount, 0)
    }

    // MARK: - 受ける側の上限・枠の検査

    func testPlainOf60000IsAcceptedAnd60001IsPlainTooLarge() throws {
        var (a, b) = pair()
        let ok = try a.encrypt(Data([0x00]) + jsonObject(size: 59_999))
        XCTAssertEqual(try b.open(ok), jsonObject(size: 59_999))

        let tooBig = try a.encrypt(Data([0x00]) + jsonObject(size: 60_000))
        XCTAssertEqual(tooBig.count - 16, maxPlain + 1)
        XCTAssertEqual(openError(b, tooBig), .plainTooLarge)
    }

    func testEmptyPlainIsBadChunk() throws {
        var (a, b) = pair()
        XCTAssertEqual(openError(b, try a.encrypt(Data())), .badChunk)
    }

    func testUnknownHeadIsBadChunk() throws {
        var (a, b) = pair()
        XCTAssertEqual(openError(b, try a.encrypt(Data([0x02]) + Data(repeating: 0x7b, count: 10))), .badChunk)
    }

    func testShortChunkHeadIsBadChunk() throws {
        var (a, b) = pair()
        XCTAssertEqual(openError(b, try a.encrypt(Data([0x01, 0, 0, 0, 1]))), .badChunk)
    }

    func testBadLastFlagIsBadChunk() throws {
        var (a, b) = pair()
        let plain = chunkPlain(id: 1, last: false, body: [UInt8](repeating: 0x61, count: 59_994))
        var raw = [UInt8](plain)
        raw[5] = 2
        XCTAssertEqual(openError(b, try a.encrypt(Data(raw))), .badChunk)
    }

    func testNonLastChunkMustBeFull() throws {
        var (a, b) = pair()
        XCTAssertEqual(openError(b, try a.encrypt(chunkPlain(id: 1, last: false, body: [UInt8](repeating: 0x61, count: 59_993)))), .badChunk)
    }

    func testLastChunkMayBeShort() throws {
        var (a, b) = pair()
        let body = Array(jsonObject(size: 9))
        XCTAssertEqual(try b.open(try a.encrypt(chunkPlain(id: 1, last: true, body: body))), Data(body))
    }

    // 同時に開ける分割は4つまで。既にある ID の続きは数えない。5つ目の新しい ID は断る。
    func testFourPartialsAllowedFifthIsTooMany() throws {
        var (a, b) = pair()
        let ids: [UInt32] = [7, 3, 10, 1]
        // 途中の片をつなぐと JSON のオブジェクトになるように作る（{"s":"aaa…  で始め、最後の片で "} を付ける）
        let opening = Array(#"{"s":""#.utf8) + [UInt8](repeating: 0x61, count: 59_994 - 6)
        let closing = [UInt8](repeating: 0x61, count: 10) + Array(#""}"#.utf8)
        for id in ids {
            let part = id == 3 ? opening : [UInt8](repeating: 0x61, count: 59_994)
            XCTAssertNil(try b.open(try a.encrypt(chunkPlain(id: id, last: false, body: part))))
        }
        // 既にある ID（3）の続きは、新しい ID として数えないので通る。最後の片で完成する。
        let finishing = closing
        let completed = try b.open(try a.encrypt(chunkPlain(id: 3, last: true, body: finishing)))
        XCTAssertNotNil(completed)
        // 完成した分（ID 3）が抜けたので、新しい ID を1つ足せる（まだ3つ開いている）
        XCTAssertNil(try b.open(try a.encrypt(chunkPlain(id: 99, last: false, body: [UInt8](repeating: 0x61, count: 59_994)))))
        // ここで開いているのは 7・10・1・99 の4つ。5つ目の新しい ID は断る。
        XCTAssertEqual(openError(b, try a.encrypt(chunkPlain(id: 50, last: false, body: [UInt8](repeating: 0x61, count: 59_994)))), .tooManyPartials)
    }

    // 組み上がる前の本体の合計（頭の 6 バイトは数えない）。上限ちょうどは通り、1 超えると tooLarge。
    func testAssembledTotalLimitIsInclusive() throws {
        let limit = 2 * 59_994
        var (a, b) = pair()
        XCTAssertNil(try b.open(try a.encrypt(chunkPlain(id: 1, last: false, body: [UInt8](repeating: 0x61, count: 59_994))), maxAssembled: limit))
        XCTAssertNil(try b.open(try a.encrypt(chunkPlain(id: 2, last: false, body: [UInt8](repeating: 0x61, count: 59_994))), maxAssembled: limit))

        var (c, d) = pair()
        XCTAssertNil(try d.open(try c.encrypt(chunkPlain(id: 1, last: false, body: [UInt8](repeating: 0x61, count: 59_994))), maxAssembled: limit - 1))
        let over = try c.encrypt(chunkPlain(id: 2, last: false, body: [UInt8](repeating: 0x61, count: 59_994)))
        XCTAssertThrowsError(try d.open(over, maxAssembled: limit - 1)) { XCTAssertEqual($0 as? NoiseError, .tooLarge) }
    }

    // 組み上がった分は合計から抜ける（抜かないと、長くつないでいるうちに上限へ届いて切れる）
    func testFinishedMessagesDoNotCountTowardTheLimit() throws {
        var (a, b) = pair()
        let body = jsonObject(size: 2 * 59_994)
        for _ in 0..<3 {
            let frames = try a.seal(json: body)
            XCTAssertNil(try b.open(frames[0], maxAssembled: 2 * 59_994))
            XCTAssertEqual(try b.open(frames[1], maxAssembled: 2 * 59_994), body)
        }
    }

    // 本番の口（open(_:)）でも、128 MB で断る
    func testPublicOpenStopsAtMaxMessage() throws {
        var (a, b) = pair()
        let part = chunkPlain(id: 1, last: false, body: [UInt8](repeating: 0x61, count: 59_994))
        for _ in 0..<(NoiseSession.maxMessage / 59_994) { XCTAssertNil(try b.open(try a.encrypt(part))) }
        XCTAssertThrowsError(try b.open(try a.encrypt(part))) { XCTAssertEqual($0 as? NoiseError, .tooLarge) }
    }

    func testAssembledBodyMustBeJSONObject() throws {
        var (a, b) = pair()
        XCTAssertEqual(openError(b, try a.encrypt(Data([0x00]) + Data("[1,2]".utf8))), .badJSON)
        var (c, d) = pair()
        XCTAssertEqual(openError(d, try c.encrypt(Data([0x00]) + Data("not json".utf8))), .badJSON)
        var (e, f) = pair()
        XCTAssertEqual(openError(f, try e.encrypt(Data([0x00]) + Data([0x7b, 0x22, 0x73, 0x22, 0x3a, 0x22, 0xff, 0x22, 0x7d]))), .badJSON)
        var (g, h) = pair()
        XCTAssertEqual(openError(h, try g.encrypt(Data([0x00]))), .badJSON)
        var (i, j) = pair()
        XCTAssertEqual(openError(j, try i.encrypt(chunkPlain(id: 1, last: true, body: Array("[1,2]".utf8)))), .badJSON)
    }

    // 中身は UTF-8 だけ。JSONSerialization は UTF-16 も読めるので、その前に断る（印の付いた UTF-16）
    func testAssembledBodyMustBeUTF8EvenWhenItIsJSONInUTF16() throws {
        let body = Data([0xFF, 0xFE]) + Data(#"{"a":1}"#.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with: body), "JSON としては読める")
        var (a, b) = pair()
        XCTAssertEqual(openError(b, try a.encrypt(Data([0x00]) + body)), .badJSON)
    }

    func testOpenReturnsBodyWithoutHead() throws {
        var (a, b) = pair()
        let body = Data(#"{"a":1}"#.utf8)
        XCTAssertEqual(try b.open(try a.encrypt(Data([0x00]) + body)), body)
    }

    // MARK: - 上限の番号（送った通の数）

    // 送った通が 2^31 に届く前までは送れる。届く1通目は exhausted（ちょうどと1超え）。
    func testExhaustedAtRekeyLimit() throws {
        var (a, _) = pair(sentStart: rekeyLimit - 2)
        _ = try a.encrypt(Data())            // 2^31 - 1 通目: 送れる
        XCTAssertThrowsError(try a.encrypt(Data())) { XCTAssertEqual($0 as? NoiseError, .exhausted) }
        XCTAssertEqual(a.sentCount, rekeyLimit - 1, "断った通は数えない")

        var (c, _) = pair(sentStart: rekeyLimit - 1)
        XCTAssertThrowsError(try c.encrypt(Data())) { XCTAssertEqual($0 as? NoiseError, .exhausted) }
    }

    func testSealExhaustedBeforeAnyFrameIsSent() throws {
        var (a, _) = pair(sentStart: rekeyLimit - 2)
        // 2片の分割は、2^31 に届くので、1片も送らずに断る
        XCTAssertThrowsError(try a.seal(json: jsonObject(size: 60_000))) { XCTAssertEqual($0 as? NoiseError, .exhausted) }
        XCTAssertEqual(a.sentCount, rekeyLimit - 2)
        // 1片の本体は、まだ送れる
        XCTAssertEqual(try a.seal(json: jsonObject(size: 100)).count, 1)
    }

    // 受ける側の本体の合計は、組み上がる前に数える（ID ごとの本体・同時に4つまで）
    func testAssembledCountedAcrossTheSameID() throws {
        var (a, b) = pair()
        let body = jsonObject(size: 2 * 59_994)
        let frames = try a.seal(json: body)
        XCTAssertNil(try b.open(frames[0]))
        XCTAssertEqual(try b.open(frames[1]), body)
    }

    // MARK: - 試験の口（握手の後の状態）

    func testSentAndReceivedCountersAdvanceOnSuccessOnly() throws {
        var (a, b) = pair()
        XCTAssertEqual(a.sentCount, 0)
        let frames = try a.seal(json: jsonObject(size: 20))
        XCTAssertEqual(a.sentCount, 1)
        _ = try b.open(frames[0])
        XCTAssertEqual(b.receivedCount, 1)
    }

    // MARK: - openValue（受けた1通を、値のまま返す。JSON は1回だけ解析する）

    func testOpenValueReturnsObjectForSingleAndAssembledFrames() throws {
        var (a, b) = pair()
        XCTAssertEqual(try b.openValue(try a.encrypt(Data([0x00]) + Data(#"{"type":"x","n":3}"#.utf8))),
                       .object(["type": .string("x"), "n": .int(3)]))
        let body = Data(#"{"s":""#.utf8) + Data(repeating: 0x61, count: 70_000) + Data(#""}"#.utf8)
        let frames = try a.seal(json: body)
        XCTAssertEqual(frames.count, 2)
        XCTAssertNil(try b.openValue(frames[0]), "分割の途中は nil")
        XCTAssertEqual(try b.openValue(frames[1])?["s"]?.stringValue?.count, 70_000)
    }

    func testOpenValueRejectsNonObjectAndBadUTF8AsBadJSON() throws {
        var (a, b) = pair()
        XCTAssertThrowsError(try b.openValue(try a.encrypt(Data([0x00]) + Data("[1,2]".utf8)))) {
            XCTAssertEqual($0 as? NoiseError, .badJSON)
        }
        var (c, d) = pair()
        XCTAssertThrowsError(try d.openValue(try c.encrypt(Data([0x00]) + Data([0x7b, 0x22, 0x73, 0x22, 0x3a, 0x22, 0xff, 0x22, 0x7d])))) {
            XCTAssertEqual($0 as? NoiseError, .badJSON)
        }
    }

    func testOpenValueRejectsTooManyElementsAsBadJSON() throws {
        var (a, b) = pair()
        let body = "[" + String(repeating: "0,", count: 1_000_000) + "0]"   // 1,000,001 個
        let frames = try a.seal(json: Data(body.utf8))
        var result: NoiseError?
        for frame in frames {
            do { _ = try b.openValue(frame) } catch { result = error as? NoiseError }
        }
        XCTAssertEqual(result, .badJSON, "要素が多すぎる1通は、受けた側で断る")
    }

}

// MARK: - 試験用の応答側

/// Noise_IK_25519_ChaChaPoly_BLAKE2b の応答側を、仕様（PROTOCOL.md 3章）のとおりに書いたもの。
/// 試験の中だけで使う。Go の相手（bridge）との握手の試験は、IkesuLinkTests が行う。
private final class SpecResponder {
    private let bridge: Curve25519.KeyAgreement.PrivateKey
    private var h: [UInt8]
    private var ck: [UInt8]
    private var key: SymmetricKey?
    private var n: UInt64 = 0
    private var tx: SymmetricKey?
    private var rx: SymmetricKey?
    private var txCount: UInt64 = 0
    private var rxCount: UInt64 = 0

    var hash: [UInt8] { h }

    init(room: Data, bridge: Curve25519.KeyAgreement.PrivateKey) throws {
        self.bridge = bridge
        let name = Array("Noise_IK_25519_ChaChaPoly_BLAKE2b".utf8)
        let initial = name + [UInt8](repeating: 0, count: 64 - name.count)
        ck = initial
        let afterPrologue = Blake2b.hash(initial, Array("ikesu-mobile/1".utf8) + [UInt8](room))
        h = Blake2b.hash(afterPrologue, [UInt8](bridge.publicKey.rawRepresentation))
    }

    private func mixHash(_ d: [UInt8]) { h = Blake2b.hash(h, d) }

    private func mixKey(_ ikm: [UInt8]) {
        let t = Blake2b.hmac(key: ck, ikm)
        let o1 = Blake2b.hmac(key: t, [1])
        let o2 = Blake2b.hmac(key: t, o1, [2])
        ck = o1
        key = SymmetricKey(data: o2.prefix(32))
        n = 0
    }

    private func nonce(_ count: UInt64) throws -> ChaChaPoly.Nonce {
        var b = [UInt8](repeating: 0, count: 12)
        for i in 0..<8 { b[4 + i] = UInt8(truncatingIfNeeded: count >> (8 * UInt64(i))) }
        return try ChaChaPoly.Nonce(data: b)
    }

    private func encryptAndHash(_ p: [UInt8]) throws -> [UInt8] {
        guard let key else { mixHash(p); return p }
        let box = try ChaChaPoly.seal(p, using: key, nonce: nonce(n), authenticating: h)
        n += 1
        let ct = [UInt8](box.ciphertext + box.tag)
        mixHash(ct)
        return ct
    }

    private func decryptAndHash(_ c: [UInt8]) throws -> [UInt8] {
        guard let key else { mixHash(c); return c }
        let box = try ChaChaPoly.SealedBox(nonce: nonce(n), ciphertext: Data(c.dropLast(16)), tag: Data(c.suffix(16)))
        let p = try ChaChaPoly.open(box, using: key, authenticating: h)
        n += 1
        mixHash(c)
        return [UInt8](p)
    }

    private func dh(_ priv: Curve25519.KeyAgreement.PrivateKey, _ pub: [UInt8]) throws -> [UInt8] {
        let pk = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(pub))
        return try priv.sharedSecretFromKeyAgreement(with: pk).withUnsafeBytes { Array($0) }
    }

    /// 1通目（96 バイト）を受けて、2通目（48 バイト）と、アプリの静的な公開鍵を返す
    func respond(_ message: Data) throws -> (Data, Data) {
        let m = [UInt8](message)
        let re = Array(m[0..<32])
        mixHash(re)
        mixKey(try dh(bridge, re))
        let rs = try decryptAndHash(Array(m[32..<80]))
        mixKey(try dh(bridge, rs))
        _ = try decryptAndHash(Array(m[80..<96]))

        let e = Curve25519.KeyAgreement.PrivateKey()
        let ePub = [UInt8](e.publicKey.rawRepresentation)
        mixHash(ePub)
        mixKey(try dh(e, re))
        mixKey(try dh(e, rs))
        let payload = try encryptAndHash([])

        let t = Blake2b.hmac(key: ck, [])
        let k1 = Blake2b.hmac(key: t, [1])
        let k2 = Blake2b.hmac(key: t, k1, [2])
        tx = SymmetricKey(data: k2.prefix(32))
        rx = SymmetricKey(data: k1.prefix(32))
        return (Data(ePub + payload), Data(rs))
    }

    func receive(_ frame: Data) throws -> Data {
        let box = try ChaChaPoly.SealedBox(nonce: nonce(rxCount), ciphertext: Data(frame.dropLast(16)), tag: Data(frame.suffix(16)))
        let plain = try ChaChaPoly.open(box, using: rx!)
        rxCount += 1
        return plain
    }

    func send(_ plain: Data) throws -> Data {
        let box = try ChaChaPoly.seal(plain, using: tx!, nonce: nonce(txCount))
        txCount += 1
        return Data(box.ciphertext + box.tag)
    }

}
