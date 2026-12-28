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
        let sheetRect = sheet.convert(sheet.bounds, to: nil)
        var visible = 0
        for name in models.screen.machineChoices.map({ $0.name }) {
            let row = await testMarkAppears("mark.screen.machines.row.\(name)", in: window)
            let frame = try XCTUnwrap(row, "行 \(name) の目印が出ない").convert(row!.bounds, to: nil)
            if sheetRect.contains(frame) { visible += 1 }
        }
        return (visible, names.count)
    }

    /// 文字が普通の大きさ・特大（xxxLarge）では、一覧は半分の高さから始まり、閉じるが見え、PC の行が3つ以上まるごと見える
    func testMediumSheetAtXXXLargeShowsRows() async throws {
        // 幅の区分は、画面の大きさ（size class）で決まる。iPad の広い幅は、半分の高さの対象ではない（全部の高さが正しい）
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "iPad は幅が広く、半分の高さの対象ではない")
        let sheet = try await openListSheet(.extraExtraExtraLarge)
        XCTAssertLessThan(sheet.bounds.height, window.bounds.height * 0.75, "半分の高さで始まっていない")
        let detents = window.rootViewController?.presentedViewController?.sheetPresentationController?.detents.count
        XCTAssertEqual(detents, 2, "半分の高さと全部の高さの、2つの決まりになっていない")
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
