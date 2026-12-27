import XCTest

/// 入力欄にカーソルがあるまま PC 名の一覧と設定を開き、外付けキー（typeKey）で q・Return・CTRL+a を打つ。
/// 一覧・設定の間に打った物は、PC にも入力欄にも入らない事を見る（L15 の守り。外付けキーの本物の道）。
/// 対照として、何も出ていない時は、入力欄の送る道（k）と、外付けの q が入力欄に入る事を先に見る。
/// PC 側は `cat > ~/l15.txt`。PC に届いた物はそのまま書かれるので、最後のファイルの中身で見る。
/// iPhone だけで流す（iPad では、シートの中の typeKey が60秒待つ事があるため。DESIGN.md の外付けキーの節）。
/// 「CTRL を押したまま待つ」形は XCUITest では作れない（修飾キーだけを押し続けられない）。ここは CTRL+1字を1度に打つ形だけ。
/// 欄の文字と PC の中身だけで見る（XCUI の hasFocus は、欄が第一応答者の時でも false を返すので使わない）。
@MainActor
final class L15KeyPathE2ETests: E2ECase {
    private var fixtures: Fixtures {
        Fixtures(bridge: bridge, directory: e2eDirectory)
    }

    func testL15KeysInListAndSettingsReachNeitherPcNorField() throws {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()
        try fixtures.registerA(app: app)
        waitForScreenReady(app)

        // PC 側: 送られた物を ~/l15.txt へ書き続ける（cat）。入力欄から送る（1回目は文、2回目は改行）
        let input = element(app, "screen.input")
        input.tap()
        input.typeText("cat > ~/l15.txt")
        let enter = element(app, "screen.enter")
        enter.tap()
        enter.tap()
        XCTAssertTrue(waitUntil(within: 20) { self.pcText("A", "l15.txt") != nil }, "PC 側の ~/l15.txt ができない")

        // 対照 1: 何も出ていない時、入力欄から k を送ると、PC には「k の行」が届く（入力欄の送る道）
        input.typeText("k")
        enter.tap()
        enter.tap()
        XCTAssertTrue(waitUntil(within: 20) { self.pcText("A", "l15.txt") == "k\n" }, "対照の k が PC へ届かない")

        // 対照 2: 何も出ていない時、外付けの q は入力欄に入る。q は入力欄に残したまま次へ進む
        input.tap()
        app.typeKey("q", modifierFlags: [])
        XCTAssertEqual((input.value as? String) ?? "", "q", "対照: 何も出ていない時、外付けの q が入力欄に入らない")

        // PC 名の一覧（短いシート）を開く。入力欄には q が残っている
        input.tap()
        let machine = app.descendants(matching: .any)["screen.machine"]
        XCTAssertTrue(waitUntil(within: 10) { machine.exists && machine.isHittable }, "PC 名（screen.machine）が押せない")
        machine.tap()
        let settings = app.descendants(matching: .any)["screen.settings"]
        XCTAssertTrue(waitHittable(settings, timeout: 10), "PC 名の一覧の設定（screen.settings）が押せない")
        app.typeKey("q", modifierFlags: [])
        app.typeKey("\r", modifierFlags: [])
        app.typeKey("a", modifierFlags: .control)
        XCTAssertEqual((input.value as? String) ?? "", "q", "一覧の間に打った物が入力欄に入った")

        // 設定を開き、設定の中でも CTRL+a を1つ先に打ち、次に q と Return を打つ
        settings.tap()
        let close = element(app, "settings.close")
        XCTAssertTrue(waitHittable(close, timeout: 10), "設定の閉じるボタン（settings.close）が前に出ない")
        app.typeKey("a", modifierFlags: .control)
        app.typeKey("q", modifierFlags: [])
        app.typeKey("\r", modifierFlags: [])
        XCTAssertEqual((input.value as? String) ?? "", "q", "設定の間に打った物が入力欄に入った")

        // 設定を閉じる。遅れて届く物が無い事を見るため、少し待ってから PC の中身を見る（無い事を見る待ち）。
        // 欄に残った q を Return で送っても PC に q が届かない事も、この最後の比較で見る（中身は "k\n" のみ）
        close.tap()
        XCTAssertTrue(waitUntil(within: 10) { !close.exists }, "設定を閉じた後も、設定の閉じるボタンが残っている")
        RunLoop.current.run(until: Date().addingTimeInterval(3))
        let got = pcText("A", "l15.txt") ?? ""
        XCTAssertEqual(got, "k\n", "一覧・設定の間に打った物が PC へ届いた: \(got.debugDescription)")
    }
}
