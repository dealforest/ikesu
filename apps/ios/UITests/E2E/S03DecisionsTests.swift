import XCTest

/// S3（鍵がかかった一覧と解除）・S4（一覧 → 中身 → 回答）・S5（複数選択・コメント・同じ組の選択肢・あとで）。
/// 期待値と手順は設計 9.3 の表が正。PC 側の確かめは見張りの answer-of・list だけを使う。
@MainActor
final class S03DecisionsTests: E2ECase {
    private var fixtures: Fixtures {
        Fixtures(bridge: bridge, directory: e2eDirectory)
    }

    // S3: 認証は wait。行を押すと鍵の表示だけ。approve にすると、その場で本文・選択肢が出る
    // 30秒を超える理由: 鍵の解除（認証の待ち）と本物の判断待ちの一覧を通す。上限は slow-tests.d/e2e-pairing-decisions.txt
    func testS3LockedListAndUnlock() throws {
        try fixtures.resetHost()
        try fixtures.setBiometry(.wait)
        let app = fixtures.launchFresh()
        try fixtures.registerA(app: app)
        try fixtures.ask("s3-1")
        try fixtures.ask("s3-2")
        let first = Fixtures.asks["s3-1"]!, second = Fixtures.asks["s3-2"]!
        XCTAssertTrue(try fixtures.waitForPending(title: first.title, pc: "A", within: 30), "判断待ち 1件目が list A に出ない")
        XCTAssertTrue(try fixtures.waitForPending(title: second.title, pc: "A", within: 30), "判断待ち 2件目が list A に出ない")

        // 1. ベル → 一覧の件数が2
        let bell = element(app, "screen.bell")
        XCTAssertTrue(waitHittable(bell), "ベル（screen.bell）が押せない")
        XCTAssertTrue(openDecisionList(app), "判断待ちの一覧が開かない")
        let count = element(app, "decisions.count")
        XCTAssertTrue(count.waitForExistence(timeout: 20), "判断待ちの件数（decisions.count）が出ない")
        XCTAssertTrue(waitLabel(count, equals: "判断待ち 2 件"), "件数が 2 件でない: \(count.label)")

        // 2. 1件目の行を押す → 鍵の表示だけ（場所・見出し・説明・「顔・指紋で開く」。本文・選択肢・回答は無い）
        // 行の中の場所（一覧で、見出しより前に出ている文）を、鍵の表示が出る前に控える。鍵の表示にも同じ場所が出るはず
        let row = decisionRow(app, title: first.title)
        XCTAssertTrue(scrollIntoView(row, in: app), "1件目の行（decisions.row）が押せない")
        let place = row.staticTexts.allElementsBoundByIndex.map { $0.label }.first { !$0.contains(first.title) }
        let placeText = try XCTUnwrap(place, "1件目の行に場所の文が無い: \(row.label)")
        row.tap()
        let unlock = element(app, "decisions.unlock")
        XCTAssertTrue(waitHittable(unlock), "鍵の表示（decisions.unlock）が出ない")
        // 鍵の表示は、場所・見出し・説明・「顔・指紋で開く」が前に出ている（欠けた物があれば、ここで落ちる）
        XCTAssertTrue(waitHittable(app.staticTexts[placeText]), "鍵の表示に場所（\(placeText)）が出ない")
        XCTAssertTrue(waitHittable(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", first.title)).firstMatch),
                      "鍵の表示に見出し（\(first.title)）が出ない")
        XCTAssertTrue(waitHittable(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "中身と選択肢は、顔・指紋で開くと見えます。")).firstMatch),
                      "鍵の表示に説明の文が出ない")
        XCTAssertFalse(element(app, "decisions.body").exists, "認証の前に本文（decisions.body）が出ている")
        XCTAssertFalse(element(app, "decisions.answer").exists, "認証の前に回答のボタン（decisions.answer）が出ている")
        XCTAssertFalse(anyOption(app).exists, "認証の前に選択肢が出ている")
        XCTAssertFalse(bodyMarker(first.marker, in: app).exists, "認証の前に、本文の決まった文字が画面にある")

        // 3. 認証を approve にして、その場で待つ（同じ詳細に本文と選択肢が出る。一覧へ戻らない）
        try fixtures.setBiometry(.approve)
        let body = element(app, "decisions.body")
        XCTAssertTrue(waitHittable(body, timeout: 30), "認証の後に本文（decisions.body）が出ない")
        XCTAssertTrue(waitHittable(bodyMarker(first.marker, in: app), timeout: 30),
                      "認証の後に、本文の決まった文字（\(first.marker)）が画面に出ない")
        XCTAssertTrue(waitHittable(element(app, "decisions.option.ok"), timeout: 30), "認証の後に選択肢（decisions.option.ok）が出ない")
        XCTAssertFalse(element(app, "decisions.unlock").exists, "認証の後も鍵の表示が残っている")
        XCTAssertTrue(panelBackButton(app)?.isHittable ?? false, "認証の後に詳細の「戻る」が押せない")
    }

    // S4: 認証は approve。開く → 選ぶ → 回答 → 知らせと、パネルが閉じたのを見る
    // 30秒を超える理由: 本物の判断を開いて回答し、PC 側の回答まで待つ。上限は slow-tests.d/e2e-pairing-decisions.txt
    func testS4OpenChooseAnswer() throws {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()
        try fixtures.registerA(app: app)
        try fixtures.ask("s4")
        let ask = Fixtures.asks["s4"]!
        XCTAssertTrue(try fixtures.waitForPending(title: ask.title, pc: "A", within: 30), "判断待ち（s4）が list A に出ない")

        // 1. ベル → 行 → 本文。ベルの件数と、ベルの識別子が両方ある（画面が次の入力を受けられるのを待ってから）
        let bell = element(app, "screen.bell")
        XCTAssertTrue(element(app, "mark.screen.accepts").waitForExistence(timeout: 30), "画面が次の入力を受けられる状態にならない")
        let countBadge = element(app, "screen.bell.count")
        XCTAssertTrue(countBadge.waitForExistence(timeout: 20), "件数（screen.bell.count）が出ない")
        XCTAssertEqual(countBadge.label, "1", "件数が 1 でない: \(countBadge.label)")
        // 押す。押せる判定（isHittable）は、画面が描き終わる前は false のことがあるので使わず、押した後に一覧が開いたのを見る
        XCTAssertTrue(openDecisionDetail(app, title: ask.title), "判断待ちの詳細が出ない")
        XCTAssertTrue(waitHittable(bodyMarker(ask.marker, in: app), timeout: 30),
                      "行を開いた後に、本文の決まった文字（\(ask.marker)）が出ない")

        // 2. 選択肢を選び、回答する
        let option = element(app, "decisions.option.ok")
        XCTAssertTrue(waitHittable(option), "選択肢（decisions.option.ok）が押せない")
        option.tap()
        let answer = element(app, "decisions.answer")
        XCTAssertTrue(waitHittable(answer), "回答する（decisions.answer）が押せない")
        answer.tap()
        let answeredAt = Date()

        // 3. 知らせが出て、パネルが閉じる。知らせは、パネルが閉じた後も見えている。件数は消える
        //    （PC 側の結果を待つ前に、画面の確かめを終える。知らせは3秒で消えるため）
        XCTAssertTrue(waitToast(app, contains: "回答しました"), "回答の知らせ（screen.toast）が出ない、または文が違う")
        // パネルが閉じたのを見てから、知らせがまだ出ているのを見る（閉じた瞬間に知らせが消える実装を通さない）
        let panelClosed = waitPanelGone(app)
        let closeSeconds = Date().timeIntervalSince(answeredAt)
        XCTAssertTrue(panelClosed, "パネルが閉じていない（ベルが押せない、または戻るが残っている）")
        XCTAssertTrue(waitToast(app, contains: "回答しました", timeout: 0),
                      "パネルが閉じた後に、回答の知らせが消えている（回答から閉じるまで \(String(format: "%.1f", closeSeconds)) 秒）")
        XCTAssertFalse(countBadge.exists, "回答した後も件数（screen.bell.count）が残っている")

        // 4. PC 側: ikesu decision ask が、その選択肢で終わる
        let answered = try waitAnswer(name: "s4")
        XCTAssertEqual(answered.status, "answered", "回答が返らない: \(answered)")
        XCTAssertEqual(answered.optionID, "ok", "PC に届いた選択肢が違う: \(answered)")
    }

    // 長い判断: 本文が長くても、回答・あとでは、スクロールせずに押せる（固定したバー）。あとでの後、もう一度開いて、選んで回答まで行く
    // 30秒を超える理由: 本物の PC を通して、長い判断を2回開き、回答まで流す。上限は slow-tests.d/e2e-pairing-decisions.txt
    func testLongDecisionButtonsStayReachable() throws {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()
        try fixtures.registerA(app: app)
        try fixtures.ask("d-long")
        let ask = Fixtures.asks["d-long"]!
        XCTAssertTrue(try fixtures.waitForPending(title: ask.title, pc: "A", within: 30), "判断待ち（d-long）が list A に出ない")

        let bell = element(app, "screen.bell")
        XCTAssertTrue(element(app, "mark.screen.accepts").waitForExistence(timeout: 30), "画面が次の入力を受けられる状態にならない")
        XCTAssertTrue(element(app, "screen.bell.count").waitForExistence(timeout: 20), "件数（screen.bell.count）が出ない")
        XCTAssertTrue(openDecisionDetail(app, title: ask.title), "判断待ちの詳細が出ない")
        XCTAssertTrue(waitHittable(bodyMarker(ask.marker, in: app), timeout: 30),
                      "行を開いた後に、本文の決まった文字（\(ask.marker)）が出ない")

        // 1. スクロールせずに、回答もあとでも押せる（固定したバーの上に、両方が出ている）。あとでを押すと一覧へ戻る
        XCTAssertTrue(waitHittable(element(app, "decisions.answer")), "スクロールせずに回答する（decisions.answer）が押せない")
        XCTAssertTrue(waitHittable(element(app, "decisions.later")), "スクロールせずにあとで（decisions.later）が押せない")
        let laterID = try pendingID(title: ask.title, pc: "A")
        element(app, "decisions.later").tap()
        XCTAssertTrue(element(app, "decisions.count").waitForExistence(timeout: 20), "あとでの後、一覧に戻らない")
        XCTAssertTrue(scrollIntoView(decisionRow(app, title: ask.title), in: app), "あとでの後、判断待ちの行が一覧に残っていない")
        XCTAssertEqual(try pendingID(title: ask.title, pc: "A"), laterID, "あとでの後、PC に判断待ちが残っていない")

        // 2. もう一度開く → 承認を、上へ送って選ぶ（選び方は S4 と同じ）→ そのまま回答する
        decisionRow(app, title: ask.title).tap()
        XCTAssertTrue(waitHittable(bodyMarker(ask.marker, in: app), timeout: 30), "もう一度開いても、本文が出ない")
        let option = element(app, "decisions.option.ok")
        // 送るのは詳細の ScrollView（画面全体をなぞると、iPad では端末の側の操作になる）。本文は200行あり、届く回数まで送る
        let detailScroll = app.scrollViews.containing(.any, identifier: "decisions.option.ok").firstMatch
        XCTAssertTrue(scrollIntoView(option, in: detailScroll, maxSwipes: 30, above: element(app, "mark.decisions.answerBar")), "選択肢（decisions.option.ok）が押せない")
        option.tap()
        let answer = element(app, "decisions.answer")
        XCTAssertTrue(waitHittable(answer), "回答する（decisions.answer）が押せない")
        answer.tap()

        // 3. 知らせが出て、パネルが閉じる（S4 と同じ確かめ）
        XCTAssertTrue(waitToast(app, contains: "回答しました"), "回答の知らせ（screen.toast）が出ない、または文が違う")
        let answered = try waitAnswer(name: "d-long")
        XCTAssertEqual(answered.status, "answered", "回答が返らない: \(answered)")
        XCTAssertEqual(answered.optionID, "ok", "PC に届いた選択肢が違う: \(answered)")
    }

    // S5: 1件目（複数選択・コメント）、2件目（同じ組・開いた選択肢）、3件目（あとで）、4件目（同じ組・開かずに回答）
    // 30秒を超える理由: 複数選択・コメント・組の選択肢・あとでを4件分、本物の PC を通して流す。上限は slow-tests.d/e2e-pairing-decisions.txt
    func testS5MultiCommentGroupLater() throws {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()
        try fixtures.registerA(app: app)
        for name in ["s5-1", "s5-2", "s5-3", "s5-4"] {
            try fixtures.ask(name)
        }
        for name in ["s5-1", "s5-2", "s5-3", "s5-4"] {
            let ask = Fixtures.asks[name]!
            XCTAssertTrue(try fixtures.waitForPending(title: ask.title, pc: "A", within: 30), "判断待ち（\(name)）が list A に出ない")
        }

        // 1. 1件目を開く（複数選択で、コメントを書ける）
        let bell = element(app, "screen.bell")
        XCTAssertTrue(element(app, "mark.screen.accepts").waitForExistence(timeout: 30), "画面が次の入力を受けられる状態にならない")
        XCTAssertTrue(waitHittable(bell), "ベル（screen.bell）が押せない")
        XCTAssertTrue(openDecisionDetail(app, title: Fixtures.asks["s5-1"]!.title), "1件目の詳細が出ない")
        XCTAssertTrue(waitHittable(bodyMarker(Fixtures.asks["s5-1"]!.marker, in: app), timeout: 30), "1件目の本文が出ない")
        XCTAssertTrue(waitHittable(element(app, "decisions.comment")), "コメントの欄（decisions.comment）が出ない")

        // 2. 2つ選び、コメントを書いて回答。残りがあるので、パネルは一覧へ戻る（件数 3）
        // 表示の順（a、c）と逆の順（c、a）に押す。送られるのは画面の順（a、c）
        XCTAssertTrue(waitHittable(element(app, "decisions.option.a")), "選択肢 a が押せない")
        XCTAssertTrue(waitHittable(element(app, "decisions.option.c")), "選択肢 c が押せない")
        element(app, "decisions.option.c").tap()
        element(app, "decisions.option.a").tap()
        let comment = element(app, "decisions.comment")
        comment.tap()
        comment.typeText("memo5")
        let answer1 = element(app, "decisions.answer")
        XCTAssertTrue(scrollIntoView(answer1, in: app), "回答する（decisions.answer）が押せない")
        answer1.tap()
        XCTAssertTrue(waitLabel(element(app, "decisions.count"), equals: "判断待ち 3 件"), "回答の後の件数が 3 件でない")
        let first = try waitAnswer(name: "s5-1")
        XCTAssertEqual(first.status, "answered", "1件目の回答が返らない")
        XCTAssertEqual(first.optionIDs, ["a", "c"], "1件目の選んだ選択肢（画面の順）が違う: \(first)")
        XCTAssertEqual(first.text, "memo5", "1件目のコメントが届いていない: \(first)")

        // 3. 2件目（同じ組）: 行の中のボタンで選択肢を開き、3時間を選んで回答
        let row2 = decisionRow(app, title: Fixtures.asks["s5-2"]!.title)
        XCTAssertTrue(scrollIntoView(row2, in: app), "2件目の行（decisions.row）が押せない")
        row2.tap()
        XCTAssertTrue(waitHittable(bodyMarker(Fixtures.asks["s5-2"]!.marker, in: app), timeout: 30), "2件目の本文が出ない")
        let group = element(app, "decisions.group.time")
        let current = element(app, "decisions.option.space_1h")
        XCTAssertTrue(waitHittable(group), "選択肢を開く（decisions.group.time）が押せない")
        XCTAssertTrue(waitHittable(current), "今出ている選択肢（decisions.option.space_1h）が押せない")
        group.tap()
        let choice = element(app, "decisions.groupChoice.space_3h")
        XCTAssertTrue(waitHittable(choice), "開いた選択肢（decisions.groupChoice.space_3h）が出ない")
        choice.tap()
        XCTAssertTrue(waitGone(choice), "選んだ後も選択肢（space_3h）が開いたまま")
        let answer2 = element(app, "decisions.answer")
        XCTAssertTrue(waitHittable(answer2), "回答する（decisions.answer）が押せない（2件目）")
        answer2.tap()
        XCTAssertTrue(waitLabel(element(app, "decisions.count"), equals: "判断待ち 2 件"), "2件目の後の件数が 2 件でない")

        // 4. 3件目: あとで。一覧へ戻り、3件目の行が残っている（件数 2 のまま）
        let row3 = decisionRow(app, title: Fixtures.asks["s5-3"]!.title)
        XCTAssertTrue(scrollIntoView(row3, in: app), "3件目の行（decisions.row）が押せない")
        row3.tap()
        XCTAssertTrue(waitHittable(bodyMarker(Fixtures.asks["s5-3"]!.marker, in: app), timeout: 30), "3件目の本文が出ない")
        // 保留の前の PC 側の ID を控え、保留の後も同じ ID が PC に残っているのを見る
        let laterTitle = Fixtures.asks["s5-3"]!.title
        let laterID = try pendingID(title: laterTitle, pc: "A")
        let later = element(app, "decisions.later")
        XCTAssertTrue(waitHittable(later), "あとで（decisions.later）が押せない")
        later.tap()
        XCTAssertTrue(waitLabel(element(app, "decisions.count"), equals: "判断待ち 2 件"), "あとで の後の件数が 2 件でない")
        XCTAssertTrue(scrollIntoView(decisionRow(app, title: laterTitle), in: app), "あとで の後、3件目の行が一覧に残っていない")
        XCTAssertEqual(try pendingID(title: laterTitle, pc: "A"), laterID, "あとで の後、PC に3件目の判断待ちが残っていない")

        // 5. 4件目（同じ組）: 選択肢を開かずに、行を押して回答。既定の選択肢（最初）が送られる
        let row4 = decisionRow(app, title: Fixtures.asks["s5-4"]!.title)
        XCTAssertTrue(scrollIntoView(row4, in: app), "4件目の行（decisions.row）が押せない")
        row4.tap()
        XCTAssertTrue(waitHittable(bodyMarker(Fixtures.asks["s5-4"]!.marker, in: app), timeout: 30), "4件目の本文が出ない")
        let defaultChoice = element(app, "decisions.option.space_1h")
        XCTAssertTrue(waitHittable(defaultChoice), "同じ組の行（decisions.option.space_1h）が押せない")
        defaultChoice.tap()
        let answer4 = element(app, "decisions.answer")
        XCTAssertTrue(waitHittable(answer4), "回答する（decisions.answer）が押せない（4件目）")
        answer4.tap()
        XCTAssertTrue(waitLabel(element(app, "decisions.count"), equals: "判断待ち 1 件"), "4件目の後の件数が 1 件でない")

        // PC 側の確かめ（同じ組の判断待ちの結果）。2件目は space_3h、4件目は最初の選択肢（space_1h）が届いていること
        let second = try waitAnswer(name: "s5-2")
        XCTAssertEqual(second.status, "answered", "2件目の回答が返らない: \(second)")
        XCTAssertEqual(second.optionID, "space_3h", "2件目で選んだ選択肢が違う: \(second)")
        let fourth = try waitAnswer(name: "s5-4")
        XCTAssertEqual(fourth.status, "answered", "4件目の回答が返らない: \(fourth)")
        XCTAssertEqual(fourth.optionID, "space_1h", "4件目の既定の選択肢が違う: \(fourth)")
    }

    /// 順に見る: 3件を「3件を順に見る」で続けて答える。1件答えるたびに次の質問へ進み（位置「3件中 N件目」）、3件目の後はパネルが閉じる。
    /// 3件とも同じ選択肢（a・b・c）で、コメントを許す質問（S6）。答えは質問ごとに違う（a と「文1」、b と「文2」、c と「文3」）。
    /// 取り違えると、PC が選択肢かコメントで比べて合わないので、試験は違う理由で落ちない。質問は、出た本文の目印で見分ける（表示の順には頼らない）。
    /// PC 側は、質問の名ごとに、選んだ選択肢とコメントを確かめる
    /// 3件を答えるのに60秒を超える理由: 本物の PC 役（2台目の答え・画面の戻る・払う）を通すため（上限は実測から決めた。check の slow-tests 参照）
    func testS6TourAnswersThreeQuestionsInOrder() throws {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()
        try fixtures.registerA(app: app)
        let names = ["s6-1", "s6-2", "s6-3"]
        let choices = ["a", "b", "c"]
        let comments = ["文1", "文2", "文3"]
        for name in names {
            try fixtures.ask(name)
        }
        for name in names {
            let ask = Fixtures.asks[name]!
            XCTAssertTrue(try fixtures.waitForPending(title: ask.title, pc: "A", within: 30), "判断待ち（\(name)）が list A に出ない")
        }

        XCTAssertTrue(tapBell(app), "ベル（screen.bell）が押せない")
        let start = element(app, "decisions.tour.start")
        XCTAssertTrue(waitHittable(start, timeout: 30), "一覧の「3件を順に見る」（decisions.tour.start）が押せない")
        XCTAssertTrue(waitLabel(start, equals: "3件を順に見る"), "一覧のボタンの文が「3件を順に見る」でない")
        start.tap()

        var answered: [String] = []
        for step in 1...names.count {
            XCTAssertTrue(waitLabel(element(app, "decisions.tour.position"), equals: "\(names.count)件中 \(step)件目"), "\(step)件目の位置が出ない")
            let name = try waitForShownAsk(app, among: names, excluding: answered)
            let i = names.firstIndex(of: name)!
            let option = element(app, "decisions.option.\(choices[i])")
            XCTAssertTrue(waitHittable(option), "選択肢 \(choices[i]) が押せない（\(name)）")
            option.tap()
            typeComment(app, comments[i])
            let answer = element(app, "decisions.answer")
            XCTAssertTrue(scrollIntoView(answer, in: app), "回答する（decisions.answer）が押せない（\(name)）")
            answer.tap()
            answered.append(name)
            if step == 1 {
                // 1件目の後は2件目の詳細が出ている。押せる状態（押す所の描画が済んだ）まで待ってから一覧へ戻る（狭い幅は本物の「戻る」）。
                // 戻るの後は、一覧の件数が出て、詳細が消えるまで待つ。「続きを見る」で同じ位置から続ける
                _ = try waitForShownAsk(app, among: names, excluding: answered)
                let back = panelBackButton(app)
                XCTAssertNotNil(back, "1件目の後、詳細の「戻る」が見えない")
                XCTAssertTrue(back.map { waitHittable($0, timeout: 10) } ?? false, "1件目の後、詳細の「戻る」が押せない")
                back!.tap()
                let count = element(app, "decisions.count")
                XCTAssertTrue(waitUntil(within: 10) { count.exists && count.isHittable && !panelDetailIsShown(app) }, "1件目の後、戻っても一覧へ戻らない")
                let resume = element(app, "decisions.tour.start")
                XCTAssertTrue(waitHittable(resume, timeout: 10), "一覧の「続きを見る」（decisions.tour.start）が押せない")
                XCTAssertTrue(waitLabel(resume, equals: "続きを見る（残り 2件）"), "一覧のボタンの文が「続きを見る（残り 2件）」でない")
                resume.tap()
            }
            if step == 2, app.windows.firstMatch.frame.width < 600 {
                // 狭い幅（iPhone）は、左端から払っても一覧へ戻れる（系の払う動き）。戻ると「続きを見る（残り 1件）」
                _ = try waitForShownAsk(app, among: names, excluding: answered)
                let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
                let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
                from.press(forDuration: 0.05, thenDragTo: to)
                let count = element(app, "decisions.count")
                XCTAssertTrue(waitUntil(within: 10) { count.exists && count.isHittable && !panelDetailIsShown(app) }, "左端から払っても一覧へ戻らない")
                let resume = element(app, "decisions.tour.start")
                XCTAssertTrue(waitHittable(resume, timeout: 10), "払って戻った後、「続きを見る」が押せない")
                XCTAssertTrue(waitLabel(resume, equals: "続きを見る（残り 1件）"), "払って戻った後のボタンの文が違う")
                resume.tap()
            }
        }
        XCTAssertTrue(waitPanelGone(app, within: 30), "3件目の後、パネルが閉じない")

        // PC 側の確かめ（質問の名で見分ける。選んだ選択肢とコメントが、その質問の物と合う）
        for (i, name) in names.enumerated() {
            let got = try waitAnswer(name: name)
            XCTAssertEqual(got.status, "answered", "\(name) の回答が返らない: \(got)")
            XCTAssertEqual(got.optionID, choices[i], "\(name) で選んだ選択肢が違う: \(got)")
            XCTAssertEqual(got.text, comments[i], "\(name) のコメントが違う（取り違えの疑い）: \(got)")
        }
    }

    /// 出ている詳細が、どの質問か（本文の目印と、その質問の題が、どちらも押せる見え方で出ているかで見分ける）。答えた物は除く。見つかるまで待つ
    private func waitForShownAsk(_ app: XCUIApplication, among names: [String], excluding answered: [String], timeout: TimeInterval = 30) throws -> String {
        let limit = Date().addingTimeInterval(timeout)
        while Date() < limit {
            for name in names where !answered.contains(name) {
                let ask = Fixtures.asks[name]!
                let marker = bodyMarker(ask.marker, in: app)
                let title = app.staticTexts[ask.title]
                if marker.exists, marker.isHittable, title.exists, title.isHittable { return name }
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTFail("出ている質問が、まだ答えていない物の中に無い")
        throw NSError(domain: "S6", code: 1)
    }

    /// コメントの欄に字を入れる（欄を押してから書く）
    private func typeComment(_ app: XCUIApplication, _ text: String) {
        let comment = element(app, "decisions.comment")
        XCTAssertTrue(scrollIntoView(comment, in: app, above: element(app, "mark.decisions.answerBar")), "コメントの欄（decisions.comment）が出ない")
        comment.tap()
        comment.typeText(text)
    }

    /// PC A の判断待ちの見出しから、その ID（decision_id）を取る（list の1行 = 見出し TAB ID）
    private func pendingID(title: String, pc: String) throws -> String {
        let r = try bridge.run(["list", pc])
        XCTAssertEqual(r.rc, 0, "list \(pc) が失敗: \(r.err)")
        let lines = r.out.split(whereSeparator: \.isNewline)
        for line in lines {
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            if parts.count == 2, parts[0] == title { return parts[1] }
        }
        XCTFail("判断待ちの ID が list \(pc) に無い: \(title)")
        throw HostBridge.Failure.badResult
    }

    /// 判断待ちの結果（answer-of）を、回答が返るまで待つ。期限つき（決まった時間は待たない）
    private func waitAnswer(name: String, timeout: TimeInterval = 30) throws -> Answered {
        let limit = Date().addingTimeInterval(timeout)
        var last = Answered(status: "pending", optionID: nil, optionIDs: [], text: nil)
        while Date() < limit {
            let r = try bridge.run(["answer-of", name])
            XCTAssertEqual(r.rc, 0, "answer-of \(name) が失敗: \(r.err)")
            last = try Answered(parsing: r.out)
            if last.status == "answered" { return last }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return last
    }

    struct Answered: Equatable, CustomStringConvertible {
        let status: String
        let optionID: String?
        let optionIDs: [String]
        let text: String?

        init(status: String, optionID: String?, optionIDs: [String], text: String?) {
            self.status = status
            self.optionID = optionID
            self.optionIDs = optionIDs
            self.text = text
        }

        /// answer-of の出力: 1行目が「pending」か「answered rc=…」。回答が返っていれば、続く JSON の result.decision から読む
        init(parsing out: String) throws {
            guard out.contains("answered") else {
                self.init(status: "pending", optionID: nil, optionIDs: [], text: nil)
                return
            }
            let line = try XCTUnwrap(out.split(whereSeparator: \.isNewline).first { $0.hasPrefix("{") }, "回答の JSON が無い: \(out)")
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], "回答が JSON でない")
            let result = try XCTUnwrap(root["result"] as? [String: Any], "result が無い")
            let decision = try XCTUnwrap(result["decision"] as? [String: Any], "decision が無い")
            let status = (decision["status"] as? String) ?? "unknown"
            let answer = decision["answer"] as? [String: Any]
            self.init(status: status,
                      optionID: answer?["option_id"] as? String,
                      optionIDs: (answer?["option_ids"] as? [String]) ?? [],
                      text: answer?["text"] as? String)
        }

        var description: String {
            "status=\(status) option_id=\(optionID ?? "nil") option_ids=\(optionIDs) text=\(text ?? "nil")"
        }
    }
}
