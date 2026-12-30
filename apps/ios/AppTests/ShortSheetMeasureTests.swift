import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink

/// PC 名の一覧（短いシート）の高さの試験。実際の ScreenView を出し、一覧を開いて、シートの枠と行の位置を測る。
/// 幅が狭く、端末の高さが普通の時は、半分の高さ（つまみ付き）で始め、文字がアクセシビリティの大きさの時は全部の高さ（計画 2.5 節）。
@MainActor final class ShortSheetMeasureTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var models: ScreenModels!
    private var window: UIWindow!
    private let names = ["A", "B", "C", "D", "E", "F"]

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        for name in names {
            _ = try await addOperable(app, w, machineOf(name))
        }
        models = ScreenModels(app: app)
        app.ui.compactWidth = true
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        models = nil
        world = nil
        app = nil
    }

    private func findMark(_ id: String, _ view: UIView) -> Bool {
        view.accessibilityIdentifier == id || view.subviews.contains { findMark(id, $0) }
    }

    /// 一覧を開いて、シートの枠（presentedView）を返す
    private func openListSheet(_ category: UIContentSizeCategory) async throws -> UIView {
        let m = models!
        let screen = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        window = try mountForTest(screen, category: category)
        let ready = await testMarkAppears("mark.screen.menu", in: window)
        XCTAssertNotNil(ready)
        app.setMachineListShown(true)
        try await waitFor { (self.window.rootViewController?.presentedViewController?.view.bounds.width ?? 0) > 0 }
        return try XCTUnwrap(window.rootViewController?.presentedViewController?.view)
    }

    private func rowFrames(in sheet: UIView) async throws -> (visible: Int, total: Int) {
        let choices = models.screen.machineChoices.map(\.name)
        XCTAssertEqual(choices.count, names.count, "前提: 6台とも一覧の材料にある")
        let first = await testMarkAppears("mark.screen.machines.row.\(choices[0])", in: window)
        XCTAssertNotNil(first, "一番上の行の目印が出ない")
        await settle()
        // 一覧は、窓の外の行をまだ作らない事がある。作られていない行は、見えていない行として数える
        let sheetRect = sheet.convert(sheet.bounds, to: nil)
        let visible = choices.filter { name in
            findMarks("mark.screen.machines.row.\(name)", in: window).contains { sheetRect.contains($0.convert($0.bounds, to: nil)) }
        }
        return (visible.count, choices.count)
    }

    /// 文字が普通の大きさ・特大（xxxLarge）では、一覧は半分の高さから始まり、閉じるが見え、PC の行が3つ以上まるごと見える
    func testMediumSheetAtXXXLargeShowsRows() async throws {
        let sheet = try await openListSheet(.extraExtraExtraLarge)
        // 半分か全部かは、幅の区分（app.ui.compactWidth）が決める。画面の幅の区分は、画面が読んだ実際の値で見る。
        // iPad の広い幅では区分が「広い」になり、全部の高さが正しい（半分の高さを強制しない）
        let half = app.ui.compactWidth
        XCTAssertEqual(half, UIDevice.current.userInterfaceIdiom == .phone, "幅の区分が、端末の想定と違う")
        let detents = window.rootViewController?.presentedViewController?.sheetPresentationController?.detents.count
        XCTAssertEqual(detents, half ? 2 : 1, "幅の区分と、決まりの数が合っていない（半分: \(half)）")
        if half {
            // 高さの 75% は、狭い幅の時だけ見る
            XCTAssertLessThan(sheet.bounds.height, window.bounds.height * 0.75, "半分の高さで始まっていない")
        }
        let rows = try await rowFrames(in: sheet)
        XCTAssertGreaterThanOrEqual(rows.visible, 3, "半分の高さで、PC の行が3つ以上まるごと見えない（\(rows.visible)/\(rows.total)）")
    }

    /// アクセシビリティの大きさでは、半分の高さにならず、全部の高さで出る
    func testFullSheetAtAccessibilitySize() async throws {
        let sheet = try await openListSheet(.accessibilityMedium)
        // 決まりの数は両方の端末で見る。窓の高さの 90% 以上は、狭い幅（iPhone）の時だけ見る（iPad は固定の大きさの枠）
        let detents = window.rootViewController?.presentedViewController?.sheetPresentationController?.detents.count
        XCTAssertEqual(detents, 1, "アクセシビリティの大きさで、全部の高さだけの決まりになっていない")
        if UIDevice.current.userInterfaceIdiom == .phone {
            XCTAssertGreaterThanOrEqual(sheet.bounds.height, window.bounds.height * 0.9, "アクセシビリティの大きさで、全部の高さになっていない")
        }
    }
}
