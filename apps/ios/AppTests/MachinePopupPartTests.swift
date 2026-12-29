import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink

/// PC の小さな一覧（設計 6.1）の部品の試験: 位置と大きさ（純粋な関数）・行の高さ・今の PC のチェック・名前を切らない。
/// 大きさの値は、iPhone の縦・iPad の広い幅・狭い窓で、同じ関数の値を見る。
@MainActor final class MachinePopupPartTests: XCTestCase {

    // MARK: 位置と大きさ（純粋な関数）

    /// iPhone の縦: PC 名の下から、左を PC 名に合わせて出す。幅は最低 240。高さは列の下端まで
    func testPhonePortraitLeftAlignedUnderTheName() {
        let anchor = CGRect(x: 16, y: 60, width: 120, height: 48)
        let f = MachinePopup.layout(anchor: anchor, columnWidth: 390, columnHeight: 700)
        XCTAssertEqual(f.width, 240, "幅は最低 240")
        XCTAssertEqual(f.x, 16, "左は PC 名に合わせる")
        XCTAssertEqual(f.y, 114, "PC 名の下に 6 空ける（108 + 6）")
        XCTAssertEqual(f.maxHeight, 578, "高さは列の下端まで（700 - 114 - 8）")
    }

    /// PC 名が右の端に寄っている: 右の端からはみ出さない（左へずらす）
    func testNameNearTheRightEdgeKeepsThePanelInside() {
        let anchor = CGRect(x: 300, y: 60, width: 80, height: 48)
        let f = MachinePopup.layout(anchor: anchor, columnWidth: 390, columnHeight: 700)
        XCTAssertEqual(f.width, 240)
        XCTAssertEqual(f.x, 142, "右の端から 8 空ける（390 - 240 - 8 = 142）")
        XCTAssertLessThanOrEqual(f.x + f.width, 390 - 8)
    }

    /// PC 名が長い（幅が 240 より広い）: 名前の幅に合わせる。ただし列の幅の中に収める
    func testWideNameUsesItsOwnWidthUpToTheColumn() {
        let anchor = CGRect(x: 8, y: 60, width: 300, height: 48)
        let f = MachinePopup.layout(anchor: anchor, columnWidth: 390, columnHeight: 700)
        XCTAssertEqual(f.width, 300, "名前の幅に合わせる")
        let narrow = MachinePopup.layout(anchor: anchor, columnWidth: 200, columnHeight: 700)
        XCTAssertEqual(narrow.width, 184, "列が狭いと、列の幅から 8 ずつ空けた幅に収まる")
        XCTAssertEqual(narrow.x, 8)
    }

    /// iPad の広い幅: 左は PC 名に合わせ、列の幅の中に収まる
    func testPadWideWindowStaysInsideTheColumn() {
        let anchor = CGRect(x: 400, y: 60, width: 200, height: 48)
        let f = MachinePopup.layout(anchor: anchor, columnWidth: 1000, columnHeight: 900)
        XCTAssertEqual(f.x, 400)
        XCTAssertEqual(f.width, 240)
        XCTAssertLessThanOrEqual(f.x + f.width, 1000 - 8)
    }

    /// 低い窓（列の高さが小さい）: 残りが下限（80）に足りない時は、上へずらして80を取る。下の端は、列の中に収まる（はみ出さない）
    func testShortColumnKeepsAMinimumHeightInsideTheColumn() {
        let anchor = CGRect(x: 16, y: 60, width: 120, height: 48)
        let f = MachinePopup.layout(anchor: anchor, columnWidth: 390, columnHeight: 150)
        XCTAssertEqual(f.maxHeight, MachinePopup.minListHeight, "残りが足りないので、上へずらして下限を取る（150 - 62 - 8 = 80）")
        XCTAssertLessThanOrEqual(f.y + f.maxHeight, 150 - 8, "下の端が列の中に収まる（はみ出さない）")
        XCTAssertGreaterThanOrEqual(f.y, 8, "上の端は 8pt まで")
    }

    // MARK: 行の高さ・名前を切らない（部品として窓に載せて見る）

    /// 行は 44pt 以上（指で押せる広さ）。今見ている PC には、チェックの印が付く。PC の名前は行の中に出る
    func testRowsAreAtLeastFortyFourPointsAndMarkTheCurrentPC() async throws {
        let (app, w) = startedApp()
        _ = try await addOperable(app, w, machineOf("a"))
        _ = try await addOperable(app, w, machineOf("b"))
        app.selectMachine(id: "a")
        let models = ScreenModels(app: app)
        let window = try mountForTest(
            MachinePopup(app: app, screen: models.screen, input: models.input, voice: models.voice,
                         anchor: CGRect(x: 16, y: 60, width: 120, height: 48), columnWidth: 390, columnHeight: 700)
                .frame(width: 390, height: 700, alignment: .topLeading)
        )
        defer { window.isHidden = true }
        let rowA = await testMarkAppears("mark.screen.popup.row.PC a", in: window)
        let rowB = await testMarkAppears("mark.screen.popup.row.PC b", in: window)
        XCTAssertNotNil(rowA)
        XCTAssertNotNil(rowB)
        XCTAssertGreaterThanOrEqual(rowA?.bounds.height ?? 0, 44, "行は 44pt 以上")
        XCTAssertGreaterThanOrEqual(rowB?.bounds.height ?? 0, 44, "行は 44pt 以上")
        let current = await testMarkAppears("mark.screen.popup.current", in: window)
        XCTAssertNotNil(current, "今見ている PC（a）に、チェックの印")
        XCTAssertEqual(findMarkFrameCount("mark.screen.popup.current", in: window), 1, "チェックは今の PC の1つだけ")
    }

    /// 特に大きい文字でも、行に名前が出る（目印が行の中にある）。切らないこと自体は、写真で確かめる（この試験は、出ている事だけを見る）
    func testNameMarksAppearAtTheLargestText() async throws {
        let (app, w) = startedApp()
        _ = try await addOperable(app, w, machineOf("a"))
        _ = try await addOperable(app, w, machineOf("b"))
        app.selectMachine(id: "a")
        let models = ScreenModels(app: app)
        let window = try mountForTest(
            MachinePopup(app: app, screen: models.screen, input: models.input, voice: models.voice,
                         anchor: CGRect(x: 16, y: 60, width: 120, height: 48), columnWidth: 390, columnHeight: 700)
                .frame(width: 390, height: 700, alignment: .topLeading),
            category: .accessibilityExtraExtraExtraLarge
        )
        defer { window.isHidden = true }
        let name = await testMarkAppears("mark.screen.popup.name", in: window)
        XCTAssertNotNil(name, "行の名前が出る")
    }

    /// 同じ名前の PC が2台ある時: 小さな一覧と下の一覧の両方の行に、それぞれの指紋が出る（見分けられる）。名前が違う PC の行には出ない
    func testSameNamePCsShowTheirOwnFingerprintsInBothLists() async throws {
        let (app, w) = startedApp()
        _ = try await addOperable(app, w, machineOf("a", name: "PC"))
        _ = try await addOperable(app, w, machineOf("b", name: "PC"))
        _ = try await addOperable(app, w, machineOf("c"))
        let models = ScreenModels(app: app)
        let expected = Set(models.screen.machineChoices.compactMap(\.fingerprint))
        XCTAssertEqual(expected.count, 2, "前提: 同じ名前の2台に、違う指紋がある")
        let popup = MachinePopup(app: app, screen: models.screen, input: models.input, voice: models.voice,
                                 anchor: CGRect(x: 16, y: 60, width: 120, height: 48), columnWidth: 390, columnHeight: 700)
            .frame(width: 390, height: 700, alignment: .topLeading)
        let sheet = MachineListSheet(app: app, screen: models.screen, settings: models.settings, input: models.input, voice: models.voice)
        for (label, id, view) in [("小さな一覧", "mark.screen.popup.fingerprint", AnyView(popup)),
                                  ("下の一覧", "mark.screen.machine.fingerprint", AnyView(sheet))] {
            let window = try mountForTest(view)
            defer { window.isHidden = true }
            let appears = await testMarkAppears(id, in: window)
            XCTAssertNotNil(appears, "\(label): 指紋が出る")
            let shown = findMarks(id, in: window).compactMap(\.accessibilityLabel)
            XCTAssertEqual(shown.count, 2, "\(label): 指紋は、同じ名前の2台の行だけ")
            XCTAssertEqual(Set(shown), expected, "\(label): それぞれの行の指紋")
            let heights = findMarks(id, in: window).map(\.bounds.height)
            XCTAssertLessThan(heights.max() ?? 99, 24, "\(label): 指紋は1行に入る（チェックの印のある行でも、最後の組だけ落ちない）")
        }
    }

    /// 目印の数を数える（同じ目印が2つあれば、ほかの試験の影響を疑う）
    private func findMarkFrameCount(_ id: String, in window: UIWindow) -> Int? {
        var count = 0
        var stack: [UIView] = [window]
        while let v = stack.popLast() {
            if v.accessibilityIdentifier == id { count += 1 }
            stack.append(contentsOf: v.subviews)
        }
        return count
    }
}
