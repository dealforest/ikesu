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
            || ["Views/Screen/MachineListSheet.swift", "Views/Screen/LongPressMenuSheet.swift", "Views/Screen/PaneTextSheet.swift", "Views/Screen/AttachSheet.swift", "Views/Decisions/DecisionsNarrowPanel.swift"].contains(path)   // 短いシートの題の帯（計画 2.5）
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

    /// シート・全画面は、どれも配色を OS の見え方に従わせる（窓は暗いので、付け忘れると暗いまま出る）。写真・書類・カメラの選ぶ画面（PickerSheets）は、OS の物なので数えない
    func testEverySheetOrCoverFollowsTheSystemAppearance() throws {
        var presentations = 0
        var followers = 0
        for source in try appSources() where source.path != "Adapters/PickerSheets.swift" {
            for line in source.lines {
                let code = line.trimmingCharacters(in: .whitespaces)
                if code.hasPrefix("//") { continue }
                if code.contains(".sheet(") || code.contains(".fullScreenCover(") { presentations += 1 }
                if code.contains(".followsSystemAppearance(app)") { followers += 1 }
            }
        }
        XCTAssertEqual(presentations, followers, "シート・全画面の数と、followsSystemAppearance の数が合わない（付け忘れ）")
        XCTAssertEqual(presentations, 5, "数えたシート・全画面の数（ScreenView 3・AdaptiveLayout 1・OverlayPresenter 1）")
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

    /// 登録の案内は、PC で実際に動くコマンドを書く（今の [menu] → Android pairing QR は、そのメニューが無いので使わない）
    func testAppDoesNotGuideWithTheOldMenuPath() throws {
        for source in try appSources() {
            for (index, line) in source.lines.enumerated() where line.contains("Android pairing QR") {
                XCTFail("App/\(source.path):\(index + 1) 存在しないメニューの案内が残っている: \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
    }
}
