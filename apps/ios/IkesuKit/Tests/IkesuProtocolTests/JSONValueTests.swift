import Foundation
import XCTest
@testable import IkesuProtocol

// JSONValue の試験。整数と小数の見分け（bridge は beat や screen を 5.0 と書くと断る）。
final class JSONValueTests: XCTestCase {
    private func parse(_ text: String) throws -> JSONValue {
        try JSONValue(parsing: Data(text.utf8))
    }

    func testParsesIntegerBoolAndDouble() throws {
        let v = try parse(#"{"beat":5,"x":1.5,"ok":true}"#)
        XCTAssertEqual(v["beat"], .int(5))
        XCTAssertEqual(v["x"], .double(1.5))
        XCTAssertEqual(v["ok"], .bool(true))
    }

    func testBoolIsNotReadAsNumberAndNumberIsNotReadAsBool() throws {
        let v = try parse(#"{"b":false,"one":1}"#)
        XCTAssertEqual(v["b"], .bool(false))
        XCTAssertEqual(v["one"], .int(1))
        XCTAssertNil(v["one"]?.boolValue)
        XCTAssertNil(v["b"]?.intValue)
    }

    func testParsesLargeIntegerExactly() throws {
        let v = try parse(#"{"n":9007199254740993}"#)
        XCTAssertEqual(v["n"], .int(9_007_199_254_740_993))
    }

    func testParsesIntegerBeyondInt64WithoutWrappingToNegative() throws {
        let v = try parse(#"{"n":18446744073709551615}"#)
        XCTAssertEqual(v["n"], .double(18_446_744_073_709_551_615))
        XCTAssertNil(v["n"]?.intValue)
    }

    func testReadsAndWritesSingleValues() throws {
        XCTAssertEqual(try parse(#""a""#), .string("a"))
        XCTAssertEqual(String(decoding: JSONValue.string("a").serialized(), as: UTF8.self), #""a""#)
        XCTAssertEqual(String(decoding: JSONValue.null.serialized(), as: UTF8.self), "null")
    }

    func testParsesArrayAndNull() throws {
        let v = try parse(#"[1,"a",null]"#)
        XCTAssertEqual(v, .array([.int(1), .string("a"), .null]))
    }

    func testInvalidJSONThrows() {
        XCTAssertThrowsError(try JSONValue(parsing: Data("{".utf8)))
    }

    func testSerializedIntegerHasNoDecimalPoint() {
        let text = String(decoding: JSONValue.object(["beat": .int(5)]).serialized(), as: UTF8.self)
        XCTAssertEqual(text, #"{"beat":5}"#)
        XCTAssertFalse(text.contains("5.0"))
    }

    func testSerializedSortsKeysAndKeepsSlashes() {
        // キーが少ないと、並べ替えなくても偶然この順になる。10 個で確かめる
        let keys = (0..<10).map { "k\($0)" }
        let v = JSONValue.object(Dictionary(uniqueKeysWithValues: keys.map { ($0, JSONValue.string("a/b")) }))
        let text = String(decoding: v.serialized(), as: UTF8.self)
        XCTAssertEqual(text, "{" + keys.map { "\"\($0)\":\"a/b\"" }.joined(separator: ",") + "}")
    }

    func testIntValueAcceptsIntegralValuesOnly() {
        XCTAssertEqual(JSONValue.int(5).intValue, 5)
        XCTAssertEqual(JSONValue.double(5.0).intValue, 5)
        XCTAssertNil(JSONValue.double(1.5).intValue)
        XCTAssertNil(JSONValue.double(1e30).intValue)
        XCTAssertNil(JSONValue.string("5").intValue)
    }

    func testTypedAccessorsReturnNilForOtherTypes() {
        XCTAssertEqual(JSONValue.string("s").stringValue, "s")
        XCTAssertNil(JSONValue.int(1).stringValue)
        XCTAssertEqual(JSONValue.bool(true).boolValue, true)
        XCTAssertEqual(JSONValue.array([.null]).arrayValue, [.null])
        XCTAssertNil(JSONValue.null.arrayValue)
    }

    func testSubscriptOnNonObjectIsNil() {
        XCTAssertNil(JSONValue.int(1)["k"])
        XCTAssertNil(JSONValue.object(["k": .int(1)])["missing"])
    }

    func testFallbackHelpers() throws {
        let v = try parse(#"{"s":"x","n":3,"b":true,"arr":[1],"big":1e30}"#)
        XCTAssertEqual(v.string("s"), "x")
        XCTAssertEqual(v.string("n"), "", "型が違うと空")
        XCTAssertEqual(v.string("missing"), "")
        XCTAssertEqual(v.int("n"), 3)
        XCTAssertEqual(v.int("s", 7), 7, "型が違うと fallback")
        XCTAssertEqual(v.int("missing", 9), 9)
        XCTAssertEqual(v.int("big", 4), 4, "Int64 に入らない値は nil 扱いで fallback")
        XCTAssertTrue(v.bool("b"))
        XCTAssertFalse(v.bool("n"))
        XCTAssertFalse(v.bool("missing"))
        XCTAssertEqual(v.array("arr"), [.int(1)])
        XCTAssertEqual(v.array("missing"), [])
    }

    // MARK: - 要素の数の上限（文字列の外の [ { , を数える）

    private func parseLimited(_ text: String, max: Int) throws -> JSONValue {
        try JSONValue(parsing: Data(text.utf8), maxElements: max)
    }

    func testElementCountAcceptsExactlyTheLimitAndRejectsOneMore() throws {
        // [1,2,3] は [ と , を2つ = 3。ちょうどは通り、1超えは投げる
        XCTAssertEqual(try parseLimited("[1,2,3]", max: 3), .array([.int(1), .int(2), .int(3)]))
        XCTAssertThrowsError(try parseLimited("[1,2,3]", max: 2)) {
            XCTAssertEqual($0 as? JSONLimitError, .tooManyElements)
        }
    }

    func testElementCountCountsObjectsAndNestingToo() throws {
        // {"a":[[1]]} は { と [ と [ の3つ（, は無い）
        XCTAssertNotNil(try parseLimited(#"{"a":[[1]]}"#, max: 3))
        XCTAssertThrowsError(try parseLimited(#"{"a":[[1]]}"#, max: 2))
        // [[[]]] は3つ
        XCTAssertNotNil(try parseLimited("[[[]]]", max: 3))
        XCTAssertThrowsError(try parseLimited("[[[]]]", max: 2))
    }

    func testSymbolsInsideStringsAreNotCounted() throws {
        // 文字列の中の [ { , は数えない。外の [ と , だけで2
        let text = #"["[,{,", "b"]"#
        XCTAssertNotNil(try parseLimited(text, max: 2))
        XCTAssertThrowsError(try parseLimited(text, max: 1))
    }

    func testEscapedQuoteDoesNotEndTheString() throws {
        // "a\",[{" の \" は文字列を終えない。外の [ と , の2つ（文字列の中の , [ { は数えない）
        let text = #"["a\",[{", "b"]"#
        XCTAssertNotNil(try parseLimited(text, max: 2))
        XCTAssertThrowsError(try parseLimited(text, max: 1))
    }

    func testEscapedBackslashBeforeQuoteEndsTheString() throws {
        // "a\\" は \\ の後に " で終わる。その後の , と [ と外の [ で3
        let text = #"["a\\", [1]]"#
        XCTAssertNotNil(try parseLimited(text, max: 3))
        XCTAssertThrowsError(try parseLimited(text, max: 2))
    }

    func testDefaultLimitIsOneMillionElements() throws {
        // [ と , が 999,999 個で、合わせて 1,000,000（ちょうど・通る）
        let ok = "[" + String(repeating: "0,", count: 999_999) + "0]"
        XCTAssertEqual(try JSONValue(parsing: Data(ok.utf8)).arrayValue?.count, 1_000_000)
        // 1,000,001 個は投げる（JSONSerialization に渡す前に）
        let over = "[" + String(repeating: "0,", count: 1_000_000) + "0]"
        XCTAssertThrowsError(try JSONValue(parsing: Data(over.utf8))) {
            XCTAssertEqual($0 as? JSONLimitError, .tooManyElements)
        }
    }
}
