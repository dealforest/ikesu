import XCTest

/// S1（QR でのペアリング）・S2（貼り付けでの登録）・S18（不正な接続情報）。期待値と手順は設計 9.3 の表が正。
@MainActor
final class S01PairingTests: E2ECase {
    private var fixtures: Fixtures {
        Fixtures(bridge: bridge, directory: e2eDirectory)
    }

    // S1: 未登録から QR で A を登録する。端末では6桁を押さず、pairhelper に渡す
    // 30秒を超える理由: 本物の PC と QR 登録を通す（PC の応答・画面の描き直しを状態で待つ）。上限は slow-tests.d/e2e-pairing-decisions.txt
    func testS1QRPairing() throws {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()

        // 1. 中央の「設定を開く」（未登録の案内と入口が出ている）
        let status = element(app, "screen.status")
        XCTAssertTrue(status.waitForExistence(timeout: 15), "未登録の案内（screen.status）が出ない")
        XCTAssertTrue(waitLabel(status, contains: "PC が登録されていません"),
                      "未登録の案内の文が違う: \(status.label)")
        let statusAction = element(app, "screen.statusAction")
        XCTAssertTrue(waitHittable(statusAction), "設定への入口（screen.statusAction）が押せない")
        statusAction.tap()
        XCTAssertTrue(waitSettingsOpen(app), "設定が開かない")

        // 2. QR で追加。差し込み口が pairhelper の QR の文字列を渡す（読み取りは、設定を開いてから始まる）
        let started = try fixtures.bridge.run(["pair-start", "A"])
        XCTAssertEqual(started.rc, 0, "pair-start A が失敗（中身は出さない）")
        let pairing = try pairingFromPairHelper(started.out)
        try fixtures.setHookFile("qr", pairing.qr)
        let scan = element(app, "settings.scanQR")
        XCTAssertTrue(scrollIntoView(scan, in: app), "QR で追加（settings.scanQR）が出ない")
        scan.tap()

        // 3. 名前と指紋の確認。指紋は bridge が出したものと同じ
        let confirm = app.buttons["pairing.confirm"].firstMatch
        XCTAssertTrue(waitConfirmReady(app), "名前と指紋の確認（pairing.confirm）が出ない。理由の文: \(element(app, "pairing.error").exists ? element(app, "pairing.error").label : "無い")")
        XCTAssertEqual(app.buttons.matching(identifier: "pairing.confirm").count, 1, "肯定のボタンが1つでない")
        XCTAssertEqual(pairingCheckProblems(app, name: "A", fingerprint: pairing.fingerprint), [], "照合の名前・指紋が合わない")
        confirm.tap()

        // 4. 6桁が出る。端末では押さず（ボタンは「やめる」だけ）、6桁を pairhelper へ渡す
        let sas = element(app, "pairing.sas")
        XCTAssertTrue(waitHittable(sas, timeout: 20), "6桁（pairing.sas）が出ない")
        let digits = sas.label.filter { $0.isASCII && $0.isNumber }
        XCTAssertEqual(digits.count, 6, "6桁ではない（中身は出さない）")
        // 前に出ていて押せるボタンだけを見る（後ろの設定の画面のボタンは押せないので、数えない）
        let pressable = app.buttons.allElementsBoundByIndex.filter { $0.isHittable }.map { $0.label }
        XCTAssertEqual(pressable, ["やめる"], "6桁の画面で押せるボタンが「やめる」だけでない: \(pressable)")
        // 後ろの設定の「閉じる」は、登録の途中は押せない（シートの下でも、押せない状態のまま）
        // 登録の途中は、設定の「閉じる」を出さない（取り消しは帯の左の「やめる」1つ）
        XCTAssertFalse(app.descendants(matching: .any)["settings.close"].exists, "登録の途中に、設定の「閉じる」が見える")
        XCTAssertEqual(app.buttons.matching(identifier: "pairing.cancel").count, 1, "取り消しが帯の左の1つでない")
        let confirmed = try fixtures.bridge.run(["pair-confirm", "A", digits])
        XCTAssertEqual(confirmed.rc, 0, "pair-confirm A が失敗（中身は出さない）")
        let result = try XCTUnwrap(lastJSONObject(confirmed.out), "pair-confirm の結果が JSON で返らない（中身は出さない）")
        XCTAssertEqual(result["ok"] as? Bool, true, "登録が確定していない（中身は出さない）")
        let registeredDevice = try XCTUnwrap(result["device"] as? String, "登録した端末の ID が無い（中身は出さない）")

        // 5. 登録の知らせ。設定は自分で閉じ、PC 名の一覧の入口が押せる
        XCTAssertTrue(waitToast(app, contains: "A を登録しました", timeout: 20), "登録の知らせ（screen.toast）が出ない、または文が違う")
        let machine = element(app, "screen.machine")
        XCTAssertTrue(waitHittable(machine), "登録の後に PC 名の一覧（screen.machine）が押せない（設定が閉じていない）")
        XCTAssertTrue(element(app, "mark.screen.accepts").waitForExistence(timeout: 30), "画面が次の入力を受けられる状態にならない")

        // 6. 設定を開き直し、一覧に A。名前の行と削除の入口の両方が押せる
        machine.tap()
        let settings = element(app, "screen.settings")
        if !waitHittable(settings) {
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "after-machine-tap"
            add(tree)
        }
        XCTAssertTrue(waitHittable(settings), "設定の入口（screen.settings）が押せない")
        settings.tap()
        XCTAssertTrue(waitSettingsOpen(app), "設定が開かない")
        let row = element(app, "settings.machine.A")
        XCTAssertTrue(scrollIntoView(row, in: app, upFirst: true), "設定の一覧に、登録した A（settings.machine.A）が出ない")
        XCTAssertTrue(row.label.contains("A"), "行の名前が A でない: \(row.label)")
        // 外す入口は、行を左へはじいて出る「外す」（押さない。押すと確認が出る）
        let swipe = revealSwipeDelete(app, row: settingsRowCell(app, "A"), swipeID: "settings.swipeDelete.A")
        XCTAssertTrue(swipe.isHittable, "A の削除の入口（はじきで出る settings.swipeDelete.A）が押せない")

        // bridge の側: 登録した端末が、ちょうど1件だけ、登録の結果の ID で出ている（0件の「登録済みの端末はありません」は通さない）
        let devices = try fixtures.bridge.run(["devices", "A"])
        XCTAssertEqual(devices.rc, 0, "devices A が失敗（中身は出さない）")
        XCTAssertEqual(try deviceRowIDs(devices.out, pc: "A"), [registeredDevice],
                       "bridge の devices の端末が、登録した端末と一致しない（中身は出さない）")
    }

    // S2: A に登録済み。この端末の鍵の1行を B に渡し、返った1行を貼って B を追加する
    // 30秒を超える理由: 本物の PC に2台目を登録し、貼り付けの文字を打つ。上限は slow-tests.d/e2e-pairing-decisions.txt
    func testS2PasteRegistration() throws {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()
        try fixtures.registerA(app: app)  // 設定を閉じて終わる

        // 1. 設定を開く（端末 → PC 名の一覧 → 設定）
        let machine = element(app, "screen.machine")
        XCTAssertTrue(waitHittable(machine), "PC 名の一覧（screen.machine）が押せない")
        XCTAssertTrue(element(app, "mark.screen.accepts").waitForExistence(timeout: 30), "画面が次の入力を受けられる状態にならない")
        machine.tap()
        let settings = element(app, "screen.settings")
        if !waitHittable(settings) {
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "s2-after-machine-tap"
            add(tree)
        }
        XCTAssertTrue(waitHittable(settings), "設定の入口（screen.settings）が押せない")
        settings.tap()
        XCTAssertTrue(waitSettingsOpen(app), "設定が開かない")

        // 2. 鍵の1行を JSON として読む（v が 1、kind が ikesu-device）。指紋は、この端末の鍵の物
        let deviceLine = element(app, "settings.deviceLine")
        XCTAssertTrue(scrollIntoView(deviceLine, in: app), "この端末の鍵の1行（settings.deviceLine）が前に出ない")
        let line = deviceLine.label
        let device = try XCTUnwrap(lastJSONObject(line), "鍵の1行が JSON でない（中身は出さない）")
        XCTAssertEqual(device["v"] as? Int, 1, "鍵の1行の v が 1 でない")
        XCTAssertEqual(device["kind"] as? String, "ikesu-device", "鍵の1行の kind が違う")
        let fingerprintText = element(app, "settings.fingerprint")
        XCTAssertTrue(scrollIntoView(fingerprintText, in: app), "鍵の指紋（settings.fingerprint）が前に出ない")
        let deviceFingerprint = try XCTUnwrap(fingerprints(in: fingerprintText.label).first,
                                              "鍵の指紋の形が違う（中身は出さない）")

        // 3. B の devices add に渡す。返った1行（接続情報）を貼る
        let added = try fixtures.bridge.run(["devices-add", "B", line])
        XCTAssertEqual(added.rc, 0, "devices-add B が失敗（中身は出さない）")
        let link = try Fixtures.linkText(fromCLIOutput: added.out)
        // devices add の標準エラーは「登録したスマホの鍵の指紋」と「この PC の鍵の指紋」の2行。行の名前ごとに指紋を取り、
        // 端末の指紋は設定の鍵の指紋と、PC の指紋は B の bridge の QR の指紋と、それぞれ同じであること（欄の取り違えを通さない）
        let phoneFingerprint = try XCTUnwrap(labeledFingerprint(added.err, label: "登録したスマホの鍵の指紋:"),
                                             "devices-add の標準エラーに、端末の鍵の指紋の行が無い（中身は出さない）")
        XCTAssertEqual(phoneFingerprint, deviceFingerprint, "devices-add の端末の指紋が、設定の鍵の指紋と同じでない")
        let listed = try fixtures.bridge.run(["devices", "B"])
        XCTAssertEqual(listed.rc, 0, "devices B が失敗（中身は出さない）")
        let linkDevice = try XCTUnwrap(lastJSONObject(link)?["device"] as? String, "接続情報に端末の ID が無い（中身は出さない）")
        XCTAssertEqual(try deviceRowIDs(listed.out, pc: "B"), [linkDevice],
                       "B の devices の端末が、貼った接続情報の端末と一致しない（中身は出さない）")
        // PC B の鍵の指紋（確認に出るもの）は、B の bridge を pairhelper で見た時の QR の指紋と同じ
        let bridgeB = try fixtures.bridge.run(["pair-start", "B"])
        XCTAssertEqual(bridgeB.rc, 0, "pair-start B が失敗（中身は出さない）")
        let bridgeFingerprint = try pairingFromPairHelper(bridgeB.out).fingerprint
        let pcFingerprint = try XCTUnwrap(labeledFingerprint(added.err, label: "この PC の鍵の指紋:"),
                                          "devices-add の標準エラーに、PC の鍵の指紋の行が無い（中身は出さない）")
        XCTAssertEqual(pcFingerprint, bridgeFingerprint, "devices-add の PC の指紋が、B の bridge の指紋と同じでない")

        // 欄と「追加」は設定の下のほうにある。iPad では画面の外で、見えるまで木に無い
        let input = element(app, "settings.linkInput")
        XCTAssertTrue(scrollIntoView(input, in: app), "接続情報の欄（settings.linkInput）が見えない")
        input.tap()
        input.typeText(link)
        let addLink = element(app, "settings.addLink")
        XCTAssertTrue(scrollIntoView(addLink, in: app), "貼り付けの「追加」（settings.addLink）が見えない")
        addLink.tap()

        // 4. 指紋の確認。確認の文に B の指紋が出る
        let confirm = app.buttons["pairing.confirm"].firstMatch
        XCTAssertTrue(waitConfirmReady(app), "指紋の確認（pairing.confirm）が出ない")
        XCTAssertTrue(faceShows(app, "B を追加しますか"), "確認の題に B が出ない")
        XCTAssertEqual(pairingCheckProblems(app, name: "B", fingerprint: bridgeFingerprint), [], "貼り付けの照合の名前・指紋が合わない")
        XCTAssertEqual(app.buttons.matching(identifier: "pairing.confirm").count, 1, "貼り付けの照合の肯定が1つでない")
        confirm.tap()

        // 5. 設定を閉じ、両方の PC が一覧に出て、どちらもつながっている（「（未接続）」が無い）
        element(app, "settings.close").tap()
        XCTAssertTrue(waitHittable(element(app, "screen.machine")), "設定の後に PC 名の一覧が押せない")
        element(app, "screen.machine").tap()
        for name in ["A", "B"] {
            let row = element(app, "screen.machine.\(name)")
            XCTAssertTrue(row.waitForExistence(timeout: 20), "PC \(name) の行（screen.machine.\(name)）が出ない")
            XCTAssertTrue(row.label.contains(name), "行の名前が \(name) でない: \(row.label)")
            XCTAssertTrue(waitLabel(row, notContaining: "（未接続）", timeout: 30),
                          "PC \(name) が、つながるのを待っても「（未接続）」のまま: \(row.label)")
        }
    }

    // S18: 未登録で、不正な接続情報と QR を断る。断った理由の文は、条件ごとに1つ（同じ文を続けて見ない）
    // 30秒を超える理由: 不正な接続情報を6つ・QR を3つ、1つずつ打って理由の文を確かめる。上限は slow-tests.d/e2e-pairing-decisions.txt
    func testS18aBadLinkTexts() throws {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()

        // 1. 中央の「設定を開く」→ 貼り付けの欄
        let action = element(app, "screen.statusAction")
        XCTAssertTrue(waitHittable(action), "設定への入口（screen.statusAction）が押せない")
        action.tap()
        XCTAssertTrue(waitSettingsOpen(app), "設定が開かない")
        let addLink = element(app, "settings.addLink")
        XCTAssertTrue(scrollIntoView(addLink, in: app), "接続情報で追加（settings.addLink）が出ない")

        // 有効な接続情報の元（鍵の1行を PC A に渡して返してもらう。これは、壊す条件を1つだけ入れるための元）
        let deviceLine = element(app, "settings.deviceLine")
        XCTAssertTrue(scrollIntoView(deviceLine, in: app), "この端末の鍵の1行（settings.deviceLine）が前に出ない")
        let added = try fixtures.bridge.run(["devices-add", "A", deviceLine.label])
        XCTAssertEqual(added.rc, 0, "devices-add A が失敗（中身は出さない）")
        let valid = try XCTUnwrap(lastJSONObject(added.out), "接続情報が JSON でない（中身は出さない）")
        let relay = try XCTUnwrap(valid["relay"] as? String, "接続情報に relay が無い")
        let port = relay.components(separatedBy: ":").last ?? ""

        // 2. 貼り付け: 条件ごとに貼って「追加」。順は、壊れた JSON → http:// → kind が違う → loopback でない ws:// → 鍵の長さ → パスの付いた URL
        var linkCases: [(String, String, String)] = []  // (名前, 貼る文, 出る文)
        linkCases.append(("壊れた JSON", String(lastJSONText(added.out).prefix(40)), "ikesu の接続情報ではありません"))
        linkCases.append(("http://", changed(valid, ["relay": "http://127.0.0.1:\(port)"]), "中継の URL は wss:// で始まる必要があります"))
        linkCases.append(("kind が違う", changed(valid, ["kind": "ikesu-other"]), "ikesu の接続情報ではありません"))
        linkCases.append(("loopback でない ws://", changed(valid, ["relay": "ws://relay.example.com:\(port)"]), "中継の URL は wss:// で始まる必要があります"))
        linkCases.append(("鍵の長さが違う", changed(valid, ["device": base64url(count: 8)]), "接続情報の中身の長さが合いません"))
        linkCases.append(("パスの付いた URL", changed(valid, ["relay": "wss://127.0.0.1:\(port)/path"]), "この中継の URL は使えません"))

        let before = try observeCount("relay-requests")
        let input = element(app, "settings.linkInput")
        // 押せる範囲は、画面の端ではなく、設定の面（シート）の中で見る（iPad のシートは画面の下の端より上で終わる）
        let sheet = settingsScroll(app, containing: addLink)
        for (name, text, expected) in linkCases {
            // 前の文の「追加」で、欄は上へ送られて隠れている。先に上へ送ると、無駄な往復が減る
            XCTAssertTrue(scrollIntoView(input, in: app, upFirst: true), "\(name): 接続情報の欄（settings.linkInput）が前に出ない")
            replaceText(in: input, with: text)
            // 貼ると欄が伸び、「追加」がシートの下へ出る事がある（iPad）。押す前に、押せる所まで送る
            XCTAssertTrue(scrollIntoView(addLink, in: sheet, maxSwipes: 8), "\(name): 接続情報で追加（settings.addLink）が押せる所に出ない")
            addLink.tap()
            let error = element(app, "settings.linkError")
            XCTAssertTrue(error.waitForExistence(timeout: 10), "\(name): 理由の文（settings.linkError）が出ない")
            XCTAssertTrue(waitLabel(error, equals: expected), "\(name): 理由の文が違う: \(error.label)")
            XCTAssertFalse(app.buttons["pairing.confirm"].exists, "\(name): 確認へ進んでしまった")
        }

        // 4. 設定を閉じ、登録が増えていない（「PC が登録されていません」が出る）。中継に登録の要求も届いていない
        element(app, "settings.close").tap()
        let status = element(app, "screen.status")
        XCTAssertTrue(status.waitForExistence(timeout: 15), "登録が無いままの案内（screen.status）が出ない")
        XCTAssertTrue(waitLabel(status, contains: "PC が登録されていません"), "登録が増えた: \(status.label)")
        let after = try observeCount("relay-requests")
        XCTAssertEqual(after, before, "断った後に、中継へ要求が届いた（\(before) → \(after)）")
    }

    /// S18 の2本目: QR の3件（貼り付けの6件は1本目）。前の状態には頼らず、同じ準備から始める
    func testS18bBadQRCodes() throws {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()

        // 1. 中央の「設定を開く」→ 貼り付けの欄
        let action = element(app, "screen.statusAction")
        XCTAssertTrue(waitHittable(action), "設定への入口（screen.statusAction）が押せない")
        action.tap()
        XCTAssertTrue(waitSettingsOpen(app), "設定が開かない")
        let addLink = element(app, "settings.addLink")
        XCTAssertTrue(scrollIntoView(addLink, in: app), "接続情報で追加（settings.addLink）が出ない")

        // 有効な接続情報の元（鍵の1行を PC A に渡して返してもらう。これは、壊す条件を1つだけ入れるための元）
        let deviceLine = element(app, "settings.deviceLine")
        XCTAssertTrue(scrollIntoView(deviceLine, in: app), "この端末の鍵の1行（settings.deviceLine）が前に出ない")
        let added = try fixtures.bridge.run(["devices-add", "A", deviceLine.label])
        XCTAssertEqual(added.rc, 0, "devices-add A が失敗（中身は出さない）")
        let valid = try XCTUnwrap(lastJSONObject(added.out), "接続情報が JSON でない（中身は出さない）")
        let relay = try XCTUnwrap(valid["relay"] as? String, "接続情報に relay が無い")
        let port = relay.components(separatedBy: ":").last ?? ""

        _ = (valid, relay, port)   // 準備の確かめ（上と同じ）。QR の確かめでは、中身の文は使わない
        let before = try observeCount("relay-requests")
        // 3. QR: 条件ごとに、QR で追加（差し込み口が文字を渡す）。断った理由の文は、表のとおり
        let started = try fixtures.bridge.run(["pair-start", "A"])
        XCTAssertEqual(started.rc, 0, "pair-start A が失敗（中身は出さない）")
        let qr = try pairingFromPairHelper(started.out).qr
        let qrCases: [(String, String, String)] = [
            ("期限切れ", try changedQR(qr, ["exp": 1]), "この QR は期限が切れています。PC でもう一度出してください"),
            ("tag が大文字", try changedQR(qr, ["tag": "A" + String(qrTag(qr).dropFirst())]), "QR のタグが不正です"),
            ("room が31バイト", try changedQR(qr, ["room": base64url(count: 31)]), "QR の中身の長さが合いません"),
        ]
        let scan = element(app, "settings.scanQR")
        for (name, text, expected) in qrCases {
            try fixtures.setHookFile("qr", text)
            XCTAssertTrue(scrollIntoView(scan, in: app, upFirst: true), "\(name): QR で追加（settings.scanQR）が出ない")   // 貼り付けの欄より上にある
            scan.tap()
            let error = element(app, "pairing.error")
            XCTAssertTrue(error.waitForExistence(timeout: 20), "\(name): 理由の文（pairing.error）が出ない")
            XCTAssertTrue(waitLabel(error, equals: expected), "\(name): 理由の文が違う: \(error.label)")
        }

        // 4. 設定を閉じ、登録が増えていない（「PC が登録されていません」が出る）。中継に登録の要求も届いていない
        element(app, "settings.close").tap()
        let status = element(app, "screen.status")
        XCTAssertTrue(status.waitForExistence(timeout: 15), "登録が無いままの案内（screen.status）が出ない")
        XCTAssertTrue(waitLabel(status, contains: "PC が登録されていません"), "登録が増えた: \(status.label)")
        let after = try observeCount("relay-requests")
        XCTAssertEqual(after, before, "断った後に、中継へ要求が届いた（\(before) → \(after)）")
    }

    // MARK: 試験の中だけで使う助け

    /// 照合の面（画面の中）に、ある文字が出ている
    private func faceShows(_ app: XCUIApplication, _ text: String) -> Bool {
        app.descendants(matching: .any)
            .containing(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.exists
    }

    /// 欄の中身を全部消してから、新しい文を入れる。右の端を押して、カーソルを末尾に置く（真ん中を押すと、折れた行の途中に
    /// カーソルが入り、後ろの文字が消えずに残る）。消えた事と、入れた後の値が text と同じ事を確かめる。中身は出さず、長さだけ
    private func replaceText(in field: XCUIElement, with text: String) {
        // 右の下の端を押す（折れた行の右の端を押すと、1行目の行末にカーソルが入り、後ろが残る）
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.85)).tap()
        let before = ((field.value as? String) ?? "").count
        // 消す文字の数は、入力の仕方で1回に1字ずつ消えない事がある。残りがあれば、残りの数だけ、少ない回数まで消し直す
        for _ in 0..<4 {
            let left = (field.value as? String) ?? ""
            if left.isEmpty || left == (field.placeholderValue ?? "") { break }
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: left.count))
        }
        let cleared = (field.value as? String) ?? ""
        XCTAssertTrue(cleared.isEmpty || cleared == (field.placeholderValue ?? ""),
                      "欄が消えていない（残り \(cleared.count) 字。消す前は \(before) 字）")
        field.typeText(text)
        let typed = (field.value as? String) ?? ""
        XCTAssertTrue(typed == text, "入れた後の欄の値が、入れた文と違う（長さ \(typed.count) / \(text.count)）")
    }

    /// pairhelper の標準出力の1行目（{"qr":…,"fingerprint":…}）から、QR と指紋を取る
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

    private func lastJSONText(_ text: String) -> String {
        String(text.split(whereSeparator: \.isNewline).last { $0.hasPrefix("{") } ?? "")
    }

    /// 文字列の中の指紋（8 組の 16 進の2桁を : でつないだもの）を、出た順に返す
    private func fingerprints(in text: String) -> [String] {
        text.matches(of: /[0-9a-f]{2}(?::[0-9a-f]{2}){7}/).map { String($0.output) }
    }

    /// 標準エラーの「<名前>: <指紋>（…）」の行から、その行の指紋だけを取る（名前の行を指定する。別の行の指紋は取らない）
    private func labeledFingerprint(_ text: String, label: String) -> String? {
        guard let line = text.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix(label) }) else { return nil }
        return fingerprints(in: String(line)).first
    }

    /// `devices` の出力（1行が「端末 ID TAB 名前 TAB 権限 TAB 作成日時」）から、端末 ID の列を返す。
    /// 0件の文（「登録済みの端末はありません」）は行ではないので、空の列にはしない（失敗にする）。形が違う行があれば失敗
    private func deviceRowIDs(_ out: String, pc: String) throws -> [String] {
        let lines = out.split(whereSeparator: \.isNewline).map(String.init)
        var ids: [String] = []
        for line in lines {
            let columns = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard columns.count == 4, !columns[0].isEmpty else {
                XCTFail("PC \(pc) の devices の行の形が違う（中身は出さない）")
                return []
            }
            ids.append(String(columns[0]))
        }
        return ids
    }

    /// 接続情報の辞書の項目を変えて、貼る文にする（ほかの項目は変えない）
    private func changed(_ object: [String: Any], _ updates: [String: Any]) -> String {
        var copy = object
        for (key, value) in updates { copy[key] = value }
        let data = try? JSONSerialization.data(withJSONObject: copy, options: [.sortedKeys])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// QR の文字列の項目を変えて、ファイルに書く文にする
    private func changedQR(_ qr: String, _ updates: [String: Any]) throws -> String {
        let object = try XCTUnwrap(lastJSONObject(qr), "QR が JSON でない")
        return changed(object, updates)
    }

    private func qrTag(_ qr: String) -> String {
        (lastJSONObject(qr)?["tag"] as? String) ?? ""
    }

    /// 長さが決まった、詰めない base64url の文字列（正規の形の、長さだけが違う値を作るため）
    private func base64url(count: Int) -> String {
        Data(repeating: 0x41, count: count).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// 設定の面の中で、ある部品を含むスクロールの入れ物（シートの中の見える範囲）。見つからなければ画面全体
func settingsScroll(_ app: XCUIApplication, containing element: XCUIElement) -> XCUIElement {
    let forms = app.collectionViews.containing(.any, identifier: element.identifier).firstMatch
    if forms.exists { return forms }
    let scroll = app.scrollViews.containing(.any, identifier: element.identifier).firstMatch
    return scroll.exists ? scroll : app
}
