import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuFeatures
import IkesuLink

/// 長押しのメニューと 📎 の選択（半分の高さで出る2つ）で、項目がまるごと見える数を、標準と特大の文字で測る。
/// 形（決まりの数・枠の高さ）も見てから数える。空や、全部の高さで開いても通らないように、項目数も確かめる。
@MainActor final class ShortSheetCountTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var models: ScreenModels!
    private var window: UIWindow!

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        _ = try await addOperableWithScreen(app, w, "a", terminal: FakeTerminal(w.rec))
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

    private func mountScreen(_ category: UIContentSizeCategory) throws {
        let m = models!
        let screen = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        window = try mountForTest(screen, category: category)
    }

    /// 出ている短いシートの枠の中に、目印の行がまるごと入っている数
    private func countVisible(_ ids: [String]) async throws -> (visible: Int, total: Int, sheetHeight: CGFloat) {
        let sheet = try XCTUnwrap(window.rootViewController?.presentedViewController?.view, "シートが出ていない")
        let rect = sheet.convert(sheet.bounds, to: nil)
        var visible = 0
        for id in ids {
            let found = await testMarkAppears(id, in: window)
            guard let row = found else { continue }
            if rect.contains(row.convert(row.bounds, to: nil)) { visible += 1 }
        }
        return (visible, ids.count, rect.height)
    }

    /// 半分か全部かの形を確かめる。決まりの数は、画面が読んだ幅の区分（app.ui.compactWidth）と合うこと。
    /// 半分の時は、狭い幅（iPhone）で枠が窓の75%未満。iPad の広い幅は全部の高さが正しい（半分は強制しない）
    private func assertShape(_ label: String) throws {
        let sheet = try XCTUnwrap(window.rootViewController?.presentedViewController?.view, "シートが出ていない（\(label)）")
        let half = app.ui.compactWidth
        XCTAssertEqual(half, UIDevice.current.userInterfaceIdiom == .phone, "幅の区分が、端末の想定と違う（\(label)）")
        let detents = window.rootViewController?.presentedViewController?.sheetPresentationController?.detents.count
        XCTAssertEqual(detents, half ? 2 : 1, "幅の区分と決まりの数が合わない（\(label)）")
        if half && UIDevice.current.userInterfaceIdiom == .phone {
            XCTAssertLessThan(sheet.bounds.height, window.bounds.height * 0.75, "半分の高さで始まっていない（\(label)）")
        }
    }

    func testLongPressMenuItemsStandard() async throws { try await longPress(.large, "標準") }
    func testLongPressMenuItemsXXXLarge() async throws { try await longPress(.extraExtraExtraLarge, "特大") }
    func testAttachItemsStandard() async throws { try await attach(.large, "標準") }
    func testAttachItemsXXXLarge() async throws { try await attach(.extraExtraExtraLarge, "特大") }

    private func longPress(_ category: UIContentSizeCategory, _ label: String) async throws {
        try mountScreen(category)
        _ = await testMarkAppears("mark.screen.menu", in: window)
        models.touch.longPress(col: 1, row: 1)
        let total = models.touch.menu?.items.count ?? 0
        let ids = (0..<total).map { "mark.lp.row.\($0)" }
        let found = await testMarkAppears("mark.screen.shortSheet", in: window)
        XCTAssertNotNil(found, "長押しのメニューが出ない（\(label)）")
        try assertShape("長押し・\(label)")
        let r = try await countVisible(ids)
        print("測定 長押しのメニュー [\(label)]: 項目 \(r.total) 個のうち、まるごと見える \(r.visible) 個・シートの高さ \(Int(r.sheetHeight))pt")
        XCTAssertGreaterThanOrEqual(r.total, 3, "長押しの項目が3つより少ない（\(label)）")
        XCTAssertGreaterThanOrEqual(r.visible, 3, "項目が3つ以上まるごと見えない（\(label)）")
    }

    private func attach(_ category: UIContentSizeCategory, _ label: String) async throws {
        try mountScreen(category)
        _ = await testMarkAppears("mark.screen.menu", in: window)
        models.onAttachment?()
        let found = await testMarkAppears("mark.screen.attach", in: window)
        XCTAssertNotNil(found, "📎 の選択が出ない（\(label)）")
        try assertShape("📎・\(label)")
        let r = try await countVisible(["mark.attach.row.photo", "mark.attach.row.file"])
        print("測定 📎 [\(label)]: 項目 \(r.total) 個のうち、まるごと見える \(r.visible) 個・シートの高さ \(Int(r.sheetHeight))pt")
        // 📎 は項目が2つ（写真・ファイル）。閉じるは題の帯にあるので、2つとも見えること
        XCTAssertEqual(r.total, 2, "📎 の項目数が2つではない（\(label)）")
        XCTAssertEqual(r.visible, 2, "📎 の項目が2つともまるごと見えない（\(label)）")
    }
}
