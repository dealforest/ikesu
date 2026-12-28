import CryptoKit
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

    // 標準の上限（UI テスト 30 秒）を超える。速くできない理由: 登録（約 20 秒）、ファイルを選ぶ画面（10〜20 秒）、
    // 写真を選ぶ画面（15 秒）を、それぞれ出て・選んで・戻るのを待つ。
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
        XCTAssertTrue(waitHittable(media, timeout: 15), "本文のパスから、画像の行が出ない")

        // 2: 画像の行を押し、画像が出たのを見る（パネルの上のビューア）
        media.tap()
        let image = app.descendants(matching: .any)["viewer.image"]
        XCTAssertTrue(waitHittable(image, timeout: 30), "画像が出ない（取得に失敗して、表示できませんでしたの文だけになっている）")

        // 3: ビューアを閉じる → 詳細は残っている（閉じると、パネルと詳細も閉じる、ではない）
        app.descendants(matching: .any)["viewer.close"].tap()
        XCTAssertTrue(waitUntil(within: 10) { !image.exists }, "ビューアが閉じない")
        let body = app.descendants(matching: .any)["decisions.body"]
        XCTAssertTrue(waitUntil(within: 10) { body.exists && body.isHittable }, "ビューアを閉じた後、詳細が残っていない")

        // 4: パネルを閉じ、HTML のパスを画面いっぱいに出す（60 行）。PC 側の HOME に、印（s13.done）を作ってから終わる
        closePanel(app)
        waitForScreenReady(app)
        typeLine(app, #"clear; yes "$HOME/s13.html" | head -60; touch "$HOME/s13.done""#)
        hideKeyboardIfShown(app)
        // 出し終わったことを、PC 側の印で見る（決まった時間は待たない）
        XCTAssertTrue(waitUntilReadable(f, within: 60, "s13.done"), "HTML のパスを出し終わった印（s13.done）が PC に無い")

        // 5: 端末の真ん中を長押し →「アプリ内で開く」
        let terminal = app.descendants(matching: .any)["screen.terminal"]
        XCTAssertTrue(waitHittable(terminal, timeout: 10), "端末（screen.terminal）が無い")
        // 4a: 長押しのメニューの「ペインの文字をコピー」で、ペインの文字の画面を開き、題の帯の閉じるで閉じる。次に長押しのメニューを、題の帯の「やめる」で閉じる
        terminalPathPoint(terminal).press(forDuration: 1.2)
        let paneItem = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'ペインの文字'")).firstMatch
        XCTAssertTrue(waitHittable(paneItem, timeout: 10), "長押しのメニューの「ペインの文字をコピー」が押せない")
        paneItem.tap()
        let paneClose = element(app, "paneText.close")
        XCTAssertTrue(waitHittable(paneClose, timeout: 10), "ペインの文字の画面の閉じる（paneText.close）が押せない")
        paneClose.tap()
        XCTAssertTrue(waitGone(paneClose, timeout: 10), "ペインの文字の画面が閉じない")
        XCTAssertTrue(waitHittable(terminal, timeout: 10), "ペインの文字の画面を閉じた後、端末が押せない")
        terminalPathPoint(terminal).press(forDuration: 1.2)
        let menuCancel = element(app, "termMenu.cancel")
        XCTAssertTrue(waitHittable(menuCancel, timeout: 10), "長押しのメニューの「やめる」（termMenu.cancel）が押せない")
        menuCancel.tap()
        XCTAssertTrue(waitGone(menuCancel, timeout: 10), "長押しのメニューが閉じない")
        XCTAssertTrue(waitHittable(terminal, timeout: 10), "長押しのメニューを閉じた後、端末が押せない")

        attachScreen(named: "S13 長押しの前")
        terminalPathPoint(terminal).press(forDuration: 1.2)
        // メニューは動きながら出るので、押せるようになるまで待つ
        let openInAppItems = app.descendants(matching: .any).matching(identifier: "termMenu.openInApp")
        let openedMenu = waitUntil(within: 10) { openInAppItems.allElementsBoundByIndex.contains { $0.isHittable } }
        if !openedMenu { attachScreen(named: "S13 長押しの後") }
        XCTAssertTrue(openedMenu, "「アプリ内で開く」が出ない（パスの上の長押し）")
        XCTAssertEqual(openInAppItems.count, 1, "「アプリ内で開く」が1つでない（パス1つに1つのはず）")
        openInAppItems.element(boundBy: 0).tap()

        // 6: HTML の決まった文字を読んで、閉じる → 端末とベルが戻る
        let htmlMarker = app.webViews.staticTexts["IKESU-HTML-OK"]
        XCTAssertTrue(waitHittable(htmlMarker, timeout: 30), "HTML の決まった文字（IKESU-HTML-OK）が読めない（表示できませんでした、だけになっている）")
        app.descendants(matching: .any)["viewer.close"].tap()
        let bell = app.descendants(matching: .any)["screen.bell"]
        XCTAssertTrue(waitUntil(within: 15) { bell.exists && bell.isHittable }, "HTML を閉じた後、ベルが押せない")

        // 7: 追加のキーの段を開く（📎 は出し入れする段にある。段は初めは閉じている）
        let handle = app.descendants(matching: .any)["screen.keys.handle"]
        XCTAssertTrue(waitHittable(handle, timeout: 10), "キーの段の取っ手（screen.keys.handle）が無い")
        handle.tap()
        let attach = app.descendants(matching: .any)["screen.key.📎"]
        XCTAssertTrue(waitUntil(within: 10) { attach.exists && attach.isHittable }, "📎 が押せない（段が開かない）")

        // 7b: 📎 →「やめる」（×）→ 選ぶ画面は出ず、保存の帯も出ない。もう一度 📎 で出て、もう一度 × で閉じる
        attach.tap()
        let cancel = app.descendants(matching: .any)["screen.attach.cancel"]
        XCTAssertTrue(waitHittable(cancel, timeout: 10), "📎 の「やめる」（×）が押せない")
        cancel.tap()
        let photoRow = app.descendants(matching: .any)["screen.attach.photo"]
        XCTAssertTrue(waitGone(photoRow, timeout: 10), "× で閉じた後も、📎 の選択が残っている")
        XCTAssertFalse(app.images.matching(identifier: "PXGGridLayout-Info").firstMatch.exists, "× の後に、写真を選ぶ画面が出た")
        XCTAssertFalse(app.descendants(matching: .any)["screen.saved"].exists, "× の後に、保存の帯が出た（何か送られた）")
        attach.tap()
        XCTAssertTrue(waitHittable(photoRow, timeout: 10), "× の後にもう一度 📎 を押しても、選択が出ない")
        cancel.tap()
        XCTAssertTrue(waitGone(photoRow, timeout: 10), "2回目の × で閉じない")

        // 8: 📎 →「ファイル（ファイラー）」
        attach.tap()
        let fileItem = app.descendants(matching: .any)["screen.attach.file"]
        XCTAssertTrue(waitHittable(fileItem, timeout: 10), "📎 の「ファイル（ファイラー）」が出ない（識別子 screen.attach.file が無い）")
        fileItem.tap()

        // 9: シミュレータの「ファイル」の1つを選ぶ（別プロセス）
        pickUploadFile(app)

        // 10: 保存の帯（screen.saved。1行目「A に保存しました」、2行目が PC の保存先の絶対パス）。
        // 帯は 3 秒で消えるので、label は出た時に1回だけ読んで変数に入れる。PC は HOME の Downloads/ikesu-phone/ の下に保存する
        let saved = app.descendants(matching: .any)["screen.saved"]
        XCTAssertTrue(waitHittable(saved, timeout: 60), "保存の帯（screen.saved）が出ない")
        let firstLabel = saved.label
        XCTAssertTrue(firstLabel.hasPrefix("A に保存しました"), "保存の帯の文が違う: \(firstLabel)")
        let firstRel = try relativeSavedPath(firstLabel)
        XCTAssertTrue(firstRel.hasSuffix("s13-upload.txt"), "保存された名前が s13-upload.txt で終わらない: \(firstRel)")
        // 送ったファイルは「ikesu-s13-upload」と改行 1 つの 17 バイト。バイト数と sha256 が一致するかを見る（contains ではない）
        let firstInfo = try f.bridge.run(["file-info", "A", firstRel])
        XCTAssertEqual(firstInfo.rc, 0, "PC に届いていない（\(firstRel)）: \(firstInfo.err)")
        let firstParts = firstInfo.out.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").map(String.init)
        XCTAssertEqual(firstParts.count, 3, "file-info の形が違う: \(firstInfo.out)")
        let sent = Data("ikesu-s13-upload\n".utf8)
        XCTAssertEqual(firstParts[0], String(sent.count), "届いた大きさが送ったファイルと違う: \(firstInfo.out)")
        XCTAssertEqual(firstParts[1], SHA256.hash(data: sent).map { String(format: "%02x", $0) }.joined(), "届いた中身（sha256）が送ったものと違う")

        // 11: 📎 →「写真（カメラロール）」→ 写真の1枚目。2つ目の保存の帯が出て、1つ目と違うパスに、中身が空でないファイルがある
        let attachAgain = app.descendants(matching: .any)["screen.key.📎"]
        XCTAssertTrue(waitUntil(within: 10) { attachAgain.exists && attachAgain.isHittable }, "📎 が押せない（2回目）")
        attachAgain.tap()
        let photoItem = app.descendants(matching: .any)["screen.attach.photo"]
        XCTAssertTrue(waitHittable(photoItem, timeout: 10), "📎 の「写真（カメラロール）」が出ない（識別子 screen.attach.photo が無い）")
        photoItem.tap()
        let photo = app.images.matching(identifier: "PXGGridLayout-Info").firstMatch
        XCTAssertTrue(waitHittable(photo, timeout: 30), "写真を選ぶ画面の1枚目が出ない")
        photo.tap()
        var secondLabel = ""
        XCTAssertTrue(waitUntil(within: 60) {
            let b = app.descendants(matching: .any)["screen.saved"]
            guard b.exists, b.isHittable, b.label.hasPrefix("A に保存しました"), b.label != firstLabel else { return false }
            secondLabel = b.label
            return true
        }, "写真を送った後、2つ目の保存の帯が出ない")
        let secondRel = try relativeSavedPath(secondLabel)
        XCTAssertNotEqual(secondRel, firstRel, "2つ目の保存先が1つ目と同じ")
        // 写真の中身は文字にできないので、file-info（バイト数・sha256・先頭4バイト）で見る
        // (1) 拡張子がつく（設計 6.7）  (2) 0 バイトより大きい  (3) 先頭の4バイトが、その形式（HEIC は先頭が大きさなので見ない）
        let lower = secondRel.lowercased()
        let extensions = [".jpeg", ".jpg", ".png", ".heic"]
        XCTAssertTrue(extensions.contains { lower.hasSuffix($0) }, "写真の保存名に拡張子が無い（\(secondRel)）")
        let info = try f.bridge.run(["file-info", "A", secondRel])
        XCTAssertEqual(info.rc, 0, "写真の保存先（\(secondRel)）が PC に無い: \(info.err)")
        let parts = info.out.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").map(String.init)
        XCTAssertEqual(parts.count, 3, "file-info の形が違う: \(info.out)")
        let bytes = try XCTUnwrap(Int(parts[0]), "バイト数が読めない: \(info.out)")
        XCTAssertGreaterThan(bytes, 0, "写真の保存先（\(secondRel)）の大きさが 0 バイト")
        let head = parts[2]
        if lower.hasSuffix(".jpeg") || lower.hasSuffix(".jpg") {
            XCTAssertTrue(head.hasPrefix("ffd8ff"), "JPEG の先頭が ffd8ff でない: \(head)")
        } else if lower.hasSuffix(".png") {
            XCTAssertEqual(head, "89504e47", "PNG の先頭が 89504e47 でない: \(head)")
        }
    }

    /// S14 HTML が外へ通信しない（iPhone）。通信のしかたを全部試す HTML を1つ開き、最後の印まで進んだのを読む。
    /// 開く前に数えた要求の数（http-requests）と、印が出てから 2 秒たつまでの要求の数が同じ。
    /// 「2 秒」は、設計 7.2 の決めた窓（通信が遅れて届く分を待つ）。状態の印が無い待ちなので、窓そのものを時間で決める。
    /// 上限は、60 行の出力（印が 14 段で、1 段ごとに 300 ミリ秒の間を置く）と、窓の 2 秒。合わせて 60 秒の中に収まる。
    // 標準の上限（UI テスト 30 秒）を超える。速くできない理由: 登録（約 20 秒）と、通信の窓（設計 7.2 の 2 秒）。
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
        typeLine(app, #"clear; yes "$HOME/s14.html" | head -60; touch "$HOME/s14.done""#)
        hideKeyboardIfShown(app)
        XCTAssertTrue(waitUntilReadable(f, within: 60, "s14.done"), "HTML のパスを出し終わった印（s14.done）が PC に無い")
        let before = try requestCount(f)
        let terminal = app.descendants(matching: .any)["screen.terminal"]
        XCTAssertTrue(waitHittable(terminal, timeout: 10), "端末（screen.terminal）が無い")
        terminalPathPoint(terminal).press(forDuration: 1.2)
        let openInAppItems = app.descendants(matching: .any).matching(identifier: "termMenu.openInApp")
        XCTAssertTrue(waitUntil(within: 10) { openInAppItems.allElementsBoundByIndex.contains { $0.isHittable } }, "「アプリ内で開く」が出ない")
        XCTAssertEqual(openInAppItems.count, 1, "「アプリ内で開く」が1つでない（パス1つに1つのはず）")
        openInAppItems.element(boundBy: 0).tap()

        // 2: 画面の印が、最後まで進んだのを読む（アクセシビリティから）
        let end = app.webViews.staticTexts["IKESU-PROBE-END"]
        XCTAssertTrue(waitHittable(end, timeout: 30), "印が最後まで進まない（途中で止まる・移動する）: 最後の印が出ない")

        // 3: 印が出てから 2 秒のあいだ、要求が増えない（設計 7.2 の窓）
        let window = XCTestExpectation(description: "通信の窓（2秒）")
        window.isInverted = true
        // 反転した期待は、2秒のあいだ満たされなかった時に「完了」になる（満たされたら、外へ通信した印）
        XCTAssertEqual(XCTWaiter().wait(for: [window], timeout: 2), .completed)
        let after = try requestCount(f)
        XCTAssertEqual(after, before, "HTML が外へ通信した（http-requests が \(before) から \(after) に増えた）")
    }

    // MARK: 試験の中だけの道具

    /// 判断待ちの行（識別子の後ろは行の ID。見出しの文字で探す）→ 詳細（本文が出るまで）。認証は approve
    private func openDecision(_ app: XCUIApplication, title: String) {
        let bell = app.descendants(matching: .any)["screen.bell"]
        XCTAssertTrue(waitUntil(within: 15) { bell.exists }, "ベル（screen.bell）が無い")
        bell.tap()
        let row = decisionRow(app, title: title)
        XCTAssertTrue(waitHittable(row, timeout: 15), "判断待ちの行が出ない")
        row.tap()
        XCTAssertTrue(waitHittable(app.descendants(matching: .any)["decisions.body"], timeout: 30), "本文が出ない（認証の後）")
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

    /// シミュレータの「ファイル」の picker で、名前に s13-upload を含む1つを選ぶ。
    /// picker は ikesu の中に出る場合と、「ファイル」の別のアプリに出る場合があるので、両方を見て、先に出た方を押す。
    private func pickUploadFile(_ app: XCUIApplication) {
        let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
        let predicate = NSPredicate(format: "label CONTAINS %@", "s13-upload")
        let inApp = app.descendants(matching: .any).matching(predicate).firstMatch
        let inFiles = files.descendants(matching: .any).matching(predicate).firstMatch
        var picked: XCUIElement?
        // 初めは「最近」の段で空。「ブラウズ」→「この iPhone 内」の順に開く（英語と日本語の両方の表示を受ける）
        let browse = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label IN %@", ["Browse", "ブラウズ"])).firstMatch
        if browse.waitForExistence(timeout: 15), browse.isHittable { browse.tap() }
        let onMyDevice = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR label CONTAINS %@ OR label CONTAINS %@ OR label CONTAINS %@", "On My iPhone", "On My iPad", "この iPhone", "この iPad")).firstMatch
        if onMyDevice.waitForExistence(timeout: 10), onMyDevice.isHittable { onMyDevice.tap() }
        let found = waitUntil(within: 30) {
            if inApp.exists { picked = inApp; return true }
            if inFiles.exists { picked = inFiles; return true }
            return false
        }
        if !found {
            // 出なかった時の木を、結果の添付で残す（どこで止まったかを直す時に読む）
            for (name, text) in [("picker: ikesu の木", app.debugDescription), ("picker: Files の木", files.debugDescription)] {
                let a = XCTAttachment(string: text)
                a.name = name
                a.lifetime = .keepAlways
                add(a)
            }
        }
        XCTAssertTrue(found, "「ファイル」に s13-upload のファイルが出ない")
        picked?.tap()
        attachScreen(named: "S13 ファイルを押した後")
    }

    /// 端末の上で、パス（//…/s13.html）の行の上の点。iPhone は真ん中（x 0.3, y 0.5）で当たる。
    /// iPad は行が広く、パスは左の端（x 0.1）に寄る。命令の行も画面に残るので、命令の先頭に clear を付けて、画面をパスの行だけにしてから押す
    private func terminalPathPoint(_ terminal: XCUIElement) -> XCUICoordinate {
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let offset = isPad ? CGVector(dx: 0.1, dy: 0.3) : CGVector(dx: 0.3, dy: 0.5)
        return terminal.coordinate(withNormalizedOffset: offset)
    }

    /// 保存の帯の2行目（PC の保存先の絶対パス）から、HOME からの相対パス（Downloads/…）を取り出す
    private func relativeSavedPath(_ label: String) throws -> String {
        let lines = label.components(separatedBy: "\n")
        let path = lines.count >= 2 ? lines[1] : ""
        let marker = "/Downloads/"
        let r = try XCTUnwrap(path.range(of: marker), "保存のパスに /Downloads/ が無い: \(label)")
        return "Downloads/" + path[r.upperBound...]
    }

    /// キーボードが出ていたら「閉じる」（screen.keyboard.hide）を押す。出ていなければ何もしない
    private func hideKeyboardIfShown(_ app: XCUIApplication) {
        let keyboardHide = app.descendants(matching: .any)["screen.keyboard.hide"]
        if keyboardHide.waitForExistence(timeout: 5), keyboardHide.isHittable { keyboardHide.tap() }
    }

    /// 失敗の時の画面の写し（結果の添付。直す時に読む）
    private func attachScreen(named name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// 見張りの http-requests（S14 用の HTTP サーバーに届いた要求の数）
    private func requestCount(_ f: Fixtures) throws -> Int {
        let r = try f.bridge.run(["http-requests"])
        XCTAssertEqual(r.rc, 0, "http-requests が失敗: \(r.err)")
        return try XCTUnwrap(Int(r.out.trimmingCharacters(in: .whitespacesAndNewlines)), "http-requests の数が読めない: \(r.out)")
    }

    /// PC 側の HOME に、そのファイルがあるか（見張りの read が返れば、ある）
    private func waitUntilReadable(_ f: Fixtures, within seconds: TimeInterval, _ name: String) -> Bool {
        waitUntil(within: seconds) { pcText("A", name) != nil }
    }
}
