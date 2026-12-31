import XCTest

/// 入力欄にカーソルがあるまま PC 名の一覧と設定を開き、外付けキー（typeKey）で q・Return・CTRL+a を打つ。
/// 一覧・設定の間に打った物は、PC にも入力欄にも入らない事を見る（外付けキーの本物の道）。
/// 入力欄の送る道のうち、ア Return と イ CTRL のあとの1字は、何も出ていない時に PC へ届く事を先に見る（対照）。
/// ウ Ctrl+Tab は、XCUI の typeKey では欄の onKeyPress に届かない（PC へ何も出ない）ので、ここでは見ない（報告に書く）。
/// PC 側は `cat > ~/l15.txt`。cat は改行で行を書くので、改行の無い字は、次の改行まで見えない。
/// そこで最後の比較は、改行の無い字も含めてファイルの中身の全部を、期待の文字列と完全に一致させる（待ちは状態を見る待ち）。
/// iPhone だけで流す（iPad では、シートの中の typeKey が60秒待つ事があるため。DESIGN.md の外付けキーの節）。
/// 「CTRL を押したまま待つ」形は XCUITest では作れない（修飾キーだけを押し続けられない）。ここは CTRL を1度押してから1字を打つ形だけ。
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
        var expected = ""

        // 対照 ア（何も出ていない）: 入力欄の Return で、欄の文「k」が PC へ届く。改行で行を閉じる
        input.tap()
        input.typeText("k")
        app.typeKey("\n", modifierFlags: [])   // 外付けの Return（欄の送る道）
        app.typeKey("\n", modifierFlags: [])   // 空の欄の Return（改行で行を閉じる）
        expected += "k\n"
        XCTAssertTrue(waitUntil(within: 20) { self.pcText("A", "l15.txt") == expected }, "対照 ア: k の行が PC へ届かない")

        // 対照 イ（何も出ていない）: CTRL を1度押してから1字 a を打つと、Ctrl+A（0x01）が PC へ届く。改行で行を閉じる
        // 追加のキーの段を開いてから CTRL を押す（S06 と同じ手順）
        let handle = element(app, "screen.keys.handle")
        XCTAssertTrue(waitHittable(handle, timeout: 10), "追加のキーの取っ手（screen.keys.handle）が押せない")
        if handle.label == "キーを開く" { handle.tap() }
        XCTAssertTrue(waitLabel(handle, equals: "キーを閉じる"), "段を開いた後、取っ手が「キーを閉じる」にならない: \(handle.label)")
        let ctrl = element(app, "screen.key.CTRL")
        XCTAssertTrue(waitHittable(ctrl, timeout: 10), "段を開いた後、CTRL が押せない")
        ctrl.tap()
        input.tap()
        input.typeText("a")
        enter.tap()
        expected += "\u{1}\n"
        XCTAssertTrue(waitUntil(within: 20) { self.pcText("A", "l15.txt") == expected }, "対照 イ: CTRL の後の1字（Ctrl+A）が PC へ届かない")

        // 欄に q を残す（何も出ていない時に、外付けの q は欄に入る）。以後、一覧・設定の間は欄の文を動かさない
        input.tap()
        app.typeKey("q", modifierFlags: [])
        XCTAssertEqual((input.value as? String) ?? "", "q", "対照: 何も出ていない時、外付けの q が入力欄に入らない")

        // 一覧の間: CTRL を1度押して待たせたまま、PC 名の一覧（短いシート）を開き、外付けの q・Return・CTRL+a を打つ
        ctrl.tap()
        let machine = app.descendants(matching: .any)["screen.machine"]
        XCTAssertTrue(waitUntil(within: 10) { machine.exists && machine.isHittable }, "PC 名（screen.machine）が押せない")
        machine.tap()
        let settings = app.descendants(matching: .any)["screen.settings"]
        XCTAssertTrue(waitHittable(settings, timeout: 10), "PC 名の一覧の設定（screen.settings）が押せない")
        app.typeKey("q", modifierFlags: [])
        app.typeKey("\n", modifierFlags: [])
        app.typeKey("a", modifierFlags: .control)
        XCTAssertEqual(pcFile(), expected, "一覧の間に打った物が PC へ届いた")

        // 一覧を閉じる。CTRL を一覧の前に押して待たせた状態が、閉じた後も残るかは、ここで1字打って見る（事実の記録）
        let listClose = element(app, "screen.machines.close")
        XCTAssertTrue(waitHittable(listClose, timeout: 10), "一覧の閉じるボタン（screen.machines.close）が前に出ない")
        listClose.tap()
        XCTAssertTrue(waitUntil(within: 10) { !listClose.exists }, "一覧を閉じた後も、閉じるボタンが残っている")
        input.tap()
        input.typeText("a")
        // 待たせた CTRL は、一覧を開け閉めしても残る（測った事実）。だから a は Ctrl+A（0x01）になり、欄の文は「q」のまま
        let fieldAfterList = (input.value as? String) ?? ""
        XCTAssertEqual(fieldAfterList, "q", "一覧を開け閉めした後も、待たせた CTRL が1字を取る（欄は q のまま）")

        // 設定の間: PC 名の一覧をもう一度開いてから設定を開き、CTRL+a・q・Return を打つ。欄の文は動かない
        // （設定の前に CTRL を待たせ直すと、設定を閉じた後の z が Ctrl+Z になり、欄は「q」のまま。「qz」と両立しないので、待たせ直さない）
        machine.tap()
        XCTAssertTrue(waitHittable(settings, timeout: 10), "PC 名の一覧の設定（screen.settings）が押せない（一覧を開き直した後）")
        settings.tap()
        let close = element(app, "settings.close")
        XCTAssertTrue(waitHittable(close, timeout: 10), "設定の閉じるボタン（settings.close）が前に出ない")
        app.typeKey("a", modifierFlags: .control)
        app.typeKey("q", modifierFlags: [])
        app.typeKey("\n", modifierFlags: [])
        XCTAssertEqual((input.value as? String) ?? "", fieldAfterList, "設定の間に打った物が入力欄に入った")
        XCTAssertEqual(pcFile().debugDescription, expected.debugDescription, "設定の間に打った物が PC へ届いた")

        // 設定を閉じる。欄の文に z を足し、欄から送り（文）、改行で閉じる。PC の中身は、ここまでの物の全部と完全に一致する事
        close.tap()
        XCTAssertTrue(waitUntil(within: 10) { !close.exists }, "設定を閉じた後も、設定の閉じるボタンが残っている")
        input.tap()
        input.typeText("z")
        XCTAssertEqual((input.value as? String) ?? "", "qz", "欄の文が qz でない（待たせた CTRL が z を取った可能性）")
        enter.tap()
        enter.tap()
        // 0x01 は、改行が来るまで cat の中に溜まる。ここで、待たせた CTRL の分（\u{1}）を足す
        expected += "\u{1}" + "qz" + "\n"
        XCTAssertTrue(waitUntil(within: 20) { self.pcFile() == expected },
                      "PC の中身が期待と一致しない: 実際 \(self.pcFile().debugDescription) 期待 \(expected.debugDescription)")
    }

    /// PC の ~/l15.txt の中身（無ければ空）
    private func pcFile() -> String {
        pcText("A", "l15.txt") ?? ""
    }
}
