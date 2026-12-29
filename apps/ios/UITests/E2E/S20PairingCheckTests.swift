import XCTest

/// S20（登録の照合の面）: QR の道と貼り付けの道。照合の面（題・名前・指紋・肯定1つ・取り消し1つ）、払って閉じられない、取り消し、裏へ回って戻る。
/// 期待値と手順は plan 4章 P2 の表が正。S01（登録の確かめ）と分けて、照合の面の動きだけを見る。
@MainActor
final class S20PairingCheckTests: E2ECase {
    private var fixtures: Fixtures {
        Fixtures(bridge: bridge, directory: e2eDirectory)
    }

    // QR の道: 使えない QR → 理由の文 → もう一度 QR → 照合 → 下へ払っても閉じない → やめる（PC は増えない）
    // → もう一度 QR → 照合 → 裏へ回って戻る（登録の途中の段に戻り、PC は増えていない）
    // 30秒を超える理由: 本物の PC に2回 QR を出し、使えない QR も1つ打つ。上限は slow-tests.d/e2e-pairing-checks.txt
    func testS20QRCheckFlow() throws {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()

        // 1. 設定を開く
        let action = element(app, "screen.statusAction")
        XCTAssertTrue(waitHittable(action), "設定への入口（screen.statusAction）が押せない")
        action.tap()
        XCTAssertTrue(waitSettingsOpen(app), "設定が開かない")

        // 2. 使えない QR（期限が切れた物）。理由の文が Form に出る
        // pair-start は1回だけ（処理中の回が残るあいだ、次の回は出ない）。使えない QR は、同じ回の期限だけを過去にした物
        let started = try fixtures.bridge.run(["pair-start", "A"])
        XCTAssertEqual(started.rc, 0, "pair-start A が失敗（中身は出さない）")
        let pairing = try pairingFromPairHelper(started.out)
        try fixtures.setHookFile("qr", try expiredQRText(pairing.qr))
        let scan = element(app, "settings.scanQR")
        XCTAssertTrue(scrollIntoView(scan, in: app), "QR で追加（settings.scanQR）が出ない")
        scan.tap()
        let reason = element(app, "pairing.error")
        XCTAssertTrue(reason.waitForExistence(timeout: 20), "使えない QR の理由の文（pairing.error）が出ない")
        XCTAssertFalse(app.buttons["pairing.confirm"].exists, "使えない QR で照合の面が出た")

        // 3. もう一度 QR（同じ回の、期限の内の QR）。照合の面: 題・名前・指紋・肯定1つ・取り消し1つ・設定の「閉じる」は無い
        try fixtures.setHookFile("qr", pairing.qr)
        XCTAssertTrue(scrollIntoView(scan, in: app), "QR で追加（settings.scanQR）が出ない（2回目）")
        scan.tap()
        let confirm = app.buttons["pairing.confirm"].firstMatch
        XCTAssertTrue(waitConfirmReady(app), "名前と指紋の確認（pairing.confirm）が出ない")
        XCTAssertEqual(app.buttons.matching(identifier: "pairing.confirm").count, 1, "肯定のボタンが1つでない")
        XCTAssertTrue(faceShows(app, "この PC を登録しますか"), "照合の題が出ない")
        XCTAssertEqual(pairingCheckProblems(app, name: "A", fingerprint: pairing.fingerprint), [], "照合の名前・指紋が合わない")
        XCTAssertFalse(app.descendants(matching: .any)["settings.close"].exists, "照合の途中に、設定の「閉じる」が見える")

        // 4. 下へ払っても閉じない（照合の面はまだ出ている）
        app.swipeDown(velocity: .fast)
        XCTAssertTrue(app.buttons["pairing.confirm"].waitForExistence(timeout: 5), "下へ払ったら照合の面が閉じた")

        // 5. やめる → Form に戻り、PC A は増えていない
        app.buttons["pairing.cancel"].firstMatch.tap()
        XCTAssertTrue(waitGone(app.buttons["pairing.confirm"]), "やめるの後も照合の面が残っている")
        XCTAssertTrue(scrollIntoView(scan, in: app), "やめるの後に Form（settings.scanQR）が出ない")
        element(app, "settings.close").tap()
        expectNoRegisteredPCs(app, "設定を閉じた後に未登録の入口（screen.statusAction）が押せない")
        XCTAssertFalse(element(app, "screen.machine.A").exists, "やめたのに PC A が増えている")

        // 6. もう一度 QR（新しい回）。照合 → 裏へ回って戻る → 照合の面は無く、Form に戻る。PC は増えていない
        try fixtures.setHookFile("qr", pairing.qr)
        element(app, "screen.statusAction").tap()
        XCTAssertTrue(waitSettingsOpen(app), "設定が開かない（2回目）")
        XCTAssertTrue(scrollIntoView(scan, in: app), "QR で追加（settings.scanQR）が出ない（3回目）")
        scan.tap()
        XCTAssertTrue(waitConfirmReady(app), "照合の面が出ない（3回目）")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10), "裏へ回らない")
        app.activate()
        XCTAssertTrue(waitGone(app.buttons["pairing.confirm"], timeout: 20), "裏へ回って戻ったのに、照合の面が残っている")
        XCTAssertTrue(scrollIntoView(scan, in: app), "裏へ回って戻った後に Form（settings.scanQR）が出ない")
        element(app, "settings.close").tap()
        expectNoRegisteredPCs(app, "設定を閉じた後に未登録の入口が押せない（最後）")
        XCTAssertFalse(element(app, "screen.machine.A").exists, "裏へ回って戻った後に PC A が増えている")
    }

    // 貼り付けの道: 貼る → 照合 → 下へ払っても閉じない → いいえ → Form（欄の文字が残る）→ もう一度「追加」→ 照合 → 追加する → B だけ一覧に出て、設定は開いたまま
    // 30秒を超える理由: 本物の PC の鍵を、devices add で作ってから貼る。上限は slow-tests.d/e2e-pairing-checks.txt
    func testS20PasteCheckFlow() throws {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()

        // 1. 設定を開き、この端末の鍵と、PC B の接続情報（PC 側で作ったもの）を用意する
        let action = element(app, "screen.statusAction")
        XCTAssertTrue(waitHittable(action), "設定への入口（screen.statusAction）が押せない")
        action.tap()
        XCTAssertTrue(waitSettingsOpen(app), "設定が開かない")
        let deviceLine = element(app, "settings.deviceLine")
        XCTAssertTrue(scrollIntoView(deviceLine, in: app), "この端末の鍵の1行（settings.deviceLine）が前に出ない")
        let added = try fixtures.bridge.run(["devices-add", "B", deviceLine.label])
        XCTAssertEqual(added.rc, 0, "devices-add B が失敗（中身は出さない）")
        let link = try Fixtures.linkText(fromCLIOutput: added.out)

        // 2. 貼る → 照合の面（題に B、肯定1つ、取り消しは「いいえ」1つ、設定の「閉じる」は無い）
        let input = element(app, "settings.linkInput")
        XCTAssertTrue(scrollIntoView(input, in: app), "接続情報の欄（settings.linkInput）が見えない")
        input.tap()
        input.typeText(link)
        let addLink = element(app, "settings.addLink")
        XCTAssertTrue(scrollIntoView(addLink, in: app), "貼り付けの「追加」（settings.addLink）が見えない")
        addLink.tap()
        // 注: 面が出てから 600ms の連打の確かめは、XCUI の打つ速さに左右されるため E2E には置かない（肯定の決まりは PairingStageTests で見る）
        let confirm = app.buttons["pairing.confirm"].firstMatch
        XCTAssertTrue(waitConfirmReady(app), "照合の面（pairing.confirm）が出ない")
        XCTAssertEqual(app.buttons.matching(identifier: "pairing.confirm").count, 1, "肯定のボタンが1つでない")
        XCTAssertTrue(faceShows(app, "B を追加しますか"), "照合の題に B が出ない")
        XCTAssertFalse(app.descendants(matching: .any)["settings.close"].exists, "照合の途中に、設定の「閉じる」が見える")

        // 3. 下へ払っても閉じない → いいえ → Form に戻り、欄の文字が残る
        app.swipeDown(velocity: .fast)
        XCTAssertTrue(app.buttons["pairing.confirm"].waitForExistence(timeout: 5), "下へ払ったら照合の面が閉じた")
        app.buttons["pairing.pasteCancel"].firstMatch.tap()
        XCTAssertTrue(waitGone(app.buttons["pairing.confirm"]), "いいえの後も照合の面が残っている")
        // 「いいえ」で戻った欄は、前の「追加」の後と同じく上に隠れている事が多い。先に上へ送る
        XCTAssertTrue(scrollIntoView(input, in: app, upFirst: true), "いいえの後に欄（settings.linkInput）が見えない")
        XCTAssertFalse((input.value as? String ?? "").isEmpty, "いいえの後に欄の文字が消えた")

        // 4. もう一度「追加」→ 照合 → 追加する → 一覧に B だけ、設定は開いたまま
        XCTAssertTrue(scrollIntoView(addLink, in: app), "貼り付けの「追加」（settings.addLink）が見えない（2回目）")
        addLink.tap()
        XCTAssertTrue(waitConfirmReady(app), "照合の面が出ない（2回目）")
        app.buttons["pairing.confirm"].firstMatch.tap()
        XCTAssertTrue(waitGone(app.buttons["pairing.confirm"], timeout: 20), "追加する後も照合の面が残っている")
        XCTAssertTrue(element(app, "settings.close").waitForExistence(timeout: 10), "追加した後に設定が閉じた")
        element(app, "settings.close").tap()
        XCTAssertTrue(waitHittable(element(app, "screen.machine")), "設定を閉じた後に PC 名の一覧が押せない")
        element(app, "screen.machine").tap()
        let rowB = element(app, "screen.machine.B")
        XCTAssertTrue(rowB.waitForExistence(timeout: 20), "PC B の行（screen.machine.B）が出ない")
        XCTAssertFalse(element(app, "screen.machine.A").exists, "PC A が一覧に出ている（B だけのはず）")
    }

    // 準備の途中（カメラの準備を、試験の差し込みで止めている）: 読み取りの「追加」・貼り付けの「追加」・鍵の作り直しは押せず、肯定も出ない
    func testS20PreparingKeepsTheThreeButtonsOff() throws {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()
        let action = element(app, "screen.statusAction")
        XCTAssertTrue(waitHittable(action), "設定への入口（screen.statusAction）が押せない")
        action.tap()
        XCTAssertTrue(waitSettingsOpen(app), "設定が開かない")
        try fixtures.setHookFile("qr-readiness", "wait")   // 準備の結果を、試験が決めるまで返さない
        let scan = element(app, "settings.scanQR")
        XCTAssertTrue(scrollIntoView(scan, in: app), "QR で追加（settings.scanQR）が出ない")
        scan.tap()
        XCTAssertFalse(scan.isEnabled, "準備の途中に、QR で追加を押せる")
        let regenerate = element(app, "settings.regenerateKey")
        XCTAssertTrue(scrollIntoView(regenerate, in: app), "鍵の作り直し（settings.regenerateKey）が出ない")
        XCTAssertFalse(regenerate.isEnabled, "準備の途中に、鍵の作り直しを押せる")
        let addLink = element(app, "settings.addLink")
        XCTAssertTrue(scrollIntoView(addLink, in: app), "貼り付けの追加（settings.addLink）が出ない")
        XCTAssertFalse(addLink.isEnabled, "準備の途中に、貼り付けの追加を押せる")
        let close = element(app, "settings.close")
        XCTAssertTrue(close.waitForExistence(timeout: 10), "閉じる（settings.close）が出ない")
        XCTAssertFalse(close.isEnabled, "準備の途中に、閉じる（×）を押せる")
        XCTAssertFalse(app.buttons["pairing.confirm"].exists, "準備の途中に、肯定の面が出ている")
    }

    // 貼り付けの照合の途中で裏へ回る → 戻ると、照合の面は無く、欄は空、PC は増えていない
    func testS20PasteBackgroundReturnKeepsTheListAndNoPC() throws {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()
        let action = element(app, "screen.statusAction")
        XCTAssertTrue(waitHittable(action), "設定への入口（screen.statusAction）が押せない")
        action.tap()
        XCTAssertTrue(waitSettingsOpen(app), "設定が開かない")
        let deviceLine = element(app, "settings.deviceLine")
        XCTAssertTrue(scrollIntoView(deviceLine, in: app), "この端末の鍵の1行が前に出ない")
        let added = try fixtures.bridge.run(["devices-add", "B", deviceLine.label])
        XCTAssertEqual(added.rc, 0, "devices-add B が失敗（中身は出さない）")
        let link = try Fixtures.linkText(fromCLIOutput: added.out)
        let input = element(app, "settings.linkInput")
        XCTAssertTrue(scrollIntoView(input, in: app), "接続情報の欄（settings.linkInput）が見えない")
        input.tap()
        input.typeText(link)
        let addLink = element(app, "settings.addLink")
        XCTAssertTrue(scrollIntoView(addLink, in: app), "貼り付けの追加（settings.addLink）が見えない")
        addLink.tap()
        XCTAssertTrue(waitConfirmReady(app), "照合の面が出ない")

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10), "裏へ回らない")
        app.activate()

        XCTAssertTrue(waitGone(app.buttons["pairing.confirm"], timeout: 20), "裏へ回って戻ったのに、照合の面が残っている")
        XCTAssertTrue(scrollIntoView(input, in: app), "戻った後に、欄（settings.linkInput）が見えない")
        // 空の欄の値は、XCUI では案内の文（プレースホルダ）として読める。空か、案内の文だけなら、欄は空
        let shown = (input.value as? String) ?? "（値なし）"
        XCTAssertTrue(shown.isEmpty || shown == "接続情報（{\"v\":1,\"kind\":\"ikesu-link\",…}）を貼る", "戻った後に、欄の文字が残っている（中身は出さない）")
        element(app, "settings.close").tap()
        expectNoRegisteredPCs(app, "設定を閉じた後に、未登録の入口が押せない（PC が増えたのかもしれない）")
        XCTAssertFalse(element(app, "screen.machine.B").exists, "裏へ回った後に PC B が増えている")
    }

    // MARK: helpers（S01 と同じ形。ここでは照合の面の確かめに要るものだけ）

    /// QR から、期限切れの QR を作る（期限の項目を過去の時刻にする。ほかの項目は変えない）
    private func expiredQRText(_ qr: String) throws -> String {
        let object = try XCTUnwrap(lastJSONObject(qr), "QR が JSON でない（中身は出さない）")
        var copy = object
        copy["exp"] = Int(Date().timeIntervalSince1970) - 3600
        let data = try JSONSerialization.data(withJSONObject: copy, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private func pairingFromPairHelper(_ out: String) throws -> (qr: String, fingerprint: String) {
        let object = try XCTUnwrap(lastJSONObject(out), "pair-start の出力が JSON でない（中身は出さない）")
        let qr = try XCTUnwrap(object["qr"] as? String, "QR が無い")
        let fingerprint = try XCTUnwrap(object["fingerprint"] as? String, "指紋が無い")
        return (qr, fingerprint)
    }

    /// 出力のどこかの JSON の行（{ で始まる行）を、辞書にする
    private func lastJSONObject(_ text: String) -> [String: Any]? {
        let line = text.split(whereSeparator: \.isNewline).last { $0.hasPrefix("{") }
        guard let line else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
    }

    private func faceShows(_ app: XCUIApplication, _ text: String) -> Bool {
        app.descendants(matching: .any)
            .containing(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.exists
    }

    /// 要素が消えるまで待つ（状態を見て待つ。決まった時間は待たない）
    private func waitGone(_ element: XCUIElement, timeout: TimeInterval = 15) -> Bool {
        let gone = NSPredicate(format: "exists == false")
        return XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: element)], timeout: timeout) == .completed
    }
}    /// 設定を閉じた後の未登録を、設定の中の空の一覧（「まだ登録した PC はありません。」）で見る。見えなければ失敗する
    @MainActor private func expectNoRegisteredPCs(_ app: XCUIApplication, _ message: String) {
        let action = element(app, "screen.statusAction")
        XCTAssertTrue(waitHittable(action), message)
        action.tap()
        XCTAssertTrue(waitSettingsOpen(app), "設定が開かない（未登録の確認）")
        XCTAssertTrue(app.staticTexts["まだ登録した PC はありません。"].waitForExistence(timeout: 10), "設定の一覧が空でない（PC が増えたのかもしれない）")
        element(app, "settings.close").tap()
        XCTAssertTrue(waitHittable(action), "設定を閉じた後に未登録の入口が押せない")
    }

