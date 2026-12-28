import XCTest

/// 判断待ちの詳細の細かい動き（iPhone。登録は試験ごとに1回）。
/// 試験 A: 一覧の2件目の行（本文は2件目だけ）・単一選択をもう一度押す・組の選択肢を開く・閉じる。
/// 試験 B: コメントの 🎤（録音中・待機・文字がコメントに入る・PC の入力欄には入らない）・切れて閲覧のみの間はコメントを打てない。
/// 既にほかの試験が見ている物（S3: 鍵の解除と選択肢の表示、S4: 1件の回答、S5: 2件目の本文・組の選択肢を開いて選ぶ・あとで）は、ここでは外す。
/// 未確認（アプリに識別子が無い）: 設定の「もう一度」（つなぎ直し）と、裏から戻った時の PC の状態の読み直し（設定の状態の文に識別子が無い）。
@MainActor
final class PanelDetailsTests: E2ECase {
    private var fixtures: Fixtures {
        Fixtures(bridge: bridge, directory: e2eDirectory)
    }

    // A: 2件目の行の本文だけが出る。単一選択は、もう一度押しても外れない（設計 9.3・B5）。組の選択肢は、開く・閉じる
    // 上限は 180 秒（登録 1 回と、2件の判断待ち、組の開け閉め）。
    func testPanelRowsSingleAndGroup() throws {
        let f = fixtures
        try f.resetHost()
        try f.setBiometry(.approve)
        let app = f.launchFresh()
        try f.registerA(app: app)
        let single = Fixtures.asks["s4"]!, group = Fixtures.asks["s5-2"]!
        try f.ask("s4")
        try f.ask("s5-2")
        XCTAssertTrue(try f.waitForPending(title: single.title, pc: "A", within: 30), "判断待ち（s4）が list A に出ない")
        XCTAssertTrue(try f.waitForPending(title: group.title, pc: "A", within: 30), "判断待ち（s5-2）が list A に出ない")

        // 1: 一覧の2件目の行を押すと、2件目の本文（決まった文字）が出る。1件目の本文は出ない
        let bell = element(app, "screen.bell")
        XCTAssertTrue(waitHittable(bell), "ベル（screen.bell）が押せない")
        bell.tap()
        let rows = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "decisions.row."))
        XCTAssertTrue(rows.element(boundBy: 1).waitForExistence(timeout: 20), "2件目の行（decisions.row）が出ない")
        let second = rows.element(boundBy: 1)
        let secondAsk = [single, group].first { second.label.contains($0.title) }
        let firstAsk = [single, group].first { $0.name != secondAsk?.name }
        let mine = try XCTUnwrap(secondAsk, "2件目の行が、どちらの判断待ちでもない: \(second.label)")
        let other = try XCTUnwrap(firstAsk)
        second.tap()
        XCTAssertTrue(bodyMarker(mine.marker, in: app).waitForExistence(timeout: 30), "2件目の本文（\(mine.marker)）が出ない")
        XCTAssertFalse(bodyMarker(other.marker, in: app).exists, "1件目の本文（\(other.marker)）が、2件目を開いた時に出ている")
        XCTAssertTrue(backToList(app), "一覧に戻れない")

        // 2: 単一選択（s4）。選んだ選択肢をもう一度押しても、外れない（設計 B5・MainActivity.kt:488）
        let s4Row = decisionRow(app, title: single.title)
        XCTAssertTrue(scrollIntoView(s4Row, in: app), "s4 の行（decisions.row）が押せない")
        s4Row.tap()
        let ok = element(app, "decisions.option.ok")
        XCTAssertTrue(waitHittable(ok, timeout: 30), "選択肢（decisions.option.ok）が出ない")
        let answer = element(app, "decisions.answer")
        ok.tap()
        XCTAssertTrue(waitUntil(within: 10) { ok.isSelected }, "選んだ選択肢（ok）が選ばれた印になっていない")
        XCTAssertTrue(waitUntil(within: 10) { answer.exists && answer.isEnabled }, "選んだ後、回答のボタンが押せない")
        ok.tap()
        XCTAssertTrue(waitUntil(within: 10) { ok.isSelected }, "単一選択をもう一度押したら外れた（設計 B5 では外れない）")
        XCTAssertTrue(answer.isEnabled, "もう一度押した後、回答のボタンが押せない")
        XCTAssertTrue(backToList(app), "一覧に戻れない（s4）")

        // 3: 組の選択肢（s5-2）。「選択肢を開く」で組の選択肢が出て、もう一度押すと閉じる
        let groupRow = decisionRow(app, title: group.title)
        XCTAssertTrue(scrollIntoView(groupRow, in: app), "s5-2 の行（decisions.row）が押せない")
        groupRow.tap()
        let open = element(app, "decisions.group.time")
        XCTAssertTrue(waitHittable(open, timeout: 30), "選択肢を開く（decisions.group.time）が押せない")
        let choice = element(app, "decisions.groupChoice.space_3h")
        open.tap()
        XCTAssertTrue(waitHittable(choice, timeout: 10), "開いた組の選択肢（space_3h）が出ない")
        open.tap()
        XCTAssertTrue(waitGone(choice, timeout: 10), "もう一度「選択肢を開く」を押しても、組の選択肢が閉じない")
    }

    // C: 複数選択（s5-1）。選んだ選択肢をもう一度押すと外れる。全部外れても、回答のボタンは押せる（設計: 選択の条件は付けない）
    // 上限は 180 秒（登録 1 回と、選択肢の 2 つの出し入れ）。
    func testPanelMultiDeselect() throws {
        let f = fixtures
        try f.resetHost()
        try f.setBiometry(.approve)
        let app = f.launchFresh()
        try f.registerA(app: app)
        let multi = Fixtures.asks["s5-1"]!
        try f.ask("s5-1")
        XCTAssertTrue(try f.waitForPending(title: multi.title, pc: "A", within: 30), "判断待ち（s5-1）が list A に出ない")
        waitForScreenReady(app)
        let bell = element(app, "screen.bell")
        XCTAssertTrue(bell.waitForExistence(timeout: 15), "ベル（screen.bell）が無い")
        bell.tap()
        let row = decisionRow(app, title: multi.title)
        XCTAssertTrue(scrollIntoView(row, in: app), "判断待ちの行（decisions.row）が押せない")
        row.tap()
        XCTAssertTrue(bodyMarker(multi.marker, in: app).waitForExistence(timeout: 30), "本文が出ない")

        let a = element(app, "decisions.option.a"), c = element(app, "decisions.option.c")
        let answer = element(app, "decisions.answer")
        XCTAssertTrue(waitHittable(a, timeout: 30), "選択肢（decisions.option.a）が出ない")
        a.tap()
        XCTAssertTrue(waitUntil(within: 10) { a.isSelected }, "a を選んだ印が付かない")
        c.tap()
        XCTAssertTrue(waitUntil(within: 10) { c.isSelected }, "c を選んだ印が付かない")
        // 1回目: a をもう一度押すと外れ、c は残る
        a.tap()
        XCTAssertTrue(waitUntil(within: 10) { !a.isSelected }, "複数選択で、もう一度押した a が外れない")
        XCTAssertTrue(c.isSelected, "a を外したら、c の印まで消えた")
        // 2回目: c も外れ、全部外れても回答のボタンは押せる（選択の条件は付けない）
        c.tap()
        XCTAssertTrue(waitUntil(within: 10) { !c.isSelected }, "c が外れない")
        XCTAssertTrue(waitUntil(within: 10) { answer.exists && answer.isEnabled }, "全部外れたら、回答のボタンが押せなくなった")
    }

    // B: 🎤 でコメントに文字が入る（PC の入力欄には入らない）。切れて閲覧のみの間は、コメントの欄を押してもキーボードが出ない
    // 上限は 180 秒（登録 1 回と、録音の開始・止め、切れるまでの待ち、キーボードの出ない窓 3 秒）。
    func testPanelCommentVoiceAndReadOnly() throws {
        let f = fixtures
        try f.resetHost()
        try f.setBiometry(.approve)
        let app = f.launchFresh()
        try f.registerA(app: app)
        let ask = Fixtures.asks["s5-1"]!
        try f.ask("s5-1")
        XCTAssertTrue(try f.waitForPending(title: ask.title, pc: "A", within: 30), "判断待ち（s5-1）が list A に出ない")
        waitForScreenReady(app)
        let bell = element(app, "screen.bell")
        XCTAssertTrue(bell.waitForExistence(timeout: 15), "ベル（screen.bell）が無い")
        bell.tap()
        let row = decisionRow(app, title: ask.title)
        XCTAssertTrue(scrollIntoView(row, in: app), "判断待ちの行（decisions.row）が押せない")
        row.tap()
        XCTAssertTrue(bodyMarker(ask.marker, in: app).waitForExistence(timeout: 30), "本文が出ない")

        // 4: 🎤 →「録音中」→ もう一度で「待機」。差し込み口の文字が、コメントの欄に入る。PC の入力欄には入らない
        // 詳細のコメントの 🎤 は識別子が無い（ラベルで探す）。画面の下の 🎤（screen.voice）とは識別子で分ける
        let micPredicate = NSPredicate(format: "label == %@ AND identifier != %@", "話して入力", "screen.voice")
        let start = app.buttons.matching(micPredicate).firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 30), "🎤（話して入力）が出ない")
        // 途中の文字（ZZPARTIAL）は欄の下に出るだけで、コメントには入らない。確定は2行の区間を、つないだ文字になる
        let spoken = "panel-voice-text"
        defer { for name in ["speech.partials", "speech.segments"] { try? FileManager.default.removeItem(at: f.hooksDirectory.appendingPathComponent(name)) } }
        try f.setHookFile("speech.partials", "ZZPARTIAL\nZZPARTIAL2")
        try f.setHookFile("speech.segments", "panel-voice-\ntext\n")
        let commentBefore = (element(app, "decisions.comment").value as? String) ?? ""
        start.tap()
        // 途中の文字は、録音が始まった直後から出る（1つ目を見逃さないように、押してすぐ見る）
        let partial = element(app, "decisions.voice.partial")
        var seen: [String] = []
        XCTAssertTrue(waitUntil(within: 15) {
            let text = partial.exists ? partial.label : ""
            if seen.last != text { seen.append(text) }
            return text == "ZZPARTIAL2"
        }, "途中の文字が、判断待ちのコメントの欄の下に2つ目まで出ない: \(seen)")
        XCTAssertTrue(seen.contains("ZZPARTIAL"), "途中の文字の1つ目が、2つ目に替わる前に出ていない: \(seen)")
        let stop = app.buttons["録音を止める"]
        XCTAssertTrue(waitHittable(stop, timeout: 10), "録音を止めるボタンが出ない")
        XCTAssertEqual(stop.value as? String, "録音中", "録音中の文（値）が出ない")
        XCTAssertEqual((element(app, "decisions.comment").value as? String) ?? "", commentBefore,
                       "途中の文字が、コメントの欄に入っている")
        stop.tap()
        XCTAssertTrue(waitUntil(within: 15) { app.buttons.matching(micPredicate).firstMatch.exists && (app.buttons.matching(micPredicate).firstMatch.value as? String) == "待機" },
                      "止めた後に「待機」に戻らない")
        let comment = element(app, "decisions.comment")
        XCTAssertTrue(waitUntil(within: 15) { ((comment.value as? String) ?? "").contains(spoken) },
                      "文字がコメントの欄に入らない: \((comment.value as? String) ?? "（読めない）")")
        XCTAssertFalse(((comment.value as? String) ?? "").contains("ZZPARTIAL"), "途中の文字が、止めた後もコメントに入っている")
        let input = element(app, "screen.input")
        XCTAssertFalse(((input.value as? String) ?? "").contains(spoken), "文字が PC の入力欄に入っている")

        // 5: 切れて閲覧のみの間は、コメントの欄を押してもキーボードが出ない（設計 B10・DESIGN 651）
        let stopped = try f.bridge.run(["stop-relay"])
        XCTAssertEqual(stopped.rc, 0, "中継を止められない: \(stopped.err)")
        // 中継は試験をまたいで残る（reset は中継を捨てない）。終わり（失敗したときも）に起こし直す
        defer { _ = try? f.bridge.run(["start-relay"]) }
        let readOnly = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "閲覧のみ")).firstMatch
        XCTAssertTrue(readOnly.waitForExistence(timeout: 30), "切れた後の「閲覧のみ」の印が出ない")
        XCTAssertTrue(bodyMarker(ask.marker, in: app).exists, "閲覧のみの間に、読めていた本文が消えた")
        comment.tap()
        XCTAssertFalse(waitUntil(within: 3) { app.keyboards.firstMatch.exists }, "閲覧のみの間にキーボードが出た")
    }

    /// 詳細の「戻る」で一覧へ戻る。一覧の件数（decisions.count）が押せるまで待つ
    /// 狭い幅の詳細（戻る・左端から払う・途中で離す・戻ってすぐ別の行）を、本物の操作で行き来する。
    /// 払って離した時は、同じ詳細のまま、選んだ選択肢が残り、回答が押せる。戻る・払うは、1回ごとに一覧へ戻り、同じ行をまた開ける
    func testNarrowDetailBackSwipeAndNextRow() throws {
        let f = fixtures
        try f.resetHost()
        try f.setBiometry(.approve)
        let app = f.launchFresh()
        try f.registerA(app: app)
        let first = Fixtures.asks["s3-1"]!, second = Fixtures.asks["s3-2"]!
        try f.ask("s3-1")
        try f.ask("s3-2")
        XCTAssertTrue(try f.waitForPending(title: first.title, pc: "A", within: 30), "判断待ち 1件目が list A に出ない")
        XCTAssertTrue(try f.waitForPending(title: second.title, pc: "A", within: 30), "判断待ち 2件目が list A に出ない")
        let bell = element(app, "screen.bell")
        XCTAssertTrue(element(app, "mark.screen.accepts").waitForExistence(timeout: 30), "画面が次の入力を受けられない")
        bell.tap()
        XCTAssertTrue(element(app, "decisions.count").waitForExistence(timeout: 20), "判断待ちの一覧が開かない")

        func openRow(_ title: String, _ marker: String) {
            let row = decisionRow(app, title: title)
            XCTAssertTrue(scrollIntoView(row, in: app), "行（\(title)）が押せない")
            row.tap()
            XCTAssertTrue(waitHittable(bodyMarker(marker, in: app), timeout: 30), "詳細の本文（\(marker)）が出ない")
        }
        func backToList(_ what: String) {
            XCTAssertTrue(element(app, "decisions.count").waitForExistence(timeout: 10), "\(what): 一覧に戻らない")
        }

        // 1. 戻るボタンで一覧へ戻り、同じ行をまた開ける（2回）
        for _ in 1...2 {
            openRow(first.title, first.marker)
            app.navigationBars.buttons.firstMatch.tap()
            backToList("戻る")
        }
        // 2. 左端から最後まで払って一覧へ戻り、同じ行をまた開ける（2回）
        for _ in 1...2 {
            openRow(first.title, first.marker)
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
                .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)))
            backToList("払う")
        }
        // 3. 選んで、左端から幅の1/4まで払って離す（半分より手前なので戻る）。同じ詳細のまま、選択が残り、回答が押せる
        openRow(first.title, first.marker)
        let option = element(app, "decisions.option.ok")
        XCTAssertTrue(waitHittable(option), "選択肢（decisions.option.ok）が押せない")
        option.tap()
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)),
                   withVelocity: .slow, thenHoldForDuration: 0.5)
        XCTAssertTrue(waitHittable(bodyMarker(first.marker, in: app), timeout: 5), "途中で離した後、詳細のまま（本文が出ない）")
        XCTAssertTrue(waitHittable(element(app, "decisions.answer"), timeout: 5), "途中で離した後、回答する（decisions.answer）が押せない")
        // 4. 戻るを押して、すぐ別の行を開く（2回）。別の行の詳細が出て、消えない
        for _ in 1...2 {
            app.navigationBars.buttons.firstMatch.tap()
            backToList("戻る後")
            openRow(second.title, second.marker)
            XCTAssertTrue(waitHittable(bodyMarker(second.marker, in: app), timeout: 3), "別の行の詳細が消えた")
            app.navigationBars.buttons.firstMatch.tap()
            backToList("戻る後の別の行")
        }
    }

    private func backToList(_ app: XCUIApplication) -> Bool {
        let back = element(app, "decisions.back")
        guard waitHittable(back, timeout: 10) else { return false }
        back.tap()
        return waitHittable(element(app, "decisions.count"), timeout: 10)
    }
}
