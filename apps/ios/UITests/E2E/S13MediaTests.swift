import UIKit
import XCTest

/// S13 ファイルを送る・メディアを開く（設計 9.3 の S13・手順の表の S13）。iPhone と iPad の両方で流す。
/// 初めの状態: A に登録済み。本文に画像のパス（A の HOME の PNG）を書いた判断待ち1件。A の HOME に HTML のファイル。
/// シミュレータの「ファイル」の「この iPhone 内」に `s13-upload` の付く1つを置いてから流す（E1 の段取りが置く。手では `Fixtures` の外）。
/// 写真は、新しいシミュレータに初めから入っている1枚目を選ぶ。
@MainActor
final class S13MediaTests: E2ECase {
    private var fixtures: Fixtures {
        Fixtures(bridge: bridge, directory: e2eDirectory)
    }

    /// 入力欄の案内が「送れるとき」の文（ScreenStatus.inputPlaceholder。設計 6.7）
    private let sendablePlaceholder = "ここに打って Enter で送る（空で Enter は改行を送る）"

    func testS13FilesAndMedia() throws {
        let f = fixtures
        try f.resetHost()
        // 画像と HTML は、判断待ちを出す前に PC の HOME に置く（本文の @HOME@/s13.png を読めるように）
        let png = try f.bridge.run(["put", "A", "s13", "png"])
        XCTAssertEqual(png.rc, 0, "画像を置けない: \(png.err)")
        let html = try f.bridge.run(["put", "A", "s13", "html"])
        XCTAssertEqual(html.rc, 0, "HTML を置けない: \(html.err)")
        try f.setBiometry(.approve)
        let app = f.launchFresh()
        try f.registerA(app: app)
        try f.ask("s13")
        waitForScreenReady(app)

        // 1: ベル → 行 → 画像の行があるのを見る
        openDecision(app, title: "S13 画像")
        let media = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "decisions.media.")).firstMatch
        XCTAssertTrue(media.waitForExistence(timeout: 15), "本文のパスから、画像の行が出ない")

        // 2: 画像の行を押し、画像が出たのを見る（パネルの上のビューア）
        media.tap()
        let image = app.descendants(matching: .any)["viewer.image"]
        XCTAssertTrue(image.waitForExistence(timeout: 30) && image.isHittable, "画像が出ない（取得に失敗して、表示できませんでしたの文だけになっている）")

        // 3: ビューアを閉じる → 詳細は残っている（閉じると、パネルと詳細も閉じる、ではない）
        app.descendants(matching: .any)["viewer.close"].tap()
        XCTAssertTrue(waitUntil(within: 10) { !image.exists }, "ビューアが閉じない")
        let body = app.descendants(matching: .any)["decisions.body"]
        XCTAssertTrue(waitUntil(within: 10) { body.exists && body.isHittable }, "ビューアを閉じた後、詳細が残っていない")

        // 4: パネルを閉じ、HTML のパスを画面いっぱいに出す（60 行）。PC 側の HOME に、印（s13.done）を作ってから終わる
        closePanel(app)
        waitForScreenReady(app)
        typeLine(app, #"yes "$HOME/s13.html" | head -60; touch "$HOME/s13.done""#)
        let keyboardHide = app.descendants(matching: .any)["screen.keyboard.hide"]
        if keyboardHide.waitForExistence(timeout: 5), keyboardHide.isHittable { keyboardHide.tap() }
        // 出し終わったことを、PC 側の印で見る（決まった時間は待たない）
        XCTAssertTrue(waitUntilReadable(f, within: 60, "s13.done"), "HTML のパスを出し終わった印（s13.done）が PC に無い")

        // 5: 端末の真ん中を長押し →「アプリ内で開く」
        let terminal = app.descendants(matching: .any)["screen.terminal"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 10), "端末（screen.terminal）が無い")
        terminal.press(forDuration: 1.2)
        let openInApp = app.descendants(matching: .any)["termMenu.openInApp"]
        XCTAssertTrue(openInApp.waitForExistence(timeout: 10) && openInApp.isHittable, "「アプリ内で開く」が出ない（パスの上の長押し）")
        openInApp.tap()

        // 6: HTML の決まった文字を読んで、閉じる → 端末とベルが戻る
        let htmlMarker = app.webViews.staticTexts["IKESU-HTML-OK"]
        XCTAssertTrue(htmlMarker.waitForExistence(timeout: 30), "HTML の決まった文字（IKESU-HTML-OK）が読めない（表示できませんでした、だけになっている）")
        app.descendants(matching: .any)["viewer.close"].tap()
        let bell = app.descendants(matching: .any)["screen.bell"]
        XCTAssertTrue(waitUntil(within: 15) { bell.exists && bell.isHittable }, "HTML を閉じた後、ベルが押せない")

        // 7: 追加のキーの段を開く（📎 は出し入れする段にある。段は初めは閉じている）
        let handle = app.descendants(matching: .any)["screen.keys.handle"]
        XCTAssertTrue(handle.waitForExistence(timeout: 10), "キーの段の取っ手（screen.keys.handle）が無い")
        handle.tap()
        let attach = app.descendants(matching: .any)["screen.key.📎"]
        XCTAssertTrue(waitUntil(within: 10) { attach.exists && attach.isHittable }, "📎 が押せない（段が開かない）")

        // 8: 📎 →「ファイル（ファイラー）」
        attach.tap()
        let fileItem = app.descendants(matching: .any)["screen.attach.file"]
        XCTAssertTrue(fileItem.waitForExistence(timeout: 10), "📎 の「ファイル（ファイラー）」が出ない（識別子 screen.attach.file が無い）")
        fileItem.tap()

        // 9: シミュレータの「ファイル」の1つを選ぶ（別プロセス）
        pickUploadFile(app)

        // 10: 保存の帯（「A に保存しました」とパス）
        let saved = app.descendants(matching: .any)["screen.saved"]
        XCTAssertTrue(saved.waitForExistence(timeout: 60), "保存の帯（screen.saved）が出ない")
        XCTAssertTrue(saved.label.contains("A に保存しました"), "保存の帯の文が違う: \(saved.label)")
        let savedFile = try f.bridge.run(["read", "A", "s13-upload.txt"])
        XCTAssertEqual(savedFile.rc, 0, "PC に届いていない: \(savedFile.err)")
        let firstSaved = saved.label

        // 11: 📎 →「写真（カメラロール）」→ 写真の1枚目。2つ目のファイルが PC にでき、大きさが 0 でない
        let attachAgain = app.descendants(matching: .any)["screen.key.📎"]
        XCTAssertTrue(waitUntil(within: 10) { attachAgain.exists && attachAgain.isHittable }, "📎 が押せない（2回目）")
        attachAgain.tap()
        let photoItem = app.descendants(matching: .any)["screen.attach.photo"]
        XCTAssertTrue(photoItem.waitForExistence(timeout: 10), "📎 の「写真（カメラロール）」が出ない（識別子 screen.attach.photo が無い）")
        photoItem.tap()
        let photo = app.images.matching(identifier: "PXGGridLayout-Info").firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 30), "写真を選ぶ画面の1枚目が出ない")
        photo.tap()
        XCTAssertTrue(waitUntil(within: 60) { saved.exists && saved.label.contains("保存しました") && saved.label != firstSaved },
                      "写真を送った後、保存の帯が2つ目の保存に替わらない: \(saved.label)")
    }

    /// S14 HTML が外へ通信しない（iPhone）。通信のしかたを全部試す HTML を1つ開き、最後の印まで進んだのを読む。
    /// 開く前に数えた要求の数（http-requests）と、印が出てから 2 秒たつまでの要求の数が同じ。
    /// 「2 秒」は、設計 7.2 の決めた窓（通信が遅れて届く分を待つ）。状態の印が無い待ちなので、窓そのものを時間で決める。
    /// 上限は、60 行の出力（印が 14 段で、1 段ごとに 300 ミリ秒の間を置く）と、窓の 2 秒。合わせて 60 秒の中に収まる。
    func testS14HtmlDoesNotCallOut() throws {
        let f = fixtures
        try f.resetHost()
        try f.setBiometry(.approve)
        let app = f.launchFresh()
        try f.registerA(app: app)
        let put = try f.bridge.run(["put", "A", "s14", "html-probe-all"])
        XCTAssertEqual(put.rc, 0, "S14 の HTML を置けない: \(put.err)")
        waitForScreenReady(app)

        // 1: HTML のパスを画面いっぱいに出し（60 行）、真ん中を長押し →「アプリ内で開く」
        typeLine(app, #"yes "$HOME/s14.html" | head -60; touch "$HOME/s14.done""#)
        XCTAssertTrue(waitUntilReadable(f, within: 60, "s14.done"), "HTML のパスを出し終わった印（s14.done）が PC に無い")
        let before = try requestCount(f)
        let terminal = app.descendants(matching: .any)["screen.terminal"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 10), "端末（screen.terminal）が無い")
        terminal.press(forDuration: 1.2)
        let openInApp = app.descendants(matching: .any)["termMenu.openInApp"]
        XCTAssertTrue(openInApp.waitForExistence(timeout: 10) && openInApp.isHittable, "「アプリ内で開く」が出ない")
        openInApp.tap()

        // 2: 画面の印が、最後まで進んだのを読む（アクセシビリティから）
        let end = app.webViews.staticTexts["IKESU-PROBE-END"]
        XCTAssertTrue(end.waitForExistence(timeout: 30), "印が最後まで進まない（途中で止まる・移動する）: 最後の印が出ない")

        // 3: 印が出てから 2 秒のあいだ、要求が増えない（設計 7.2 の窓）
        let window = XCTestExpectation(description: "通信の窓（2秒）")
        window.isInverted = true
        XCTAssertEqual(XCTWaiter().wait(for: [window], timeout: 2), .timedOut)
        let after = try requestCount(f)
        XCTAssertEqual(after, before, "HTML が外へ通信した（http-requests が \(before) から \(after) に増えた）")
    }

    // MARK: 試験の中だけの道具

    /// 画面が開いて送れるようになるまで待つ（つながった後に判断待ちが届く）
    private func waitForScreenReady(_ app: XCUIApplication) {
        let input = app.descendants(matching: .any)["screen.input"]
        XCTAssertTrue(waitUntil(within: 30) { input.exists && input.placeholderValue == self.sendablePlaceholder },
                      "画面が開かない（入力欄の案内が送れるときの文にならない）")
    }

    /// 判断待ちの行（識別子の後ろは行の ID。見出しの文字で探す）→ 詳細（本文が出るまで）。認証は approve
    private func openDecision(_ app: XCUIApplication, title: String) {
        let bell = app.descendants(matching: .any)["screen.bell"]
        XCTAssertTrue(waitUntil(within: 15) { bell.exists }, "ベル（screen.bell）が無い")
        bell.tap()
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "decisions.row.", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "判断待ちの行が出ない")
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["decisions.body"].waitForExistence(timeout: 30), "本文が出ない（認証の後）")
    }

    /// パネルを閉じる: 詳細 →「戻る」→ 一覧 →「戻る」→ 閉じた（ベルが押せて、戻るが無い）
    private func closePanel(_ app: XCUIApplication) {
        let back = app.descendants(matching: .any)["decisions.back"]
        if back.exists, back.isHittable { back.tap() }
        let count = app.descendants(matching: .any)["decisions.count"]
        XCTAssertTrue(waitUntil(within: 10) { count.exists && count.isHittable }, "一覧に戻らない")
        back.tap()
        let bell = app.descendants(matching: .any)["screen.bell"]
        XCTAssertTrue(waitUntil(within: 10) { bell.exists && bell.isHittable && !back.exists }, "パネルが閉じない")
    }

    /// 文字を打って、Enter を2回（1回目は文字を送り、2回目は空の改行で実行する）
    private func typeLine(_ app: XCUIApplication, _ text: String) {
        let input = app.descendants(matching: .any)["screen.input"]
        input.tap()
        input.typeText(text)
        let enter = app.descendants(matching: .any)["screen.enter"]
        XCTAssertTrue(waitUntil(within: 10) { enter.exists && enter.isHittable }, "送るボタン（screen.enter）が押せない")
        enter.tap()
        enter.tap()
    }

    /// シミュレータの「ファイル」で、名前に s13-upload を含む1つを選ぶ（iPhone はブラウズの3つ目、iPad は「On My iPad」）
    private func pickUploadFile(_ app: XCUIApplication) {
        let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        if isPad {
            let onMyIPad = files.cells["DOC.sidebar.item.On My iPad"]
            XCTAssertTrue(onMyIPad.waitForExistence(timeout: 30), "「ファイル」の「On My iPad」が出ない")
            onMyIPad.tap()
        } else {
            let browse = files.tabBars["DOC.browsingModeTabBar"].buttons.element(boundBy: 2)
            XCTAssertTrue(browse.waitForExistence(timeout: 30), "「ファイル」のブラウズの行が出ない")
            browse.tap()
        }
        let cell = files.cells.containing(NSPredicate(format: "label CONTAINS %@", "s13-upload")).firstMatch
        XCTAssertTrue(cell.waitForExistence(timeout: 30), "「ファイル」に s13-upload のファイルが出ない")
        cell.tap()
    }

    /// 見張りの http-requests（S14 用の HTTP サーバーに届いた要求の数）
    private func requestCount(_ f: Fixtures) throws -> Int {
        let r = try f.bridge.run(["http-requests"])
        XCTAssertEqual(r.rc, 0, "http-requests が失敗: \(r.err)")
        return Int(r.out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
    }

    /// PC 側の HOME に、そのファイルがあるか（見張りの read が返れば、ある）
    private func waitUntilReadable(_ f: Fixtures, within seconds: TimeInterval, _ name: String) -> Bool {
        waitUntil(within: seconds) { ((try? f.bridge.run(["read", "A", name]))?.rc ?? 1) == 0 }
    }

    /// 条件が成り立つまで、状態を見て待つ（期限つき。決まった時間は待たない）
    private func waitUntil(within seconds: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            _ = XCTWaiter().wait(for: [XCTestExpectation(description: "poll")], timeout: 0.2)
        }
        return condition()
    }
}
