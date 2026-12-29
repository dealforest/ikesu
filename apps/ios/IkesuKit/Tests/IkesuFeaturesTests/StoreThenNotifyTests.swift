import Foundation
import Observation
import XCTest
@testable import IkesuFeatures
import IkesuCore

/// 知らせが届いた時に読めた値の入れ物（知らせは、書き換えと同じメインの上で、その場で届く）
private final class SeenBox<T>: @unchecked Sendable { var value: T? }

/// 変わった知らせが届いた、その場で読める値（読み手 = SwiftUI の代わり）。知らせが来なければ nil。
/// SwiftUI は、知らせを受けたその場で描き直す事がある。古い値が読めると、その値で描いて知らせを使い切り、閉じた物が画面に残る（AppModel.ui の説明）
@MainActor func valueWhenNotified<T: Sendable>(_ read: @escaping @MainActor @Sendable () -> T, change: () -> Void) -> T? {
    let box = SeenBox<T>()
    withObservationTracking { _ = read() } onChange: { MainActor.assumeIsolated { box.value = read() } }
    change()
    return box.value
}

/// 画面を出し入れする値は、書き換えてから知らせる（端末のメニュー・ビューアは、それぞれの試験のファイルにある）
@MainActor final class StoreThenNotifyTests: XCTestCase {
    func testPanelAndSettingsAreNewWhenNotified() {
        let (app, _) = startedApp()
        XCTAssertEqual(valueWhenNotified({ app.ui.showDecisions }, change: { app.setDecisionsShown(true) }), true, "パネルを開く")
        XCTAssertEqual(valueWhenNotified({ app.ui.showDecisions }, change: { app.setDecisionsShown(false) }), false, "パネルを閉じる")
        XCTAssertEqual(valueWhenNotified({ app.ui.showSettings }, change: { app.openSettings() }), true, "設定を開く")
        XCTAssertEqual(valueWhenNotified({ app.ui.showSettings }, change: { app.closeSettings() }), false, "設定を閉じる")
    }

    func testCoverIsNewWhenNotified() {
        let (app, _) = startedApp()
        let before = app.covered
        XCTAssertEqual(valueWhenNotified({ app.covered }, change: { app.applyCovered(!before) }), !before)
    }

    func testMachinesAreNewWhenNotified() async throws {
        let (app, w) = startedApp()
        _ = try await addOperable(app, w, machineOf("A"))
        _ = try await addOperable(app, w, machineOf("B"))
        let moved = valueWhenNotified({ app.machines.map(\.id) }, change: { try? app.moveMachines(fromOffsets: IndexSet(integer: 1), toOffset: 0) })
        XCTAssertEqual(moved, ["B", "A"], "並べ替え")
        XCTAssertEqual(valueWhenNotified({ app.machines.map(\.id) }, change: { try? app.removeMachine(id: "B") }), ["A"], "外す")
    }

    func testDetailIsNewWhenNotified() async throws {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("A"))
        link.emit(.message(jmsg("snapshot", ["decisions": .array([.object(["id": .string("d1"), "title": .string("題")])])])))
        try await waitFor { app.store.items.count == 1 }
        let panel = DecisionsPanelModel(app: app)
        app.setDecisionsShown(true)
        XCTAssertEqual(valueWhenNotified({ panel.detail != nil }, change: { panel.open(id: "A~d1") }), true, "詳細を開く")
        XCTAssertEqual(valueWhenNotified({ panel.detail != nil }, change: { panel.closeDetail() }), false, "一覧へ戻る")
    }

    func testPairingStepIsNewWhenNotified() async throws {
        let (app, _) = startedApp()
        let pairing = PairingModel(app: app)
        pairing.begin()
        try await waitFor { pairing.step == .scanning }   // 前提: 読み取りの途中
        XCTAssertEqual(valueWhenNotified({ pairing.step }, change: { pairing.cancel() }), .idle, "やめる")
    }
}
