import IkesuCore
import XCTest

// 長押しのメニューの項目の並びと文言。K/TerminalLongPressMenu.kt:15-47 と K/ScreenActivity.kt:968-976 の該当行と比べる。
final class LongPressMenuTests: XCTestCase {
    private let actions: [LongPressItem] = [.doubleClick, .click, .rightClick, .paste, .sendPhoto, .sendFile, .showKeyboard]

    private func link(_ path: String, _ name: String, _ kind: String) -> DetectedMediaLink {
        DetectedMediaLink(range: 0..<path.utf16.count, raw: path, normalizedPath: path, displayName: name, kind: kind)
    }

    func testTextOnlyShowsPaneCopyAndTheActions() {
        let content = PressedTerminalContent(text: "abc", url: nil)
        XCTAssertEqual(LongPressMenu.items(for: content), [.paneText] + actions)
    }

    func testUrlUnderThePressShowsOpenAndCopyLink() {
        let content = PressedTerminalContent(text: "https://a.co/x", url: "https://a.co/x")
        XCTAssertEqual(LongPressMenu.items(for: content), [.openLink, .copyLink, .paneText] + actions)
    }

    func testMediaPathUnderThePressShowsOpenInAppAndCopyPath() {
        let html = link("/tmp/report.html", "report.html", "html")
        let content = PressedTerminalContent(text: "/tmp/report.html", url: nil, mediaLink: html, paneMediaLinks: [html])
        XCTAssertEqual(LongPressMenu.items(for: content), [.openMedia(html), .copyPath(html), .paneText] + actions)
    }

    func testTwoPanePathsShowTwoOpenItemsInOrder() {
        let first = link("/tmp/a.png", "a.png", "image")
        let second = link("/tmp/b.mp4", "b.mp4", "video")
        let content = PressedTerminalContent(text: "/tmp/a.png\n/tmp/b.mp4", url: nil,
                                             mediaLink: first, paneMediaLinks: [first, second])
        XCTAssertEqual(LongPressMenu.items(for: content), [.openMedia(first), .openMedia(second), .copyPath(first), .paneText] + actions)
    }

    func testBlankCopyTextHasNoPaneCopyItem() {
        let content = PressedTerminalContent(text: "   ", url: nil, copyText: "  ")
        XCTAssertEqual(LongPressMenu.items(for: content), actions)
    }

    func testTitlesMatchTheKotlinLabels() {
        let html = link("/tmp/a.html", "a.html", "html")
        let video = link("/tmp/a.mp4", "a.mp4", "video")
        let image = link("/tmp/a.png", "a.png", "image")
        XCTAssertEqual(LongPressMenu.title(.openMedia(html)), "📄 アプリ内で開く: a.html")
        XCTAssertEqual(LongPressMenu.title(.openMedia(video)), "🎬 アプリ内で開く: a.mp4")
        XCTAssertEqual(LongPressMenu.title(.openMedia(image)), "🖼 アプリ内で開く: a.png")
        XCTAssertEqual(LongPressMenu.title(.copyPath(image)), "パスをコピー: a.png")
        XCTAssertEqual(LongPressMenu.title(.openLink), "リンクを開く")
        XCTAssertEqual(LongPressMenu.title(.copyLink), "リンクをコピー")
        XCTAssertEqual(LongPressMenu.title(.paneText), "ペインの文字をコピー")
        XCTAssertEqual(LongPressMenu.title(.doubleClick), "ダブルクリック")
        XCTAssertEqual(LongPressMenu.title(.click), "クリック（1回）")
        XCTAssertEqual(LongPressMenu.title(.rightClick), "右クリック")
        XCTAssertEqual(LongPressMenu.title(.paste), "貼り付け")
        XCTAssertEqual(LongPressMenu.title(.sendPhoto), "写真を送る（カメラロール）")
        XCTAssertEqual(LongPressMenu.title(.sendFile), "ファイルを送る（ファイラー）")
        XCTAssertEqual(LongPressMenu.title(.showKeyboard), "キーボードを出す")
    }
}
