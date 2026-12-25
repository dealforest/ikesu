import Foundation
import XCTest
import IkesuProtocol

// 符号化の試験（B64・Hex）。期待値は設計 8.2 と PROTOCOL.md 3章・5章の決まり。
final class B64Tests: XCTestCase {
    func testURLEncodeUsesURLAlphabetWithoutPadding() {
        XCTAssertEqual(B64.urlEncode(Data([0xfb, 0xff])), "-_8")
    }

    func testStdEncodeUsesStandardAlphabetWithPadding() {
        XCTAssertEqual(B64.stdEncode(Data([0xfb, 0xff])), "+/8=")
    }

    func testURLDecodeAcceptsUnpaddedURLAlphabet() {
        XCTAssertEqual(B64.urlDecode("-_8"), Data([0xfb, 0xff]))
    }

    func testURLDecodeAcceptsPaddedURLAlphabet() {
        XCTAssertEqual(B64.urlDecode("-_8="), Data([0xfb, 0xff]))
    }

    func testURLDecodeRejectsStandardAlphabet() {
        XCTAssertNil(B64.urlDecode("+/8="))
    }

    func testURLDecodeRejectsIncompletePadding() {
        XCTAssertEqual(B64.urlDecode("AA=="), Data([0]))
        XCTAssertNil(B64.urlDecode("AA="))
    }

    func testURLDecodeWithCountRejectsWrongLength() {
        XCTAssertNil(B64.urlDecode("AAAA", count: 4))
        XCTAssertEqual(B64.urlDecode("AAAA", count: 3), Data([0, 0, 0]))
    }

    func testIsCanonicalURLAcceptsOnlyReEncodingToSameText() {
        XCTAssertTrue(B64.isCanonicalURL("-_8"))
        // 末尾の余りのビットが 0 でない（-_9 は -_8 と同じ値に復号される）
        XCTAssertFalse(B64.isCanonicalURL("-_9"))
        // 詰めあり・標準の文字は、正規の形ではない
        XCTAssertFalse(B64.isCanonicalURL("-_8="))
        XCTAssertFalse(B64.isCanonicalURL("+/8"))
    }

    func testStdDecodeRoundTripsAndRejectsURLAlphabet() {
        XCTAssertEqual(B64.stdDecode("+/8="), Data([0xfb, 0xff]))
        XCTAssertNil(B64.stdDecode("-_8="))
    }

    func testURLRoundTripForShortLengths() {
        for length in 0...40 {
            let bytes = Data((0..<length).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) })
            let text = B64.urlEncode(bytes)
            XCTAssertFalse(text.contains("="), "詰めなしで書く（長さ \(length)）")
            XCTAssertEqual(B64.urlDecode(text), bytes, "往復（長さ \(length)）")
            XCTAssertTrue(B64.isCanonicalURL(text), "正規の形（長さ \(length)）")
        }
    }

    func testHexLowerIsLowercase() {
        XCTAssertEqual(Hex.lower(Data([0xAB, 0x01])), "ab01")
    }

    func testIsLower64AcceptsOnly64LowercaseHexDigits() {
        let good = String(repeating: "ab", count: 32)
        XCTAssertTrue(Hex.isLower64(good))
        XCTAssertFalse(Hex.isLower64(good.uppercased()))
        XCTAssertFalse(Hex.isLower64(String(good.dropLast())))
        XCTAssertFalse(Hex.isLower64(String(repeating: "ab", count: 31) + "+/"))
        XCTAssertFalse(Hex.isLower64(String(repeating: "ab", count: 31) + "ag"))
    }
}
