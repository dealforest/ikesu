import IkesuCore
import XCTest

/// Android 版の元のコード（TerminalPress.kt・CopyText.kt・MediaLinkFinder.kt）を動かして得た答えとの突き合わせ。
/// 入力は、条件を1つ壊した時に答えが変わる、一番短い物を機械で探した。行の右の注は、壊した条件。
/// 正規表現の `\s`・`\d` は、Android の実機と同じく Unicode で見た答え。`+` だけは、設計のとおり空白にしない。
final class AndroidParityTests: XCTestCase {
    private static func link(_ lower: Int, _ upper: Int, _ raw: String, _ path: String, _ name: String, _ kind: String) -> DetectedMediaLink {
        DetectedMediaLink(range: lower..<upper, raw: raw, normalizedPath: path, displayName: name, kind: kind)
    }

    private struct Press {
        let cols: Int, rows: Int, preserve: Bool, col: Int, row: Int, screen: String
        let text: String, url: String?, copyText: String
        let mediaLink: DetectedMediaLink?, paneMediaLinks: [DetectedMediaLink]
    }

    private static let mediaCases: [(text: String, links: [DetectedMediaLink])] = [
        ("[](/]/..htm)", [link(0, 12, "/]/..htm", "/]/..htm", "..htm", "html")]),   // Markdown と重なる物を捨てない
        ("[](/]/a.png)", [link(0, 12, "/]/a.png", "/]/a.png", "a.png", "image")]),   // Markdown と重なる物を捨てない
        ("[](<[](<FILE:///.png>)", [link(8, 20, "FILE:///.png", "/.png", ".png", "image")]),   // Markdown の後の続ける位置
        ("[](<[](<file:///.gif>)", [link(8, 20, "file:///.gif", "/.gif", ".gif", "image")]),   // Markdown の後の続ける位置
        ("/\u{0}.png", []),   // NUL の入ったパス
        ("file://.png", [link(5, 11, "//.png", "//.png", ".png", "image")]),   // file の名前が空でもよい
        ("/.PNG", []),   // パスの名前が空でもよい
        ("/図.webp[/図.webp", [link(0, 7, "/図.webp", "/図.webp", "図.webp", "image")]),   // 同じパスを2回出す
        ("/a.b.PNG /a.b.PNG", [link(0, 8, "/a.b.PNG", "/a.b.PNG", "a.b.PNG", "image")]),   // 同じパスを2回出す
        ("/..ogg[](/.gif)", [link(0, 6, "/..ogg", "/..ogg", "..ogg", "video"), link(6, 15, "/.gif", "/.gif", ".gif", "image")]),   // 重なりの右の境
        ("//.jpg[](/.PNG)", [link(0, 6, "//.jpg", "//.jpg", ".jpg", "image"), link(6, 15, "/.PNG", "/.PNG", ".PNG", "image")]),   // 重なりの右の境
        ("[](/.mp4)/%.gif", [link(0, 9, "/.mp4", "/.mp4", ".mp4", "video"), link(9, 15, "/%.gif", "/%.gif", "%.gif", "image")]),   // 重なりの左の境
        ("[](<file://localhost/.gif>)/図.ogg", [link(0, 27, "file://localhost/.gif", "/.gif", ".gif", "image"), link(27, 33, "/図.ogg", "/図.ogg", "図.ogg", "video")]),   // 重なりの左の境
        ("[](</.png>\"\")", []),   // 題の前の空白
    ]

    private static let copyCases: [(width: Int, rows: [String], text: String)] = [
        (4, ["│ h", "e"], "│ h\ne"),   // 前の行が表
        (4, ["  |", "  本"], "|\n本"),   // 前の行が表
        (4, ["  -", "  🎉"], "-\n🎉"),   // 絵文字の幅0
        (6, ["x.png", "🎉"], "x.png\n🎉"),   // 絵文字の幅0
        (12, ["//x", "foxébrown"], "//x foxébrown"),   // 行がいっぱいか
        (25, ["- /mp/long/path/file", "x.png"], "- /mp/long/path/file x.png"),   // 行がいっぱいか
    ]

    private static let pressCases: [Press] = [
        Press(cols: 17, rows: 3, preserve: false, col: 2, row: 2, screen: "│https://a.b/aut││horize?code=tru││ex&client_id=1&│",
              text: "https://a.b/aut\nhorize?code=tru\nex&client_id=1&", url: "https://a.b/authorize?code=truex&client_id=1&", copyText: "https://a.b/authorize?code=truex&client_id=1&",
              mediaLink: nil, paneMediaLinks: []),   // code=true の終わり
        Press(cols: 12, rows: 5, preserve: true, col: 7, row: 3, screen: "│https://a.│\n│b/oauth/au│\n│thorize?co│\n│de=truex&c│\n│lient_id=1│",
              text: "https://a.\nb/oauth/au\nthorize?co\nde=truex&c\nlient_id=1", url: "https://a.b/oauth/authorize?code=truex&client_id=1", copyText: "https://a.b/oauth/authorize?code=truex&client_id=1",
              mediaLink: nil, paneMediaLinks: []),   // code=true の終わり
        Press(cols: 13, rows: 3, preserve: true, col: 8, row: 1, screen: "│http://x.i │\n│ob=&a2%b&  │\n│=%ca=2%b/2 │",
              text: "http://x.i\nob=&a2%b&\n=%ca=2%b/2", url: "http://x.i", copyText: "http://x.iob=&a2%b&=%ca=2%b/2",
              mediaLink: nil, paneMediaLinks: []),   // そろった行の数
        Press(cols: 17, rows: 3, preserve: true, col: 9, row: 2, screen: "│   http://x    │\n│   .io%a2b     │\n│   /b&2/=cb    │",
              text: "   http://x\n   .io%a2b\n   /b&2/=cb", url: nil, copyText: "http://x.io%a2b/b&2/=cb",
              mediaLink: nil, paneMediaLinks: []),   // そろった行の数
        Press(cols: 31, rows: 2, preserve: false, col: 15, row: 1, screen: "//.htm[<./%.PNG //-..mov(<./.b.PNG",
              text: "//.htm[<./%.PNG //-..mov(<./.b.\nPNG", url: nil, copyText: "//.htm[<./%.PNG //-..mov(<./.b.PNG",
              mediaLink: link(9, 15, "/%.PNG", "/%.PNG", "%.PNG", "image"), paneMediaLinks: [link(9, 15, "/%.PNG", "/%.PNG", "%.PNG", "image"), link(0, 6, "//.htm", "//.htm", ".htm", "html"), link(16, 24, "//-..mov", "//-..mov", "-..mov", "video")]),   // パスは3つまで
        Press(cols: 16, rows: 4, preserve: false, col: 1, row: 4, screen: "![x](</f.mp4> 't' )ef本ae.md~_..gif/a+ba..x..mov//.gif",
              text: "![x](</f.mp4> 't\n' )ef本ae.md~_..\ngif/a+ba..x..mov\n//.gif", url: nil, copyText: "![x](</f.mp4> 't ' )ef本ae.md~_.. gif/a+ba..x..mov //.gif",
              mediaLink: link(34, 53, "/a+ba..x..mov//.gif", "/a+ba..x..mov//.gif", ".gif", "image"), paneMediaLinks: [link(34, 53, "/a+ba..x..mov//.gif", "/a+ba..x..mov//.gif", ".gif", "image"), link(0, 20, "/f.mp4", "/f.mp4", "f.mp4", "video"), link(36, 49, "/a+ba..x..mov", "/a+ba..x..mov", "a+ba..x..mov", "video")]),   // パスは3つまで
        Press(cols: 6, rows: 3, preserve: false, col: 4, row: 2, screen: "├%5 ─┐││   │└────┘",
              text: "", url: nil, copyText: "",
              mediaLink: nil, paneMediaLinks: []),   // ペインの題
        Press(cols: 7, rows: 3, preserve: true, col: 3, row: 2, screen: "┌%│ ──┐\n│ h│t │\n┼─────┤",
              text: " h", url: nil, copyText: "h",
              mediaLink: nil, paneMediaLinks: []),   // ペインの題
        Press(cols: 12, rows: 3, preserve: false, col: 11, row: 2, screen: "├ %1 ─┼ ZOO┤│     │    │┼─────└────┼",
              text: "", url: nil, copyText: "",
              mediaLink: nil, paneMediaLinks: []),   // 下の罫線
        Press(cols: 16, rows: 3, preserve: false, col: 7, row: 2, screen: "├ 🔔 %3 ───────┐│http│//例?q=  │┼───────────あ─┼",
              text: "//例?q=", url: nil, copyText: "//例?q=",
              mediaLink: nil, paneMediaLinks: []),   // 下の罫線
        Press(cols: 11, rows: 5, preserve: true, col: 4, row: 5, screen: "│http://x │\n│.io%acc= │\n│aaca/c%= │\n│aa&/2/b  │\n│ca/=%&b/ │",
              text: "http://x\n.io%acc=\naaca/c%=\naa&/2/b\nca/=%&b/", url: nil, copyText: "http://x.io%acc=aaca/c%=aa&/2/bca/=%&b/",
              mediaLink: nil, paneMediaLinks: []),   // 使った行の外
        Press(cols: 11, rows: 6, preserve: false, col: 2, row: 6, screen: "│http://  ││ab.c=2=  ││&cc/&//  ││/%bbaba  ││%b/a&%   ││/=%c2c   │",
              text: "http://\nab.c=2=\n&cc/&//\n/%bbaba\n%b/a&%\n/=%c2c", url: nil, copyText: "http://ab.c=2=&cc/&///%bbaba%b/a&%/=%c2c",
              mediaLink: nil, paneMediaLinks: []),   // 使った行の外
        Press(cols: 14, rows: 5, preserve: true, col: 3, row: 2, screen: "│http://a    │\n│bcdefghi    │\n│bcdefghijk  │\n│x           │\n│            │",
              text: "http://a\nbcdefghi\nbcdefghijk\nx", url: nil, copyText: "http://abcdefghibcdefghijk\nx",
              mediaLink: nil, paneMediaLinks: []),   // 同じ幅の行の次が、もっと長い
        Press(cols: 14, rows: 4, preserve: true, col: 3, row: 2, screen: "│http://a    │\n│bcdefghi    │\n│bcde        │\n│            │",
              text: "http://a\nbcdefghi\nbcde", url: "http://abcdefghibcde", copyText: "http://abcdefghibcde",
              mediaLink: nil, paneMediaLinks: []),   // 同じ幅の行の次が短い（つなぐ）
        Press(cols: 11, rows: 1, preserve: true, col: 11, row: 1, screen: "\n(",
              text: "(", url: nil, copyText: "(",
              mediaLink: nil, paneMediaLinks: []),   // 多い行は後ろを取る
        Press(cols: 27, rows: 1, preserve: true, col: 27, row: 1, screen: "\nf",
              text: "f", url: nil, copyText: "f",
              mediaLink: nil, paneMediaLinks: []),   // 多い行は後ろを取る
        Press(cols: 6, rows: 3, preserve: true, col: 2, row: 2, screen: "┌ %1 ┐\n│ │\n┼────┤",
              text: "", url: nil, copyText: "",
              mediaLink: nil, paneMediaLinks: []),   // 左右の壁
        Press(cols: 6, rows: 3, preserve: true, col: 3, row: 2, screen: "┼ %1 ┤\n│ h\n┴────┤",
              text: "h", url: nil, copyText: "h",
              mediaLink: nil, paneMediaLinks: []),   // 左右の壁
        Press(cols: 16, rows: 1, preserve: true, col: 16, row: 1, screen: "b](\u{3000}<//é.f.jpg ",
              text: "<//é.f.jpg", url: nil, copyText: "<//é.f.jpg",
              mediaLink: nil, paneMediaLinks: [link(1, 10, "//é.f.jpg", "//é.f.jpg", "é.f.jpg", "image")]),   // 押した所の右端
        Press(cols: 25, rows: 1, preserve: true, col: 25, row: 1, screen: "│ c本語[x](\u{3000}<~/a.b.webp ",
              text: "<~/a.b.webp", url: nil, copyText: "<~/a.b.webp",
              mediaLink: nil, paneMediaLinks: [link(1, 11, "~/a.b.webp", "~/a.b.webp", "a.b.webp", "image")]),   // 押した所の右端
        Press(cols: 7, rows: 1, preserve: true, col: 1, row: 1, screen: "./f.jpg",
              text: "./f.jpg", url: nil, copyText: "./f.jpg",
              mediaLink: nil, paneMediaLinks: [link(1, 7, "/f.jpg", "/f.jpg", "f.jpg", "image")]),   // 押した所の左端
        Press(cols: 32, rows: 1, preserve: true, col: 26, row: 1, screen: "<file://host/図 1.🎉図.PNG/..jpg",
              text: "1.🎉図.PNG/..jpg", url: nil, copyText: "1.🎉図.PNG/..jpg",
              mediaLink: nil, paneMediaLinks: [link(9, 15, "/..jpg", "/..jpg", "..jpg", "image")]),   // 押した所の左端
        Press(cols: 19, rows: 2, preserve: false, col: 16, row: 1, screen: "be日 //d//図.jpgFILE",
              text: "be日 //d//図.jpgFIL\nE", url: nil, copyText: "be日 //d//図.jpgFILE",
              mediaLink: nil, paneMediaLinks: []),   // 拡張子の長さ
        Press(cols: 7, rows: 8, preserve: false, col: 4, row: 8, screen: "[図] (\u{3000}/a.png/%20/図.html> 't' )/tmp/図.PNGaex)",
              text: "[図] (\n\u{3000}/a.pn\ng/%20/\n図.html\n> 't' )\n/tmp/図\n.PNGaex\n)", url: nil, copyText: "[図] ( /a.pn g/%20/図.html\n> 't' ) /tmp/図.PNGaex)",
              mediaLink: nil, paneMediaLinks: [link(13, 24, "/%20/図.html", "/%20/図.html", "図.html", "html")]),   // 拡張子の長さ
        Press(cols: 6, rows: 2, preserve: false, col: 4, row: 2, screen: "│file│┼────┼",
              text: "file\n────", url: nil, copyText: "file\n────",
              mediaLink: nil, paneMediaLinks: []),   // 次の行が表
        Press(cols: 6, rows: 2, preserve: false, col: 4, row: 2, screen: "│http││────┼",
              text: "http\n────", url: nil, copyText: "http\n────",
              mediaLink: nil, paneMediaLinks: []),   // 次の行が表
        Press(cols: 6, rows: 3, preserve: true, col: 5, row: 3, screen: "│/Use│\n│ /tm│\n│.png│",
              text: "/Use\n /tm\n.png", url: nil, copyText: "/Use\n /tm\n.png",
              mediaLink: link(6, 13, "/tm.png", "/tm.png", "tm.png", "image"), paneMediaLinks: [link(6, 13, "/tm.png", "/tm.png", "tm.png", "image")]),   // 次の行の頭が空白
        Press(cols: 13, rows: 2, preserve: false, col: 13, row: 2, screen: "/.jpeg> 't' ! (\"tfi]/f.mp4",
              text: "/.jpeg> 't' !\n (\"tfi]/f.mp4", url: nil, copyText: "/.jpeg> 't' !\n (\"tfi]/f.mp4",
              mediaLink: link(21, 27, "/f.mp4", "/f.mp4", "f.mp4", "video"), paneMediaLinks: [link(21, 27, "/f.mp4", "/f.mp4", "f.mp4", "video")]),   // 次の行の頭が空白
        Press(cols: 18, rows: 2, preserve: false, col: 14, row: 1, screen: "b.本/日本日d「http://1.2.3.4:80/a/x)4",
              text: "b.本/日本日d「http\n://1.2.3.4:80/a/x)", url: "http://1.2.3.4:80/a/x", copyText: "b.本/日本日d「http ://1.2.3.4:80/a/x)",
              mediaLink: nil, paneMediaLinks: []),   // 続くのは最後の URL だけ
        Press(cols: 19, rows: 2, preserve: false, col: 16, row: 2, screen: " d語e本cf日f日日hps:/a.bhttps://a://例=",
              text: " d語e本cf日f日日hps\n:/a.bhttps://a://例", url: "https://a://", copyText: " d語e本cf日f日日hps\n:/a.bhttps://a://例",
              mediaLink: nil, paneMediaLinks: []),   // 続くのは最後の URL だけ
        Press(cols: 1, rows: 2, preserve: true, col: 1, row: 2, screen: "日",
              text: "", url: nil, copyText: "",
              mediaLink: nil, paneMediaLinks: []),   // 行の番号を保つ
        Press(cols: 4, rows: 2, preserve: true, col: 4, row: 2, screen: "/語日",
              text: "", url: nil, copyText: "",
              mediaLink: nil, paneMediaLinks: []),   // 行の番号を保つ
        Press(cols: 7, rows: 2, preserve: false, col: 4, row: 1, screen: "🎉🎉 http://a",
              text: "🎉🎉 ht\ntp://a", url: "http://a", copyText: "🎉🎉 ht tp://a",
              mediaLink: nil, paneMediaLinks: []),   // 近くの幅 1
        Press(cols: 17, rows: 1, preserve: true, col: 17, row: 1, screen: "🎉🎉 http://a.b",
              text: "http://a.b", url: "http://a.b", copyText: "http://a.b",
              mediaLink: nil, paneMediaLinks: []),   // 近くの幅 1
        Press(cols: 7, rows: 2, preserve: false, col: 3, row: 1, screen: "🎉🎉 http://1",
              text: "🎉🎉 ht\ntp://1", url: nil, copyText: "🎉🎉 ht tp://1",
              mediaLink: nil, paneMediaLinks: []),   // 近くの幅 3
        Press(cols: 24, rows: 1, preserve: true, col: 14, row: 1, screen: " 語ea\u{2003}HTTP://例-http://a",
              text: "HTTP://例-http://a", url: nil, copyText: "HTTP://例-http://a",
              mediaLink: nil, paneMediaLinks: []),   // 近くの幅 3
    ]

    func testMediaLinksMatchAndroid() {
        for c in Self.mediaCases { XCTAssertEqual(MediaLinkFinder.findAll(c.text), c.links, "入力: \(c.text.debugDescription)") }
    }

    func testCopyTextMatchesAndroid() {
        for c in Self.copyCases { XCTAssertEqual(CopyText.unwrap(rows: c.rows, width: c.width), c.text, "入力: \(c.width) \(c.rows)") }
    }

    func testPressedContentMatchesAndroid() {
        for c in Self.pressCases {
            let screen = TerminalScreenData.fromText(c.screen, cols: c.cols, rows: c.rows, preserveRowIndex: c.preserve)
            let expected = PressedTerminalContent(text: c.text, url: c.url, copyText: c.copyText, rawText: c.text,
                                                  mediaLink: c.mediaLink, paneMediaLinks: c.paneMediaLinks)
            XCTAssertEqual(TerminalPress.read(screen, col: c.col, row: c.row), expected, "入力: \(c.screen.debugDescription) \(c.col),\(c.row)")
        }
    }
}
