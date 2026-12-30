import XCTest
import IkesuCore
@testable import IkesuFeatures

/// PC の帯を長押しした時の小さな一覧（設計 6.1）の、モデルの試験: 開く条件・閉じる条件・選んだ時・外付けキーを止める値。
/// 入口は AppModel の4つだけ（openMachinePopup・closeMachinePopup・choosePopupMachine・takeMachineConfirm）。
@MainActor final class MachinePopupTests: XCTestCase {
    /// PC を2台（a は操作できる・b も操作できる）つないで、a を見ている状態にする
    private func twoPCs() async throws -> (AppModel, World, FakeLink, FakeLink) {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("a"))
        let b = try await addOperable(app, w, machineOf("b"))
        app.selectPC("a")
        return (app, w, a, b)
    }

    /// 長押しで出す（2台以上なら、小さな一覧が出て、一覧は出ない）
    func testLongPressWithTwoPCsShowsThePopupNotTheList() async throws {
        let (app, _, _, _) = try await twoPCs()
        app.openMachinePopup()
        XCTAssertTrue(app.ui.machinePopupShown, "小さな一覧が出る")
        XCTAssertFalse(app.ui.showMachines, "下から出る一覧は出ない")
    }

    /// 1台・0台の時の長押しは、短く押した時と同じ（一覧を開く）
    func testLongPressWithOnePCOpensTheListLikeAShortPress() async throws {
        let (app, w) = startedApp()
        _ = try await addOperable(app, w, machineOf("a"))
        app.openMachinePopup()
        XCTAssertTrue(app.ui.showMachines, "1台なら一覧を開く")
        XCTAssertFalse(app.ui.machinePopupShown)
    }

    /// 0台も、同じく一覧を開く（開けない理由はない）
    func testLongPressWithNoPCsOpensTheListLikeAShortPress() {
        let (app, _) = startedApp()
        app.openMachinePopup()
        XCTAssertTrue(app.ui.showMachines)
        XCTAssertFalse(app.ui.machinePopupShown)
    }

    /// 別の物（一覧・パネル・設定・選ぶ画面）が出ている時は、小さな一覧を出さない
    func testPopupDoesNotOpenOverAnotherFront() async throws {
        let (app, _, _, _) = try await twoPCs()
        app.ui.compactWidth = true   // 狭い幅のパネルはシート（横に並ばない）。横に並ぶ時は、下の別の試験で出す
        app.setDecisionsShown(true, byUser: false)
        app.openMachinePopup()
        XCTAssertFalse(app.ui.machinePopupShown, "狭い幅のパネル（シート）が出ている間は出さない")
        app.setDecisionsShown(false)
        app.setMachineListShown(true)
        app.openMachinePopup()
        XCTAssertFalse(app.ui.machinePopupShown, "一覧が出ている間は出さない")
    }

    /// 出している間は、新しい質問の知らせを出さない（外からの入口も閉じる）。出す時は、今の知らせも消す
    func testPopupBlocksArrivalsAndDropsTheShownOne() async throws {
        let (app, _, _, _) = try await twoPCs()
        app.showArrival(source: "b", id: "b~x", count: 1, heading: "題")
        XCTAssertNotNil(app.ui.arrival)
        app.openMachinePopup()
        XCTAssertNil(app.ui.arrival, "小さな一覧を出した時は、知らせも消す")
        XCTAssertFalse(app.canOpenDecisionsFromOutside, "出している間は、外からのパネルも開けない")
        app.closeMachinePopup()
        XCTAssertTrue(app.canOpenDecisionsFromOutside, "閉じれば、また開ける")
    }

    /// 今見ている PC を選んだ: 閉じるだけ。替わらない・一覧も出ない
    func testChoosingTheCurrentPCOnlyCloses() async throws {
        let (app, _, _, _) = try await twoPCs()
        app.openMachinePopup()
        app.choosePopupMachine(id: "a", needsConfirm: false)
        XCTAssertFalse(app.ui.machinePopupShown)
        XCTAssertFalse(app.ui.showMachines)
        XCTAssertEqual(app.screen.source, "a")
    }

    /// 違う PC を選んだ（確かめが要らない）: その PC に替わり、閉じる。一覧は出ない
    func testChoosingAnotherPCSwitchesAndCloses() async throws {
        let (app, _, _, _) = try await twoPCs()
        app.openMachinePopup()
        app.choosePopupMachine(id: "b", needsConfirm: false)
        XCTAssertEqual(app.screen.source, "b", "替わる")
        XCTAssertFalse(app.ui.machinePopupShown, "閉じる")
        XCTAssertFalse(app.ui.showMachines, "一覧は出ない")
        XCTAssertNil(app.takeMachineConfirm(), "確かめは作らない")
    }

    /// 打ちかけの文字・声が残っている時に違う PC を選んだ: 替えずに、一覧を、その PC の確かめから開く（確かめは1つ）
    func testChoosingAnotherPCWithPendingTypingOpensTheListWithConfirm() async throws {
        let (app, _, _, _) = try await twoPCs()
        app.openMachinePopup()
        app.choosePopupMachine(id: "b", needsConfirm: true)
        XCTAssertEqual(app.screen.source, "a", "替えない")
        XCTAssertFalse(app.ui.machinePopupShown)
        XCTAssertTrue(app.ui.showMachines, "一覧を開く")
        XCTAssertEqual(app.takeMachineConfirm(), "b", "確かめは押した PC")
        XCTAssertNil(app.takeMachineConfirm(), "1度読んだら消す")
    }

    /// 閉じる条件の入口は、どれも小さな一覧を閉じる（選ぶ画面・パネル・設定・一覧・裏へ回る・片付け）
    func testEveryFrontClosesThePopup() async throws {
        let openers: [(String, (AppModel) async -> Void)] = [
            ("パネル", { $0.setDecisionsShown(true, byUser: false) }),
            ("設定", { $0.openSettings() }),
            ("選ぶ画面", { $0.setPickerShown(true) }),
            ("一覧", { $0.setMachineListShown(true) }),
            ("裏へ回る", { await $0.scenePhaseChanged(.background) }),
        ]
        for (name, act) in openers {
            let (app, _, _, _) = try await twoPCs()
            app.openMachinePopup()
            XCTAssertTrue(app.ui.machinePopupShown, "（前提）\(name)の前に出ている")
            await act(app)
            XCTAssertFalse(app.ui.machinePopupShown, "\(name)が出ると閉じる")
        }
    }

    /// 閉じる（外を押す・Esc・PC が2台を切った・回転）の入口は closeMachinePopup の1つ。閉じると、また開ける
    func testCloseEntryClosesAndCanBeOpenedAgain() async throws {
        let (app, _, _, _) = try await twoPCs()
        app.openMachinePopup()
        app.closeMachinePopup()
        XCTAssertFalse(app.ui.machinePopupShown)
        app.openMachinePopup()
        XCTAssertTrue(app.ui.machinePopupShown, "閉じた後、もう一度開ける")
    }

    /// 出している間は、外付けキーを PC へ送らない（KeyGate の止める値）。閉じれば送る
    func testPopupStopsTheHardwareKeysToThePC() async throws {
        let (app, _, _, _) = try await twoPCs()
        app.openMachinePopup()
        let stops = KeyGate.stops(overlayHost: app.overlayHost, viewerHasContent: false, pickPending: false,
                                  popupShown: app.ui.machinePopupShown)
        XCTAssertTrue(stops, "出している間は止める")
        XCTAssertFalse(KeyGate.sends(screenOperable: true, stops: stops, terminalChosen: true), "外付けキーの文字を、裏の PC へ送らない")
        app.closeMachinePopup()
        let after = KeyGate.stops(overlayHost: app.overlayHost, viewerHasContent: false, pickPending: false,
                                  popupShown: app.ui.machinePopupShown)
        XCTAssertTrue(KeyGate.sends(screenOperable: true, stops: after, terminalChosen: true), "閉じたら送る")
    }

    /// 判断のパネルが横に並んでいる（広い幅）時は、小さな一覧を出す（パネルは PC の画面を隠さない）。狭い幅のシートの時は出さない
    func testPopupOpensBesideAWidePanelButNotOverANarrowSheet() async throws {
        let (app, _, _, _) = try await twoPCs()
        app.ui.compactWidth = false
        app.setDecisionsShown(true, byUser: false)
        app.openMachinePopup()
        XCTAssertTrue(app.ui.machinePopupShown, "横に並ぶパネルの時は出る")
        app.closeMachinePopup()
        app.ui.compactWidth = true
        app.openMachinePopup()
        XCTAssertFalse(app.ui.machinePopupShown, "狭い幅のシートの時は出ない")
    }

    /// 確かめの受け渡しは、一覧を閉じた時に消える（残ったまま次に一覧を開くと、頼んでいない確かめが出る）。設定を開いた時も同じ
    func testConfirmHandOffIsClearedWhenTheListCloses() async throws {
        let (app, _, _, _) = try await twoPCs()
        app.choosePopupMachine(id: "b", needsConfirm: true)   // 一覧が開き、確かめを頼む
        XCTAssertEqual(app.ui.machineConfirmFor, "b")
        app.setMachineListShown(false)   // 一覧が、確かめを読まずに閉じた
        XCTAssertNil(app.ui.machineConfirmFor, "閉じたら消す")
        app.setMachineListShown(true)
        XCTAssertNil(app.takeMachineConfirm(), "次に開いた一覧へ持ち越さない")
    }

    // MARK: 「PC を追加」（一覧のシートの次の段）

    /// 開く入口は、ほかに出ている物を同じ更新で閉じ、一覧ごと閉じると印も消える
    func testAddMachineOpensInsideTheListAndClearsWithIt() async throws {
        let (app, _, _, _) = try await twoPCs()
        app.openSettings()
        app.openAddMachine()
        XCTAssertTrue(app.ui.showMachines && app.ui.addingMachine)
        XCTAssertFalse(app.ui.showSettings, "設定は閉じる（シートは1つ）")
        app.closeAddMachine()
        XCTAssertTrue(app.ui.showMachines, "戻ると、一覧は開いたまま")
        app.openAddMachine()
        app.setMachineListShown(false)
        XCTAssertFalse(app.ui.addingMachine, "一覧を閉じたら、次に開いた時へ持ち越さない")
        app.openAddMachine()
        app.openSettings()
        XCTAssertFalse(app.ui.showMachines || app.ui.addingMachine, "設定を開いたら、どちらも閉じる")
    }

    /// 「接続情報で追加」の段は、「PC を追加」の中だけにある。「PC を追加」が閉じる道のどれでも一緒に消え、次に開いた時へ持ち越さない
    func testManualPageLivesOnlyInsideAddMachine() async throws {
        let (app, _, _, _) = try await twoPCs()
        app.setManualAddShown(true)
        XCTAssertFalse(app.ui.addingManually, "「PC を追加」を出していない時は、出さない")
        let closes: [(String, () -> Void)] = [
            ("戻る", { app.closeAddMachine() }),
            ("一覧ごと閉じる", { app.setMachineListShown(false) }),
            ("設定を開く", { app.openSettings() }),
        ]
        for (label, close) in closes {
            app.openAddMachine()
            XCTAssertFalse(app.ui.addingManually, "\(label): 開いた時は1つ目の段")
            app.setManualAddShown(true)
            XCTAssertTrue(app.ui.addingManually, label)
            close()
            XCTAssertFalse(app.ui.addingManually, label)
        }
        app.openAddMachine()
        app.setManualAddShown(true)
        app.coordinator.sweep(.all)
        XCTAssertTrue(app.ui.addingManually, "裏へ回っても残す（接続情報を取りに、別のアプリへ行く）")
        app.setManualAddShown(false)
        XCTAssertTrue(app.ui.addingMachine, "1段だけ戻る")
    }

    /// 狭い幅の判断待ちのパネル（シート）を開いていても、「PC を追加」が前に出る（シートは1つだけ）
    func testAddMachineClosesTheNarrowPanel() async throws {
        let (app, _, _, _) = try await twoPCs()
        app.ui.compactWidth = true
        app.setDecisionsShown(true, byUser: true)
        app.openAddMachine()
        XCTAssertFalse(app.ui.showDecisions)
        XCTAssertTrue(app.ui.addingMachine)
        app.setMachineListShown(false)
        app.ui.compactWidth = false
        app.setDecisionsShown(true, byUser: true)
        app.openAddMachine()
        XCTAssertTrue(app.ui.showDecisions, "横に並ぶパネルは残す")
    }

    /// 裏へ回っても、「PC を追加」の間は残す（接続情報やカメラの許可を取りに、別のアプリへ行って戻る）。一覧だけの時は、今までどおり閉じる
    func testAddMachineSurvivesTheBackground() async throws {
        let (app, _, _, _) = try await twoPCs()
        app.openAddMachine()
        app.coordinator.sweep(.all)
        XCTAssertTrue(app.ui.showMachines && app.ui.addingMachine)
        app.closeAddMachine()
        app.coordinator.sweep(.all)
        XCTAssertFalse(app.ui.showMachines)
    }

    /// 登録の途中を、PC から届いたメニューで壊さない。一覧だけの時は、メニューが先
    func testShortSheetKeepsAddMachineInFrontOfTheMenu() {
        XCTAssertEqual(ShortSheet.resolve(native: true, longPress: false, paneText: false, machines: true, adding: true), .machines)
        XCTAssertEqual(ShortSheet.resolve(native: true, longPress: false, paneText: false, machines: true, adding: false), .native)
        XCTAssertEqual(ShortSheet.resolve(native: true, longPress: false, paneText: false, machines: false, adding: true), .native, "一覧が閉じていれば、印は効かない")
    }
}
