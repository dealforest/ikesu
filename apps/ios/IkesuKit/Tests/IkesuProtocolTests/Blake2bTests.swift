import Foundation
import XCTest
@testable import IkesuProtocol

// BLAKE2b と HMAC-BLAKE2b の試験。期待値は RFC 7693 の付録 A と、Python の hashlib・hmac（blake2b）で出した値。
// Go の相手は使わない（握手の相互運用は IkesuLinkTests が受け持つ）。
final class Blake2bTests: XCTestCase {
    private func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func pattern(_ n: Int) -> [UInt8] {
        (0..<n).map { UInt8($0 & 0xff) }
    }

    // RFC 7693 付録 A: BLAKE2b-512("abc")
    func testAbcVector() {
        XCTAssertEqual(
            hex(Blake2b.hash(Array("abc".utf8))),
            "ba80a53f981c4d0d6a2797b69f12f6e94c212f14685ac4b74b12bb6fdbffa2d17d87c5392aab792dc252d5de4533cc9518d38aa8dbf1925ab92386edd4009923")
    }

    func testEmptyInputVector() {
        XCTAssertEqual(
            hex(Blake2b.hash([])),
            "786a02f742015903c6c6fd852552d272912f4740e15847618a86e217f71f5419d25e1031afee585313896444934eb04b903a685b1448b755d56f701afe9be2ce")
    }

    // 境目の長さ（ブロック 128 バイトの前後）で、値が Python の hashlib と一致する
    func testBlockBoundaryVectors() {
        let expected: [(Int, String)] = [
            (127, "b6292669ccd38d5f01caae96ba272c76a879a45743afa0725d83b9ebb26665b731f1848c52f11972b6644f554c064fa90780dbbbf3a89d4fc31f67df3e5857ef"),
            (128, "2319e3789c47e2daa5fe807f61bec2a1a6537fa03f19ff32e87eecbfd64b7e0e8ccff439ac333b040f19b0c4ddd11a61e24ac1fe0f10a039806c5dcc0da3d115"),
            (129, "f59711d44a031d5f97a9413c065d1e614c417ede998590325f49bad2fd444d3e4418be19aec4e11449ac1a57207898bc57d76a1bcf3566292c20c683a5c4648f"),
            (255, "5b21c5fd8868367612474fa2e70e9cfa2201ffeee8fafab5797ad58fefa17c9b5b107da4a3db6320baaf2c8617d5a51df914ae88da3867c2d41f0cc14fa67928"),
            (256, "1ecc896f34d3f9cac484c73f75f6a5fb58ee6784be41b35f46067b9c65c63a6794d3d744112c653f73dd7deb6666204c5a9bfa5b46081fc10fdbe7884fa5cbf8"),
            (257, "d8bfe068de0b4f9fa876a3f8024eb9f7b0029fd5dcf251199e065cee89e1a282c8dbf0442f2ade7294ac1c6be19b388dc990c34d8cb79f5f10c54fa813834fda"),
            (1000, "9fe687126e6566313081b43167cbfa0b4f721b45a5afd4076af327765d63a616478ffbd1cd5fbe4033e8638b8bcf8de6b3978b54a30f1d9d8d68fbe66c2b74cf"),
        ]
        for (n, want) in expected {
            XCTAssertEqual(hex(Blake2b.hash(pattern(n))), want, "長さ \(n)")
        }
    }

    // 1バイトずつ入れた結果と、一度に入れた結果が同じ（ブロックの境目をまたぐ入れ方）
    func testByteByByteUpdateMatchesOneShot() {
        for n in [127, 128, 129, 255, 256, 257, 1000] {
            let data = pattern(n)
            var s = Blake2b()
            for byte in data { s.update([byte]) }
            XCTAssertEqual(s.finalize(), Blake2b.hash(data), "長さ \(n)")
        }
    }

    // ブロックの途中で区切って入れても同じ値（128 の倍数の境目を、ちょうど終わる入れ方も含む）
    func testUnevenChunksMatchOneShot() {
        let data = pattern(300)
        var s = Blake2b()
        s.update(data[0..<128])
        s.update(data[128..<256])
        s.update(data[256..<300])
        XCTAssertEqual(s.finalize(), Blake2b.hash(data))
    }

    func testHMACVectors() {
        XCTAssertEqual(
            hex(Blake2b.hmac(key: Array("key".utf8), Array("The quick brown fox jumps over the lazy dog".utf8))),
            "92294f92c0dfb9b00ec9ae8bd94d7e7d8a036b885a499f149dfe2fd2199394aaaf6b8894a1730cccb2cd050f9bcf5062a38b51b0dab33207f8ef35ae2c9df51b")
        XCTAssertEqual(
            hex(Blake2b.hmac(key: [], [])),
            "198cd2006f66ff83fbbd913f78aca2251caf4f19fe9475aade8cf2091b99a68466775177424f58286886cbae8229644cec747237d4b721735485e17372fdf59c")
    }

    // 鍵が 128 バイトを超えると、先に鍵を BLAKE2b でまとめる
    func testHMACWithLongKeyHashesTheKey() {
        XCTAssertEqual(
            hex(Blake2b.hmac(key: [UInt8](repeating: 0x61, count: 200), Array("abc".utf8))),
            "b8a3ceb0cb52754fc66b869e7107764896b158365ff51f21470ea3969e491a2f30431617cff0702f5bcac377b60f6731bf81478adca8867949b141eab4656d71")
    }

    // 部分（可変長の引数）を続けて入れたときは、1つにつないだ入力と同じ
    func testHMACPartsEqualConcatenation() {
        XCTAssertEqual(
            hex(Blake2b.hmac(key: Array("k".utf8), Array("ab".utf8), Array("cd".utf8))),
            "231ede55090cf4beea8a66fc5a30008521e447246f03ec3466a6ee4c609404864f5235835fdcbd1de3e8a32034165ed26405741fad61c2368505b4e1a3f10a71")
    }
}
