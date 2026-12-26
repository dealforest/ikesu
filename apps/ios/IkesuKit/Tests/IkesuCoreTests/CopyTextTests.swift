import IkesuCore
import XCTest

// Kotlin の CopyTextTest.kt（12本）の移し替え。入力と期待値は同じ。
final class CopyTextTests: XCTestCase {
    func testJapaneseSentenceWrappedByThePaneComesBackAsOneLine() {
        // 幅 24 マス、字下げ 2 のペインに、AI が全角の文を折り返して描いた形。
        let rows = [
            "  同じ 4 vCPU VM 1台（並",
            "  列分散なし）での pass を",
            "  短くしました。",
        ]
        XCTAssertEqual(CopyText.unwrap(rows: rows, width: 24), "同じ 4 vCPU VM 1台（並列分散なし）での pass を短くしました。")
    }

    func testLatinWordsWrappedAtASpaceGetTheSpaceBack() {
        let rows = [
            "    run `npm run",
            "    pass` again",
        ]
        // "pass`" (5) would not fit after "    run `npm run" (16) in 20 columns: it was wrapped.
        XCTAssertEqual(CopyText.unwrap(rows: rows, width: 20), "run `npm run pass` again")
    }

    func testShortLinesBlankLinesAndListItemsKeepTheirBreaks() {
        let rows = [
            "  ▼ 次やること",
            "  1. 最終の確認をして、ui-live へ統合",
            "     する",
            "  2. 手元の mini へ移す",
            "",
            "  おわり",
        ]
        XCTAssertEqual(CopyText.unwrap(rows: rows, width: 36), "▼ 次やること\n1. 最終の確認をして、ui-live へ統合する\n2. 手元の mini へ移す\n\nおわり")
    }

    func testALineThatEndedEarlyIsNotJoinedToTheNext() {
        XCTAssertEqual(CopyText.unwrap(rows: ["  短い行", "  次の行"], width: 40), "短い行\n次の行")
    }

    func testAUrlCutByTheWidthJoinsWithoutASpace() {
        XCTAssertEqual(CopyText.unwrap(rows: ["https://a.co", "/x"], width: 12), "https://a.co/x")
        XCTAssertEqual(CopyText.unwrap(rows: ["see https://example", ".com/a/b/c/d"], width: 19), "see https://example.com/a/b/c/d")
    }

    func testRowsInsideACodeFenceAndAUrlOverThreeRows() {
        let code = ["```", "val x = 1", "val y = 2", "val z = 3", "```", "あと"]
        XCTAssertEqual(CopyText.unwrap(rows: code, width: 9), code.joined(separator: "\n"))
        XCTAssertEqual(CopyText.unwrap(rows: ["https://exa", "mple.com/aa", "aa/bbbb/cc"], width: 11), "https://example.com/aaaa/bbbb/cc")
    }

    func testTablesCodeFencesAndMarkdownMarkersKeepTheirBreaks() {
        let table = ["| a    | b    |", "| 1    | 2    |"]
        XCTAssertEqual(CopyText.unwrap(rows: table, width: 15), table.joined(separator: "\n"))
        let fence = ["```kotlin", "val x = 1"]
        XCTAssertEqual(CopyText.unwrap(rows: fence, width: 9), fence.joined(separator: "\n"))
        XCTAssertEqual(CopyText.unwrap(rows: ["長い行がちょうどここで終わる", "+ 項目", "> 引用"], width: 28), "長い行がちょうどここで終わる\n+ 項目\n> 引用")
    }

    func testADifferentIndentStartsANewLine() {
        let rows = ["  あいうえおかきくけこさしすせそ", "      コードの行"]
        XCTAssertEqual(CopyText.unwrap(rows: rows, width: 32), "あいうえおかきくけこさしすせそ\n    コードの行")
    }

    func testAFilePathWrappedAtItsSlashesJoinsWithoutSpaces() {
        // Codex breaks a long path after a '/' and indents every row.
        let rows = [
            "  試聴ページ",
            "",
            "  /Users/me/src/poster/",
            "  face/見本の資料Assets/voice/demo18-acting/",
            "  Demo18-Acting.html",
        ]
        let text = CopyText.unwrap(rows: rows, width: 46)
        XCTAssertEqual(text, "試聴ページ\n\n/Users/me/src/poster/face/見本の資料Assets/voice/demo18-acting/Demo18-Acting.html")
        XCTAssertEqual(MediaLinkFinder.findAll(text).map { $0.normalizedPath },
                       ["/Users/me/src/poster/face/見本の資料Assets/voice/demo18-acting/Demo18-Acting.html"])
    }

    func testAFilePathCutAtTheLastColumnJoinsWithoutASpace() {
        XCTAssertEqual(CopyText.unwrap(rows: ["/Users/me/out/long-na", "me.html"], width: 21), "/Users/me/out/long-name.html")
    }

    func testWordsAfterAFinishedPathStillGetTheirSpace() {
        // The row reached the last column, but the path already ended with its extension.
        XCTAssertEqual(CopyText.unwrap(rows: ["see /tmp/a.png", "and more"], width: 14), "see /tmp/a.png and more")
        // A path that ended early, not at a '/' and not at the last column, is followed by a word.
        XCTAssertEqual(CopyText.unwrap(rows: ["open /tmp/dir then", "run it now"], width: 20), "open /tmp/dir then run it now")
    }

    // 境目: 折り返すのは、最初の語が「入らない」ときだけ。ちょうど入るなら折り返さない。
    func testWrapOnlyWhenTheFirstWordDoesNotFitExactly() {
        // 字下げ 2 + "abcdef"（8 マス）+ 空白 1 + "gh"（2 マス）= 11 マス。
        XCTAssertEqual(CopyText.unwrap(rows: ["  abcdef", "  gh"], width: 11), "abcdef\ngh")
        XCTAssertEqual(CopyText.unwrap(rows: ["  abcdef", "  gh"], width: 10), "abcdef gh")
    }

    // 追加: 結合文字が行末の直後にある行でも、字下げと折り返しの判定が崩れない（幅は結合文字を0として数える）。
    // 全角の数字の箇条書きと、全角の空白で区切ったパス（Android の実機の \s・\d は Unicode）。
    func testWideDigitsAndWideSpacesCountLikeOnTheDevice() {
        XCTAssertEqual(CopyText.unwrap(rows: ["見る\u{3000}/tmp/abc", "defgh"], width: 14), "見る\u{3000}/tmp/abcdefgh")
        XCTAssertEqual(CopyText.unwrap(rows: ["abcdefghij", "１. klm"], width: 10), "abcdefghij\n１. klm")
        XCTAssertEqual(CopyText.unwrap(rows: ["１. abcdef", "   ghijk"], width: 10), "１. abcdef ghijk")
    }

    func testCombiningMarkAtTheRowEndDoesNotBreakTheJoin() {
        // 1行目は字下げを含めて14マス（結合文字は0）。「か」(2マス)は入らないので折り返し。結合文字の後ろには空白を入れない。
        XCTAssertEqual(CopyText.unwrap(rows: ["  あいうえお e\u{0301}", "  かきくけこ"], width: 15),
                       "あいうえお e\u{0301}かきくけこ")
    }
}
