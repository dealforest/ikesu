import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuProtocol

/// PC の画面の一覧（上の PC 名から開く）で外す試験（設計 6.7・6.4 の U10）。はじきの操作そのもの（行を左へ引く・「外す」を押す）は UI テストが見る。
/// ここは、はじきが呼ぶ入口（askRemove・confirmRemove・cancelRemove）と、一覧の出し方（行・確かめ・保存の文・閉じた後の印）を、モデルの値と目印で見る。
@MainActor final class MachineListRemovalTests: XCTestCase {
    /// モデルは AppModel を弱く持つ。試験の間ずっと、ここで強く持つ
    private var app: AppModel!
    private var world: World!
    private var terminal: FakeTerminal!
    private var linkA: FakeLink!
    private var linkB: FakeLink!

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        terminal = FakeTerminal(w.rec)
        linkA = try await addOperableWithScreen(app, w, "a", terminal: terminal)
        linkB = try await addOperable(app, w, machineOf("b"))
    }

    override func tearDown() async throws {
        linkA = nil
        linkB = nil
        terminal = nil
        world = nil
        app = nil
    }

    /// 一覧を、題の帯の閉じる（ui.showMachines）で出し入れする、本物の親（ScreenView の一覧の入口と同じ条件）
    private struct ListHost: View {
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

    /// 一覧を窓に載せる（ScreenView と同じ材料。入力欄と声は、試験が動かす）
    private func mountSheet(_ settings: SettingsModel, input: InputLineModel? = nil) throws -> UIWindow {
        try mountForTest(MachineListSheet(app: app, screen: ScreenModel(app: app), settings: settings,
                                          input: input ?? InputLineModel(app: app, keys: ExtraKeysModel(app: app)),
                                          voice: VoiceModel(app: app)))
    }

    private func rowMark(_ name: String) -> String { "mark.screen.machines.row.\(name)" }

    /// 目印が窓に見えて出ている（隠れた物は数えない: 一覧は、外した行を隠して取っておく）。最長 seconds 秒まで待つ
    private func waitShown(_ id: String, in window: UIWindow, seconds: Int = 3) async -> Bool {
        await waitState(seconds) { shownMark(id, in: window) }
    }

    /// 目印が窓に見えなくなる（隠れた物も、消えた物と数える）。最長 seconds 秒まで待つ
    private func waitGone(_ id: String, in window: UIWindow, seconds: Int = 3) async -> Bool {
        await waitState(seconds) { !shownMark(id, in: window) }
    }

    private func shownMark(_ id: String, in window: UIWindow) -> Bool {
        findMarks(id, in: window).contains { view in
            var cur: UIView? = view
            while let c = cur, c !== window {
                if c.isHidden || c.alpha < 0.01 { return false }
                cur = c.superview
            }
            return true
        }
    }

    /// 条件が成り立つまで、状態を見て待つ（時間で待つのは上限だけ）
    private func waitState(_ seconds: Int, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while true {
            if condition() { return true }
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// 外すの確認を出して「やめる」（はじいて「外す」を押した後の一手と同じ入口）。何も変わらない
    func testAskThenCancelKeepsTheRowAndTheSheet() async throws {
        let settings = SettingsModel(app: app)
        let window = try mountSheet(settings)
        defer { window.isHidden = true }
        let shown = await waitShown(rowMark("PC b"), in: window)
        XCTAssertTrue(shown, "前提: PC b の行が出る")

        settings.askRemove(id: "b")
        XCTAssertEqual(settings.removal?.title, "PC b を外しますか？", "確認の題")
        XCTAssertEqual(settings.removal?.message, "この端末から PC b の登録を消します。PC 側の登録も外すには、PC で devices と revoke を実行してください。", "確認の文")
        settings.cancelRemove()

        XCTAssertNil(settings.removal, "やめるで確認が消える")
        let stays = await waitShown(rowMark("PC b"), in: window)
        XCTAssertTrue(stays, "やめるで PC b の行が残る")
        XCTAssertEqual(app.machines.count, 2, "やめるで PC は減らない")
    }

    /// 確認の「外す」: 行が一覧から消え、一覧は開いたまま（残った PC の行は出る）
    func testConfirmRemovesTheRowAndTheSheetStaysOpen() async throws {
        let settings = SettingsModel(app: app)
        let window = try mountSheet(settings)
        defer { window.isHidden = true }
        let shown = await waitShown(rowMark("PC b"), in: window)
        XCTAssertTrue(shown, "前提: PC b の行が出る")

        settings.askRemove(id: "b")
        settings.confirmRemove()

        let gone = await waitGone(rowMark("PC b"), in: window)
        XCTAssertTrue(gone, "確認の「外す」で、PC b の行が一覧から消える")
        let open = await waitShown("mark.screen.machines", in: window)
        XCTAssertTrue(open, "一覧は開いたまま")
        let kept = await waitShown(rowMark("PC a"), in: window)
        XCTAssertTrue(kept, "残った PC a の行は出る")
        XCTAssertNil(settings.error, "保存できたので、文は出ない")
    }

    /// 今見ている PC（a）を外すと、残りの PC（b）が選ばれ、一覧は開いたまま（AppModel.forget の動きのまま）
    func testRemovingTheCurrentPCPicksTheNextAndKeepsTheSheet() async throws {
        XCTAssertEqual(app.screen.source, "a", "前提: 今見ている PC は a")
        let settings = SettingsModel(app: app)
        let window = try mountSheet(settings)
        defer { window.isHidden = true }
        let shown = await waitShown(rowMark("PC a"), in: window)
        XCTAssertTrue(shown, "前提: PC a の行が出る")

        settings.askRemove(id: "a")
        settings.confirmRemove()

        let gone = await waitGone(rowMark("PC a"), in: window)
        XCTAssertTrue(gone, "PC a の行が消える")
        XCTAssertEqual(app.screen.source, "b", "今見ている PC を外したので、残りの PC b が選ばれる")
        let kept = await waitShown(rowMark("PC b"), in: window)
        XCTAssertTrue(kept, "残った PC b の行は出る")
        let open = await waitShown("mark.screen.machines", in: window)
        XCTAssertTrue(open, "一覧は開いたまま")
    }

    /// 切り替えの確かめ（U10）が出ている PC を外すと、確かめも消える（残ると、次に同じ PC が戻った時に出てしまう）
    func testRemovingTheListedPCDropsItsSwitchConfirm() async throws {
        let settings = SettingsModel(app: app)
        let input = InputLineModel(app: app, keys: ExtraKeysModel(app: app))
        input.text = "打ちかけ"
        let window = try mountSheet(settings, input: input)
        defer { window.isHidden = true }
        let rowB = await testElementAppears("screen.machine.PC b", in: window)
        XCTAssertNotNil(rowB, "前提: PC b の行が出る")
        let pressed = await testPress("screen.machine.PC b", in: window)
        XCTAssertTrue(pressed, "前提: PC b を押せる")
        let confirm = await waitShown("mark.screen.machines.confirm", in: window)
        XCTAssertTrue(confirm, "前提: 打ちかけがあるので、確かめが出る")

        settings.askRemove(id: "b")
        settings.confirmRemove()

        let confirmGone = await waitGone("mark.screen.machines.confirm", in: window)
        XCTAssertTrue(confirmGone, "PC b を外したら、確かめも消える")
        let rowGone = await waitGone(rowMark("PC b"), in: window)
        XCTAssertTrue(rowGone, "PC b の行も消える")
        XCTAssertEqual(app.screen.source, "a", "確かめが消えても、今見ている PC は替わらない")

        // 同じ PC が戻っても、確かめは復活しない（残った印で出てしまわないように）
        _ = try await addOperable(app, world, machineOf("b"))
        let back = await waitShown(rowMark("PC b"), in: window)
        XCTAssertTrue(back, "（前提）PC b が一覧へ戻った")
        var revived = false
        let until = ContinuousClock.now + .milliseconds(400)
        while ContinuousClock.now < until {
            if shownMark("mark.screen.machines.confirm", in: window) { revived = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(revived, "同じ PC が戻っても、確かめは復活しない")
    }

    /// 0台になったら、行は残らず、設定の行だけが残る（一覧は開いたまま）
    func testZeroPCsShowsTheEmptyLineAndTheGear() async throws {
        let settings = SettingsModel(app: app)
        let window = try mountSheet(settings)
        defer { window.isHidden = true }
        let shown = await waitShown(rowMark("PC a"), in: window)
        XCTAssertTrue(shown, "前提: PC a の行が出る")

        settings.askRemove(id: "a")
        settings.confirmRemove()
        settings.askRemove(id: "b")
        settings.confirmRemove()

        XCTAssertTrue(settings.rows.isEmpty, "前提: 0台")
        let aGone = await waitGone(rowMark("PC a"), in: window)
        XCTAssertTrue(aGone, "PC a の行が消える")
        let bGone = await waitGone(rowMark("PC b"), in: window)
        XCTAssertTrue(bGone, "PC b の行が消える")
        let emptyLine = await waitShown("mark.screen.machines.empty", in: window)
        XCTAssertTrue(emptyLine, "0台では、まだ登録した PC はありませんの1行が出る")
        let gear = await testElementAppears("screen.settings", in: window)
        XCTAssertNotNil(gear, "0台でも、題の帯の設定（歯車）は出る")
        let open = await waitShown("mark.screen.machines", in: window)
        XCTAssertTrue(open, "一覧は開いたまま")
    }

    /// 題の帯の「設定」（歯車）: 押すと設定が開き、一覧は閉じる。開く時に出ていた外すの確認も消える（閉じた後に残らない）
    func testGearOpensSettingsAndDropsThePrompt() async throws {
        let settings = SettingsModel(app: app)
        app.setMachineListShown(true)
        let window = try mountForTest(ListHost(app: app, screen: ScreenModel(app: app), settings: settings,
                                               input: InputLineModel(app: app, keys: ExtraKeysModel(app: app)),
                                               voice: VoiceModel(app: app)))
        defer { window.isHidden = true }
        let shown = await waitShown(rowMark("PC a"), in: window)
        XCTAssertTrue(shown, "前提: 一覧が出ている")

        settings.askRemove(id: "a")
        XCTAssertNotNil(settings.removal, "前提: 外すの確認が出ている")
        // 歯車の押し方（accessibilityActivate）は、題の帯の項目では効かないため、押した時の動き（app.openSettings()）を直接呼ぶ。実際の押しは E2E で見る
        app.openSettings()
        let opened = await waitState(3) { app.ui.showSettings }
        XCTAssertTrue(opened, "設定が開く")
        let closed = await waitState(3) { !app.ui.showMachines }
        XCTAssertTrue(closed, "一覧は閉じる")
        let dropped = await waitState(3) { settings.removal == nil }
        XCTAssertTrue(dropped, "開く時に、外すの確認を消す（閉じた後に残らない）")
    }

    /// 保存できなかった外す: この一覧を開いてからの失敗だけ、一覧の上に出る。開く前に出ていた文は見せない。次の「外す」で消える
    func testSaveFailureShowsOnlyWhatHappensWhileOpen() async throws {
        let settings = SettingsModel(app: app)
        // 開く前に、設定で保存に失敗した文が出ていた
        world.machines.setFails(save: true)
        settings.askRemove(id: "b")
        settings.confirmRemove()
        XCTAssertNotNil(settings.error, "前提: 開く前に、保存の文が出ている")
        world.machines.setFails(save: false)

        let window = try mountSheet(settings)
        defer { window.isHidden = true }
        // 一覧が描けてから見る（描く前に見ると、開いた時の消去の前に読んでしまう）
        let rendered = await waitShown(rowMark("PC a"), in: window)
        XCTAssertTrue(rendered, "前提: 一覧が出ている")
        let cleared = await waitState(3) { settings.error == nil }
        XCTAssertTrue(cleared, "開いた時に、前の文を消す")
        let oldShown = await waitShown("mark.screen.machines.error", in: window, seconds: 1)
        XCTAssertFalse(oldShown, "開く前の文は、一覧に見せない")

        // この一覧を開いてから、もう一度失敗する
        world.machines.setFails(save: true)
        settings.askRemove(id: "b")
        settings.confirmRemove()
        let failed = await waitShown("mark.screen.machines.error", in: window)
        XCTAssertTrue(failed, "開いてからの失敗は、一覧の上に出る")
        XCTAssertEqual(app.machines.count, 2, "保存できなかったので、一覧は変わらない")

        // 次の「外す」で文が消える（保存は戻っているので、今度は外せる）
        world.machines.setFails(save: false)
        settings.askRemove(id: "b")
        let clearedNext = await waitGone("mark.screen.machines.error", in: window)
        XCTAssertTrue(clearedNext, "次の「外す」で、文が消える")
        settings.confirmRemove()
        let bGone = await waitGone(rowMark("PC b"), in: window)
        XCTAssertTrue(bGone, "次の「外す」で、PC b が消える")
    }

    /// 閉じた後に確認の印を残さない（次に開いた時に、外すの確認が出てしまわないように）
    func testClosingTheSheetDropsItsRemovalPrompt() async throws {
        let settings = SettingsModel(app: app)
        app.setMachineListShown(true)
        let window = try mountForTest(ListHost(app: app, screen: ScreenModel(app: app), settings: settings,
                                               input: InputLineModel(app: app, keys: ExtraKeysModel(app: app)),
                                               voice: VoiceModel(app: app)))
        defer { window.isHidden = true }
        let shown = await waitShown(rowMark("PC b"), in: window)
        XCTAssertTrue(shown, "前提: 一覧が出ている")

        settings.askRemove(id: "b")
        XCTAssertNotNil(settings.removal, "前提: 確認が出ている")
        app.setMachineListShown(false)

        let cleared = await waitState(3) { settings.removal == nil }
        XCTAssertTrue(cleared, "一覧を閉じたら、確認の印が残らない")
        XCTAssertEqual(app.machines.count, 2, "閉じただけで、PC は減らない")
    }
}
