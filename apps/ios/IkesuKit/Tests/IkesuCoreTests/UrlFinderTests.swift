import Foundation
import IkesuCore
import XCTest

// Kotlin の VolumeNavTest.kt の UrlFinderTest（2組）の移し替え。入力と期待値は同じ。
// 位置は UTF-16 単位（Kotlin の添字と同じ）で比べる。
final class UrlFinderTests: XCTestCase {
    private func urls(_ text: String) -> [String] {
        UrlFinder.find(text).map { String(text[$0]) }
    }

    func testFullWidthParens() {
        XCTAssertEqual(urls("（https://x.com/a/pull/113）"), ["https://x.com/a/pull/113"])
    }

    func testStopsAtFullWidthPeriod() {
        XCTAssertEqual(urls("https://x.com/a。次"), ["https://x.com/a"])
    }

    func testStopsAtFullWidthParenThenKana() {
        XCTAssertEqual(urls("https://x.com/a）みたい"), ["https://x.com/a"])
    }

    func testBalancedParens() {
        XCTAssertEqual(urls("(https://en.wikipedia.org/wiki/Foo_(bar))"), ["https://en.wikipedia.org/wiki/Foo_(bar)"])
    }

    func testBalancedSquareBracketsStayAndExtraOnesGo() {
        XCTAssertEqual(urls("[https://x.com/a[1]]"), ["https://x.com/a[1]"])
        XCTAssertEqual(urls("https://x.com/a(1]"), ["https://x.com/a(1"])
        XCTAssertEqual(urls("https://x.com/(a).)*"), ["https://x.com/(a)"])
    }

    // 記号が長く続く本文でも固まらない（外すたびに数え直す書き方だと、この長さで1分を超える）
    func testManyTrailingBracketsAreFast() {
        let start = Date()
        XCTAssertEqual(urls("https://x.com/a" + String(repeating: ")", count: 100_000)), ["https://x.com/a"])
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    func testTrailingDot() {
        XCTAssertEqual(urls("https://x.com/a."), ["https://x.com/a"])
    }

    func testTrailingMixed() {
        XCTAssertEqual(urls("see \"https://x.com/a\"!?"), ["https://x.com/a"])
    }

    func testQueryAndFragment() {
        XCTAssertEqual(urls("https://x.com/?q=1&b=2#h"), ["https://x.com/?q=1&b=2#h"])
    }

    func testTwoUrls() {
        XCTAssertEqual(urls("見て http://a.example/x と、https://b.example/y。"), ["http://a.example/x", "https://b.example/y"])
    }

    func testNoScheme() {
        XCTAssertEqual(urls("example.com と https:// だけ"), [])
    }

    func testIpUrl() {
        XCTAssertEqual(urls("http://127.0.0.1:8080/x"), ["http://127.0.0.1:8080/x"])
    }

    func testTildePlusAt() {
        XCTAssertEqual(urls("https://x.com/~u/a+b@c"), ["https://x.com/~u/a+b@c"])
    }

    func testPercentEncoded() {
        XCTAssertEqual(urls("https://x.com/a%E3%81%82"), ["https://x.com/a%E3%81%82"])
    }

    func testMarkdownBold() {
        XCTAssertEqual(urls("**https://x.com/a**"), ["https://x.com/a"])
    }

    func testRangesAreUTF16Offsets() {
        // 「見て 」は UTF-16 で3単位。範囲の位置も UTF-16 で比べる（Kotlin の IntRange と同じ）。
        let text = "見て http://a.example/x と"
        let ranges = UrlFinder.find(text)
        XCTAssertEqual(ranges.count, 1)
        let r = NSRange(ranges[0], in: text)
        XCTAssertEqual(r.location, 3)
        XCTAssertEqual(r.length, "http://a.example/x".utf16.count)
    }

    func testEmptyAndUrlWithoutHostIsNotReported() {
        XCTAssertEqual(urls(""), [])
        // 「https://」の後が英数字でないものは、どこで切っても URL にならない。
        XCTAssertEqual(urls("https://.x"), [])
        XCTAssertEqual(urls("https://)"), [])
    }

    func testCombiningMarkAfterClosingParenStillStrips() {
        // 閉じ括弧の直後に結合文字。Kotlin は「)」を見て、対にならないので除く。
        XCTAssertEqual(urls("https://x.com/a)\u{0301} 次"), ["https://x.com/a"])
    }

    func testCombiningMarkAfterPeriodStillStrips() {
        XCTAssertEqual(urls("https://x.com/a.\u{0301}次"), ["https://x.com/a"])
    }
}
