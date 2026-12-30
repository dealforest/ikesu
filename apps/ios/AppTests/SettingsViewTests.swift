#if IKESU_TEST_HOOKS && targetEnvironment(simulator)
import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuProtocol
import IkesuLink
import IkesuFeatures

@MainActor @Observable private final class SettingsShown { var value = true }

private struct RemovableSettings: View {
    let shown: SettingsShown
    let settings: SettingsModel
    var body: some View {
        if shown.value { SettingsView(settings: settings) }
    }
}

/// 接続情報の欄を窓に載せる形。欄の @FocusState は、ここが持つ（ManualAddView と同じ置き方）
private struct ManualLinkForm: View {
    let settings: SettingsModel
    let pairing: PairingModel
    @FocusState private var focused: Bool
    var body: some View { Form { ManualLinkView(settings: settings, pairing: pairing, focus: $focused) } }
}

/// 設定の画面（SettingsView）と、「PC を追加」「接続情報で追加」のページを窓に載せて見る試験。画面の文字は AppTests からは読めないので、
/// 目印（mark.settings.deviceLine）と、モデルが出す鍵の1行で見る。ボタンを押す試験は UI テストが受け持つ
@MainActor final class SettingsViewTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = try makeTempFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// 鍵の失敗を、試験の中で切り替えられる鍵（本物の鍵は HookOperateKey。失敗させるときだけ、publicSPKI が投げる）
    final class SwitchableKey: OperateKeyProviding {
        let inner: HookOperateKey
        var failing = false
        init(inner: HookOperateKey) { self.inner = inner }
        var exists: Bool { inner.exists }
        func publicSPKI() throws -> Data {
            if failing { throw OperateKeyFailure.failed }
            return try inner.publicSPKI()
        }
        func signer() -> any OperateSigning { inner.signer() }
        func reset() throws { try inner.reset() }
        func existingSPKI() -> Data? { inner.existingSPKI() }
    }

    /// 試験の中の画面の組み立て一式（アプリ・設定・PC の登録）。鍵は呼び出し側が選ぶ
    private func makeScreen(_ operateKey: any OperateKeyProviding, qr: (any QRScanning)? = nil) -> (AppModel, SettingsModel, PairingModel) {
        let cover = PrivacyCoverWindow()
        var deps = makeTestDependencies(cover: cover, secrets: MemorySecrets(),
                                        operateKey: operateKey,
                                        machinesFile: folder.appendingPathComponent("machines.json"),
                                        mediaRoot: folder)
        if let qr { deps.qr = qr }
        let app = AppModel(deps)
        app.openAddMachine()   // 「PC を追加」のページを載せる試験の用（設定だけを載せる試験には影響しない）
        return (app, SettingsModel(app: app), PairingModel(app: app))
    }

    /// 鍵を作り直す確認を出したまま設定が閉じたら、確認の印も消える（残ると、次に設定を開いた時に出る）
    func testClosingSettingsDropsTheRegenerateConfirmation() async throws {
        let (_, settings, pairing) = makeScreen(HookOperateKey(secrets: MemorySecrets(), directory: folder))
        let shown = SettingsShown()
        let window = try mountForTest(RemovableSettings(shown: shown, settings: settings))
        defer { window.isHidden = true }
        let mark = await testMarkAppears("mark.settings.fontValue", in: window)
        XCTAssertNotNil(mark)
        settings.askRegenerate()
        shown.value = false
        try await waitFor { !settings.confirmsRegenerate }
    }

    /// 鍵の1行が出ている画面は、目印が出る。その1行は、ikesu の鍵の形（v = 1・kind = ikesu-device）
    func testShowsDeviceLineWhenKeyIsAvailable() async throws {
        let key = HookOperateKey(secrets: MemorySecrets(), directory: folder)
        let (_, settings, pairing) = makeScreen(key)
        let window = try mountForTest(ManualAddPage(settings: settings, pairing: pairing))
        defer { window.isHidden = true }
        let mark = await testMarkAppears("mark.settings.deviceLine", in: window)
        XCTAssertNotNil(mark, "鍵の1行の目印が出る")
        guard case .line(let line) = settings.deviceKey else {
            return XCTFail("鍵が1行として取れている")
        }
        let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        XCTAssertEqual(object?["v"] as? Int, 1)
        XCTAssertEqual(object?["kind"] as? String, "ikesu-device")
    }

    /// 次の段の行は、どの文字の大きさでも縦に積まれ（起きる事は押す所の下）、窓の幅の中に収まる
    func testKeyGuideRowsStackAtLargestTextAndFitTheWindow() async throws {
        /// 行ごとの（押す所・起きる事）の位置。窓の座標
        func rowFrames(_ category: UIContentSizeCategory) async throws -> [(keys: CGRect, action: CGRect)] {
            let window = try mountForTest(NavigationStack { KeyGuideView() }, category: category)
            defer { window.isHidden = true }
            var rows: [(keys: CGRect, action: CGRect)] = []
            for index in KeyGuide.rows.indices {
                let row = await scrollToMark("mark.settings.keyGuide.\(index)", in: window)   // List は見える所の行しか作らない
                XCTAssertNotNil(row, "\(index) 行目が出ている（\(category.rawValue)）")
                let keys = findMarks("mark.settings.keyGuide.\(index).keys", in: window).first
                let action = findMarks("mark.settings.keyGuide.\(index).action", in: window).first
                guard let keys, let action else { XCTFail("\(index) 行目の押す所・起きる事が出ている（\(category.rawValue)）"); continue }
                let k = keys.convert(keys.bounds, to: window)
                let a = action.convert(action.bounds, to: window)
                rows.append((k, a))
                XCTAssertGreaterThanOrEqual(min(k.minX, a.minX), 0, "\(index) 行目は窓の左の中（\(category.rawValue)）")
                XCTAssertLessThanOrEqual(max(k.maxX, a.maxX), window.bounds.maxX, "\(index) 行目は窓の右の中（\(category.rawValue)）")
            }
            return rows
        }
        let standard = try await rowFrames(.large)
        let largest = try await rowFrames(.accessibilityExtraExtraExtraLarge)
        XCTAssertEqual(standard.count, KeyGuide.rows.count)
        XCTAssertEqual(largest.count, KeyGuide.rows.count)
        for (index, row) in largest.enumerated() {
            XCTAssertGreaterThanOrEqual(row.action.minY, row.keys.maxY - 1, "\(index) 行目は最大の文字で、起きる事が押す所の下に積まれる")
        }
        for (index, row) in standard.enumerated() {
            XCTAssertGreaterThanOrEqual(row.action.minY, row.keys.maxY - 1, "\(index) 行目は標準でも、起きる事が押す所の下にそろう")
        }
    }

    /// 文字の大きさの行: 「−」で1つ小さく、「標準に戻す」で13 pt に戻る（読み上げと同じ道で押す）。見本も同じ大きさ
    /// 「確かめてから送る」は、既定で切。スイッチを入れると、設定の保存に入る（次の録音から効く）。切れば 0 に戻る
    func testVoiceConfirmSwitchSavesItsValue() async throws {
        let key = HookOperateKey(secrets: MemorySecrets(), directory: folder)
        let (app, settings, pairing) = makeScreen(key)
        let window = try mountForTest(SettingsView(settings: settings))
        defer { window.isHidden = true }
        _ = await scrollToMark("mark.settings.voiceConfirm", in: window)
        XCTAssertFalse(settings.voiceConfirmFirst, "前提: 既定は切")
        let found = await testMarkAppears("mark.settings.voiceConfirm", in: window)
        let mark = try XCTUnwrap(found, "前提: 「確かめてから送る」の目印が木にある")
        guard let sw = switchNear(mark) else { return XCTFail("目印の行に「確かめてから送る」のスイッチが無い") }
        XCTAssertFalse(sw.isOn)
        sw.setOn(true, animated: false)
        sw.sendActions(for: .valueChanged)
        let on = await settle { settings.voiceConfirmFirst }
        XCTAssertTrue(on, "入れると、設定の値が入る")
        XCTAssertEqual(app.deps.preferences.double(SettingsModel.voiceConfirmFirstKey), 1, "入れた値は保存される")
        sw.setOn(false, animated: false)
        sw.sendActions(for: .valueChanged)
        let off = await settle { !settings.voiceConfirmFirst }
        XCTAssertTrue(off, "切れば、設定の値も切")
        XCTAssertEqual(app.deps.preferences.double(SettingsModel.voiceConfirmFirstKey), 0, "切った値も保存される")
    }

    func testFontRowStepsAndResets() async throws {
        let key = HookOperateKey(secrets: MemorySecrets(), directory: folder)
        let (_, settings, pairing) = makeScreen(key)
        let window = try mountForTest(SettingsView(settings: settings))
        defer { window.isHidden = true }
        let shown = await scrollToMark("mark.settings.fontValue", in: window)
        XCTAssertEqual(shown?.accessibilityLabel, "13 pt", "前提: 保存が無ければ 13 pt")
        let smaller = await testPress("settings.fontSmaller", in: window)
        XCTAssertTrue(smaller, "「−」を押せる")
        let after = await settle { settings.terminalFontSize == 12 }
        XCTAssertTrue(after, "「−」で 12 pt")
        let shownSmall = await testTextAppears("mark.settings.fontValue", equal: "12 pt", in: window)
        XCTAssertTrue(shownSmall, "行の見えている値も 12 pt")
        // 「＋」を実際に押す: 見本の枠が高くなる。3つのボタンの当たりは 44 以上
        _ = await testTextAppears("mark.settings.fontSample", equal: "12", in: window)
        let smallFound = await scrollToMark("mark.settings.fontSample", in: window)
        let smallHeight = try XCTUnwrap(smallFound, "12 pt の見本が出ている").bounds.height
        XCTAssertGreaterThan(smallHeight, 0, "12 pt の見本に高さがある")
        _ = await scrollToMark("mark.settings.fontValue", in: window)
        let larger = await testPress("settings.fontLarger", in: window)
        XCTAssertTrue(larger, "「＋」を押せる")
        let up = await settle { settings.terminalFontSize == 13 }
        XCTAssertTrue(up, "「＋」で 13 pt")
        let grownSample = await testTextAppears("mark.settings.fontSample", equal: "13", in: window)
        XCTAssertTrue(grownSample, "見本の表す大きさも 13 に替わる")
        let biggerFound = await scrollToMark("mark.settings.fontSample", in: window)
        let biggerHeight = try XCTUnwrap(biggerFound, "13 pt の見本が出ている").bounds.height
        XCTAssertGreaterThan(biggerHeight, 0, "13 pt の見本に高さがある")
        XCTAssertGreaterThan(biggerHeight, smallHeight, "大きくすると、見本の枠も高くなる")
        _ = await scrollToMark("mark.settings.fontValue", in: window)
        for id in ["settings.fontSmaller", "settings.fontLarger"] {
            let element = await testElementAppears(id, in: window)
            let frame = element?.accessibilityFrame ?? .zero
            XCTAssertGreaterThanOrEqual(frame.height, 44, "\(id) の当たりの高さは 44 以上")
            XCTAssertGreaterThanOrEqual(frame.width, 44, "\(id) の当たりの幅は 44 以上")
        }
        // 13 pt のときの「標準に戻す」は押せない。大きくして 14 にしてから、標準に戻す
        _ = await scrollToMark("mark.settings.fontSample", in: window)   // 「標準に戻す」は見本の上。見本まで動かして、出す
        let resetDisabledAtDefault = await settlesDisabled("settings.fontReset", true, in: window)
        XCTAssertTrue(resetDisabledAtDefault, "13 pt のときは「標準に戻す」は押せない")
        let resetFrame = await testElementAppears("settings.fontReset", in: window)?.accessibilityFrame ?? .zero
        XCTAssertGreaterThanOrEqual(resetFrame.height, 44, "「標準に戻す」の当たりの高さは 44 以上")
        XCTAssertGreaterThanOrEqual(resetFrame.width, 44, "「標準に戻す」の当たりの幅は 44 以上")
        _ = await scrollToMark("mark.settings.fontValue", in: window)
        let larger2 = await testPress("settings.fontLarger", in: window)
        XCTAssertTrue(larger2, "もう一度「＋」を押せる")
        let up2 = await settle { settings.terminalFontSize == 14 }
        XCTAssertTrue(up2, "「＋」で 14 pt")
        _ = await scrollToMark("mark.settings.fontSample", in: window)   // 「標準に戻す」は見本の上。見本まで動かして、押せる位置に出す
        let resetEnabled = await settlesDisabled("settings.fontReset", false, in: window)
        XCTAssertTrue(resetEnabled, "14 pt のときは「標準に戻す」を押せる")
        let reset = await testPress("settings.fontReset", in: window)
        XCTAssertTrue(reset, "「標準に戻す」を押せる")
        let back = await settle { settings.terminalFontSize == 13 }
        XCTAssertTrue(back, "「標準に戻す」で 13 pt")
    }

    /// 「キーの使い方」は、一覧の行（settings.keyGuideLink）から次の段へ進み、表と同じ文・同じ順の行が出る。表より多い行は出ない
    func testShowsKeyGuideRowsFromTheTable() async throws {
        let key = HookOperateKey(secrets: MemorySecrets(), directory: folder)
        let (_, settings, pairing) = makeScreen(key)
        let window = try mountForTest(SettingsView(settings: settings))
        defer { window.isHidden = true }
        _ = await scrollToMark("mark.settings.keyGuideLink", in: window)
        let pressed = await testPress("settings.keyGuideLink", in: window)
        XCTAssertTrue(pressed, "「キーの使い方」の行を押して、次の段へ進める")
        for (index, row) in KeyGuide.rows.enumerated() {
            // 読み上げの要素（1行＝1つの要素）のラベルが、表の押す所と起きる事を、この順に含む（その行まで動かしてから見る）
            let mark = await scrollToMark("mark.settings.keyGuide.\(index)", in: window)
            XCTAssertNotNil(mark, "\(index) 行目が出ている")
            let element = await testElementAppears("settings.keyGuide.\(index)", in: window)
            let label = element?.accessibilityLabel ?? ""
            let keys = label.range(of: row.keys)
            let action = label.range(of: row.action)
            XCTAssertNotNil(keys, "\(index) 行目の読み上げに、押す所（\(row.keys)）が入る")
            XCTAssertNotNil(action, "\(index) 行目の読み上げに、起きる事（\(row.action)）が入る")
            if let keys, let action { XCTAssertLessThan(keys.lowerBound, action.lowerBound, "\(index) 行目は、押す所の後に起きる事") }
        }
        _ = await scrollToMark("mark.settings.keyGuide.\(KeyGuide.rows.count - 1)", in: window)
        let extra = await testMarkStaysAbsent("mark.settings.keyGuide.\(KeyGuide.rows.count)", for: .milliseconds(300), in: window)
        XCTAssertTrue(extra, "表より多い行は出ない（最後の行まで動かしても、その先の行は出ない）")
    }

    /// 鍵が作れないときは、1行の目印は出ない（文と「もう一度」を出す。画面は鍵の1行を出さない）
    func testHidesDeviceLineWhenKeyFails() async throws {
        let key = SwitchableKey(inner: HookOperateKey(secrets: MemorySecrets(), directory: folder))
        key.failing = true
        let (_, settings, pairing) = makeScreen(key)
        let window = try mountForTest(ManualAddPage(settings: settings, pairing: pairing))
        defer { window.isHidden = true }
        let hidden = await testMarkStaysAbsent("mark.settings.deviceLine", in: window)
        XCTAssertTrue(hidden, "鍵が作れないときは1行を出さない")
        guard case .failed(let text) = settings.deviceKey else {
            return XCTFail("鍵の所は失敗の文になる")
        }
        XCTAssertEqual(text, "鍵を作れませんでした。もう一度")
    }

    /// 「もう一度」で、画面が鍵の1行を読み直す（鍵が作れるようになったら、1行の目印が出る）
    func testRetryRedrawsTheScreenWithTheLine() async throws {
        let key = SwitchableKey(inner: HookOperateKey(secrets: MemorySecrets(), directory: folder))
        key.failing = true
        let (_, settings, pairing) = makeScreen(key)
        let window = try mountForTest(ManualAddPage(settings: settings, pairing: pairing))
        defer { window.isHidden = true }
        let before = await testMarkStaysAbsent("mark.settings.deviceLine", in: window)
        XCTAssertTrue(before)
        key.failing = false
        settings.retryKey()
        let after = await testMarkAppears("mark.settings.deviceLine", in: window)
        XCTAssertNotNil(after, "もう一度で、画面が鍵の1行を出す")
    }

    /// 鍵の作れなかった理由（ui.keyError）が入っている間は、取りに行かず、その文を失敗として出す（1行は出ない）
    func testUIKeyErrorShowsFailureWithoutLine() async throws {
        let key = HookOperateKey(secrets: MemorySecrets(), directory: folder)
        let (app, settings, pairing) = makeScreen(key)
        app.ui.keyError = "鍵を作り直せませんでした"
        let window = try mountForTest(ManualAddPage(settings: settings, pairing: pairing))
        defer { window.isHidden = true }
        let hidden = await testMarkStaysAbsent("mark.settings.deviceLine", in: window)
        XCTAssertTrue(hidden)
        guard case .failed(let text) = settings.deviceKey else {
            return XCTFail("鍵の所は失敗の文になる")
        }
        XCTAssertEqual(text, "鍵を作り直せませんでした")
    }

    /// 鍵を作り直すと、画面は新しい鍵の1行を出す（目印は出たまま）
    func testRegenerateKeepsTheLineOnScreen() async throws {
        let key = HookOperateKey(secrets: MemorySecrets(), directory: folder)
        let (_, settings, pairing) = makeScreen(key)
        let window = try mountForTest(ManualAddPage(settings: settings, pairing: pairing))
        defer { window.isHidden = true }
        let first = await testMarkAppears("mark.settings.deviceLine", in: window)
        XCTAssertNotNil(first)
        guard case .line(let before) = settings.deviceKey else { return XCTFail("作り直す前は1行") }
        settings.regenerateKey()
        let second = await testMarkAppears("mark.settings.deviceLine", in: window)
        XCTAssertNotNil(second, "作り直しの後も、1行が出る")
        guard case .line(let after) = settings.deviceKey else { return XCTFail("作り直した後も1行") }
        XCTAssertNotEqual(before, after, "作り直すと、操作用の公開鍵が変わる")
    }

    /// 「登録した PC の指紋」の行を押すと、次の段に、PC の名前と鍵の指紋が並ぶ。0台では1行だけ
    func testFingerprintsPageListsEveryMachine() async throws {
        let (app, settings, _) = makeScreen(HookOperateKey(secrets: MemorySecrets(), directory: folder))
        let window = try mountForTest(SettingsView(settings: settings))
        defer { window.isHidden = true }
        _ = await scrollToMark("mark.settings.fingerprintsLink", in: window)
        let pressed = await testPress("settings.fingerprintsLink", in: window)
        XCTAssertTrue(pressed, "「登録した PC の指紋」を押せる")
        let empty = await testMarkAppears("mark.settings.machines.empty", in: window)
        XCTAssertNotNil(empty, "0台の時は、登録した PC はありませんの1行")
        for index in 1...2 { try app.addMachine(testMachine(index)) }
        let listed = await settle { findMarks("mark.settings.machine.fingerprint", in: window).count == 2 }
        XCTAssertTrue(listed, "2台の指紋が並ぶ")
        XCTAssertEqual(Set(findMarks("mark.settings.machine.fingerprint", in: window).map(\.accessibilityLabel)), Set(settings.rows.map(\.fingerprint)))
        let gone = await settle { !shownMark("mark.settings.machines.empty", in: window) }
        XCTAssertTrue(gone, "PC があれば、無い時の1行は出ない")
    }

    /// 鍵の作り直しに失敗したままの時は、設定の「鍵の管理」に理由が出る（PC の画面の文が、ここへ案内する）。ふだんは出ない
    func testKeyErrorIsShownInTheKeySection() async throws {
        let (app, settings, _) = makeScreen(HookOperateKey(secrets: MemorySecrets(), directory: folder))
        let window = try mountForTest(SettingsView(settings: settings))
        defer { window.isHidden = true }
        let link = await scrollToMark("mark.settings.fingerprintsLink", in: window)
        XCTAssertNotNil(link, "前提: 「鍵の管理」が出ている")
        let none = await testMarkStaysAbsent("mark.settings.keyError", for: .milliseconds(200), in: window)
        XCTAssertTrue(none, "ふだんは理由を出さない")
        app.ui.keyError = "鍵を作り直せませんでした"
        let shown = await scrollToMark("mark.settings.keyError", in: window)
        XCTAssertEqual(shown?.accessibilityLabel, "鍵を作り直せませんでした")
    }

    /// PC の一覧の下の説明: 外せる PC が無い時は出さず、並べ替えは2台以上の時だけ言う
    func testMachineListHintFollowsTheNumberOfMachines() async throws {
        XCTAssertNil(MachineListSheet.hint(machines: 0))
        XCTAssertEqual(MachineListSheet.hint(machines: 1), "行を左へはじくと外せます。")
        XCTAssertEqual(MachineListSheet.hint(machines: 2), "行を左へはじくと外せます。長押しで並べ替えます。")
        let (app, settings, _) = makeScreen(HookOperateKey(secrets: MemorySecrets(), directory: folder))
        app.closeAddMachine()   // makeScreen は「PC を追加」を開いて始める。ここで見るのは、手前の一覧
        let keys = ExtraKeysModel(app: app)
        let window = try mountForTest(MachineListSheet(app: app, screen: ScreenModel(app: app), settings: settings,
                                                       input: InputLineModel(app: app, keys: keys), voice: VoiceModel(app: app)))
        defer { window.isHidden = true }
        let add = await testMarkAppears("mark.screen.machines.add", in: window)
        XCTAssertNotNil(add, "0台でも、「PC を追加」の行はある")
        let none = await testMarkStaysAbsent("mark.screen.machines.hint", for: .milliseconds(200), in: window)
        XCTAssertTrue(none, "PC が0台の時は、はじいて外せる説明を出さない")
        try app.addMachine(testMachine(1))
        let shown = await testMarkAppears("mark.screen.machines.hint", in: window)
        XCTAssertEqual(shown?.accessibilityLabel, "行を左へはじくと外せます。", "PC が1台あると、はじいて外せる説明が出る")
    }

    /// 案内の文は、PC のターミナルで打つ本物のコマンドを示す（「Android pairing QR」のメニューは、標準メニューの設定では出ないので書かない）
    func testPairingGuideNamesTheRealCommand() async throws {
        let key = HookOperateKey(secrets: MemorySecrets(), directory: folder)
        let (app, settings, pairing) = makeScreen(key)
        let window = try mountForTest(AddMachinePage(app: app, settings: settings, pairing: pairing))
        defer { window.isHidden = true }
        let found = await testMarkAppears("mark.settings.pairCommand", in: window)
        let mark = try XCTUnwrap(found, "前提: 案内のコマンドが出ている")
        XCTAssertEqual(mark.accessibilityLabel, "ikesu bridge android pair --name 自宅Mac", "案内のコマンドが、本物のコマンドと違う")
    }

    /// 差し込み口の画面（カメラの画面を持つ読み取り）を渡しても、載る。画面の無い時は nil を渡す
    func testMountsWithQRPreviewProvider() async throws {
        let key = HookOperateKey(secrets: MemorySecrets(), directory: folder)
        let (app, settings, pairing) = makeScreen(key)
        let adapter = DataScannerAdapter(scan: { _ in })
        let window = try mountForTest(AddMachinePage(app: app, settings: settings, pairing: pairing, qrPreview: adapter))
        defer { window.isHidden = true }
        let mark = await testMarkAppears("mark.settings.scanQR", in: window)
        XCTAssertNotNil(mark)
        XCTAssertNil(adapter.previewController, "読み取りを始めていないので、画面は無い")
    }

    /// 登録の途中の部品（読み取りの待ち・6桁の画面）は、モデルの状態で載る。待ちの印は出し、ボタンの動きは UI テストが見る
    func testPairingViewMounts() throws {
        let key = HookOperateKey(secrets: MemorySecrets(), directory: folder)
        let (_, _, pairing) = makeScreen(key)
        let window = try mountForTest(PairingView(pairing: pairing))
        defer { window.isHidden = true }
        XCTAssertNotNil(window.rootViewController, "6桁の部品が載る")
    }

    /// 指紋の一覧と、貼り付けの欄は、空の状態でも、断られた後でも載る
    func testMachineAndManualViewsMount() throws {
        let key = HookOperateKey(secrets: MemorySecrets(), directory: folder)
        let (_, settings, pairing) = makeScreen(key)
        settings.pasted("断られる文字")
        let list = try mountForTest(MachineFingerprintsView(settings: settings))
        defer { list.isHidden = true }
        let manual = try mountForTest(ManualLinkForm(settings: settings, pairing: pairing))
        defer { manual.isHidden = true }
        XCTAssertNotNil(list.rootViewController)
        XCTAssertNotNil(manual.rootViewController)
        guard case .invalid = settings.paste else { return XCTFail("断られた状態") }
    }

    /// 貼り付けの照合の面で、肯定のボタンは、一番下まで送れば窓の中に入り、高さ・幅とも 44 以上（横向き・iPad・最大の文字でも）
    func testPasteConfirmButtonIsReachableAtEverySize() async throws {
        let key = HookOperateKey(secrets: MemorySecrets(), directory: folder)
        let (_, settings, pairing) = makeScreen(key)
        // 正しい接続情報（作り物。鍵は 0x01・0x02・0x03 のバイトを base64url にした値）
        settings.pasted("{\"v\":1,\"kind\":\"ikesu-link\",\"relay\":\"wss://relay.example\",\"room\":\"AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE\",\"bridge\":\"AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI\",\"device\":\"AwMDAwMDAwMDAwMDAwMDAw\",\"tag\":\"\(String(repeating: "a", count: 64))\",\"name\":\"PC A\"}")
        guard case .confirm = settings.paste else { return XCTFail("前提: 貼り付けの照合の面が出ている") }
        let sizes: [(String, CGSize, UIContentSizeCategory, Bool)] = [
            ("iPhone 縦・既定", CGSize(width: 390, height: 800), .large, false),
            ("iPhone 横・既定", CGSize(width: 667, height: 375), .large, true),
            ("iPad・既定", CGSize(width: 768, height: 1024), .large, false),
            ("iPhone 縦・最大", CGSize(width: 390, height: 800), .accessibilityExtraExtraExtraLarge, false),
        ]
        for (label, size, category, landscape) in sizes {
            let view = ManualAddPage(settings: settings, pairing: pairing)
            let window = try mountForTest(landscape ? AnyView(view.environment(\.verticalSizeClass, .compact)) : AnyView(view), category: category)
            defer { window.isHidden = true }
            window.frame = CGRect(origin: .zero, size: size)
            window.layoutIfNeeded()
            let found = await testMarkAppears("mark.pairing.check.confirm", in: window)
            let button = try XCTUnwrap(found, "\(label): 肯定が出ている")
            // 一番下まで送る（照合の面の中の ScrollView）
            if let scroll = findScrollView(window) {
                scroll.setContentOffset(CGPoint(x: 0, y: max(0, scroll.contentSize.height - scroll.bounds.height)), animated: false)
            }
            window.layoutIfNeeded()
            let frame = button.convert(button.bounds, to: window)
            XCTAssertGreaterThanOrEqual(frame.height, 44, "\(label): 肯定の高さが 44 より低い（\(Int(frame.height))）")
            XCTAssertGreaterThanOrEqual(frame.width, 44, "\(label): 肯定の幅が 44 より狭い")
            XCTAssertTrue(window.bounds.contains(frame), "\(label): 一番下まで送っても、肯定が窓の外（\(frame)）")
            // 取り消し（帯の左）も、枠の高さ・幅が 44 以上で、窓の中にある
            let cancelFound = await testMarkAppears("mark.pairing.pasteCancel", in: window)
            let cancelMark = try XCTUnwrap(cancelFound, "\(label): 取り消しが出ている")
            let cancel = cancelMark.convert(cancelMark.bounds, to: window)
            XCTAssertGreaterThanOrEqual(cancel.height, 44, "\(label): 取り消しの高さが 44 より低い（\(Int(cancel.height))）")
            XCTAssertGreaterThanOrEqual(cancel.width, 44, "\(label): 取り消しの幅が 44 より狭い")
            XCTAssertTrue(window.bounds.contains(cancel), "\(label): 取り消しが窓の外（\(cancel)）")
        }
    }

    /// 「−」は 7、「＋」は 28 で押せなくなり（読み上げでも無効と分かる）、「標準に戻す」は 13 のときは押せない
    func testFontButtonsAreDisabledAtLimitsAndAtTheDefault() async throws {
        let (_, settings, pairing) = makeScreen(HookOperateKey(secrets: MemorySecrets(), directory: folder))
        let window = try mountForTest(SettingsView(settings: settings))
        defer { window.isHidden = true }
        _ = await scrollToMark("mark.settings.fontSample", in: window)
        let atDefault = await settlesDisabled("settings.fontReset", true, in: window)
        XCTAssertTrue(atDefault, "13 pt のとき「標準に戻す」は押せない")
        _ = await scrollToMark("mark.settings.fontValue", in: window)
        let smallerAtDefault = await settlesDisabled("settings.fontSmaller", false, in: window)
        XCTAssertTrue(smallerAtDefault, "13 pt のとき「−」は押せる")
        settings.stepFont(by: 100)   // 28
        let largerAtTop = await settlesDisabled("settings.fontLarger", true, in: window)
        XCTAssertTrue(largerAtTop, "28 pt のとき「＋」は押せない")
        let smallerAtTop = await settlesDisabled("settings.fontSmaller", false, in: window)
        XCTAssertTrue(smallerAtTop, "28 pt のとき「−」は押せる")
        settings.stepFont(by: -100)  // 7
        let smallerAtBottom = await settlesDisabled("settings.fontSmaller", true, in: window)
        XCTAssertTrue(smallerAtBottom, "7 pt のとき「−」は押せない")
        let largerAtBottom = await settlesDisabled("settings.fontLarger", false, in: window)
        XCTAssertTrue(largerAtBottom, "7 pt のとき「＋」は押せる")
        settings.resetFont()         // 13
        _ = await scrollToMark("mark.settings.fontSample", in: window)
        let resetBack = await settlesDisabled("settings.fontReset", true, in: window)
        XCTAssertTrue(resetBack, "標準に戻したら、「標準に戻す」は押せない")
    }

    /// 登録の準備中（カメラの準備を待っている間）は、「接続情報を貼って追加」を押せない。次の段は出ない。準備が済むと、登録の画面が出る
    func testManualRowIsDisabledWhileRegistrationPreparing() async throws {
        let qr = HeldQR()
        let (app, settings, pairing) = makeScreen(HookOperateKey(secrets: MemorySecrets(), directory: folder), qr: qr)
        let window = try mountForTest(AddMachinePage(app: app, settings: settings, pairing: pairing))
        defer { window.isHidden = true }
        let root = await testMarkAppears("mark.settings.scanQR", in: window)
        XCTAssertNotNil(root, "「PC を追加」が出ている")
        pairing.begin()
        try await waitFor { pairing.inProgress }
        _ = await scrollToMark("mark.settings.manualLink", in: window)
        let disabled = await settlesDisabled("settings.manualLink", true, in: window)
        XCTAssertTrue(disabled, "準備中は「接続情報を貼って追加」の行が押せない印になる")
        let pressed = await testPress("settings.manualLink", in: window)
        XCTAssertFalse(pressed, "準備中は「接続情報を貼って追加」を押せない")
        let page = await testMarkStaysAbsent("mark.settings.deviceLine", for: .milliseconds(300), in: window)
        XCTAssertTrue(page, "押せないので、次の段は出ない")
        qr.release()
        let cancel = await testElementAppears("pairing.cancel", in: window)
        XCTAssertNotNil(cancel, "準備が済んだら、登録の画面（やめる）が出る")
        pairing.cancel()
    }

    /// 失敗の理由は、出た時に窓の中へ送られる。その後、下の「接続情報を貼って追加」へ進んで戻っても、送った位置は動かない（理由へ送り直さない）
    func testReturningFromTheManualPageKeepsTheScrollPosition() async throws {
        let qr = HeldQR()
        let (app, settings, pairing) = makeScreen(HookOperateKey(secrets: MemorySecrets(), directory: folder), qr: qr)
        let window = try mountLongList(app, settings, pairing)
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.settings.addMachine", in: window)
        pairing.begin()
        qr.release()
        try await waitFor { pairing.step == .scanning }
        pairing.scanned("これは QR ではありません")
        let reason = await testMarkAppears("mark.pairing.error", in: window)
        XCTAssertNotNil(reason, "前提: 失敗の理由が出ていて、見える所へ送られている")
        _ = await scrollToMark("mark.settings.manualLink", in: window)
        guard let form = formScrollView(window) else { return XCTFail("一覧の箱が見つからない") }
        let pressed = await testPress("settings.manualLink", in: window)
        XCTAssertTrue(pressed, "「接続情報を貼って追加」を押せる")
        let page = await testMarkAppears("mark.settings.deviceLine", in: window)
        XCTAssertNotNil(page, "次の段が出ている")
        let before = form.contentOffset.y
        guard let nav = navigationController(in: window.rootViewController) else { return XCTFail("ナビゲーションが見つからない") }
        XCTAssertNotNil(nav.popViewController(animated: false), "次の段から戻せる")
        let gone = await testMarkDisappears("mark.settings.deviceLine", in: window)
        XCTAssertTrue(gone, "次の段が消えた（戻れた）")
        let link = await testMarkAppears("mark.settings.manualLink", in: window)
        XCTAssertNotNil(link, "「PC を追加」へ戻った")
        XCTAssertEqual(form.contentOffset.y, before, accuracy: 1, "次の段から戻っても、位置は動かない")
    }

    /// 試験の PC（部屋と橋を1台ごとに変える。同じ部屋の PC は、登録のたびに1台へ置き換わる）
    private func testMachine(_ index: Int) -> Machine {
        Machine(id: "machine-\(index)", name: "試験の PC \(index)", relay: "https://relay.example",
                room: "room-\(index)", bridge: "bridge-\(index)", device: "dev-\(index)", tag: "tag", permissions: [])
    }

    /// 理由の目印が、窓の中（上下の内）に出るまで待つ。出れば true。送られない・出ない時は、短い上限の後に false
    private func reasonVisible(_ window: UIWindow) async -> Bool {
        for _ in 0..<25 {
            window.layoutIfNeeded()
            if let mark = findMarks("mark.pairing.error", in: window).first {
                let frame = mark.convert(mark.bounds, to: window)
                if frame.midY > 0 && frame.midY < window.bounds.maxY { return true }
            }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return false
    }

    /// 目印の無い部品（QR のボタン）が窓の中に出るまで、一覧を半画面ずつ下へ動かす。出れば、その部品を返す
    private func scrollToElement(_ id: String, in window: UIWindow) async -> NSObject? {
        for _ in 0..<20 {
            if let element = await testElementAppears(id, in: window, seconds: 0.3) { return element }
            guard let form = formScrollView(window) else { return nil }
            let maxY = form.contentSize.height - form.bounds.height + form.adjustedContentInset.bottom
            if form.contentOffset.y >= maxY - 0.5 { return nil }
            form.setContentOffset(CGPoint(x: 0, y: min(maxY, form.contentOffset.y + form.bounds.height * 0.5)), animated: false)
            window.layoutIfNeeded()
        }
        return nil
    }

    /// 最大の文字の「PC を追加」（窓の大きさは決めてある）
    private func mountLongList(_ app: AppModel, _ settings: SettingsModel, _ pairing: PairingModel) throws -> UIWindow {
        let window = try mountForTest(AddMachinePage(app: app, settings: settings, pairing: pairing), category: .accessibilityExtraExtraExtraLarge)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        window.layoutIfNeeded()
        return window
    }

    /// 一覧のまま QR を押して、カメラが許されない → 理由の行が窓の中へ送られる（理由は、最初は窓の外）
    func testCameraDeniedFromListRevealsReasonInView() async throws {
        let (app, settings, pairing) = makeScreen(HookOperateKey(secrets: MemorySecrets(), directory: folder), qr: DeniedQR())
        for index in 1...6 { try app.addMachine(testMachine(index)) }
        let window = try mountLongList(app, settings, pairing)
        defer { window.isHidden = true }
        XCTAssertEqual(settings.rows.count, 6, "前提: PC は6台")
        _ = await scrollToElement("settings.scanQR", in: window)   // QR のボタンは PC の一覧の下。窓に出るまで動かす
        let pressed = await testPress("settings.scanQR", in: window)
        XCTAssertTrue(pressed, "「QR で PC を追加」を押せる")
        let denied = await settle { pairing.step == .cameraDenied }
        XCTAssertTrue(denied, "前提: カメラが許されず、理由が出ている")
        let visible = await reasonVisible(window)
        XCTAssertTrue(visible, "理由の行が、窓の中へ送られた")
    }

    /// U5: 0台の面の「QR を読み取る」→ カメラが許されない → 本当に開いた「PC を追加」（同じ窓のシート）の中で理由の行が見える。
    /// 同じ窓で、「QR で PC を追加」をもう一度押し、「やめる」で戻り、もう一度読み取れる（読み取りの画面が出る）
    func testFirstScreenQRWithDeniedCameraRevealsReasonInTheOpenedSheet() async throws {
        let (app, _, _) = makeScreen(HookOperateKey(secrets: MemorySecrets(), directory: folder), qr: DeniedThenReadyQR())
        let models = ScreenModels(app: app)
        let m = models
        let view = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                              files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                              touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        let window = UIWindow(windowScene: try testWindowScene())
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(rootView: view.environment(\.scenePhase, .active)
                                                                    .environment(\.dynamicTypeSize, .accessibility5))
        window.isHidden = false
        window.layoutIfNeeded()
        defer { window.isHidden = true }
        let pressed = await testPress("screen.scanQR", in: window)
        XCTAssertTrue(pressed, "0台の面の「QR を読み取る」を押せる")
        let denied = await settle { models.pairing.step == .cameraDenied }
        XCTAssertTrue(denied, "前提: カメラが許されず、理由が出ている")
        let sheetOpen = await settle { app.ui.showMachines && app.ui.addingMachine }
        XCTAssertTrue(sheetOpen, "前提: PC の一覧のシートで「PC を追加」が開いている")
        let visible = await reasonVisible(window)
        XCTAssertTrue(visible, "開いたシートの中で、拒否の理由の行が見える")
        // 同じ窓で、もう一度読み取る → やめる → もう一度読み取る（今度は読み取りの画面が出る）
        let again = await testPress("settings.scanQR", in: window)
        XCTAssertTrue(again, "同じ窓で、「QR で PC を追加」を押せる")
        let scanning = await testElementAppears("pairing.cancel", in: window)
        XCTAssertNotNil(scanning, "もう一度の読み取りで、読み取りの画面（やめる）が出る")
        let cancelled = await testPress("pairing.cancel", in: window)
        XCTAssertTrue(cancelled, "「やめる」を押せる")
        let back = await testElementAppears("settings.scanQR", in: window)
        XCTAssertNotNil(back, "やめた後、「PC を追加」に戻る")
        let third = await testPress("settings.scanQR", in: window)
        XCTAssertTrue(third, "やめた後、もう一度読み取れる")
        let scanningAgain = await testElementAppears("pairing.cancel", in: window)
        XCTAssertNotNil(scanningAgain, "やめた後の読み取りでも、読み取りの画面が出る")
    }

    /// 同じ理由で、もう1回失敗したら、また理由へ送る（1回目の後に一覧を先頭へ戻しておく）
    func testRepeatedCameraDenialRevealsReasonAgain() async throws {
        let (app, settings, pairing) = makeScreen(HookOperateKey(secrets: MemorySecrets(), directory: folder), qr: DeniedQR())
        for index in 1...6 { try app.addMachine(testMachine(index)) }
        let window = try mountLongList(app, settings, pairing)
        defer { window.isHidden = true }
        _ = await scrollToElement("settings.scanQR", in: window)
        _ = await testPress("settings.scanQR", in: window)
        let first = await reasonVisible(window)
        XCTAssertTrue(first, "前提: 1回目の理由へ送られた")
        let form = try XCTUnwrap(formScrollView(window), "一覧の箱が見つからない")
        form.setContentOffset(CGPoint(x: 0, y: -form.adjustedContentInset.top), animated: false)
        window.layoutIfNeeded()
        let away = await reasonVisible(window)
        XCTAssertFalse(away, "前提: 先頭へ戻すと、理由は窓の外")
        _ = await scrollToElement("settings.scanQR", in: window)
        let again = await testPress("settings.scanQR", in: window)
        XCTAssertTrue(again, "もう一度「QR で PC を追加」を押せる")
        let second = await reasonVisible(window)
        XCTAssertTrue(second, "もう1回失敗したら、理由へ送られた")
    }

    /// シートを閉じて開き直す（新しいページ）: モデルに残っている理由へ送る
    func testReopenedPageRevealsTheKeptReason() async throws {
        let (app, settings, pairing) = makeScreen(HookOperateKey(secrets: MemorySecrets(), directory: folder), qr: DeniedQR())
        for index in 1...6 { try app.addMachine(testMachine(index)) }
        pairing.begin()
        let denied = await settle { pairing.step == .cameraDenied }
        XCTAssertTrue(denied, "前提: 理由がモデルに残っている")
        let first = try mountLongList(app, settings, pairing)
        first.isHidden = true
        let window = try mountLongList(app, settings, pairing)
        defer { window.isHidden = true }
        let visible = await reasonVisible(window)
        XCTAssertTrue(visible, "開き直した一覧は、残っている理由へ送る")
    }

    /// 一番奥に出ている画面の中で、一番内容の高い UIScrollView（設定の一覧）
    private func formScrollView(_ window: UIWindow) -> UIScrollView? {
        var top: UIViewController? = window.rootViewController
        while let next = top?.presentedViewController { top = next }
        var found: [UIScrollView] = []
        var stack: [UIView] = [top?.view ?? window]
        while let view = stack.popLast() {
            if let scroll = view as? UIScrollView { found.append(scroll) }
            stack.append(contentsOf: view.subviews)
        }
        return found.max(by: { $0.contentSize.height < $1.contentSize.height })
    }

    private func findScrollView(_ view: UIView) -> UIScrollView? {
        if let s = view as? UIScrollView { return s }
        for sub in view.subviews { if let s = findScrollView(sub) { return s } }
        return nil
    }

    /// PC が6台あり、文字が最大で、鍵が読めずに失敗して一覧へ戻った時、理由は窓の中に見えている（一覧の先頭から作り直されても、理由まで送られる）
    func testFailureReasonIsInViewWithManyMachines() async throws {
        let key = SwitchableKey(inner: HookOperateKey(secrets: MemorySecrets(), directory: folder))
        let (app, settings, pairing) = makeScreen(key)
        for index in 1...6 {
            try app.addMachine(testMachine(index))
        }
        XCTAssertEqual(settings.rows.count, 6, "前提: PC は6台")
        key.failing = true
        pairing.begin()
        guard case .unavailable = pairing.step else { return XCTFail("前提: 鍵が読めず、理由が出ている") }
        let window = try mountForTest(AddMachinePage(app: app, settings: settings, pairing: pairing), category: .accessibilityExtraExtraExtraLarge)
        defer { window.isHidden = true }
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        window.layoutIfNeeded()
        let found = await testMarkAppears("mark.pairing.error", in: window)
        let mark = try XCTUnwrap(found, "前提: 理由の目印が木にある")
        try await Task.sleep(for: .milliseconds(800))   // 理由へ送る動き（見える所まで）を待つ
        window.layoutIfNeeded()
        let frame = mark.convert(mark.bounds, to: window)
        XCTAssertTrue(frame.midY > 0 && frame.midY < window.bounds.maxY, "理由が窓の外にある（\(frame)、窓 \(window.bounds)）")
    }
    /// 貼り付けの照合を「いいえ」で戻った時は、次の段の中に戻るだけ。その後「PC を追加」へ戻っても、前の QR の失敗の理由へは送り直さない
    func testPasteReturnDoesNotRevealTheOldReason() async throws {
        let (app, settings, pairing) = makeScreen(HookOperateKey(secrets: MemorySecrets(), directory: folder), qr: DeniedQR())
        let window = try mountLongList(app, settings, pairing)
        defer { window.isHidden = true }
        pairing.begin()
        let first = await reasonVisible(window)
        XCTAssertTrue(first, "前提: 理由が出ていて、送られている")
        _ = await scrollToMark("mark.settings.manualLink", in: window)
        let pressed = await testPress("settings.manualLink", in: window)
        XCTAssertTrue(pressed, "「接続情報を貼って追加」を押せる")
        let page = await testMarkAppears("mark.settings.deviceLine", in: window)
        XCTAssertNotNil(page, "前提: 次の段が出ている")
        settings.pasted(Self.pastedLink)
        guard case .confirm = settings.paste else { return XCTFail("前提: 貼り付けの照合の面が出ている") }
        let check = await testMarkAppears("mark.pairing.check.confirm", in: window)
        XCTAssertNotNil(check, "照合の面に替わった")
        settings.cancelPasted()
        let form = await testMarkAppears("mark.settings.deviceLine", in: window)
        XCTAssertNotNil(form, "「いいえ」で、次の段の中身に戻る")
        guard let nav = navigationController(in: window.rootViewController) else { return XCTFail("ナビゲーションが見つからない") }
        XCTAssertNotNil(nav.popViewController(animated: false), "次の段から戻せる")
        let link = await testMarkAppears("mark.settings.manualLink", in: window)
        XCTAssertNotNil(link, "「PC を追加」へ戻った（下の行が見える位置のまま）")
        try await Task.sleep(for: .milliseconds(400))   // 送り直すなら、この間に動く
        let stays = findMarks("mark.settings.manualLink", in: window).first.map { $0.convert($0.bounds, to: window) }
        XCTAssertTrue(stays.map { $0.midY > 0 && $0.midY < window.bounds.maxY } ?? false, "前の QR の理由へ送り直された（\(String(describing: stays))）")
    }

    /// 正しい接続情報（作り物。鍵は 0x01・0x02・0x03 のバイトを base64url にした値）
    private static let pastedLink = "{\"v\":1,\"kind\":\"ikesu-link\",\"relay\":\"wss://relay.example\",\"room\":\"AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE\",\"bridge\":\"AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI\",\"device\":\"AwMDAwMDAwMDAwMDAwMDAw\",\"tag\":\"\(String(repeating: "a", count: 64))\",\"name\":\"PC A\"}"

    /// 貼り付けの照合を最大の文字で下まで送ると、帯の下へ潜った中身は描かれない（帯の取り消しのボタンの右側に、文字の明るい画素が無い）
    func testPasteConfirmScrolledToBottomDoesNotPaintUnderTheBar() async throws {
        let key = SwitchableKey(inner: HookOperateKey(secrets: MemorySecrets(), directory: folder))
        let (_, settings, pairing) = makeScreen(key)
        settings.pasted("{\"v\":1,\"kind\":\"ikesu-link\",\"relay\":\"wss://relay.example\",\"room\":\"AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE\",\"bridge\":\"AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI\",\"device\":\"AwMDAwMDAwMDAwMDAwMDAw\",\"tag\":\"\(String(repeating: "a", count: 64))\",\"name\":\"PC A\"}")
        guard case .confirm = settings.paste else { return XCTFail("前提: 貼り付けの照合の面が出ている") }
        let window = try mountForTest(ManualAddPage(settings: settings, pairing: pairing), category: .accessibilityExtraExtraExtraLarge)
        defer { window.isHidden = true }
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 600)   // シートの高さ（文字が見せきれず、下まで送れる高さ）
        window.layoutIfNeeded()
        let markFound = await testMarkAppears("mark.pairing.check.confirm", in: window)
        let mark = try XCTUnwrap(markFound, "前提: 肯定のボタンの目印が木にある")
        var scroll: UIView? = mark.superview
        while let view = scroll, !(view is UIScrollView) { scroll = view.superview }
        let list = try XCTUnwrap(scroll as? UIScrollView, "前提: 送りの面が見つかる")
        let bar = try XCTUnwrap(findViews(of: UINavigationBar.self, in: window).first, "前提: 帯が見つかる")
        let cancelFound = await testElementAppears("pairing.pasteCancel", in: window)
        let cancel = try XCTUnwrap(cancelFound, "前提: 取り消しのボタンが木にある")
        list.contentOffset.y = list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height
        list.layoutIfNeeded()
        window.layoutIfNeeded()
        XCTAssertGreaterThan(list.contentOffset.y, 0, "前提: 下まで送れている（content \(list.contentSize) bounds \(list.bounds) inset \(list.adjustedContentInset) 窓 \(window.bounds)）")
        // 窓を絵にする（一画素は1点）
        // 8 ビットの標準の色で描く（既定は広い色域の 16 ビットで、下の読み方と合わない）
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        format.prefersExtendedRange = false
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let pixels = try XCTUnwrap(RasterPixels(image), "前提: 絵の画素が読める")
        let cancelRect = cancel.accessibilityFrame.isEmpty ? CGRect.zero : window.convert(cancel.accessibilityFrame, from: nil)
        // 帯の枠は、文字が大きいと見えている所より下まで伸びる。見る所は、取り消しのボタンと同じ行（題が重なるのはこの行）
        let left = cancelRect.maxX + 8
        let background = pixels.luma(x: Int(window.bounds.maxX) - 4, y: Int(cancelRect.midY))
        var bright = 0
        var y = Int(cancelRect.minY)
        while CGFloat(y) < cancelRect.maxY {
            var x = Int(left)
            while CGFloat(x) < window.bounds.maxX {
                if pixels.luma(x: x, y: y) > background + 60 { bright += 1 }
                x += 1
            }
            y += 1
        }
        XCTAssertEqual(bright, 0, "帯の下へ潜った中身が、取り消しのボタンの右側に描かれている（明るい画素 \(bright)、取り消し \(cancelRect)、地 \(background)）")
    }

    /// 画素を読むための絵（RGBA の8ビット）
    private struct RasterPixels {
        let bytes: [UInt8]
        let width: Int
        let height: Int
        let bytesPerRow: Int

        init?(_ image: UIImage) {
            guard let cg = image.cgImage, let data = cg.dataProvider?.data as Data? else { return nil }
            bytes = [UInt8](data)
            width = cg.width
            height = cg.height
            bytesPerRow = cg.bytesPerRow
        }

        func luma(x: Int, y: Int) -> Int {
            guard x >= 0, y >= 0, x < width, y < height else { return 0 }
            let o = y * bytesPerRow + x * 4
            return (Int(bytes[o]) * 3 + Int(bytes[o + 1]) * 6 + Int(bytes[o + 2])) / 10
        }
    }

    private func findViews<T: UIView>(of type: T.Type, in root: UIView) -> [T] {
        var found: [T] = []
        for child in root.subviews {
            if let view = child as? T { found.append(view) }
            found += findViews(of: type, in: child)
        }
        return found
    }
}

/// 目印の行（目印を囲むセル）のスイッチ。窓の先頭や別の行のスイッチは拾わない
@MainActor fileprivate func switchNear(_ mark: UIView) -> UISwitch? {
    var view: UIView? = mark
    while let current = view {
        if current is UICollectionViewCell { return switchIn(current) }   // 行（セル）で止める。窓の先頭や別の行へは広げない
        view = current.superview
    }
    return nil
}

/// 画面の中で最初に見つかった UISwitch（「確かめてから送る」の行の中身）
@MainActor fileprivate func switchIn(_ view: UIView) -> UISwitch? {
    if let sw = view as? UISwitch { return sw }
    for sub in view.subviews {
        if let sw = switchIn(sub) { return sw }
    }
    return nil
}

/// 押せる部品の「押せない」の印が、want と同じになるまで待つ（SwiftUI は、モデルを変えた後に少し遅れて印を変える）。なれば true
@MainActor fileprivate func settlesDisabled(_ id: String, _ want: Bool, in window: UIWindow) async -> Bool {
    for _ in 0..<25 {
        if let element = await testElementAppears(id, in: window, seconds: 0.5),
           element.accessibilityTraits.contains(.notEnabled) == want {
            return true
        }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return false
}

/// 表示の下にある UINavigationController（設定の次の段を戻すため）
@MainActor fileprivate func navigationController(in controller: UIViewController?) -> UINavigationController? {
    guard let controller else { return nil }
    if let nav = controller as? UINavigationController { return nav }
    for child in controller.children {
        if let nav = navigationController(in: child) { return nav }
    }
    return nil
}

/// 準備を、試験が放すまで返さない QR の読み取り（登録の準備中を作る）。放した後は、準備できた（ready）
@MainActor fileprivate final class HeldQR: QRScanning {
    private var waiter: CheckedContinuation<QRReadiness, Never>?
    private var released = false
    func prepare() async -> QRReadiness {
        if released { return .ready }
        return await withCheckedContinuation { waiter = $0 }
    }
    func release() {
        released = true
        waiter?.resume(returning: .ready)
        waiter = nil
    }
    func start(onText: @escaping @MainActor (String) -> Void, onFailure: @escaping @MainActor () -> Void) {}
    func stop() {}
}
/// 1回目はカメラが許されず、2回目からは読み取れる（拒否の後に、同じ窓でもう一度読み取る試験）
@MainActor fileprivate final class DeniedThenReadyQR: QRScanning {
    private var prepares = 0
    func prepare() async -> QRReadiness {
        prepares += 1
        return prepares == 1 ? .denied : .ready
    }
    func start(onText: @escaping @MainActor (String) -> Void, onFailure: @escaping @MainActor () -> Void) {}
    func stop() {}
}
@MainActor fileprivate final class DeniedQR: QRScanning {
    func prepare() async -> QRReadiness { .denied }
    func start(onText: @escaping @MainActor (String) -> Void, onFailure: @escaping @MainActor () -> Void) {}
    func stop() {}
}
#endif
