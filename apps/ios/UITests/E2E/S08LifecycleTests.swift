import XCTest

/// S8 裏へ回ったときのロックと解除、S9 認証をやめる・鍵が無効（設計 9.3 の S8・S9、手順の表）。
@MainActor
final class S08LifecycleTests: E2ECase {
    private var fixtures: Fixtures {
        Fixtures(bridge: bridge, directory: e2eDirectory)
    }

    // MARK: - S8

    // 標準の上限（30秒）を超える理由（slow-tests.d/e2e-screen.txt と同じ）: ホームへ出て戻るため、アプリの前面化と判断待ちの出し入れを待つ。認証を2回通し、入力欄の文字の残りを空にする
    func testS8LockAfterBackground() throws {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()
        try fixtures.registerA(app: app)
        waitForScreenReady(app)
        let specS8 = try XCTUnwrap(Fixtures.asks["s8"])
        let specS4 = try XCTUnwrap(Fixtures.asks["s4"])
        let wide = app.frame.width >= 600  // iPad の広い幅では、パネルと端末が並ぶ（端末の入力欄が、パネルを閉じる前から見える）

        // 行 1: 入力欄に文字を打ってから（送らない）、ベル → 行 → 本文を見る
        let input = element(app, "screen.input")
        input.tap()
        input.typeText("echo kept >> ~/s8.txt")  // 送らない
        try fixtures.ask("s8")
        XCTAssertTrue(try fixtures.waitForPending(title: specS8.title, pc: "A", within: 30), "判断待ち（s8）が一覧に出ない")
        // 1件なので、ベルで詳細が直に出る（行は押さない。詳細の中身が出る）。押す前に、アプリが1件を受けた事を見る（PC の側の待ちだけでは足りない）
        XCTAssertTrue(waitLabel(element(app, "screen.bell.count"), equals: "1"), "ベルの件数が1になっていない（アプリがまだ受けていない）")
        element(app, "screen.bell").tap()
        XCTAssertTrue(waitUntil(within: 20) { panelDetailIsShown(app) }, "1件のベルで、詳細が直に出ない")
        let heading = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", specS8.title)).firstMatch
        XCTAssertTrue(waitHittable(heading, timeout: 20), "直に開いた詳細に、題（\(specS8.title)）が出ていない")
        XCTAssertTrue(waitHittable(bodyMarker(specS8.marker, in: app), timeout: 20), "認証の後に、本文の決まった文字が前に出ない")

        // 行 2: 認証を wait にして、ホームへ出て、PC 側で1件足して、戻る
        try fixtures.setBiometry(.wait)
        XCUIDevice.shared.press(.home)
        try fixtures.ask("s4")
        XCTAssertTrue(try fixtures.waitForPending(title: specS4.title, pc: "A", within: 30), "裏にいる間の判断待ち（s4）が一覧に出ない")
        app.activate()
        XCTAssertTrue(waitUntil(within: 20) { app.state == .runningForeground }, "アプリが前面に戻らない")

        // 行 2 の確かめ: 一覧の件数（2）が見え、新しい行があり、本文の文字は画面のどこにも無い
        let count = element(app, "decisions.count")
        XCTAssertTrue(waitHittable(count, timeout: 20), "戻った後、一覧の件数（decisions.count）が前に出ない")
        XCTAssertTrue(waitUntil(within: 20) { count.label == "判断待ち 2 件" }, "一覧の件数が「判断待ち 2 件」にならない: \(count.label)")
        XCTAssertTrue(waitHittable(decisionRow(app, title: specS4.title), timeout: 20), "裏で足した判断待ちの行が押せない")
        XCTAssertFalse(bodyMarker(specS8.marker, in: app).exists, "裏へ回った後、詳細の本文が残っている")

        // 行 3: 同じ行を押す → 鍵の表示のまま（本文が無い）
        decisionRow(app, title: specS8.title).tap()
        XCTAssertTrue(waitHittable(element(app, "decisions.unlock"), timeout: 20), "戻った後、鍵の表示（decisions.unlock）が前に出ない")
        XCTAssertFalse(bodyMarker(specS8.marker, in: app).exists, "認証の前に、本文を出した")

        // 行 4: approve にして、その場で待つ（同じ詳細に、本文が出る）
        try fixtures.setBiometry(.approve)
        XCTAssertTrue(waitHittable(bodyMarker(specS8.marker, in: app), timeout: 30), "認証の後、同じ詳細に本文が前に出ない")

        // iPad の広い幅: パネルを閉じる前に、PC の画面が開き直されていて、入力欄に裏へ回る前の文字が残っている（パネルを開いたままの復帰を見分ける）。
        // 入力欄は、つながっていない間も押せるので、入力欄だけでは開き直したかどうかが分からない
        if wide {
            waitForScreenReady(app)
            XCTAssertTrue(waitHittable(input, timeout: 10), "パネルを開いたまま、端末の入力欄が前に出ない")
            XCTAssertEqual((input.value as? String) ?? "", "echo kept >> ~/s8.txt", "パネルを開いたまま、裏へ回る前の文字が入力欄に残っていない")
        }

        // 行 5: パネルを閉じる
        closeDecisionPanel(app)

        // 行 6: 入力欄に、裏へ回る前に打った文字が残っているのを見て、空にする（PC へは送られていない）
        XCTAssertTrue(waitHittable(input, timeout: 10), "パネルを閉じた後、端末の入力欄が前に出ない")
        XCTAssertEqual((input.value as? String) ?? "", "echo kept >> ~/s8.txt", "裏へ回る前に打った文字が、入力欄に残っていない")
        XCTAssertNil(pcText("A", "s8.txt"), "打ちかけの文字が PC へ送られた")
        clearInput(app)

        // 行 7: echo back を送る（画面を開き直さない）
        XCTAssertTrue(waitUntil(within: 20) { input.placeholderValue == sendablePlaceholder }, "入力欄の案内が送れるときの文にならない")
        input.tap()
        input.typeText("echo back >> ~/s8.txt")
        XCTAssertEqual((input.value as? String) ?? "", "echo back >> ~/s8.txt", "打った文字が入力欄に入っていない")
        let enter = element(app, "screen.enter")
        enter.tap()
        enter.tap()
        XCTAssertTrue(waitUntil(within: 20) { self.pcText("A", "s8.txt")?.split(separator: "\n").map(String.init).contains("back") == true },
                      "PC 側の s8.txt に back の行が出ない: [\(pcText("A", "s8.txt") ?? "無い")] 欄: [\((input.value as? String) ?? "nil")] 案内: \(input.placeholderValue ?? "nil")")
        let got = (pcText("A", "s8.txt") ?? "").split(separator: "\n").map(String.init)
        XCTAssertEqual(got, ["back"], "PC 側の s8.txt に、裏へ回る前の文字が入っている")
    }

    // MARK: - S9

    // 標準の上限（30秒）を超える理由（slow-tests.d/e2e-screen.txt と同じ）: アプリを起こし直して登録を残したまま、認証の記録を数えながら cancel と invalidated の2回を押す。設定の画面も開く
    func testS9KeyCancelAndInvalidatedPhone() throws {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let first = fixtures.launchFresh()
        try fixtures.registerA(app: first)
        waitForScreenReady(first)
        // 設計 9.3 の前提: 判断待ち1件（s9）を作ってから、起こし直す
        let spec = try XCTUnwrap(Fixtures.asks["s9"])
        try fixtures.ask("s9")
        XCTAssertTrue(try fixtures.waitForPending(title: spec.title, pc: "A", within: 30), "判断待ち（s9）が PC に出ない")
        first.terminate()

        // 起こす前に、記録の数 n0 を覚える。認証は cancel
        try fixtures.setBiometry(.cancel)
        let n0 = biometryCount()
        let app = XCUIApplication()
        app.launchEnvironment["IKESU_HOOK_DIR"] = fixtures.hooksDirectory.path  // 登録は残す（IKESU_HOOK_RESET は付けない）
        app.launch()

        // 行 1: 起こした後、鍵がかかっている。記録がちょうど1行増える（起動の自動の認証が1回、cancel で終わる）
        // 鍵の文まで待ってから比べる（接続中にも帯はあるので、帯が出たことだけでは待たない）
        let status = element(app, "screen.status")
        XCTAssertTrue(waitLabel(status, contains: "顔・指紋で開くと出ます。", timeout: 30), "鍵の文（顔・指紋で開くと出ます。）が帯に出ない: \(status.label)")
        let action = element(app, "screen.statusAction")
        XCTAssertTrue(waitHittable(action, timeout: 10), "顔・指紋で開く（screen.statusAction）が押せない")
        XCTAssertTrue(waitUntil(within: 30) { self.biometryCount() >= n0 + 1 }, "起動の自動の認証の記録が出ない")
        XCTAssertEqual(biometryCount(), n0 + 1, "起動の時の認証の記録が、ちょうど1行増えていない")
        let n = biometryCount()

        // 追加: 登録のときに読んだ鍵の1行（前の値）を控える
        func settingsPath() {
            element(app, "screen.machine").tap()
            let settings = element(app, "screen.settings")
            XCTAssertTrue(waitHittable(settings, timeout: 10), "設定への入口（screen.settings）が押せない")
            settings.tap()
        }
        settingsPath()
        let deviceLine = element(app, "settings.deviceLine")
        XCTAssertTrue(scrollIntoView(deviceLine, in: app), "鍵の1行（settings.deviceLine）が前に出ない")
        let keyBefore = deviceLine.label
        let close = element(app, "settings.close")
        close.tap()
        XCTAssertTrue(waitUntil(within: 10) { !close.exists }, "設定を閉じた後も、設定の閉じるボタン（settings.close）が残っている")

        // 行 2: 「顔・指紋で開く」を押す（cancel）。記録がちょうど1行増えるのを待つ（押す前から押せるので、押せる・無いでは待たない）
        action.tap()
        XCTAssertTrue(waitUntil(within: 20) { self.biometryCount() == n + 1 }, "やめた時に、認証の記録が1行増えない（\(n) → \(biometryCount())）")
        XCTAssertEqual(biometryCount(), n + 1, "やめた時に、記録がちょうど1行増えていない")
        XCTAssertTrue(waitHittable(element(app, "screen.statusAction"), timeout: 10), "やめた後、顔・指紋で開く（screen.statusAction）が押せない")
        XCTAssertFalse(element(app, "screen.banner").exists, "やめた時に案内（screen.banner）が出た")

        // 行 3: invalidated に替えて、もう1回押す → 鍵を作り直す
        try fixtures.setBiometry(.invalidated)
        element(app, "screen.statusAction").tap()
        XCTAssertTrue(waitUntil(within: 20) { self.biometryCount() == n + 2 }, "鍵が無効の時の記録が、ちょうど1行増えていない")
        let banner = element(app, "screen.banner")
        XCTAssertTrue(waitHittable(banner, timeout: 20), "鍵を作り直した後の案内（screen.banner）が前に出ない")
        XCTAssertTrue(banner.label.contains("鍵を作り直しました。各 PC に登録し直してください"), "案内の文が違う: \(banner.label)")

        // 行 4: 設定で、鍵の1行が変わったのを見る
        settingsPath()
        let deviceLineAfter = element(app, "settings.deviceLine")
        XCTAssertTrue(scrollIntoView(deviceLineAfter, in: app), "鍵の1行（settings.deviceLine）が前に出ない")
        XCTAssertNotEqual(deviceLineAfter.label, keyBefore, "鍵を作り直したのに、鍵の1行が変わっていない")
        XCTAssertEqual(biometryCount(), n + 2, "設定を開いた後に、認証の記録が増えた（自動でもう一度聞いている）")
    }
}
