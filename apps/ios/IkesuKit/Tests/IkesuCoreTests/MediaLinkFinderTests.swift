import Foundation
import IkesuCore
import XCTest

// Kotlin の MediaLinkFinderTest.kt（2本）の移し替え。入力と期待値は同じ。位置は UTF-16 単位。
final class MediaLinkFinderTests: XCTestCase {
    func testExtractsImagesVideosAndHtmlPathsIncludingFileUrlsTildeAndMarkdown() {
        let text = [
            "結果はこちら /Users/sample/Downloads/検証レポート.html。",
            "画像: `~/Desktop/screen_1.png`",
            "動画は [デモ動画](file:///Users/sample/tmp/%E5%8B%95%E7%94%BB.mp4) です。",
            "通常のテキスト /Users/sample/notes.txt は無視する。",
        ].joined(separator: "\n")

        let found = MediaLinkFinder.findAll(text)
        XCTAssertEqual(found.count, 3)
        XCTAssertEqual(found[0].normalizedPath, "/Users/sample/Downloads/検証レポート.html")
        XCTAssertEqual(found[0].kind, "html")
        XCTAssertEqual(found[1].normalizedPath, "~/Desktop/screen_1.png")
        XCTAssertEqual(found[1].kind, "image")
        XCTAssertEqual(found[2].normalizedPath, "/Users/sample/tmp/動画.mp4")
        XCTAssertEqual(found[2].kind, "video")
        XCTAssertEqual(found[2].displayName, "動画.mp4")
    }

    func testFindAtMatchesPressedCharacterRangeOnly() {
        let line = "確認: /Users/sample/out/report.html と /Users/sample/out/shot.png"
        let htmlIndex = (line as NSString).range(of: "report.html").location
        let hit = MediaLinkFinder.findAt(line, startOffset: htmlIndex, endOffset: htmlIndex + 1)
        XCTAssertEqual(hit?.normalizedPath, "/Users/sample/out/report.html")
        XCTAssertNil(MediaLinkFinder.findAt(line, startOffset: 0, endOffset: 2))
    }

    // 追加: file:// の「+」は空白にしない（パスとして正しいのは +）。%XX だけを復号する。
    func testFileUrlKeepsPlusAndDecodesPercentEscapes() {
        XCTAssertEqual(MediaLinkFinder.normalize("file:///tmp/a+b%20c.png"), "/tmp/a+b c.png")
        XCTAssertEqual(MediaLinkFinder.normalize("FILE://localhost/tmp/a.png"), "/tmp/a.png")
        XCTAssertNil(MediaLinkFinder.normalize("file://example.com/tmp/a.png"))
        XCTAssertNil(MediaLinkFinder.normalize("file:///tmp/a%ZZ.png"))
    }

    func testKindOfIsCaseInsensitiveAndNormalizeNeedsAMediaExtension() {
        XCTAssertEqual(MediaLinkFinder.kindOf("/tmp/A.PNG"), "image")
        XCTAssertEqual(MediaLinkFinder.kindOf("/tmp/b.HTM"), "html")
        XCTAssertEqual(MediaLinkFinder.kindOf("/tmp/c.ogg"), "video")
        XCTAssertEqual(MediaLinkFinder.kindOf("/tmp/d.txt"), "")
        XCTAssertNil(MediaLinkFinder.normalize("/tmp/d.txt"))
        XCTAssertNil(MediaLinkFinder.normalize("relative/a.png"))
    }

    func testMarkdownTitleIsIgnoredAndPathIsKept() {
        let found = MediaLinkFinder.findAll("see [x](/tmp/a.png \"title\") now")
        XCTAssertEqual(found.map { $0.normalizedPath }, ["/tmp/a.png"])
    }

    // 追加: <…> の形。空白の入ったパスを書ける、ただ1つの形。範囲は [ から ) まで。
    func testMarkdownAngleBracketsKeepAPathWithSpaces() {
        let found = MediaLinkFinder.findAll("[図](</Users/a/図 1.png>) と [x](</tmp/b.png> \"題\")")
        XCTAssertEqual(found.map { $0.normalizedPath }, ["/Users/a/図 1.png", "/tmp/b.png"])
        XCTAssertEqual(found.map { $0.raw }, ["/Users/a/図 1.png", "/tmp/b.png"])
        XCTAssertEqual(found.map { $0.displayName }, ["図 1.png", "b.png"])
        XCTAssertEqual(found.map { $0.range }, [0..<23, 26..<47])
        XCTAssertEqual(MediaLinkFinder.findAll("[図](</Users/a/図 1.png)").count, 0)      // 閉じる > が無い
    }

    // 追加: 全角の空白・改行しない空白も、パスの区切り（Android の実機の \\s は Unicode）。
    func testWideSpacesEndAPath() {
        let found = MediaLinkFinder.findAll("/tmp/a.png\u{3000}を見る ~/b.mp4\u{A0}x")
        XCTAssertEqual(found.map { $0.normalizedPath }, ["/tmp/a.png", "~/b.mp4"])
        XCTAssertEqual(found.map { $0.range }, [0..<10, 15..<22])
        XCTAssertEqual(MediaLinkFinder.findAll("[x](\u{3000}/tmp/a.png\u{3000})").map { $0.range }, [0..<17])
        XCTAssertEqual(MediaLinkFinder.findAll("図\u{3000}/tmp/a\u{3000}b.png").count, 0)
        XCTAssertEqual(MediaLinkFinder.findAll("file:///tmp/a\u{3000}b.png").count, 0)
    }

    // 記号の直後に結合文字・制御文字・幅0の文字がある入力。Kotlin と同じ: 拡張子の直後が区切りでなければ拾わない。
    func testCombiningOrControlAfterExtensionIsNotAPath() {
        XCTAssertEqual(MediaLinkFinder.findAll("/tmp/a.png\u{0301}").count, 0)
        XCTAssertEqual(MediaLinkFinder.findAll("/tmp/a.png\u{0007}").count, 0)
        XCTAssertEqual(MediaLinkFinder.findAll("/tmp/a.png\u{200B}").count, 0)
    }

    // 記号の直前に制御文字・結合文字がある入力。制御文字は区切りではないので、パスの始まりの直前でだけ拾う。
    func testControlBeforeSlashStartsThePathAndCombiningMarkStaysInIt() {
        XCTAssertEqual(MediaLinkFinder.findAll("\u{0007}/tmp/a.png").map { $0.normalizedPath }, ["/tmp/a.png"])
        // Kotlin と同じ: 幅0の文字はパスの中に残る（パスの一部として扱う）。
        XCTAssertEqual(MediaLinkFinder.findAll("/tmp/a\u{200B}.png").map { $0.normalizedPath }, ["/tmp/a\u{200B}.png"])
    }

    // 同じ記号が10万個続く入力（2秒以内）。括弧・角括弧・スラッシュの連続で、2次の時間にならないこと。
    func testLongSymbolRunsAreLinear() {
        let n = 100_000
        let started = Date()
        XCTAssertEqual(MediaLinkFinder.findAll(String(repeating: "/", count: n)).count, 0)
        XCTAssertEqual(MediaLinkFinder.findAll(String(repeating: "[", count: n)).count, 0)
        XCTAssertEqual(MediaLinkFinder.findAll(String(repeating: "(", count: n)).count, 0)
        // 角括弧の連続の後ろに Markdown のリンクが1つ。どの「[」からも同じリンクに当たり、1つだけ残る。
        let markdown = String(repeating: "[", count: n) + "](/a.png)"
        XCTAssertEqual(MediaLinkFinder.findAll(markdown).map { $0.normalizedPath }, ["/a.png"])
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.0)
    }
}
