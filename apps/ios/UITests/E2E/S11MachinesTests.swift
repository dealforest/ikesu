import XCTest

/// S11 PC の切り替え（設計 9.3 の S11・手順の表の S11）。
/// 初めの状態: A・B に登録済み。A に判断待ち1件、B に2件。認証は approve。
/// 送る先が替わったことは、PC 側のファイル（T/a/s11.txt・T/b/s11.txt）で見る。
@MainActor
final class S11MachinesTests: E2ECase {
    private var fixtures: Fixtures {
        Fixtures(bridge: bridge, directory: e2eDirectory)
    }

    /// 入力欄の案内が「送れるとき」の文（ScreenStatus.inputPlaceholder。設計 6.7）

    // 標準の上限（UI テスト 30 秒）を超える。速くできない理由: 2台を貼り付けで登録する（1台ごとに、鍵の1行と接続情報を
    // 入力する約 5 秒と、つながるまでの約 10〜20 秒）。登録は、どの試験でも初めの状態を作るのに要る。
    func testS11SwitchMachine() throws {
        let f = fixtures
        try f.resetHost()
        try f.setBiometry(.approve)
        let app = f.launchFresh()
        try f.registerAandB(app: app)
        try f.ask("s11-a")
        try f.ask("s11-b1")
        try f.ask("s11-b2")

        // 1: A の画面で echo a。見ている PC は A
        let input = app.descendants(matching: .any)["screen.input"]
        XCTAssertTrue(waitUntil(within: 15) { input.exists && input.isHittable && placeholder(input) == sendablePlaceholder },
                      "A の入力欄の案内が、送れるときの文にならない: \(placeholder(input))")
        // 上の帯の押す所は、それぞれ1つだけ（同じ識別子を2つ置かない）
        for id in ["screen.menu", "screen.machine", "screen.bell"] {
            let n = app.descendants(matching: .any).matching(identifier: id).count
            XCTAssertEqual(n, 1, "\(id) は1つだけのはず（今 \(n)）")
            let buttons = app.buttons.matching(identifier: id)
            XCTAssertEqual(buttons.count, 1, "\(id) のボタンは1つだけのはず（今 \(buttons.count)）")
            XCTAssertTrue(waitHittable(buttons.element(boundBy: 0), timeout: 10), "\(id) のボタンが押せる状態にならない")
        }
        sendLine(app, "echo a >> ~/s11.txt")

        // 2: 帯の PC 名 →「B」。一覧が閉じて、端末が前に戻る
        let machine = app.descendants(matching: .any)["screen.machine"]
        XCTAssertTrue(waitHittable(machine, timeout: 10), "PC 名（screen.machine）が押せない")
        machine.tap()
        let rowB = app.descendants(matching: .any)["screen.machine.B"]
        XCTAssertTrue(waitHittable(rowB, timeout: 10), "切り替えの一覧に B が出ない")
        let rowA = app.descendants(matching: .any)["screen.machine.A"]
        XCTAssertTrue(rowA.isSelected, "今見ている A に、選んでいる印が無い")
        XCTAssertFalse(rowB.isSelected, "見ていない B に、選んでいる印が付いている")
        rowB.tap()
        XCTAssertTrue(waitUntil(within: 10) { !rowB.exists }, "B を選んだ後も切り替えの一覧が閉じない")
        XCTAssertTrue(waitUntil(within: 10) { machine.exists && machine.isHittable && ["B ▾", "B（閲覧のみ） ▾"].contains(machine.label) },
                      "帯の PC 名が B に替わらない: \(machine.label)")

        // 3: B に鍵がかかっていれば「顔・指紋で開く」を押し、B の画面が開くのを待つ
        let statusAction = app.descendants(matching: .any)["screen.statusAction"]
        // B の鍵がかかっていれば出る。押すのは「顔・指紋で開く」だけ（自動で開けなかったのを、「開き直す」を押して救わない）
        if waitHittable(statusAction, timeout: 5) {
            XCTAssertEqual(statusAction.label, "顔・指紋で開く", "B の画面の押すボタンが「顔・指紋で開く」でない（自動で開けなかった）")
            statusAction.tap()
        }
        XCTAssertTrue(waitUntil(within: 30) { input.exists && input.isHittable && self.placeholder(input) == sendablePlaceholder },
                      "B の画面が開かない（入力欄の案内が送れるときの文にならない）: \(placeholder(input))")
        // B の鍵を開けた後は、帯が「B ▾」（閲覧のみの文が消えている）
        XCTAssertTrue(waitUntil(within: 10) { machine.label == "B ▾" }, "B の画面が開いても、帯が「B ▾」にならない: \(machine.label)")

        // 切り替えの一覧を開き直すと、印は B に移っている
        machine.tap()
        XCTAssertTrue(waitHittable(rowB, timeout: 10), "切り替えの一覧が、もう一度開かない")
        XCTAssertTrue(rowB.isSelected, "B に替えた後、B に選んでいる印が無い")
        XCTAssertFalse(rowA.isSelected, "B に替えた後も、A に印が残っている")
        app.descendants(matching: .any)["screen.machines.close"].tap()
        XCTAssertTrue(waitUntil(within: 10) { !rowB.exists }, "切り替えの一覧が閉じない")

        // 4: B の画面で echo b。送る先は B、件数は A と B の合計 3
        sendLine(app, "echo b >> ~/s11.txt")
        let count = app.descendants(matching: .any)["screen.bell.count"]
        XCTAssertTrue(waitUntil(within: 10) { count.exists && count.isHittable && count.label == "3" },
                      "ベルの件数が 3 にならない: \(count.exists ? count.label : "（無い）")")

        // 送った内容は PC 側に届くまで少し遅れる。中身が期待どおりになるまで期限つきで待つ（決まった時間は待たない）
        XCTAssertTrue(waitUntil(within: 15) { readText(f, "A", "s11.txt") == "a" },
                      "A へ送った内容が違う（A の s11.txt は a だけのはず）: \(readText(f, "A", "s11.txt") ?? "（読めない）")")
        XCTAssertTrue(waitUntil(within: 15) { readText(f, "B", "s11.txt") == "b" },
                      "B へ送った内容が違う（B の s11.txt は b だけのはず）: \(readText(f, "B", "s11.txt") ?? "（読めない）")")
    }

    /// 帯の PC 名を長押しすると、その場に小さな一覧（PC の画面の上）。外を押すと閉じる（下の一覧は出ない）。
    /// 押すと替わる（B に替わり、閉じる）。今の PC（A）を押すと閉じるだけ。短く押すと、今まで通り下から一覧が出る。
    /// 長押しの試験は、登録した2台の上で流す（初めの状態は testS11SwitchMachine と同じ）。
    func testS11LongPressPopupSwitchesMachine() throws {
        let f = fixtures
        try f.resetHost()
        try f.setBiometry(.approve)
        let app = f.launchFresh()
        try f.registerAandB(app: app)
        try f.ask("s11-a")
        try f.ask("s11-b1")

        let input = app.descendants(matching: .any)["screen.input"]
        XCTAssertTrue(waitUntil(within: 15) { input.exists && input.isHittable && placeholder(input) == sendablePlaceholder },
                      "A の入力欄の案内が、送れるときの文にならない: \(placeholder(input))")
        let machine = app.descendants(matching: .any)["screen.machine"]
        XCTAssertTrue(waitHittable(machine, timeout: 10), "PC 名（screen.machine）が押せない")
        let rowA = app.descendants(matching: .any)["screen.popup.machine.A"]
        let rowB = app.descendants(matching: .any)["screen.popup.machine.B"]
        let listClose = app.descendants(matching: .any)["screen.machines.close"]

        // 1: 長押し → その場の小さな一覧が出る。下からの一覧は出ない
        machine.press(forDuration: 1.0)
        XCTAssertTrue(waitHittable(rowB, timeout: 10), "長押しで小さな一覧（B の行）が出ない")
        XCTAssertTrue(rowA.isSelected, "今見ている A に、印が無い")
        XCTAssertFalse(listClose.exists, "長押しで、下からの一覧まで出ている")

        // 2: 外を押す → 閉じる（端末の中を押しても、下の一覧は出ない）
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(waitUntil(within: 10) { !rowB.exists }, "外を押しても、小さな一覧が閉じない")
        XCTAssertFalse(listClose.exists, "外を押して、下からの一覧が出た")

        // 3: 長押し → 今の PC（A）を押す → 閉じるだけ（替わらない・一覧は出ない）
        machine.press(forDuration: 1.0)
        XCTAssertTrue(waitHittable(rowA, timeout: 10), "長押しで小さな一覧が出ない（2回目）")
        rowA.tap()
        XCTAssertTrue(waitUntil(within: 10) { !rowA.exists }, "今の PC を押しても、小さな一覧が閉じない")
        XCTAssertFalse(listClose.exists, "今の PC を押して、一覧が出た")
        XCTAssertEqual(machine.label, "A ▾", "今の PC を押して、帯の名前が替わった: \(machine.label)")

        // 4: 長押し → B を押す → B に替わり、閉じる
        machine.press(forDuration: 1.0)
        XCTAssertTrue(waitHittable(rowB, timeout: 10), "長押しで小さな一覧が出ない（3回目）")
        rowB.tap()
        XCTAssertTrue(waitUntil(within: 10) { !rowB.exists }, "B を押しても、小さな一覧が閉じない")
        XCTAssertTrue(waitUntil(within: 10) { machine.exists && ["B ▾", "B（閲覧のみ） ▾"].contains(machine.label) },
                      "帯の PC 名が B に替わらない: \(machine.label)")
        let statusAction = app.descendants(matching: .any)["screen.statusAction"]
        if waitHittable(statusAction, timeout: 5) {
            XCTAssertEqual(statusAction.label, "顔・指紋で開く", "B の画面の押すボタンが「顔・指紋で開く」でない")
            statusAction.tap()
        }
        XCTAssertTrue(waitUntil(within: 30) { input.exists && input.isHittable && self.placeholder(input) == sendablePlaceholder },
                      "B の画面が開かない: \(placeholder(input))")

        // 5: 短く押す → 今まで通り、下から一覧が出る（B に印）。小さな一覧は出ない
        machine.tap()
        XCTAssertTrue(waitHittable(listClose, timeout: 10), "短く押した時の一覧が出ない")
        XCTAssertFalse(rowB.exists, "短く押した時に、小さな一覧まで出ている")
        XCTAssertTrue(app.descendants(matching: .any)["screen.machine.B"].isSelected, "B に選んでいる印が無い")
        listClose.tap()
        XCTAssertTrue(waitUntil(within: 10) { !listClose.exists }, "一覧が閉じない")
    }

    // MARK: 試験の中だけの道具

    /// 文字を打って、Enter を2回（1回目は文字を送り、2回目は空の改行で実行する）
    private func sendLine(_ app: XCUIApplication, _ text: String) {
        let input = app.descendants(matching: .any)["screen.input"]
        input.tap()
        input.typeText(text)
        let enter = app.descendants(matching: .any)["screen.enter"]
        XCTAssertTrue(enter.isHittable, "送るボタン（screen.enter）が押せない")
        enter.tap()
        XCTAssertTrue(enter.isHittable, "送るボタン（screen.enter）が押せない（2回目）")
        enter.tap()
    }

    private func placeholder(_ element: XCUIElement) -> String {
        (element.placeholderValue) ?? ""
    }


    /// PC 側のファイルの中身（前後の空白を除く）。ファイルが無ければ nil。ほかの失敗は試験を落とす
    private func readText(_ f: Fixtures, _ machine: String, _ name: String) -> String? {
        pcText(machine, name)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 打ちかけの文字がある時、小さな一覧で B を押すと、替えずに下の一覧を B の確かめから開く。「やめる」で A のまま、文字が残る。
    /// 閉じて送ると、文字は A に届く（替えていれば B に届く）
    func testS11PopupConfirmCancelKeepsTypedTextAndSendsToA() throws {
        let f = fixtures
        try f.resetHost()
        try f.setBiometry(.approve)
        let app = f.launchFresh()
        try f.registerAandB(app: app)
        try f.ask("s11-a")
        try f.ask("s11-b1")

        let input = app.descendants(matching: .any)["screen.input"]
        XCTAssertTrue(waitUntil(within: 15) { input.exists && input.isHittable && placeholder(input) == sendablePlaceholder },
                      "A の入力欄の案内が、送れるときの文にならない: \(placeholder(input))")
        input.tap()
        input.typeText("echo s11 >> ~/s11-kept.txt")
        let machine = app.descendants(matching: .any)["screen.machine"]
        XCTAssertTrue(waitHittable(machine, timeout: 10), "PC 名（screen.machine）が押せない")

        // 1: 長押し → B を押す → 替えずに、下の一覧が B の確かめから開く
        machine.press(forDuration: 1.0)
        let rowB = app.descendants(matching: .any)["screen.popup.machine.B"]
        XCTAssertTrue(waitHittable(rowB, timeout: 10), "長押しで小さな一覧（B の行）が出ない")
        rowB.tap()
        let confirm = app.descendants(matching: .any)["screen.machines.confirm"]
        let cancel = app.descendants(matching: .any)["screen.machines.cancel"]
        let listClose = app.descendants(matching: .any)["screen.machines.close"]
        XCTAssertTrue(waitHittable(listClose, timeout: 10), "打ちかけの文字があるのに、下の一覧が開かない")
        XCTAssertTrue(waitHittable(confirm, timeout: 10), "確かめの「切り替える」が出ない")
        XCTAssertEqual(machine.label, "A ▾", "確かめの前に、PC が替わった: \(machine.label)")

        // 2: やめる → 確かめが消え、A のまま
        XCTAssertTrue(waitHittable(cancel, timeout: 10), "確かめの「やめる」が出ない")
        cancel.tap()
        XCTAssertTrue(waitUntil(within: 10) { !confirm.exists }, "やめるを押しても、確かめが消えない")
        XCTAssertEqual(machine.label, "A ▾", "やめるの後も A のまま、というのに違う: \(machine.label)")

        // 3: 一覧を閉じる → 打ちかけの文字は残り、送ると A に届く
        listClose.tap()
        XCTAssertTrue(waitUntil(within: 10) { !listClose.exists }, "一覧が閉じない")
        XCTAssertEqual((input.value as? String) ?? "", "echo s11 >> ~/s11-kept.txt", "打ちかけの文字が残っていない")
        let enter = element(app, "screen.enter")
        enter.tap()
        enter.tap()
        XCTAssertTrue(waitUntil(within: 20) { pcText("A", "s11-kept.txt")?.contains("s11") == true },
                      "送った文字が A に届かない: [\(pcText("A", "s11-kept.txt") ?? "無い")]")
        XCTAssertNil(pcText("B", "s11-kept.txt"), "送った文字が B に届いた")
    }

    /// iPad の広い幅で判断のパネルが横に並んでいる時も、長押しで小さな一覧が出る。パネルの中を押すと、小さな一覧だけが閉じ、
    /// パネルの中は変わらない（押した行の詳細は開かない）
    func testS11PopupBesideWidePanelClosesOnlyOnTap() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "横に並ぶパネルは iPad の広い幅でだけ")
        let f = fixtures
        try f.resetHost()
        try f.setBiometry(.approve)
        let app = f.launchFresh()
        try f.registerAandB(app: app)
        try f.ask("s11-a")
        try f.ask("s11-b1")

        // 判断待ちが2件（A と B の質問）になるまで待ってから押す（1件だと、押すと詳細が直接開く）
        XCTAssertTrue(waitLabel(element(app, "screen.bell.count"), equals: "2", timeout: 20), "ベルの件数が2になっていない")
        let bell = element(app, "screen.bell")
        XCTAssertTrue(waitHittable(bell, timeout: 15), "ベル（判断待ち）が押せない")
        bell.tap()
        let row = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "decisions.row.")
        ).firstMatch
        XCTAssertTrue(waitUntil(within: 10) { row.exists }, "判断待ちの一覧（パネル）が出ない")

        // 1: パネルが出ている間も、長押しで小さな一覧が出る
        let machine = app.descendants(matching: .any)["screen.machine"]
        XCTAssertTrue(waitHittable(machine, timeout: 10), "PC 名（screen.machine）が押せない")
        machine.press(forDuration: 1.0)
        let rowB = app.descendants(matching: .any)["screen.popup.machine.B"]
        XCTAssertTrue(waitHittable(rowB, timeout: 10), "パネルが出ている間、長押しで小さな一覧（B の行）が出ない")

        // 2: パネルの中を押す → 小さな一覧だけが閉じ、パネルは変わらない（押した行の詳細は開かない）
        row.tap()
        XCTAssertTrue(waitUntil(within: 10) { !rowB.exists }, "パネルの中を押しても、小さな一覧が閉じない")
        XCTAssertTrue(row.exists, "パネルの一覧が変わった（押しが抜けて、行が替わった）")
        XCTAssertFalse(element(app, "decisions.body").exists, "押しが抜けて、押した行の詳細が開いた")

        // 3: 小さな一覧が閉じた後に、同じ行をもう一度押すと、詳細が開く（受ける面が残っていない）
        XCTAssertTrue(waitUntil(within: 10) { row.exists && row.isHittable }, "パネルの行が押せない")
        row.tap()
        XCTAssertTrue(waitUntil(within: 10) { element(app, "decisions.body").exists }, "閉じた後の行の押しが、詳細を開かない")
    }
}
