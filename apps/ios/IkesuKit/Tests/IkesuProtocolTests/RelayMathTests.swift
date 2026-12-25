import Foundation
import XCTest
import IkesuProtocol

// RelayMath の試験。期待値は Go の実装（internal/bridge/android/pairing.go・devices.go）と
// 同じ入力で確かめた値（実装の前に Go で計算して一致を確認した）。
final class RelayMathTests: XCTestCase {
    private let zero32 = Data(repeating: 0, count: 32)
    private let zero64 = Data(repeating: 0, count: 64)

    func testHMACKnownVectorAndSplitParts() {
        // 部分を分けて渡しても、つないだものと同じ結果
        let expected = "f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8"
        let joined = RelayMath.hmacSHA256(key: Data("key".utf8), Data("The quick brown fox jumps over the lazy dog".utf8))
        let parts = RelayMath.hmacSHA256(key: Data("key".utf8), Data("The quick brown fox ".utf8), Data("jumps over the lazy dog".utf8))
        XCTAssertEqual(Hex.lower(joined), expected)
        XCTAssertEqual(parts, joined)
    }

    func testSASOfZeroVectorsMatchesGo() {
        XCTAssertEqual(RelayMath.sas(secret: zero32, hash: zero64), "733744")
    }

    func testSASZeroPadsLeadingZeros() {
        var hash = Data(repeating: 0, count: 64)
        hash[0] = 10
        XCTAssertEqual(RelayMath.sas(secret: zero32, hash: hash), "064233")
    }

    func testSASReadsFirstFourBytesUnsigned() {
        // 先頭の byte が 0x80 以上の MAC（符号つきに読むと別の値になる）
        var hash = Data(repeating: 0, count: 64)
        hash[0] = 2
        XCTAssertEqual(RelayMath.sas(secret: zero32, hash: hash), "278524")
    }

    func testPairProofOfZeroVectorMatchesGo() {
        XCTAssertEqual(B64.urlEncode(RelayMath.pairProof(secret: zero32, hash: zero64)),
                       "0VakP5XenEwFfU9AuxD9VAh3Sh4rJqjbsij7OkZiyW0")
    }

    func testFingerprintOfZeroKeyMatchesGo() {
        XCTAssertEqual(RelayMath.fingerprint(zero32), "66:68:7a:ad:f8:62:bd:77")
    }

    func testOperateMessageLayoutForTwoHashes() throws {
        let hashes = [Data(repeating: 1, count: 64), Data(repeating: 2, count: 64)]
        let message = try RelayMath.operateMessage(hashes: hashes)
        XCTAssertEqual(message.count, 15 + 1 + 128)
        XCTAssertEqual(Array(message.prefix(15)), Array("ikesu-operate/1".utf8))
        XCTAssertEqual(message[15], 2)
        XCTAssertEqual(Array(message[16..<80]), Array(hashes[0]))
        XCTAssertEqual(Array(message[80..<144]), Array(hashes[1]))
    }

    func testOperateMessageAcceptsOneToEightHashes() throws {
        for n in 1...8 {
            let message = try RelayMath.operateMessage(hashes: Array(repeating: zero64, count: n))
            XCTAssertEqual(message[15], UInt8(n))
            XCTAssertEqual(message.count, 16 + 64 * n)
        }
    }

    func testOperateMessageRejectsZeroNineOrWrongSizeHashes() {
        XCTAssertThrowsError(try RelayMath.operateMessage(hashes: []))
        XCTAssertThrowsError(try RelayMath.operateMessage(hashes: Array(repeating: zero64, count: 9)))
        XCTAssertThrowsError(try RelayMath.operateMessage(hashes: [Data(repeating: 0, count: 63)]))
    }
}
