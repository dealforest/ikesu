import XCTest
import SwiftUI
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink
import IkesuProtocol

/// PC の画面の上の帯（≡・PC 名・スペース名・ベル）の試験。窓に本物の ScreenView を載せ、目印が窓の中に出ることを見る。
/// 「待つ」は、目印が出るまでの、状態を見る待ち（testMarkAppears。最大1秒）。
@MainActor final class ScreenBarTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var terminal: FakeTerminal!
    private var link: FakeLink!
    private var models: ScreenModels!

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        terminal = FakeTerminal(w.rec)
        link = try await addOperableWithScreen(app, w, "a", terminal: terminal)
        models = ScreenModels(app: app)
    }

    override func tearDown() async throws {
        models = nil
        link = nil
        terminal = nil
        world = nil
        app = nil
    }

    /// 本物の ScreenView を、窓に載せる（models の入れ物は、この試験の間ずっと持つ）
    private func mountScreen(category: UIContentSizeCategory? = nil, width: CGFloat? = nil) throws -> UIWindow {
        let m = models!
        return try mountForTest(ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                           files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                           touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
            .frame(width: width).background(TestMark(id: "mark.zz.column")), category: category)
    }

    /// 判断待ちの1件（ベルの件数の試験の用。選ぶ形の、最小の項目）
    private func bellItem(_ id: String) -> JSONValue {
        .object([
            "id": .string(id), "title": .string("題 \(id)"), "notify": .bool(true),
            "options": .array([.object(["id": .string("o1"), "label": .string("L1")])]),
            "allow_text": .bool(false), "multi_select": .bool(false), "media_items": .array([]),
            "location": .string("場所"), "kind": .string("agent_prompt"), "locked": .bool(false), "offline_readonly": .bool(false),
        ])
    }

    /// ベルの読み上げに件数が出る: 判断待ちが無い時は付けず、2件届くと「2件」。件数は、目印の数字とは別に読み上げで分かる
    func testBellSpeaksItsDecisionCount() async throws {
        let window = try mountScreen()
        defer { window.isHidden = true }
        let none = await testElementAppears("screen.bell", in: window)
        XCTAssertNotNil(none, "判断待ちが無くても、ベルはある")
        XCTAssertEqual(none?.accessibilityValue ?? "", "", "判断待ちが無い時は、件数を付けない")
        link.emit(.message(jmsg("snapshot", ["decisions": .array([bellItem("d0"), bellItem("d1")])])))
        try await waitFor { self.app.store.items.count == 2 }
        await settle()
        let two = await testElementAppears("screen.bell", in: window)
        XCTAssertEqual(two?.accessibilityValue, "2件", "判断待ちの件数を読み上げる")
    }

    /// 帯の4つの目印が、窓の中に出て、左右とも窓の幅の中に収まる（長い名前が ≡ やベルを外へ押し出さない）
    func testBarMarksAreInsideTheWindow() async throws {
        let window = try mountScreen()
        for id in ["mark.screen.menu", "mark.screen.machine", "mark.screen.space", "mark.screen.bell"] {
            let found = await testMarkAppears(id, in: window)
            XCTAssertNotNil(found, "\(id) が出る")
            guard let view = found else { continue }
            let frame = view.convert(view.bounds, to: window)
            XCTAssertGreaterThanOrEqual(frame.minX, 0, "\(id) は窓の左の外へ出ない")
            XCTAssertLessThanOrEqual(frame.maxX, window.bounds.width + 0.5, "\(id) は窓の右の外へ出ない")
        }
    }

    /// この試験の PC（名前つき）と画面を作り直す
    private func prepare(machine: String) async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        terminal = FakeTerminal(w.rec)
        link = try await addOperableWithScreen(app, w, "a", terminal: terminal, name: machine)
        models = ScreenModels(app: app)
    }

    /// 画面を窓に載せ、端末の大きさが決まって開き直した画面を開いて、スペース名（PC が送る panes の文）を届ける。
    /// 載せる前に届けた名前は、開き直しの間は表示から消える
    private func mountOpenedScreen(space: String, category: UIContentSizeCategory? = nil, width: CGFloat? = nil) async throws -> UIWindow {
        let window = try mountScreen(category: category, width: width)
        try await waitFor { self.link.sent.filter { $0["type"]?.stringValue == "screen_open" }.count >= 2 }
        link.emit(.message(jmsg("screen_opened", ["screen": .int(2)])))
        try await waitFor { self.app.screen.screenId == 2 }
        let object: [String: Any] = ["kind": "panes", "cols": 80, "rows": 24, "panes": [], "space": space]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        let bytes = Data([0x1B]) + Data("]7767;ikesu-ui;".utf8) + Data(Data(json.utf8).base64EncodedString().utf8) + Data([0x07])
        link.emit(.message(jmsg("screen_data", ["screen": .int(2), "data": .string(bytes.base64EncodedString())])))
        try await waitFor { self.models.screen.spaceName == space }
        return window
    }

    /// 長い PC 名（40 字を超える）と長いスペース名を実際に入れても、帯の4つの目印は窓の中に収まり、表示される文字は入れた名前のとおり
    func testLongMachineAndSpaceNamesStayInsideTheBar() async throws {
        let machine = "とても長い PC の名前 " + String(repeating: "あ", count: 40)
        let space = "長いスペース名 " + String(repeating: "い", count: 60)
        try await prepare(machine: machine)
        XCTAssertEqual(models.screen.machineName, machine, "前提: 表示に使われる PC 名は、入れた名前のまま")
        XCTAssertEqual(ScreenRouting.headerLabel(base: models.screen.machineName, sourceCount: app.machines.count), machine, "前提: 1台の時、PC 名の文はそのまま（▾ は付かない）")
        let window = try await mountOpenedScreen(space: space)
        let spaceShown = await testMarkAppears("mark.screen.space", in: window)
        try await waitFor { (spaceShown?.bounds.width ?? 0) > 0 }   // 届いた名前が、画面に描かれるまで
        for id in ["mark.screen.menu", "mark.screen.machine", "mark.screen.space", "mark.screen.bell"] {
            let found = await testMarkAppears(id, in: window)
            XCTAssertNotNil(found, "\(id) が出る（長い名前の時）")
            guard let view = found else { continue }
            let frame = view.convert(view.bounds, to: window)
            XCTAssertGreaterThanOrEqual(frame.minX, 0, "\(id) は窓の左の外へ出ない")
            XCTAssertLessThanOrEqual(frame.maxX, window.bounds.width + 0.5, "\(id) は窓の右の外へ出ない（長い名前が押し出さない）。枠 \(frame) 窓 \(window.bounds.width)")
            if id == "mark.screen.machine" || id == "mark.screen.space" {
                XCTAssertGreaterThan(view.bounds.width, 100, "\(id) は、もう片方の長い名前に押されて潰れない")
            }
            XCTAssertLessThanOrEqual(view.bounds.height, 40, "\(id) は1行に収まる（長い名前で2行になり、帯が高くならない）。高さ \(view.bounds.height)")
        }
    }

    private func findTerminal(_ view: UIView) -> TerminalHostView? {
        if let t = view as? TerminalHostView { return t }
        for sub in view.subviews { if let t = findTerminal(sub) { return t } }
        return nil
    }

    /// 特に大きい文字でも、PC 名は「…」だけにならない: スペース名があっても、PC 名の地の中に、名前の始めと終わりの文字が入る幅がある
    /// （いちばん小さく縮めた字で測る）。幅 320・判断待ち3桁は、いちばん狭い時。
    /// 3つのボタンの当たりは 44 以上で、重ならず、画面の幅の中に収まる
    func testMachineNameStaysReadableAtAccessibilitySizes() async throws {
        let space = "長いスペース名 " + String(repeating: "い", count: 20)
        let shapes: [(width: CGFloat, count: Int, readable: String)] = [(390, 0, "開発…Pro"), (320, 100, "開…")]
        for shape in shapes {
            for category in [UIContentSizeCategory.accessibilityMedium, .accessibilityExtraLarge, .accessibilityExtraExtraExtraLarge] {
                let label = "幅 \(shape.width)・\(shape.count)件・\(category.rawValue)"
                try await prepare(machine: "開発用の MacBook Pro")
                if shape.count > 0 {
                    link.emit(.message(jmsg("snapshot", ["decisions": .array((0..<shape.count).map(decisionItem))])))
                    try await waitFor { self.app.store.items.count == shape.count }
                }
                let window = try await mountOpenedScreen(space: space, category: category, width: shape.width)
                defer { window.isHidden = true }
                let rendered = await testTextAppears("mark.screen.space", equal: space, in: window)
                XCTAssertTrue(rendered, "（前提）\(label): スペース名が画面に渡っている")
                if shape.count > 0 {
                    let counted = await testTextAppears("mark.screen.bell.count", equal: "\(shape.count)", in: window)
                    XCTAssertTrue(counted, "（前提）\(label): ベルに件数が出る")
                }
                window.layoutIfNeeded()
                func frame(_ id: String) async throws -> CGRect {
                    let found = await testMarkAppears(id, in: window)
                    let view = try XCTUnwrap(found, "\(label): \(id) が出る")
                    return view.convert(view.bounds, to: window)
                }
                let column = try await frame("mark.zz.column")
                let machine = try await frame("mark.screen.machine")
                let font = UIFont.preferredFont(forTextStyle: .callout, compatibleWith: UITraitCollection(preferredContentSizeCategory: category))
                let needed = (shape.readable as NSString).size(withAttributes: [.font: font.withSize(font.pointSize * ScreenToolbar.nameScale)]).width + 20   // 20 = 左右の余白
                XCTAssertGreaterThanOrEqual(machine.width, needed, "\(label): PC 名に「\(shape.readable)」が入る")
                let menuHit = try await frame("mark.screen.hit.menu"), machineHit = try await frame("mark.screen.hit.machine"), bellHit = try await frame("mark.screen.hit.bell")
                for (name, hit) in [("≡", menuHit), ("PC 名", machineHit), ("ベル", bellHit)] {
                    XCTAssertGreaterThanOrEqual(min(hit.width, hit.height), leastTouch, "\(label): \(name) の当たり")
                }
                XCTAssertGreaterThanOrEqual(menuHit.minX, column.minX - 0.5, "\(label): ≡ が画面の幅の中")
                XCTAssertLessThanOrEqual(menuHit.maxX, machineHit.minX + 0.5, "\(label): ≡ と PC 名が重ならない")
                XCTAssertLessThanOrEqual(machineHit.maxX, bellHit.minX + 0.5, "\(label): PC 名とベルが重ならない")
                XCTAssertLessThanOrEqual(bellHit.maxX, column.maxX + 0.5, "\(label): ベルが画面の幅の中")
                // ≡ の絵は、上限の大きさで描かれる
                let glyph = UIImage(systemName: "line.3.horizontal", withConfiguration: UIImage.SymbolConfiguration(
                    font: .preferredFont(forTextStyle: .title3, compatibleWith: UITraitCollection(preferredContentSizeCategory: min(category, .accessibilityLarge)))))
                let menu = try await frame("mark.screen.menu")
                XCTAssertGreaterThanOrEqual(menu.width, (glyph?.size.width ?? .infinity) + 8, "\(label): ≡ の絵が、丸い地からはみ出さない")
            }
        }
    }

    /// 判断待ちが届いてベルに件数が出ても、帯の高さは変わらない（変わると、端末の行の数が変わって PC へ screen_resize が出る）。
    /// 最大の文字で、件数が出る前はそのままか少し縮み、出た後はもっと縮む長さの名前で見る（長すぎる名前は、前も後も限界まで縮んでいて、違いが出ない）
    func testBarHeightDoesNotChangeWhenTheCountAppears() async throws {
        for name in ["Mac min", "Mac mini", "Mac mini 2", "開発用の MacBook Pro"] {
            try await prepare(machine: name)
            let window = try mountScreen(category: .accessibilityExtraExtraExtraLarge, width: 390)
            defer { window.isHidden = true }
            let machineFound = await testMarkAppears("mark.screen.machine", in: window)
            let machine = try XCTUnwrap(machineFound, "\(name): PC 名が出る")
            let terminal = try XCTUnwrap(findTerminal(window), "\(name): 端末が出る")
            window.layoutIfNeeded()
            let widthBefore = machine.bounds.width, topBefore = terminal.convert(terminal.bounds, to: window).minY
            link.emit(.message(jmsg("snapshot", ["decisions": .array((0..<12).map(decisionItem))])))
            let counted = await testTextAppears("mark.screen.bell.count", equal: "12", in: window)
            XCTAssertTrue(counted, "（前提）\(name): ベルに件数が出る")
            window.layoutIfNeeded()
            XCTAssertLessThan(machine.bounds.width, widthBefore, "（前提）\(name): 件数の分だけ、PC 名の幅が狭くなる")
            XCTAssertEqual(terminal.convert(terminal.bounds, to: window).minY, topBefore, accuracy: 0.1, "\(name): 件数が出ても、端末の上の端は動かない")
        }
    }

    /// 特に大きい文字の時は、≡ の読み上げの値にスペース名を入れる（狭い幅ではスペース名が見えなくなるため）。標準の大きさでは入れない
    func testMenuSpeaksTheSpaceNameOnlyAtAccessibilitySizes() async throws {
        XCTAssertTrue(AccessibilityTree.enable(), "読み上げの木を作れる")
        for (category, value) in [(UIContentSizeCategory.large, ""), (.accessibilityExtraExtraExtraLarge, "スペース 開発")] {
            try await prepare(machine: "a")
            let window = try await mountOpenedScreen(space: "開発", category: category)
            defer { window.isHidden = true }
            let rendered = await testTextAppears("mark.screen.space", equal: "開発", in: window)
            XCTAssertTrue(rendered, "（前提）スペース名が画面に渡っている")
            let menu = await testElementAppears("screen.menu", in: window)
            XCTAssertNotNil(menu, "\(category.rawValue): ≡ が読み上げの木にある")
            XCTAssertEqual(menu?.accessibilityValue ?? "", value, "\(category.rawValue): ≡ の値")
        }
    }

    private func decisionItem(_ n: Int) -> JSONValue {
        .object([
            "id": .string("d\(n)"), "title": .string("題 \(n)"), "notify": .bool(true),
            "options": .array([.object(["id": .string("o1"), "label": .string("L1")])]),
            "allow_text": .bool(true), "multi_select": .bool(false), "media_items": .array([]),
            "location": .string("場所"), "kind": .string("agent_prompt"),
            "locked": .bool(false), "offline_readonly": .bool(false),
        ])
    }

    /// どの文字の大きさでも、≡・PC 名・ベルの丸い地は、上の安全領域より下から始まり、端末の上の端までに収まる（上下が切れない）。
    /// 標準から accessibility2 までは、帯の高さは 48 のまま（端末の行の数を変えない）。それより大きい時は、伸びても 72 まで
    func testBarCapsulesAreNotCutAtAnyTextSize() async throws {
        let sizes: [(UIContentSizeCategory, keeps48: Bool)] = [
            (.large, true), (.extraExtraExtraLarge, true), (.accessibilityMedium, true), (.accessibilityLarge, true), (.accessibilityExtraLarge, false),
            (.accessibilityExtraExtraLarge, false), (.accessibilityExtraExtraExtraLarge, false)]
        try await prepare(machine: "とても長い PC の名前 " + String(repeating: "あ", count: 40))
        for (category, keeps48) in sizes {
            let window = try mountScreen(category: category)
            defer { window.isHidden = true }
            let shown = await testMarkAppears("mark.screen.bell", in: window)
            XCTAssertNotNil(shown, "\(category.rawValue): 帯が出る")
            let terminal = try XCTUnwrap(findTerminal(window), "\(category.rawValue): 端末が出る")
            let terminalTop = terminal.convert(terminal.bounds, to: window).minY
            let safeTop = window.safeAreaInsets.top
            for id in ["mark.screen.menu", "mark.screen.machine", "mark.screen.bell"] {
                let found = await testMarkAppears(id, in: window)
                let view = try XCTUnwrap(found, "\(category.rawValue): \(id) が出る")
                let frame = view.convert(view.bounds, to: window)
                XCTAssertGreaterThanOrEqual(frame.minY, safeTop - 0.5, "\(category.rawValue): \(id) の上が切れない（枠 \(frame)）")
                XCTAssertLessThanOrEqual(frame.maxY, terminalTop + 0.5, "\(category.rawValue): \(id) の下が端末に隠れない（枠 \(frame)、端末の上の端 \(terminalTop)）")
                XCTAssertGreaterThanOrEqual(frame.minX, 0, "\(category.rawValue): \(id) は左の外へ出ない")
                XCTAssertLessThanOrEqual(frame.maxX, window.bounds.width + 0.5, "\(category.rawValue): \(id) は右の外へ出ない")
            }
            if keeps48 {
                XCTAssertEqual(terminalTop - safeTop, 48, accuracy: 0.5, "\(category.rawValue): 帯の高さは 48 のまま")
            } else {
                XCTAssertGreaterThan(terminalTop - safeTop, 48, "\(category.rawValue): 帯が中身に合わせて伸びている")
                XCTAssertLessThanOrEqual(terminalTop - safeTop, 72, "\(category.rawValue): 帯が高くなりすぎない")
            }
        }
    }

    /// PC 名が1文字（"a"）だけの時も、PC 名の目印は指で押せる広さを持つ。表示される文字は "a"
    func testOneCharacterMachineNameIsStillTappable() async throws {
        try await prepare(machine: "a")
        XCTAssertEqual(models.screen.machineName, "a", "前提: 表示に使われる PC 名は、1文字の \"a\"")
        XCTAssertEqual(ScreenRouting.headerLabel(base: models.screen.machineName, sourceCount: app.machines.count), "a")
        let window = try mountScreen()
        let found = await testMarkAppears("mark.screen.machine", in: window)
        let size = try XCTUnwrap(found, "PC 名の目印が出る（1文字の時）").bounds.size
        XCTAssertGreaterThanOrEqual(size.height, 36, "1文字の PC 名の高さ")
        XCTAssertGreaterThanOrEqual(size.width, 36, "1文字の PC 名の幅（文字が短くても、押せる広さ）")
    }

    /// ≡・PC 名・ベルは、名前や件数が短くても、指で押せる広さを持つ
    func testBarButtonsAreLargeEnoughToTap() async throws {
        let window = try mountScreen()
        for id in ["mark.screen.menu", "mark.screen.machine", "mark.screen.bell"] {
            let found = await testMarkAppears(id, in: window)
            let size = try XCTUnwrap(found, "\(id) が出る").bounds.size
            XCTAssertGreaterThanOrEqual(size.height, 36, "\(id) の高さ")
            XCTAssertGreaterThanOrEqual(size.width, 36, "\(id) の幅")
        }
    }
}
