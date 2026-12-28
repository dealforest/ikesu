import SwiftUI
import UIKit
import XCTest
import IkesuFeatures
@testable import Ikesu

/// P7（短いシート）の先に測る事: 半分の高さ（`.medium`）の PC 名の一覧で、文字の大きさごとに、項目が何個まるごと見えるか。
/// 測った数は、print に出す（作り替える前の、今の作りの数）。合格の基準は、数を見てから決める。
/// 測る前に、シートが本当に `.medium` になっている事を確かめる（大きいまま測ると、数は意味が無い）。
@MainActor final class ShortSheetMeasureTests: XCTestCase {
    /// 本物の PC 名の一覧を、シートで出す（ScreenView の短いシートと同じ出し方）。幅は狭い（iPhone の縦）
    private struct SheetHost: View {
        let app: AppModel
        let screen: ScreenModel
        @State private var shown = true
        var body: some View {
            Color.red.ignoresSafeArea()
                .sheet(isPresented: $shown) { MachineListSheet(app: app, screen: screen) }
        }
    }

    private let names = ["A", "B", "C", "D", "E", "F"]

    func testMediumSheetRowsAtXXXLarge() async throws {
        try await measure(.extraExtraExtraLarge, label: "xxxLarge")
    }

    func testMediumSheetRowsAtAccessibilityMedium() async throws {
        try await measure(.accessibilityMedium, label: "accessibilityMedium")
    }

    private func measure(_ category: UIContentSizeCategory, label: String) async throws {
        let w = World()
        let app = AppModel(w.deps())
        try? w.key.reset()
        w.key.signing.setOutcome(.signed(Data([1])))
        app.start()
        for name in names {
            _ = try await addOperable(app, w, machineOf(name))
        }
        let models = ScreenModels(app: app)
        try await waitFor { models.screen.machineChoices.count == self.names.count }
        // 行の目印は、一覧の行の名前（machine.name）で付く。試験の PC の名前（PC A 等）を、そのまま使う
        let rowNames = models.screen.machineChoices.map { $0.name }
        print("測定 [\(label)]: 行の名前 \(rowNames)")
        app.ui.compactWidth = true   // iPhone の縦（狭い幅）。MachineListSheet が半分の高さを要求する条件
        let window = try mountForTest(SheetHost(app: app, screen: models.screen), category: category)
        defer { window.isHidden = true }
        let sheetFound = await testMarkAppears("mark.screen.machines", in: window)
        let sheet = try XCTUnwrap(sheetFound, "PC 名の一覧の目印が出ていない（\(label)）")
        let sheetRect = sheet.convert(sheet.bounds, to: nil).intersection(window.bounds)
        let screenHeight = window.bounds.height
        print("測定 [\(label)]: 窓の高さ \(Int(screenHeight))pt・シートの見える高さ \(Int(sheetRect.height))pt（窓の \(Int(sheetRect.height * 100 / screenHeight))%）")
        print("測定 [\(label)]: シートの枠 y \(Int(sheetRect.minY))〜\(Int(sheetRect.maxY))pt（窓の下端 \(Int(window.bounds.maxY))pt）")
        // 半分の高さ（.medium）になっている事を確かめる。大きい（.large）なら、ここで止める
        XCTAssertLessThan(sheetRect.height, screenHeight * 0.75, "シートが .medium になっていない（\(label)。測った数は使えない）")

        var fullyVisible = 0
        var lines: [String] = []
        for name in rowNames {
            let rowFound = await testMarkAppears("mark.screen.machines.row.\(name)", in: window)
            let row = try XCTUnwrap(rowFound, "行 \(name) の目印が出ていない（\(label)）")
            let rect = row.convert(row.bounds, to: nil)
            let whole = sheetRect.contains(rect)
            if whole { fullyVisible += 1 }
            lines.append("  PC \(name): y \(Int(rect.minY))〜\(Int(rect.maxY))pt \(whole ? "見える" : "見えない・一部か全部が外")")
        }
        var bottomVisible = 0
        for key in ["settings", "close"] {
            let rowFound = await testMarkAppears("mark.screen.machines.row.\(key)", in: window)
            // 行が描かれていない（リストが遅れて作るので、画面の外の行は作られない）なら、見えていないと数える
            guard let row = rowFound else {
                lines.append("  下の行 \(key): 描かれていない（画面の外。見えない）")
                continue
            }
            let rect = row.convert(row.bounds, to: nil)
            let whole = sheetRect.contains(rect)
            if whole { bottomVisible += 1 }
            lines.append("  下の行 \(key): y \(Int(rect.minY))〜\(Int(rect.maxY))pt \(whole ? "見える" : "見えない・一部か全部が外")")
        }
        print("測定 [\(label)]: PC の行がまるごと見える数 \(fullyVisible) / \(rowNames.count)・下の行（設定・閉じる）が見える数 \(bottomVisible) / 2")
        lines.forEach { print("測定 [\(label)]: \($0)") }
    }
}
