#if IKESU_TEST_HOOKS && targetEnvironment(simulator)
import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuProtocol
import IkesuLink
import IkesuFeatures

@MainActor @Observable private final class SettingsShown { var value = true }

private struct RemovableSettings: View {
    let shown: SettingsShown
    let settings: SettingsModel
    let pairing: PairingModel
    var body: some View {
        if shown.value { SettingsView(settings: settings, pairing: pairing, qrPreview: nil) }
    }
}

/// 接続情報の欄を窓に載せる形。欄の @FocusState は、ここが持つ（SettingsView と同じ置き方）
private struct ManualLinkForm: View {
    let settings: SettingsModel
    let pairing: PairingModel
    @FocusState private var focused: Bool
    var body: some View { Form { ManualLinkView(settings: settings, pairing: pairing, focus: $focused) } }
}

/// 設定の画面（SettingsView と、その部品）を窓に載せて見る試験。画面の文字は AppTests からは読めないので、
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
    private func makeScreen(_ operateKey: any OperateKeyProviding) -> (AppModel, SettingsModel, PairingModel) {
        let cover = PrivacyCoverWindow()
        let app = AppModel(makeTestDependencies(cover: cover, secrets: MemorySecrets(),
                                                operateKey: operateKey,
                                                machinesFile: folder.appendingPathComponent("machines.json"),
                                                mediaRoot: folder))
        return (app, SettingsModel(app: app), PairingModel(app: app))
    }

    /// 鍵を作り直す確認を出したまま設定が閉じたら、確認の印も消える（残ると、次に設定を開いた時に出る）
    func testClosingSettingsDropsTheRegenerateConfirmation() async throws {
        let (_, settings, pairing) = makeScreen(HookOperateKey(secrets: MemorySecrets(), directory: folder))
        let shown = SettingsShown()
        let window = try mountForTest(RemovableSettings(shown: shown, settings: settings, pairing: pairing))
        defer { window.isHidden = true }
        let mark = await testMarkAppears("mark.settings.deviceLine", in: window)
        XCTAssertNotNil(mark)
        settings.askRegenerate()
        shown.value = false
        try await waitFor { !settings.confirmsRegenerate }
    }

    /// 鍵の1行が出ている画面は、目印が出る。その1行は、ikesu の鍵の形（v = 1・kind = ikesu-device）
    func testShowsDeviceLineWhenKeyIsAvailable() async throws {
        let key = HookOperateKey(secrets: MemorySecrets(), directory: folder)
        let (_, settings, pairing) = makeScreen(key)
        let window = try mountForTest(SettingsView(settings: settings, pairing: pairing, qrPreview: nil))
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

    /// 鍵が作れないときは、1行の目印は出ない（文と「もう一度」を出す。画面は鍵の1行を出さない）
    func testHidesDeviceLineWhenKeyFails() async throws {
        let key = SwitchableKey(inner: HookOperateKey(secrets: MemorySecrets(), directory: folder))
        key.failing = true
        let (_, settings, pairing) = makeScreen(key)
        let window = try mountForTest(SettingsView(settings: settings, pairing: pairing, qrPreview: nil))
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
        let window = try mountForTest(SettingsView(settings: settings, pairing: pairing, qrPreview: nil))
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
        let window = try mountForTest(SettingsView(settings: settings, pairing: pairing, qrPreview: nil))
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
        let window = try mountForTest(SettingsView(settings: settings, pairing: pairing, qrPreview: nil))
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

    /// PC が1台登録されていても、画面は載る（一覧の行と、外すの確認が出せる形）。目印は出る
    func testMountsWithAMachineInTheList() async throws {
        let key = HookOperateKey(secrets: MemorySecrets(), directory: folder)
        let (app, settings, pairing) = makeScreen(key)
        try app.addMachine(Machine(id: "machine-one", name: "試験の PC", relay: "https://relay.example",
                                   room: "", bridge: "", device: "", tag: "", permissions: []))
        XCTAssertEqual(settings.rows.count, 1, "一覧に1台")
        let window = try mountForTest(SettingsView(settings: settings, pairing: pairing, qrPreview: nil))
        defer { window.isHidden = true }
        let mark = await testMarkAppears("mark.settings.deviceLine", in: window)
        XCTAssertNotNil(mark, "PC が1台あっても、鍵の1行は出る")
    }

    /// 案内の文は、PC のターミナルで打つ本物のコマンドを示す（今の「Android pairing QR」の案内は無い）
    func testPairingGuideNamesTheRealCommand() async throws {
        let key = HookOperateKey(secrets: MemorySecrets(), directory: folder)
        let (_, settings, pairing) = makeScreen(key)
        let window = try mountForTest(SettingsView(settings: settings, pairing: pairing, qrPreview: nil))
        defer { window.isHidden = true }
        let found = await testMarkAppears("mark.settings.pairCommand", in: window)
        let mark = try XCTUnwrap(found, "前提: 案内のコマンドが出ている")
        XCTAssertEqual(mark.accessibilityLabel, "ikesu bridge android pair --name 自宅Mac", "案内のコマンドが、本物のコマンドと違う")
    }

    /// 差し込み口の画面（カメラの画面を持つ読み取り）を渡しても、載る。画面の無い時は nil を渡す
    func testMountsWithQRPreviewProvider() async throws {
        let key = HookOperateKey(secrets: MemorySecrets(), directory: folder)
        let (_, settings, pairing) = makeScreen(key)
        let adapter = DataScannerAdapter(scan: { _ in })
        let window = try mountForTest(SettingsView(settings: settings, pairing: pairing, qrPreview: adapter))
        defer { window.isHidden = true }
        let mark = await testMarkAppears("mark.settings.deviceLine", in: window)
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

    /// 一覧の部品（PC の行・外す）と、貼り付けの欄は、空の状態でも、断られた後でも載る
    func testMachineAndManualViewsMount() throws {
        let key = HookOperateKey(secrets: MemorySecrets(), directory: folder)
        let (_, settings, pairing) = makeScreen(key)
        settings.pasted("断られる文字")
        let list = try mountForTest(Form { MachineListView(settings: settings) })
        defer { list.isHidden = true }
        let manual = try mountForTest(ManualLinkForm(settings: settings, pairing: pairing))
        defer { manual.isHidden = true }
        XCTAssertNotNil(list.rootViewController)
        XCTAssertNotNil(manual.rootViewController)
        guard case .invalid = settings.paste else { return XCTFail("断られた状態") }
    }
}
#endif
