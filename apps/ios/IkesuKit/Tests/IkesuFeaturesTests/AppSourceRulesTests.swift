import XCTest

// App/ のソースの文字を読んで、設計 6章の2つの決まりを見る（Mac で流す）。
// 開いているかをアプリから読めない標準の部品は、開いたまま外付けキーボードで打つと、文字が PC の端末へ届く（測って確かめた）。
final class AppSourceRulesTests: XCTestCase {

    /// App/ の Swift のファイル（App からの道 と、行。行の中の // から後ろは除く）
    private func appSources() throws -> [(path: String, lines: [String])] {
        let ios = URL(fileURLWithPath: #filePath)   // apps/ios/IkesuKit/Tests/IkesuFeaturesTests/この試験
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app = ios.appendingPathComponent("App")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil))
        return try files.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }.map { url in
            let text = try String(contentsOf: url, encoding: .utf8)
            let lines = text.components(separatedBy: "\n").map { $0.components(separatedBy: "//")[0] }
            return (String(url.path.dropFirst(app.path.count + 1)), lines)
        }
    }

    /// 使わない部品が、その行にあるか。帯の項目（.toolbar { }）は、端末と並ばない設定のシートだけよい。隠す指定（.toolbar(.hidden …)）は項目ではない
    private func usesForbiddenPart(_ line: String, path: String) -> Bool {
        var patterns = [#"\bMenu\s*[({]"#, #"\.contextMenu\b"#, #"\bPicker\s*[({]"#, #"\.pickerStyle\b"#]
        let toolbarAllowed = path.hasPrefix("Views/Settings/") || path == "Views/Viewers/ViewerHost.swift"
            || ["Views/Screen/MachineListSheet.swift", "Views/Screen/LongPressMenuSheet.swift", "Views/Screen/PaneTextSheet.swift", "Views/Screen/AttachSheet.swift", "Views/Screen/NativeSheet.swift", "Views/Decisions/DecisionsNarrowPanel.swift"].contains(path)   // 短いシートの題の帯（計画 2.5）
        if !toolbarAllowed { patterns.append(#"\.toolbar\s*(\{|\((?!\.hidden\b))"#) }
        return patterns.contains { line.range(of: $0, options: .regularExpression) != nil }
    }

    /// isPresented: に渡す値が、.presented( で始まっていないか
    private func breaksPresentedRule(_ line: String) -> Bool {
        line.range(of: #"\bisPresented:(?!\s*\.presented\()"#, options: .regularExpression) != nil
    }

    /// 端をぼかす効果を付ける・動かす部品が、その行にあるか
    private func usesScrollEdgeEffect(_ line: String) -> Bool {
        line.range(of: #"\.(safeAreaBar|scrollEdgeEffect\w*)\b"#, options: .regularExpression) != nil
    }

    /// 端をぼかす効果の付く部品を使っていない（キーボードの動きと重なると、動きの終わりの合図が1つ落ちて、UI テストが止まる。DESIGN.md 6.8）
    func testAppDoesNotUseScrollEdgeEffects() throws {
        for source in try appSources() {
            for (index, line) in source.lines.enumerated() where usesScrollEdgeEffect(line) {
                XCTFail("App/\(source.path):\(index + 1) 端をぼかす効果が付く（DESIGN.md 6.8）: \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        for line in [".safeAreaBar(edge: .bottom) {", ".scrollEdgeEffectStyle(.hard, for: .bottom)", ".scrollEdgeEffectHidden(true, for: .top)"] {
            XCTAssertTrue(usesScrollEdgeEffect(line), "見逃している: \(line)")
        }
        XCTAssertFalse(usesScrollEdgeEffect(".safeAreaInset(edge: .bottom, spacing: 0) {"), "使ってよい書き方を止めている")
    }

    /// 開いているかをアプリから読めない標準の部品を、App/ で使っていない
    func testAppDoesNotUsePartsWhoseOpenStateIsUnreadable() throws {
        let sources = try appSources()
        XCTAssertGreaterThan(sources.count, 40, "App/ を読めていない")
        for source in sources {
            for (index, line) in source.lines.enumerated() where usesForbiddenPart(line, path: source.path) {
                XCTFail("App/\(source.path):\(index + 1) 使わない部品がある（設計 6章）: \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
    }

    /// 配色の指定に触るのは、DarkChrome.swift だけ（暗くする: 窓の根の画面 = DarkChrome、PC の画面から出すシート = DarkSheet。残った指定を外す: FollowsOSScheme の2か所 = 見る・外す）。ほかで固定すると、判断待ちのシートとビューアが OS に従わなくなる
    func testDarkStyleIsSetOnlyInDarkChrome() throws {
        let counts = try countsPerFile(["overrideUserInterfaceStyle", "preferredColorScheme", "UIUserInterfaceStyle"])
        XCTAssertEqual(counts, ["Adapters/DarkChrome.swift": 4], "配色の指定に触っている所（ファイルごとの数）")
        XCTAssertEqual(try countsPerFile(["DarkSheet()"]), ["Views/Screen/ScreenView.swift": 1, "Views/Screen/ScreenView+Sheets.swift": 2],
                       "暗くするシートは、設定・📎・短いシートの3つだけ（判断待ちのパネルとビューアには付けない）")
    }

    /// スクロールでキーボードを閉じる決まりは、共通の修飾（KeyboardWatch.swift）が1か所で決める。直書きは、コメントの欄（TextEditor）だけ（送った時に閉じない）
    func testScrollDismissalIsDecidedOnlyBySharedModifierAndTheCommentEditor() throws {
        let counts = try countsPerFile(["scrollDismissesKeyboard("])
        XCTAssertEqual(counts, ["Adapters/KeyboardWatch.swift": 1, "Views/Decisions/DecisionDetailView.swift": 1],
                       "直書きの場所（ファイルごとの数）")
    }

    /// 配色を環境で上書きするのは、画像の後ろを黒にする1か所だけ（理由は ViewerHost に書く）。ほかで上書きすると、シートの見え方が固定される
    func testColorSchemeIsOverriddenOnlyForTheImageViewer() throws {
        let counts = try countsPerFile([".environment(\\.colorScheme"])
        XCTAssertEqual(counts, ["Views/Viewers/ViewerHost.swift": 1], "配色を環境で上書きしている所（ファイルごとの数）")
    }

    /// 空白を除いたファイルの中で、語の出る数をファイルごとに数える（改行や空白で形を崩しても数える）
    private func countsPerFile(_ needles: [String]) throws -> [String: Int] {
        var counts: [String: Int] = [:]
        for source in try appSources() {
            let text = source.lines.joined(separator: "\n").filter { !$0.isWhitespace }
            let n = needles.reduce(0) { $0 + text.components(separatedBy: $1).count - 1 }
            if n > 0 { counts[source.path] = n }
        }
        return counts
    }

    /// isPresented: は、どれも .presented( を通す（閉じたことを、モデルが必ず知る）
    func testEveryIsPresentedGoesThroughPresented() throws {
        var used = 0
        for source in try appSources() {
            for (index, line) in source.lines.enumerated() {
                if line.contains("isPresented: .presented(") { used += 1 }
                if breaksPresentedRule(line) {
                    XCTFail("App/\(source.path):\(index + 1) .presented( を通していない（設計 6章）: \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        XCTAssertGreaterThan(used, 0, "isPresented: を1つも見つけられていない")
    }

    /// 見つけ方そのものの確かめ: 使ってはいけない書き方を見逃さず、使ってよい書き方を止めない
    func testTheRulesCatchWhatTheyShould() {
        let screen = "Views/Screen/ScreenView.swift"
        for line in ["Menu(\"PC\") {", "Menu {", ".contextMenu {", "Picker(\"質問\", selection: $x) {", ".pickerStyle(.menu)", ".toolbar {", ".toolbar(content: items)"] {
            XCTAssertTrue(usesForbiddenPart(line, path: screen), "見逃した: \(line)")
        }
        for line in ["LongPressMenuSheet(app: app)", "PHPickerViewController(configuration: c)", "PickerSheetHost(state: s)", ".toolbar(.hidden, for: .navigationBar)", "NativeMenu(items)"] {
            XCTAssertFalse(usesForbiddenPart(line, path: screen), "止めすぎた: \(line)")
        }
        XCTAssertFalse(usesForbiddenPart(".toolbar {", path: "Views/Settings/SettingsView.swift"), "設定のシートの帯は対象外")
        XCTAssertFalse(usesForbiddenPart(".toolbar {", path: "Views/Viewers/ViewerHost.swift"), "ビューアの帯（閉じる・残り時間・共有）は対象外")
        XCTAssertTrue(usesForbiddenPart(".toolbar {", path: "Views/Viewers/ExportButton.swift"), "ビューアの帯は、ViewerHost.swift だけに許す")
        XCTAssertTrue(breaksPresentedRule(".sheet(isPresented: $shown) {"))
        XCTAssertTrue(breaksPresentedRule(".alert(\"題\", isPresented: Binding(get: { a }, set: { _ in })) {"))
        XCTAssertFalse(breaksPresentedRule(".sheet(isPresented: .presented({ a }, closed: { b() })) {"))
    }

    /// 知らせの地は、材質（Material）ではなく不透明な地（noteSurface）を使う（計画 K3。ガラスも材質も、内容の層には使わない）
    private func usesMaterialSurface(_ line: String) -> Bool {
        line.range(of: #"\.(regularMaterial|thinMaterial)\b"#, options: .regularExpression) != nil
    }

    func testNoticeSurfacesDoNotUseMaterials() throws {
        for source in try appSources() {
            for (index, line) in source.lines.enumerated() where usesMaterialSurface(line) {
                XCTFail("App/\(source.path):\(index + 1) 知らせの地に材質が使われている（計画 K3）: \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        XCTAssertTrue(usesMaterialSurface(".background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))"), "見逃している: regularMaterial")
        XCTAssertTrue(usesMaterialSurface(".background(.thinMaterial, in: Capsule())"), "見逃している: thinMaterial")
        XCTAssertFalse(usesMaterialSurface(".noteSurface()"), "使ってよい書き方を止めている")
    }

    /// 登録の案内は、どの Mac でも動くコマンドを書く（「Android pairing QR」のメニューは、Mac の標準メニュー（NativeMenus）の設定では出ないので使わない）
    func testAppDoesNotGuideWithTheOldMenuPath() throws {
        for source in try appSources() {
            for (index, line) in source.lines.enumerated() where line.contains("Android pairing QR") {
                XCTFail("App/\(source.path):\(index + 1) メニューの名前の案内が残っている（コマンドで書く）: \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
    }
    // MARK: 「10分後に知らせる」の決まり（S1〜S3）。ファイルの全文で見る（注釈の中も数える）

    /// App/ と IkesuKit/Sources/ の Swift のファイルの全文（// の後ろも除かない）
    private func fullSources() throws -> [(path: String, text: String)] {
        let ios = URL(fileURLWithPath: #filePath)   // apps/ios/IkesuKit/Tests/IkesuFeaturesTests/この試験
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var result: [(path: String, text: String)] = []
        for dir in ["App", "IkesuKit/Sources"] {
            let root = ios.appendingPathComponent(dir)
            let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            for case let url as URL in files where url.pathExtension == "swift" {
                result.append((String(url.path.dropFirst(ios.path.count + 1)), try String(contentsOf: url, encoding: .utf8)))
            }
        }
        XCTAssertGreaterThan(result.count, 40, "（前提）App/ と IkesuKit/Sources/ を読めている")
        return result
    }

    private let localNotifications = "App/Adapters/LocalNotifications.swift"

    /// S1: UserNotifications と UNUserNotificationCenter という語は、LocalNotifications.swift の外に1つも無い
    func testS1UserNotificationsOnlyInTheLocalNotificationsFile() throws {
        for source in try fullSources() where source.path != localNotifications {
            for word in ["UserNotifications", "UNUserNotificationCenter"] where source.text.contains(word) {
                XCTFail("\(source.path): \(word) が、LocalNotifications.swift の外にある（計画 4.6）")
            }
        }
        XCTAssertTrue(try fullSources().contains { $0.path == localNotifications && $0.text.contains("UNUserNotificationCenter") }, "（前提）LocalNotifications.swift は読めている")
    }

    /// S2: LocalNotifications.swift の宣言は、ちょうど ReminderNotice・Route・LocalNotifications の3つ。通知の呼び口は1つずつ。使わない項目が無い
    func testS2LocalNotificationsDeclaresOnlyThreeTypesAndUsesOneCall() throws {
        let text = try XCTUnwrap(try fullSources().first { $0.path == localNotifications }?.text, "（前提）LocalNotifications.swift がある")
        let names = declaredTypeNames(text)
        XCTAssertEqual(names, ["class LocalNotifications", "enum ReminderNotice", "enum Route"], "宣言はちょうど3つ（今: \(names)）")
        for call in ["UNUserNotificationCenter.current()", "UNNotificationRequest(", ".add("] {
            XCTAssertEqual(occurrences(of: call, in: text), 1, "\(call) は1つ")
        }
        for word in forbiddenNotificationWords where text.contains(word) {
            XCTFail("LocalNotifications.swift に \(word) がある（計画 4.6: 通知に、見出し・PC 名・件数・コマンド・回答の入口を持たせない）")
        }
    }

    /// S3: 通知・入口・前に出ている物・予約の決まりのファイルに、ログを書く道具が無い
    func testS3NoLoggingInTheReminderFiles() throws {
        let watched: Set<String> = [localNotifications, "App/Composition/OutsideEntry.swift", "App/Adapters/FrontSurface.swift",
                                    "IkesuKit/Sources/IkesuFeatures/ReminderModel.swift", "App/Intents/OpenDecisionsIntent.swift"]
        var checked = 0
        for source in try fullSources() where watched.contains(source.path) {
            checked += 1
            for word in ["Logger", "os_log", "print(", "debugPrint(", "NSLog"] where containsWord(word, in: source.text) {
                XCTFail("\(source.path): \(word) がある（計画 0.4: 新しいファイルにログを書かない）")
            }
        }
        XCTAssertGreaterThanOrEqual(checked, 4, "（前提）見る4つのファイルを読めている（今ある分）")
    }

    /// 見つけ方そのものの確かめ: 宣言の名前・語の数え方・ログの語が、見逃されず、止めすぎない
    func testS2AndS3CatchWhatTheyShould() {
        XCTAssertEqual(declaredTypeNames("enum ReminderNotice {\n    enum Route { case open }\n}\n@MainActor final class LocalNotifications: NSObject {}"),
                       ["class LocalNotifications", "enum ReminderNotice", "enum Route"])
        XCTAssertEqual(declaredTypeNames("struct Extra {}\nextension Foo {}"), ["extension Foo", "struct Extra"], "余計な宣言を見逃さない")
        XCTAssertEqual(declaredTypeNames("struct 追加{}\nstruct Extra{"), ["struct Extra", "struct 追加"], "日本語の名前・続けて書いた名前も拾う")
        XCTAssertEqual(declaredTypeNames("typealias Alias = Int\nactor Worker {}\nprotocol P {}"), ["actor Worker", "protocol P", "typealias Alias"], "typealias・actor・protocol も拾う")
        XCTAssertTrue(containsWord("debugPrint(", in: "debugPrint(x)"), "見逃している: debugPrint(")
        XCTAssertFalse(containsWord("debugPrint(", in: "let xdebugPrint(1) = 0"), "止めすぎ: 英数字の続き")
        XCTAssertEqual(occurrences(of: ".add(", in: "try await center.add(x)\nlet y = list.add(1)"), 2)
        XCTAssertTrue(containsWord("print(", in: "debug print(x)"), "見逃している: print(")
        XCTAssertFalse(containsWord("print(", in: "let sprint(1) = 0"), "止めすぎ: sprint(")
        XCTAssertTrue(containsWord("Logger", in: "let log = Logger(subsystem: \"a\", category: \"b\")"), "見逃している: Logger")
        XCTAssertTrue(forbiddenNotificationWords.contains { "content.title = \"x\"".contains($0) }, "見逃している: .title")
    }

    /// I1（近道）: AppIntents を使うのは App/Intents/OpenDecisionsIntent.swift だけ。そのファイルの宣言は、ちょうど2つ（近道の本体と、割り当て）。
    /// 引数・戻り値・問い合わせ・エンティティ・ダイアログ・寄付・依存を持たない。AppShortcut は1つ
    func testI1OpenDecisionsIntentIsTheOnlyAppIntentsFile() throws {
        let intentFile = "App/Intents/OpenDecisionsIntent.swift"
        let sources = try fullSources()
        for source in sources where source.path != intentFile {
            for word in ["AppIntents", "AppIntent", "AppShortcutsProvider", "AppShortcut"] where containsWord(word, in: source.text) {
                XCTFail("\(source.path): 近道の語 \(word) がある（計画 5.2: AppIntents を使うのは OpenDecisionsIntent.swift だけ）")
            }
        }
        let text = try XCTUnwrap(sources.first { $0.path == intentFile }?.text, "（前提）近道のファイルがある")
        XCTAssertEqual(declaredTypeNames(text), ["struct IkesuShortcuts", "struct OpenDecisionsIntent"], "宣言はちょうど2つ（種類と名前）")
        XCTAssertEqual(occurrences(of: "AppShortcut(", in: text), 1, "AppShortcut は1つ")
        for word in ["Parameter", "Entity", "Query", "AppEnum", "Dialog", "ReturnsValue", "Snippet", "donate", "Dependency",
                     "extension", "IntentParameter", "IntentDialog", "ProvidesDialog", "AppDependency", "dialog"] where containsWord(word, in: text) {
            XCTFail("\(intentFile): \(word) がある（計画 5.2・5.3 7b: 引数・戻り値・エンティティ・寄付を持たない）")
        }
    }

    /// 宣言（struct・class・enum・actor・extension・protocol・typealias）の名前の並び（重複を除き、並べ替える）
    private func declaredTypeNames(_ text: String) -> [String] {
        let pattern = #"\b(struct|class|enum|actor|extension|protocol|typealias)\s+([^\s:{<(]+)"#
        let regex = try! NSRegularExpression(pattern: pattern)
        let range = NSRange(text.startIndex..., in: text)
        let names = regex.matches(in: text, range: range).compactMap { match -> String? in
            guard let kind = Range(match.range(at: 1), in: text), let name = Range(match.range(at: 2), in: text) else { return nil }
            return "\(text[kind]) \(text[name])"   // 種類と名前の組（同じ名前の別の種類も、重複のまま残す）
        }
        return names.sorted()
    }

    /// 語が出てくる数（そのまま数える）
    private func occurrences(of word: String, in text: String) -> Int {
        text.components(separatedBy: word).count - 1
    }

    /// 語が、単語として含まれるか（print( の前に英数字が付く sprint( は数えない）
    private func containsWord(_ word: String, in text: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: word)
        let pattern = word.first.map { $0.isLetter || $0 == "_" } == true ? #"(?<![A-Za-z0-9_])"# + escaped : escaped
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    /// 通知の中身に入れない語（S2）
    private var forbiddenNotificationWords: [String] {
        ["userInfo", "targetContentIdentifier", "filterCriteria", "threadIdentifier", "attachments",
         ".title", ".subtitle", ".badge", "UNTextInputNotificationAction", "timeSensitive", "critical", "registerForRemoteNotifications"]
    }
}
