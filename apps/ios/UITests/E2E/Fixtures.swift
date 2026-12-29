import XCTest

/// 判断待ちの名前の表（e2e/env.sh の e2e_ask_spec と同じ。名前・PC・見出し・本文の決まった文字）。
/// 本文の決まった文字は、詳細を開いた時に本文に出ている文字（staticTexts で探す）。
struct AskSpec: Equatable {
    let name: String
    let pc: String
    let title: String
    let marker: String
}

/// シナリオの初めの状態を作る（設計 9.3「共通の決まり」の順: (1) PC を作り直す (2) 差し込み口を書く
/// (3) アプリを起こす (4) 登録する・判断待ちを出す）。前の試験の状態に頼らない。
@MainActor
struct Fixtures {
    /// 認証の結果（差し込み口 biometry のファイルの中身。HookOperateKey が読む）
    enum Biometry: String {
        case wait, approve, cancel, invalidated
    }

    static let asks: [String: AskSpec] = [
        "s3-1": AskSpec(name: "s3-1", pc: "A", title: "S3 判断 1件目", marker: "ikesu-s3-first"),
        "s3-2": AskSpec(name: "s3-2", pc: "A", title: "S3 判断 2件目", marker: "ikesu-s3-second"),
        "s4": AskSpec(name: "s4", pc: "A", title: "S4 判断", marker: "ikesu-s4"),
        "s5-1": AskSpec(name: "s5-1", pc: "A", title: "S5 複数選択", marker: "ikesu-s5-multi"),
        "s5-2": AskSpec(name: "s5-2", pc: "A", title: "S5 時間を選ぶ", marker: "ikesu-s5-time"),
        "s5-3": AskSpec(name: "s5-3", pc: "A", title: "S5 あとで", marker: "ikesu-s5-later"),
        "s5-4": AskSpec(name: "s5-4", pc: "A", title: "S5 同じ組", marker: "ikesu-s5-group"),
        "s6-1": AskSpec(name: "s6-1", pc: "A", title: "S6 質問 1", marker: "ikesu-s6-1"),
        "s6-2": AskSpec(name: "s6-2", pc: "A", title: "S6 質問 2", marker: "ikesu-s6-2"),
        "s6-3": AskSpec(name: "s6-3", pc: "A", title: "S6 質問 3", marker: "ikesu-s6-3"),
        "s8": AskSpec(name: "s8", pc: "A", title: "S8 判断", marker: "ikesu-s8"),
        "s9": AskSpec(name: "s9", pc: "A", title: "S9 判断", marker: "ikesu-s9"),
        "s10": AskSpec(name: "s10", pc: "A", title: "S10 判断", marker: "ikesu-s10"),
        "s11-a": AskSpec(name: "s11-a", pc: "A", title: "S11 A の判断", marker: "ikesu-s11-a"),
        "s11-b1": AskSpec(name: "s11-b1", pc: "B", title: "S11 B の判断 1", marker: "ikesu-s11-b1"),
        "s11-b2": AskSpec(name: "s11-b2", pc: "B", title: "S11 B の判断 2", marker: "ikesu-s11-b2"),
        "s13": AskSpec(name: "s13", pc: "A", title: "S13 画像", marker: "ikesu-s13"),
        "s15-a": AskSpec(name: "s15-a", pc: "A", title: "S15 A の見出し", marker: "ikesu-s15-a"),
        "s15-b": AskSpec(name: "s15-b", pc: "B", title: "S15 B の見出し", marker: "ikesu-s15-b"),
        "s16": AskSpec(name: "s16", pc: "A", title: "S16 判断", marker: "ikesu-s16"),
        "s17a-1": AskSpec(name: "s17a-1", pc: "A", title: "S17a 判断 1", marker: "ikesu-s17a-1"),
        "s17a-2": AskSpec(name: "s17a-2", pc: "A", title: "S17a 判断 2", marker: "ikesu-s17a-2"),
        "s17b": AskSpec(name: "s17b", pc: "A", title: "S17b 判断", marker: "ikesu-s17b"),
        "s19": AskSpec(name: "s19", pc: "A", title: "S19 判断", marker: "ikesu-s19"),
        "d-long": AskSpec(name: "d-long", pc: "A", title: "長い判断", marker: "ikesu-d-long"),
    ]

    let bridge: HostBridge
    /// 一時フォルダ（T）。差し込み口のフォルダは T/hooks（run.sh の reset が作り直す）
    let directory: URL

    var hooksDirectory: URL { directory.appendingPathComponent("hooks", isDirectory: true) }

    init(bridge: HostBridge, directory: URL) {
        self.bridge = bridge
        self.directory = directory
    }

    // (1) PC を作り直す（見張りの reset）。前の判断待ち・登録・ファイル、差し込み口のフォルダも消える
    func resetHost() throws {
        let r = try bridge.run(["reset"])
        XCTAssertEqual(r.rc, 0, "reset が失敗: \(r.err)")
    }

    // (2) 差し込み口のファイル。アプリを起こす前に書く（起こした後に書いても、読まれるとは限らない）
    func setBiometry(_ value: Biometry) throws {
        try setHookFile("biometry", value.rawValue)
    }

    func setHookFile(_ name: String, _ text: String) throws {
        try FileManager.default.createDirectory(at: hooksDirectory, withIntermediateDirectories: true)
        try text.write(to: hooksDirectory.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    // (3) アプリを起こす。保存の領域を空にして（IKESU_HOOK_RESET=1）、差し込み口のフォルダを渡す。未登録で始まる
    /// 起動する。columnWidth を渡すと、画面の列の幅をその pt にする（試験用の差し込み口。文字の大きさは毎回の起動で元に戻る）
    func launchFresh(columnWidth: CGFloat? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["IKESU_HOOK_DIR"] = hooksDirectory.path
        app.launchEnvironment["IKESU_HOOK_RESET"] = "1"
        if let columnWidth { app.launchEnvironment["IKESU_HOOK_COLUMN_WIDTH"] = String(Int(columnWidth)) }
        app.launch()
        return app
    }

    // (4) 判断待ちを出す（見張りの ask）。出たかは list で見る
    func ask(_ name: String) throws {
        guard Fixtures.asks[name] != nil else {
            XCTFail("表に無い判断待ちの名前: \(name)")
            throw E2ECaseError.missingDirectory
        }
        let r = try bridge.run(["ask", name])
        XCTAssertEqual(r.rc, 0, "ask \(name) が失敗: \(r.err)")
    }

    /// PC の判断待ちの見出し（pending）を、見出しの文字だけ返す。見張りの list の結果
    func pendingTitles(_ pc: String) throws -> [String] {
        let r = try bridge.run(["list", pc])
        XCTAssertEqual(r.rc, 0, "list \(pc) が失敗: \(r.err)")
        return r.out.split(separator: "\n").compactMap { line in
            line.split(separator: "\t", maxSplits: 1).first.map(String.init)
        }
    }

    /// 見出しが出るまで、状態を見て待つ（期限つき。決まった時間は待たない）
    func waitForPending(title: String, pc: String, within seconds: TimeInterval) throws -> Bool {
        let limit = Date().addingTimeInterval(seconds)
        while Date() < limit {
            if try pendingTitles(pc).contains(title) { return true }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return try pendingTitles(pc).contains(title)
    }

    // MARK: 登録（貼り付けでの登録。S2 と同じ道）。設定の画面の識別子だけを使う

    /// 端末の画面から設定を開く（登録済みなら PC 名の一覧から、未登録なら中央の「設定を開く」から）。
    /// 設定の画面の入口はここだけ（登録の手順は、どちらの入口でも同じ）
    func openSettings(_ app: XCUIApplication) {
        let machine = app.descendants(matching: .any)["screen.machine"]
        if machine.waitForExistence(timeout: 2), machine.isHittable {
            machine.tap()
            let settings = app.descendants(matching: .any)["screen.settings"]
            XCTAssertTrue(settings.waitForExistence(timeout: 10), "PC 名の一覧が開かない")
            settings.tap()
        } else {
            let action = app.descendants(matching: .any)["screen.statusAction"]
            XCTAssertTrue(action.waitForExistence(timeout: 10), "設定への入口（screen.statusAction）が無い")
            action.tap()
        }
        XCTAssertTrue(waitSettingsOpen(app), "設定が開かない")
    }

    /// PC 1台に、この端末を貼り付けで登録する。端末の鍵の1行を PC に渡し、PC が返した接続情報の1行を貼る
    func registerMachine(_ pc: String, app: XCUIApplication) throws {
        openSettings(app)
        let deviceLine = app.descendants(matching: .any)["settings.deviceLine"]
        XCTAssertTrue(deviceLine.waitForExistence(timeout: 10))
        // 鍵の1行は「QR を読めない時」の節で、PC の節の下にある。見える所まで送ってから取る
        XCTAssertTrue(scrollIntoView(deviceLine, in: app), "鍵の1行（settings.deviceLine）が前に出ない")
        let line = deviceLine.label
        let r = try bridge.run(["devices-add", pc, line])
        XCTAssertEqual(r.rc, 0, "devices-add \(pc) が失敗: \(r.err)")
        let link = try Fixtures.linkText(fromCLIOutput: r.out)

        let input = app.descendants(matching: .any)["settings.linkInput"]
        // 欄と「追加」は設定の下のほうにある。iPad では画面の外で、見えるまで木に無い
        XCTAssertTrue(scrollIntoView(input, in: app), "貼り付けの欄（settings.linkInput）が見えない")
        // 押してもキーボードが付かないことがある（設定の出し入れの途中）。付いたのを見てから打つ
        var focused = false
        for _ in 0..<3 where !focused {
            input.tap()
            focused = waitUntil(within: 3) { app.keyboards.firstMatch.exists }
        }
        XCTAssertTrue(focused, "貼り付けの欄にキーボードが付かない（settings.linkInput）")
        input.typeText(link)
        let addLink = app.descendants(matching: .any)["settings.addLink"]
        XCTAssertTrue(scrollIntoView(addLink, in: app), "貼り付けの「追加」（settings.addLink）が見えない")
        addLink.tap()

        let confirm = app.buttons["pairing.confirm"].firstMatch  // 照合の面の肯定（同じ名前の部品は、この面に1つだけ）
        XCTAssertTrue(waitConfirmReady(app), "登録の確認（指紋）が押せるようにならない（指紋を見せ終える前）")
        XCTAssertEqual(app.buttons.matching(identifier: "pairing.confirm").count, 1, "登録の確認の肯定が1つでない")
        confirm.tap()
        // 登録した PC が一覧に出るまで待つ（確認を押しただけでは、登録できたことにならない）
        let row = app.descendants(matching: .any)["settings.machine.\(pc)"]
        XCTAssertTrue(scrollIntoView(row, in: app, upFirst: true), "登録した PC \(pc) が、設定の一覧に出ない")

        let close = app.descendants(matching: .any)["settings.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        close.tap()
        // 閉じ終わるまで待つ（閉じている途中は、後ろの画面を押しても iOS が受けない）
        XCTAssertTrue(close.waitForNonExistence(timeout: 10), "設定が閉じない")
    }

    /// A に登録する（A の登録が無い状態から始める）。設定を閉じて終わる
    func registerA(app: XCUIApplication) throws {
        try registerMachine("A", app: app)
    }

    /// A と B に登録する。設定を閉じて終わる
    func registerAandB(app: XCUIApplication) throws {
        try registerMachine("A", app: app)
        try registerMachine("B", app: app)
    }

    /// `devices add` の標準出力（接続情報の1行だけ。指紋は標準エラーに出る）を、貼り付ける文字にする。
    /// 1行でない・JSON でない・kind が ikesu-link でないなら失敗（形が変わった時に、画面の側の失敗と取り違えない）
    static func linkText(fromCLIOutput out: String) throws -> String {
        let lines = out.split(whereSeparator: \.isNewline)
        guard lines.count == 1, let line = lines.first,
              let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              object["kind"] as? String == "ikesu-link" else {
            throw HostBridge.Failure.badResult
        }
        return String(line)
    }
}

/// 本文の決まった文字が、画面のどこにも無いことを見る（名前の付いた物が無いだけでは足りない）
@MainActor
func bodyMarker(_ marker: String, in app: XCUIApplication) -> XCUIElement {
    app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", marker)).firstMatch
}
