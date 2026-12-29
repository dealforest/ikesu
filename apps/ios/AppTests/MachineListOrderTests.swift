import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuProtocol

/// PC の一覧の並べ替え（設計 6.4・7.6）の見え方。長押しで動かす操作そのものは E2E が見る。
/// ここは、支援機能の「上へ移動」「下へ移動」が、端の行に出ないこと・確かめの間は出ないこと・押すと順番が替わることを見る。
@MainActor final class MachineListOrderTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var terminal: FakeTerminal!
    private var linkA: FakeLink!
    private var linkB: FakeLink!
    private var linkC: FakeLink!

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        terminal = FakeTerminal(w.rec)
        linkA = try await addOperableWithScreen(app, w, "a", terminal: terminal)
        linkB = try await addOperable(app, w, machineOf("b"))
        linkC = try await addOperable(app, w, machineOf("c"))
    }

    override func tearDown() async throws {
        linkA = nil
        linkB = nil
        linkC = nil
        terminal = nil
        world = nil
        app = nil
    }

    /// 一覧を窓に出す（ScreenView の一覧の入口と同じ条件）。入力欄は、試験が動かす
    private func mountList(input: InputLineModel) throws -> UIWindow {
        app.setMachineListShown(true)
        return try mountForTest(OrderListHost(app: app, screen: ScreenModel(app: app), settings: SettingsModel(app: app),
                                              input: input, voice: VoiceModel(app: app)))
    }

    /// 条件が成り立つまで、状態を見て待つ（時間で待つのは上限だけ）
    private func waitState(_ seconds: Int, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// 行の支援機能の名前（「上へ移動」「下へ移動」だけ。はじきの「外す」は数えない）。順番は見ない
    private func moveNames(_ row: NSObject) -> [String] {
        (row.accessibilityCustomActions ?? []).map(\.name).filter { $0.hasSuffix("移動") }.sorted()
    }

    /// 端の行には、外へ動く方の操作を出さない。真ん中は両方
    func testEdgeRowsOfferOnlyTheMoveThatFits() async throws {
        let window = try mountList(input: InputLineModel(app: app, keys: ExtraKeysModel(app: app)))
        defer { window.isHidden = true }
        let top = await testElementAppears("screen.machine.PC a", in: window)
        let middle = await testElementAppears("screen.machine.PC b", in: window)
        let bottom = await testElementAppears("screen.machine.PC c", in: window)
        guard let top, let middle, let bottom else { return XCTFail("前提: 3台の行が出る") }
        XCTAssertEqual(moveNames(top), ["下へ移動"], "一番上には「上へ」を出さない")
        XCTAssertEqual(moveNames(middle), ["上へ移動", "下へ移動"], "真ん中は両方")
        XCTAssertEqual(moveNames(bottom), ["上へ移動"], "一番下には「下へ」を出さない")
    }

    /// 「下へ移動」を押すと、その行が1つ下へ替わる（保存され、一覧の順番になる）
    func testMoveDownActionSwapsTheRows() async throws {
        let window = try mountList(input: InputLineModel(app: app, keys: ExtraKeysModel(app: app)))
        defer { window.isHidden = true }
        guard let top = await testElementAppears("screen.machine.PC a", in: window) else {
            return XCTFail("前提: PC a の行が出る")
        }
        let action = top.accessibilityCustomActions?.first { $0.name == "下へ移動" }
        XCTAssertNotNil(action, "前提: 下へ移動が出る")
        _ = action?.actionHandler?(action!)
        let moved = await waitState(3) { self.app.machines.map(\.id) == ["b", "a", "c"] }
        XCTAssertTrue(moved, "下へ移動で、PC a が2番目になる")
        XCTAssertEqual(try world.machines.load().map(\.id), ["b", "a", "c"], "保存された順番も同じ")
    }

    /// 切り替えの確かめが出ている間は、行の支援機能（上へ・下へ）も出さない（確かめの3行も含めて動かさない）
    func testNoMoveActionsWhileTheSwitchConfirmIsShowing() async throws {
        let input = InputLineModel(app: app, keys: ExtraKeysModel(app: app))
        input.text = "打ちかけ"
        let window = try mountList(input: input)
        defer { window.isHidden = true }
        let middle = await testElementAppears("screen.machine.PC b", in: window)
        XCTAssertNotNil(middle, "前提: PC b の行が出る")
        let pressed = await testPress("screen.machine.PC b", in: window)
        XCTAssertTrue(pressed, "前提: 打ちかけの時に別の PC を押す（確かめが出る）")
        let confirm = await testMarkAppears("mark.screen.machines.confirm", in: window)
        XCTAssertNotNil(confirm, "前提: 確かめが出ている")
        guard let row = await testElementAppears("screen.machine.PC c", in: window) else {
            return XCTFail("前提: PC c の行が出る")
        }
        XCTAssertEqual(moveNames(row), [], "確かめの間は、どの行にも移動の操作を出さない")
    }
}

/// 一覧を、題の帯の閉じる（ui.showMachines）で出し入れする、本物の親（MachineListRemovalTests と同じ条件）
private struct OrderListHost: View {
    let app: AppModel
    let screen: ScreenModel
    let settings: SettingsModel
    let input: InputLineModel
    let voice: VoiceModel
    var body: some View {
        ZStack {
            if app.ui.showMachines {
                MachineListSheet(app: app, screen: screen, settings: settings, input: input, voice: voice)
            }
        }
    }
}
