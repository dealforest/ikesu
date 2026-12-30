import XCTest
import os
import Darwin
import IkesuProtocol
import IkesuLink
@testable import IkesuFeatures

// 設定の PC の一覧・貼り付けでの追加・外す・この端末の鍵（SettingsModel）と、QR の登録（PairingModel）の試験。
// 偽物は、Fakes.swift（FakeLinks・FakeMachines・FakeSigner・World）を使う。Fakes.swift が持たない口（鍵の有無や失敗の回数・
// 読み取りの準備を止める・読み取りの回ごとの知らせ）は、この試験のファイルの中の偽物（ScriptedKey・ScriptedQR・ThrowingSecrets・ManyMachines）で補う。

// MARK: 試験の材料

/// この処理が使った CPU の時間（cpuNow を参照）
@MainActor fileprivate func cpuTime(_ work: () -> Void) -> Duration {
    let start = cpuNow()
    work()
    return cpuNow() - start
}

/// 中身を試験から決められる偽の操作用の鍵。Fakes.swift の FakeOperateKey が持たない口（鍵の有無・投げる回数・作り直しの失敗で鍵を変えない）を持つ。
/// 公開鍵は、作り直すたびに番号が1つ進む（中身は番号の1バイト）
fileprivate final class ScriptedKey: OperateKeyProviding {
    struct State: Sendable {
        var exists = false
        var serial: UInt8 = 0
        var resets = 0
        var publicCalls = 0
        var existingCalls = 0
        var publicFailure: OperateKeyFailure?      // 投げ続ける
        var publicFailureOnce: OperateKeyFailure?  // 次の1回だけ投げる
        var existingFailOnce = false               // 次の existingSPKI の1回だけ nil
        var resetFailure: OperateKeyFailure?       // 作り直しを投げる（鍵は変えない）
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let signing: FakeSigner
    init(signer: FakeSigner) { signing = signer }

    var exists: Bool { state.withLock { $0.exists } }
    var publicCalls: Int { state.withLock { $0.publicCalls } }
    var existingCalls: Int { state.withLock { $0.existingCalls } }
    var resets: Int { state.withLock { $0.resets } }
    func setExists(_ on: Bool) { state.withLock { $0.exists = on } }
    func setPublicFailure(_ f: OperateKeyFailure?) { state.withLock { $0.publicFailure = f } }
    func failPublicOnce(_ f: OperateKeyFailure) { state.withLock { $0.publicFailureOnce = f } }
    func failExistingOnce() { state.withLock { $0.existingFailOnce = true } }
    func setResetFailure(_ f: OperateKeyFailure?) { state.withLock { $0.resetFailure = f } }

    func publicSPKI() throws -> Data {
        try state.withLock { s in
            s.publicCalls += 1
            if let f = s.publicFailureOnce { s.publicFailureOnce = nil; throw f }
            if let f = s.publicFailure { throw f }
            s.exists = true
            return Data([s.serial])
        }
    }
    func signer() -> any OperateSigning { signing }
    func existingSPKI() -> Data? {
        state.withLock { s in
            s.existingCalls += 1
            if s.existingFailOnce { s.existingFailOnce = false; return nil }
            return s.exists ? Data([s.serial]) : nil
        }
    }
    func reset() throws {
        try state.withLock { s in
            s.resets += 1
            if let f = s.resetFailure { throw f }   // 失敗したら、鍵は前のまま
            s.serial &+= 1
            s.exists = true
        }
    }
}

/// 読み取りの準備を止められて、読み取りの回ごとの知らせを試験から呼べる偽の読み取り。starts は、始めた回ごとの2つの閉包（古い回の知らせを届けられる）
@MainActor fileprivate final class ScriptedQR: QRScanning {
    var readiness: QRReadiness = .ready
    var holdNextPrepare = false   // 次の prepare の1回だけ、release まで返らない
    var waitForCancel = false     // prepare は、待っている Task が取り消されるまで返らない
    private(set) var cancelled = 0   // 取り消されて返った prepare の数
    private(set) var prepareCalls = 0
    private var pending: [CheckedContinuation<QRReadiness, Never>] = []
    private(set) var starts: [(onText: @MainActor (String) -> Void, onFailure: @MainActor () -> Void)] = []
    private(set) var stops = 0
    var syncText: String?      // 次の start の中から、同期で文字を知らせる（1回だけ）
    var syncFailure = false    // 次の start の中から、同期で失敗を知らせる（1回だけ）

    func prepare() async -> QRReadiness {
        prepareCalls += 1
        if waitForCancel {
            do { try await Task.sleep(for: .seconds(60)) } catch { cancelled += 1 }
            return .unsupported
        }
        if holdNextPrepare {
            holdNextPrepare = false
            return await withCheckedContinuation { (c: CheckedContinuation<QRReadiness, Never>) in self.pending.append(c) }
        }
        return readiness
    }
    func releasePrepare(_ r: QRReadiness) {
        guard !pending.isEmpty else { return }
        pending.removeFirst().resume(returning: r)
    }
    func start(onText: @escaping @MainActor (String) -> Void, onFailure: @escaping @MainActor () -> Void) {
        starts.append((onText, onFailure))
        if let t = syncText { syncText = nil; onText(t) }
        if syncFailure { syncFailure = false; onFailure() }
    }
    func stop() { stops += 1 }
    /// 最後に始めた回へ、文字を知らせる
    func deliver(_ text: String) { starts.last?.onText(text) }
    /// 最後に始めた回へ、失敗を知らせる
    func failLast() { starts.last?.onFailure() }
}

/// 読み取れない（noisePrivateKey を読めない）秘密の保存
fileprivate final class ThrowingSecrets: SecretStoring {
    func read(_ key: String) throws -> Data? { throw FakeFailure() }
    func write(_ key: String, _ value: Data) throws { throw FakeFailure() }
    func delete(_ key: String) throws { throw FakeFailure() }
}

/// 1万件の PC を最初から持つ保存（起動の読み込みで一覧に入る）。書く側は使わない
fileprivate final class ManyMachines: MachinePersisting {
    let list: [Machine]
    init(_ list: [Machine]) { self.list = list }
    func load() throws -> [Machine] { list }
    func save(_ machines: [Machine]) throws { throw FakeFailure() }
    func preserveUnreadable() throws { throw FakeFailure() }
}

/// 試験の組み立て。World の偽物に、試験の鍵・読み取り・保存・秘密を差し替えた Dependencies で AppModel を作る。設定の画面（SettingsModel・PairingModel）も作り、設定を開いておく
@MainActor fileprivate final class Rig {
    let w: World
    let key: ScriptedKey
    let qr: ScriptedQR
    let app: AppModel
    let settings: SettingsModel
    let pairing: PairingModel
    init(start: Bool = false, machines: (any MachinePersisting)? = nil, secrets: (any SecretStoring)? = nil, prefs: (any PreferencesStoring)? = nil) {
        w = World()
        key = ScriptedKey(signer: w.key.signing)
        qr = ScriptedQR()
        var d = w.deps()
        d.operateKey = key
        d.qr = qr
        if let machines { d.machines = machines }
        if let secrets { d.secrets = secrets }
        if let prefs { d.preferences = prefs }
        app = AppModel(d)
        settings = SettingsModel(app: app)
        pairing = PairingModel(app: app)
        app.openAddMachine()   // 登録は、PC の一覧のシートの「PC を追加」の中で行う
        if start { app.start() }
    }
}

fileprivate func b64(_ count: Int, _ byte: UInt8) -> String { B64.urlEncode(Data(repeating: byte, count: count)) }

/// 正しい接続情報（貼り付け）。edit で1か所だけ変える
fileprivate func linkJSON(_ edit: (inout [String: JSONValue]) -> Void = { _ in }) -> String {
    var o: [String: JSONValue] = [
        "v": .int(1), "kind": .string("ikesu-link"), "relay": .string("wss://relay.example"),
        "room": .string(b64(32, 1)), "bridge": .string(b64(32, 2)), "device": .string(b64(16, 3)),
        "tag": .string(String(repeating: "a", count: 64)), "name": .string("PC A"),
    ]
    edit(&o)
    return String(decoding: JSONValue.object(o).serialized(), as: UTF8.self)
}

/// 正しい QR の中身。exp は、今から10分後。edit で1か所だけ変える
fileprivate func qrJSON(name: String = "PC A", expiresIn: Int64 = 600, _ edit: (inout [String: JSONValue]) -> Void = { _ in }) -> String {
    var o: [String: JSONValue] = [
        "v": .int(1), "relay": .string("wss://relay.example"),
        "room": .string(b64(32, 1)), "bridge": .string(b64(32, 2)), "pairing": .string(b64(16, 4)), "secret": .string(b64(32, 5)),
        "tag": .string(String(repeating: "a", count: 64)), "name": .string(name),
        "exp": .int(Int64(Date().timeIntervalSince1970) + expiresIn),
    ]
    edit(&o)
    return String(decoding: JSONValue.object(o).serialized(), as: UTF8.self)
}

/// PC が paired で返す中身（正しい形）
fileprivate func pairedMessage(name: String = "PC A", permissions: [JSONValue] = [.string("notify")]) -> JSONValue {
    jmsg("paired", ["device": .string(b64(16, 3)), "tag": .string(String(repeating: "b", count: 64)),
                    "permissions": .array(permissions), "name": .string(name)])
}

/// 条件が成り立つまで、上限つきで待つ（MainActor の状態を読む）
@MainActor fileprivate func waitUntil(_ condition: @escaping @MainActor () -> Bool) async throws {
    try await until { await MainActor.run { condition() } }
}

fileprivate extension PairingModel.Step {
    var isScanning: Bool { if case .scanning = self { return true }; return false }
    var isConfirmPC: Bool { if case .confirmPC = self { return true }; return false }
    var isSixDigits: Bool { if case .confirmSAS = self { return true }; return false }
}

/// 登録の途中まで進める（読み取り → 名前と指紋の確認 → 登録に使う接続 → ready → 6桁）。できた接続を返す
@MainActor fileprivate func driveToSixDigits(_ r: Rig, name: String = "PC A") async throws -> FakeLink {
    r.pairing.begin()
    try await waitUntil { r.pairing.step.isScanning }
    r.qr.deliver(qrJSON(name: name))
    try await waitUntil { r.pairing.step.isConfirmPC }
    let before = r.w.links.made.count
    r.pairing.confirmPC()
    XCTAssertEqual(r.w.links.made.count, before + 1, "確認で登録の接続を1つ作る")
    let link = r.w.links.made[before]
    link.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
    try await waitUntil { r.pairing.step.isSixDigits }
    return link
}

/// 偽の操作用の鍵の「公開鍵の1行」の中身（deviceKey の .line を JSON として読む）
fileprivate func parsedLine(_ key: DeviceKey) throws -> JSONValue {
    guard case .line(let text) = key else { throw FakeFailure() }
    return try JSONValue(parsing: Data(text.utf8))
}

// MARK: 設定（SettingsModel）

final class SettingsModelTests: XCTestCase {
    /// 両方の模型は、自分の init で1回ずつ片付けに登録される（作る側は呼ばない）
    @MainActor func testInitRegistersEachModelOnce() {
        let r = Rig()
        XCTAssertEqual(r.app.sweepers.count, 2, "設定と登録は、それぞれ1回だけ登録される")
        XCTAssertTrue(r.app.sweepers.contains { $0 === r.settings })
        XCTAssertTrue(r.app.sweepers.contains { $0 === r.pairing })
    }

    /// 正しい接続情報を貼って「追加」→ 確認 → 追加する で一覧に入る（id は新しい値。指紋は PC の鍵の指紋）
    @MainActor func testValidLinkConfirmedThenListedWithFingerprint() {
        let r = Rig()
        let text = linkJSON()
        r.settings.linkText = text
        r.settings.pasted(r.settings.linkText)
        guard case .confirm(let m, let fingerprint) = r.settings.paste else { return XCTFail("確認が出るはず: \(r.settings.paste)") }
        XCTAssertEqual(fingerprint, pcFingerprint(bridge: b64(32, 2)))
        XCTAssertEqual(r.settings.rows.count, 0, "確認の前は、一覧に入らない")
        XCTAssertTrue(r.settings.confirmsPaste, "照合の間は、シートを払えない")
        XCTAssertTrue(r.app.ui.addingMachine, "照合の間は、「PC を追加」のまま")
        r.settings.confirmPasted()
        XCTAssertFalse(r.settings.confirmsPaste)
        XCTAssertFalse(r.app.ui.addingMachine, "追加できたら、PC の一覧へ戻る")
        XCTAssertTrue(r.app.ui.showMachines, "一覧は開いたまま（足した PC の行を見せる）")
        XCTAssertEqual(r.settings.paste, .none)
        XCTAssertEqual(r.settings.linkText, "", "追加できたら欄を空にする")
        XCTAssertEqual(r.settings.rows.map(\.id), [m.id])
        XCTAssertEqual(r.settings.rows.map(\.name), ["PC A"])
        XCTAssertEqual(r.settings.rows.map(\.fingerprint), [fingerprint])
        XCTAssertEqual(r.w.machines.stored.map(\.id), [m.id])
    }

    /// 同じ PC（room と bridge の組）をもう一度登録すると置き換わり、id が変わる
    @MainActor func testSamePCAgainReplacesAndChangesId() {
        let r = Rig()
        r.settings.pasted(linkJSON())
        r.settings.confirmPasted()
        let first = r.settings.rows.map(\.id)
        r.settings.pasted(linkJSON { $0["name"] = .string("PC A 2") })
        r.settings.confirmPasted()
        XCTAssertEqual(r.settings.rows.count, 1, "同じ PC は1つにまとまる")
        XCTAssertEqual(r.settings.rows.map(\.name), ["PC A 2"])
        XCTAssertNotEqual(r.settings.rows.map(\.id), first, "置き換えた登録は、新しい id")
    }

    /// 断られた入力は、理由の文を出す。1つの点だけを変えた入力で、ほかの理由では断られない
    @MainActor func testInvalidLinksRejectedWithTheirReason() {
        let cases: [(name: String, text: String, message: String)] = [
            ("壊れた JSON", "{", "ikesu の接続情報ではありません"),
            ("kind が違う", linkJSON { $0["kind"] = .string("ikesu-device") }, "ikesu の接続情報ではありません"),
            ("http:// の中継", linkJSON { $0["relay"] = .string("http://relay.example") }, "中継の URL は wss:// で始まる必要があります"),
            ("loopback でない ws://", linkJSON { $0["relay"] = .string("ws://relay.example") }, "中継の URL は wss:// で始まる必要があります"),
            ("パスつきの URL", linkJSON { $0["relay"] = .string("wss://relay.example/path") }, "この中継の URL は使えません"),
            ("鍵の長さが違う（room が31バイト）", linkJSON { $0["room"] = .string(b64(31, 1)) }, "接続情報の中身の長さが合いません"),
            ("タグが大文字", linkJSON { $0["tag"] = .string(String(repeating: "A", count: 64)) }, "接続情報のタグが不正です"),
        ]
        for c in cases {
            let r = Rig()
            r.settings.linkText = c.text
            r.settings.pasted(r.settings.linkText)
            XCTAssertEqual(r.settings.paste, .invalid(c.message), c.name)
            XCTAssertEqual(r.settings.linkText, c.text, "\(c.name): 断られた文字は欄に残る")
            XCTAssertEqual(r.settings.rows.count, 0, "\(c.name): 一覧は変わらない")
        }
    }

    /// 保存できなかった追加: 確認は閉じ、欄の文字は残り、同じ文字でもう一度「追加」を押せる
    @MainActor func testConfirmPastedSaveFailureKeepsTextAndAllowsRetry() {
        let r = Rig()
        r.w.machines.setFails(save: true)
        r.settings.linkText = linkJSON()
        r.settings.pasted(r.settings.linkText)
        r.settings.confirmPasted()
        XCTAssertEqual(r.settings.error, "PC の一覧を保存できませんでした。もう一度試してください")
        XCTAssertEqual(r.settings.paste, .none, "保存に失敗しても確認は閉じる")
        XCTAssertEqual(r.settings.rows.count, 0)
        XCTAssertEqual(r.settings.linkText, linkJSON(), "欄の文字は残す")
        r.w.machines.setFails(save: false)
        r.settings.pasted(r.settings.linkText)
        XCTAssertNotEqual(r.settings.paste, .none, "同じ文字で、もう一度確認が出る")
        r.settings.confirmPasted()
        XCTAssertEqual(r.settings.rows.count, 1)
        XCTAssertEqual(r.settings.linkText, "")
        XCTAssertNil(r.settings.error, "次の操作で、文は消える")
    }

    /// 「いいえ」（取り消し）は、確認を閉じるだけ。欄の文字は残り、同じ文字で確認がまた出る
    @MainActor func testCancelPastedKeepsTextAndAskesAgain() {
        let r = Rig()
        r.settings.linkText = linkJSON()
        r.settings.pasted(r.settings.linkText)
        r.settings.cancelPasted()
        XCTAssertEqual(r.settings.paste, .none)
        XCTAssertEqual(r.settings.linkText, linkJSON())
        XCTAssertEqual(r.settings.rows.count, 0)
        r.settings.cancelPasted()   // 確認が無い時の取り消しは、何も変えない
        XCTAssertEqual(r.settings.paste, .none)
        r.settings.pasted(r.settings.linkText)
        if case .confirm = r.settings.paste {} else { XCTFail("取り消した確認が、出なくなることは無い") }
    }

    /// 確認が無いときの「追加する」は、何もしない（保存もしない）
    @MainActor func testConfirmPastedWithoutConfirmDoesNothing() {
        let r = Rig()
        r.settings.confirmPasted()
        XCTAssertEqual(r.w.machines.stored.count, 0)
        XCTAssertEqual(r.settings.paste, .none)
    }

    /// 外す: 「外す」の確認を出すだけでは、何も変わらない。「やめる」でも変わらない。「外す」で消える
    @MainActor func testRemovalAskThenCancelThenConfirm() {
        let r = Rig()
        r.settings.pasted(linkJSON())
        r.settings.confirmPasted()
        let id = r.settings.rows[0].id
        r.settings.askRemove(id: id)
        XCTAssertEqual(r.settings.removal?.title, "PC A を外しますか？")
        XCTAssertEqual(r.settings.removal?.message, "この端末から PC A の登録を消します。PC 側の登録も外すには、PC で devices と revoke を実行してください。")
        XCTAssertEqual(r.settings.rows.count, 1, "確認を出しただけでは消えない")
        XCTAssertEqual(r.w.machines.stored.count, 1)
        r.settings.cancelRemove()
        XCTAssertNil(r.settings.removal)
        XCTAssertEqual(r.settings.rows.count, 1, "「やめる」では何も変わらない")
        r.settings.askRemove(id: id)
        r.settings.confirmRemove()
        XCTAssertNil(r.settings.removal)
        XCTAssertEqual(r.settings.rows.count, 0, "「外す」で消える")
        XCTAssertEqual(r.w.machines.stored.count, 0)
    }

    /// 外すと、その PC の接続は閉じる（一覧から消えた登録の接続を残さない）
    @MainActor func testRemovalClosesTheConnection() async throws {
        let r = Rig(start: true)
        r.w.key.signing.setOutcome(.signed(Data([1])))
        let link = try await addHandshaken(r.app, r.w, machineOf("A"))
        let before = link.log
        r.settings.askRemove(id: "A")
        r.settings.confirmRemove()
        XCTAssertEqual(r.settings.rows.count, 0)
        try await waitUntil { link.log.count > before.count }
        XCTAssertTrue(link.log.suffix(from: before.count).contains { $0 == "operable:false" || $0 == "close" || $0.hasPrefix("shutdown") },
                      "外した PC の接続を止める: \(link.log)")
    }

    /// 保存できなかった削除: 一覧は変わらず、文が出る
    @MainActor func testRemovalSaveFailureKeepsRowsAndSetsError() {
        let r = Rig()
        r.settings.pasted(linkJSON())
        r.settings.confirmPasted()
        r.w.machines.setFails(save: true)
        r.settings.askRemove(id: r.settings.rows[0].id)
        r.settings.confirmRemove()
        XCTAssertEqual(r.settings.error, "PC の一覧を保存できませんでした。もう一度試してください")
        XCTAssertEqual(r.settings.rows.count, 1, "一覧は変わらない")
        XCTAssertNil(r.settings.removal)
    }

    /// PC の一覧を開いた時に、前の保存の文を消す（開いてからの失敗だけを出す）。一覧は変えない
    @MainActor func testClearErrorDropsTheSaveMessageAndKeepsRows() {
        let r = Rig()
        r.settings.pasted(linkJSON())
        r.settings.confirmPasted()
        r.w.machines.setFails(save: true)
        r.settings.askRemove(id: r.settings.rows[0].id)
        r.settings.confirmRemove()
        XCTAssertNotNil(r.settings.error, "前提: 保存の文が出ている")
        r.settings.clearError()
        XCTAssertNil(r.settings.error, "文が消える")
        XCTAssertEqual(r.settings.rows.count, 1, "一覧は変わらない")
    }

    /// 片付け（③ = .all）: 貼った文字・確認・外すの確認を消す。①②では、どれも残る
    @MainActor func testSweepAllClearsPasteButScopedSweepsKeepIt() {
        let r = Rig()
        r.settings.linkText = linkJSON()
        r.settings.pasted(r.settings.linkText)
        r.settings.sweep(.transportLost(source: "A"))
        r.settings.sweep(.machine(source: "A", reason: .operateExpired))
        XCTAssertNotEqual(r.settings.paste, .none, "①②では確認は残る")
        XCTAssertEqual(r.settings.linkText, linkJSON(), "①②では欄の文字は残る")
        r.settings.sweep(.all)
        XCTAssertEqual(r.settings.paste, .none)
        XCTAssertEqual(r.settings.linkText, "", "③では欄の文字を空にする")
    }

    /// 片付け（③）は、外すの確認も消す
    @MainActor func testSweepAllClearsRemovalPrompt() {
        let r = Rig()
        r.settings.pasted(linkJSON())
        r.settings.confirmPasted()
        r.settings.askRemove(id: r.settings.rows[0].id)
        r.settings.sweep(.transportLost(source: "A"))
        XCTAssertNotNil(r.settings.removal, "①では外すの確認は残る")
        r.settings.sweep(.all)
        XCTAssertNil(r.settings.removal)
        XCTAssertEqual(r.settings.rows.count, 1, "片付けは PC の一覧を消さない")
    }

    /// PC の行の状態の3つの文: 切れている・つなぎ中 → 未接続。握手だけ → 顔と指紋で開く前。操作できる → 操作できる。行の指紋は PC の鍵の指紋
    @MainActor func testRowStatusHasThreeTexts() async throws {
        let r = Rig(start: true)
        r.w.key.signing.setOutcome(.signed(Data([1])))
        _ = try r.key.publicSPKI()   // 鍵がある状態で、認証を出せる
        _ = try await addHandshaken(r.app, r.w, machineOf("A"))
        _ = try await addOperable(r.app, r.w, machineOf("B"))
        try r.app.addMachine(machineOf("C"))   // つなぎ中（握手は無い）
        let rows = r.settings.rows
        XCTAssertEqual(rows.count, 3)
        let choices = ScreenModel(app: r.app).machineChoices
        XCTAssertEqual(choices.first { $0.id == "A" }?.state, "顔と指紋で開く前")
        XCTAssertEqual(choices.first { $0.id == "B" }?.state, "操作できる")
        XCTAssertEqual(choices.first { $0.id == "C" }?.state, "未接続")
        XCTAssertEqual(rows.first { $0.id == "A" }?.fingerprint, pcFingerprint(bridge: machineOf("A").bridge))
    }

    /// 300件の一覧を100回描き直す計算は、CPU の時間で1秒以内（一覧は PC の数だけ。1件ずつ、接続の状態を1回引く）
    @MainActor func testRowsForManyMachinesReadRepeatedlyWithinOneSecond() {
        let list = (0..<300).map { machineOf("m\($0)") }
        let r = Rig(machines: ManyMachines(list))
        r.app.machinesUnread = true
        r.app.reloadMachinesIfUnread()
        XCTAssertEqual(r.app.machines.count, 300)
        var count = 0
        let elapsed = cpuTime {
            for _ in 0..<100 { count = r.settings.rows.count }
        }
        XCTAssertEqual(count, 300)
        XCTAssertLessThan(elapsed, .seconds(1), "300件の一覧を100回描き直しても、1秒以内")
    }

    /// 1 MB の入力を貼っても、CPU の時間で1秒以内に断れる。名前が長い接続情報は、PC の名前を 128 スカラーまでにする
    @MainActor func testOneMegabytePasteWithinOneSecondAndNameCapped() {
        let r = Rig()
        let junk = String(repeating: "x", count: 1_000_000)
        let elapsed = cpuTime { r.settings.pasted(junk) }
        XCTAssertEqual(r.settings.paste, .invalid("ikesu の接続情報ではありません"))
        XCTAssertLessThan(elapsed, .seconds(1))
        let long = linkJSON { $0["name"] = .string(String(repeating: "n", count: 1_000_000)) }
        var name = ""
        let elapsed2 = cpuTime {
            r.settings.pasted(long)
            if case .confirm(let m, _) = r.settings.paste { name = m.name }
        }
        XCTAssertEqual(name.unicodeScalars.count, Machine.maxNameScalars, "名前は 128 スカラーまで")
        XCTAssertLessThan(elapsed2, .seconds(1))
    }

    // MARK: この端末の鍵

    /// 鍵の1行: v は 1、kind は ikesu-device、operate は操作用の公開鍵、noise は Noise の公開鍵。指紋は noise の鍵から計算した値
    @MainActor func testDeviceLineCarriesOperateAndNoiseKeysAndFingerprint() throws {
        let r = Rig()
        let line = try parsedLine(r.settings.deviceKey)
        XCTAssertEqual(line.int("v"), 1)
        XCTAssertEqual(line["kind"]?.stringValue, "ikesu-device")
        XCTAssertEqual(line["name"]?.stringValue, "test")
        XCTAssertEqual(line["operate"]?.stringValue, B64.urlEncode(Data([0])), "操作用の公開鍵（作った直後の番号）")
        let noise = try XCTUnwrap(line["noise"]?.stringValue.flatMap { B64.urlDecode($0) })
        XCTAssertEqual(r.settings.deviceFingerprint(), RelayMath.fingerprint(noise), "指紋は noise の鍵から計算した値")
        XCTAssertEqual(r.key.publicCalls, 1, "読むのは、1回の取得の中の1回")
    }

    /// 「もう一度」は、鍵を変えずに、鍵の1行を読み直させる（画面が描き直される）
    @MainActor func testRetryRereadsWithoutChangingKey() throws {
        let r = Rig()
        let before = try parsedLine(r.settings.deviceKey)
        let fired = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = r.settings.deviceKey
        } onChange: {
            fired.withLock { $0 = true }
        }
        r.settings.retryKey()
        XCTAssertTrue(fired.withLock { $0 }, "「もう一度」で、鍵の1行を読む画面が描き直される")
        XCTAssertEqual(r.key.resets, 0, "鍵は作り直さない")
        XCTAssertEqual(try parsedLine(r.settings.deviceKey), before)
    }

    /// 操作用の鍵が投げる（顔・指紋が未登録）: 設定アプリの文。鍵の作り直しの失敗（ui.keyError）には入れない。「もう一度」で、読み直して直る
    @MainActor func testDeviceKeyFailureTextThenRetryRecovers() throws {
        let r = Rig()
        r.key.setPublicFailure(.notEnrolled)
        XCTAssertEqual(r.settings.deviceKey, .failed("設定アプリで Face ID / Touch ID を登録してください"))
        XCTAssertNil(r.app.ui.keyError, "取れなかった理由は、作り直しの失敗の印にしない")
        XCTAssertNotNil(r.settings.deviceFingerprint(), "指紋は Noise の鍵だけで決まる（操作用の鍵が取れなくても出る）")
        r.key.setPublicFailure(nil)
        r.settings.retryKey()
        let line = try parsedLine(r.settings.deviceKey)
        XCTAssertNotEqual(line.int("v"), 0)
        XCTAssertEqual(r.key.resets, 0)
    }

    /// Noise の鍵だけ読めない: 「鍵を作れませんでした。もう一度」。操作用の鍵は「ある」で取れる
    @MainActor func testNoiseKeyUnreadableGivesFailure() {
        let r = Rig(secrets: ThrowingSecrets())
        XCTAssertEqual(r.settings.deviceKey, .failed("鍵を作れませんでした。もう一度"))
        XCTAssertNil(r.settings.deviceFingerprint())
        XCTAssertNil(r.app.ui.keyError)
    }

    /// 最初の1回だけ投げる鍵: 読み取りは1回だけ。同じ読み取りの中で取り直して、行にしない
    @MainActor func testFirstReadFailureIsNotRetriedInSameRead() {
        let r = Rig()
        r.key.failPublicOnce(.failed)
        let before = r.key.publicCalls
        XCTAssertEqual(r.settings.deviceKey, .failed("鍵を作れませんでした。もう一度"))
        XCTAssertEqual(r.key.publicCalls - before, 1, "同じ読み取りで取り直さない")
    }

    /// 作り直しに失敗したまま: 鍵の所は文を出し、取りに行かない。登録は始められず、途中の状態も変わらない。作り直しに成功すると、行が出て、始められる
    @MainActor func testFailedRegenerateShowsKeyErrorAndBlocksPairing() throws {
        let r = Rig()
        r.key.setResetFailure(.failed)
        r.settings.regenerateKey()
        XCTAssertEqual(r.settings.deviceKey, .failed("鍵を作れませんでした。もう一度"))
        XCTAssertFalse(r.pairing.canBegin, "作り直しに失敗している間は、QR を始められない")
        XCTAssertFalse(r.pairing.inProgress)
        let calls = r.key.publicCalls
        _ = r.settings.deviceKey
        XCTAssertEqual(r.key.publicCalls, calls, "失敗している間は、鍵を取りに行かない")
        r.pairing.begin()
        XCTAssertEqual(r.pairing.step, .idle)
        XCTAssertEqual(r.qr.prepareCalls, 0)
        r.key.setResetFailure(nil)
        r.settings.retryKey()
        XCTAssertNil(r.app.ui.keyError)
        XCTAssertTrue(r.pairing.canBegin)
        XCTAssertEqual(r.pairing.step, .idle)
        XCTAssertNotNil(try? parsedLine(r.settings.deviceKey))
        XCTAssertEqual(r.key.resets, 2)
    }

    /// 作り直しで鍵が変わると、鍵の1行の操作用の公開鍵が変わり、Noise の鍵と指紋は変わらない
    @MainActor func testRegenerateChangesOperateKeyOnly() throws {
        let r = Rig()
        let old = try parsedLine(r.settings.deviceKey)
        r.settings.regenerateKey()
        let new = try parsedLine(r.settings.deviceKey)
        XCTAssertNotEqual(new["operate"], old["operate"], "操作用の公開鍵は変わる")
        XCTAssertEqual(new["noise"], old["noise"], "Noise の鍵は変わらない")
        let noise = try XCTUnwrap(new["noise"]?.stringValue.flatMap { B64.urlDecode($0) })
        XCTAssertEqual(r.settings.deviceFingerprint(), RelayMath.fingerprint(noise))
    }

    /// 「鍵を作り直す」を押しただけ・「やめる」では、鍵も接続も変わらない。「作り直す」で、1回だけ変わる
    @MainActor func testRegenerateNeedsConfirmation() async throws {
        let r = Rig(start: true)
        r.w.key.signing.setOutcome(.signed(Data([1])))
        let a = try await addHandshaken(r.app, r.w, machineOf("A"))
        let old = r.settings.deviceKey
        r.settings.confirmRegenerate()
        XCTAssertEqual(r.settings.deviceKey, old, "確認を出していなければ、何もしない")
        r.settings.askRegenerate()
        XCTAssertTrue(r.settings.confirmsRegenerate)
        XCTAssertEqual(r.settings.deviceKey, old, "押しただけでは変わらない")
        r.settings.cancelRegenerate()
        XCTAssertFalse(r.settings.confirmsRegenerate)
        XCTAssertEqual(r.settings.deviceKey, old, "やめたら変わらない")
        XCTAssertFalse(a.log.contains("close"), "やめた時に、接続を閉じない: \(a.log)")
        r.settings.askRegenerate()
        r.settings.confirmRegenerate()
        XCTAssertFalse(r.settings.confirmsRegenerate)
        let new = r.settings.deviceKey
        XCTAssertNotEqual(new, old, "確かめた後に変わる")
        XCTAssertTrue(a.log.contains("close"), "確かめた後に、前の接続を閉じる: \(a.log)")
        r.settings.confirmRegenerate()
        XCTAssertEqual(r.settings.deviceKey, new, "2度押しても、作り直しは1回")
    }

    /// 裏へ回った（③）ら、鍵を作り直す確認も閉じる。1台の片付けでは閉じない
    @MainActor func testSweepAllClosesRegenerateConfirmation() {
        let r = Rig()
        r.settings.askRegenerate()
        r.settings.sweep(.transportLost(source: "A"))
        XCTAssertTrue(r.settings.confirmsRegenerate)
        r.settings.sweep(.all)
        XCTAssertFalse(r.settings.confirmsRegenerate)
    }

    /// 作り直す前に生きていた接続は全部閉じ、作り直した後は、接続の条件を満たす PC に1つずつ作り直す
    @MainActor func testRegenerateClosesLiveConnectionsAndReopensEachOnce() async throws {
        let r = Rig(start: true)
        r.w.key.signing.setOutcome(.signed(Data([1])))
        let a = try await addHandshaken(r.app, r.w, machineOf("A"))
        let b = try await addHandshaken(r.app, r.w, machineOf("B"))
        let madeBefore = r.w.links.made.count
        r.settings.regenerateKey()
        XCTAssertTrue(a.log.contains("close"), "作り直す前の接続 A は閉じる: \(a.log)")
        XCTAssertTrue(b.log.contains("close"), "作り直す前の接続 B は閉じる: \(b.log)")
        try await waitUntil { r.w.links.made.count == madeBefore + 2 }
        let fresh = r.w.links.made.suffix(2)
        XCTAssertEqual(fresh.count, 2)
        XCTAssertTrue(fresh.allSatisfy { $0.log.contains("start") }, "新しい接続は、それぞれ1回始まる")
        XCTAssertNil(r.app.ui.keyError)
    }

    // MARK: QR の登録（PairingModel）

    /// U5: 0台の面から押して、カメラが許可されない → 「PC を追加」を開き、理由の番号が1つ進む（画面は、中身が描かれた後に、この番号を見て理由へ送る）
    @MainActor func testFirstScreenButtonWithDeniedCameraOpensAddMachineAndCountsReason() async throws {
        let r = Rig()
        r.app.setMachineListShown(false)
        r.qr.readiness = .denied
        r.pairing.beginFromFirstScreen()
        XCTAssertTrue(r.app.ui.showMachines && r.app.ui.addingMachine, "「PC を追加」を開く")
        try await waitUntil { r.pairing.reasonNumber == 1 }
        XCTAssertEqual(r.pairing.step, .cameraDenied, "理由は、カメラの許可の案内")
    }

    /// U5: 登録の命令は1つの値（「PC を追加」の画面と0台の面が同じ文を使う）
    @MainActor func testPairingCommandIsOneValue() {
        XCTAssertEqual(PairingCopy.command, "ikesu bridge android pair --name 自宅Mac", "命令の文")
    }

    /// U5: 0台の面の「QR を読み取る」: 「PC を追加」を開き、読み取りの準備を1回始める（準備の間は step が変わらないので、準備の呼び出しを待つ）
    /// 壊し方: beginFromFirstScreen の begin() を外すと、準備が始まらず落ちる
    @MainActor func testFirstScreenButtonOpensAddMachineAndStartsPreparationOnce() async throws {
        let r = Rig()
        r.app.setMachineListShown(false)
        r.pairing.beginFromFirstScreen()
        XCTAssertTrue(r.app.ui.showMachines && r.app.ui.addingMachine, "「PC を追加」を開く")
        XCTAssertTrue(r.pairing.inProgress, "読み取りの途中に入る")
        try await waitUntil { r.qr.prepareCalls == 1 }
        XCTAssertEqual(r.qr.prepareCalls, 1, "準備は1回だけ")
    }

    /// U5: 作り直しに失敗している間は、「PC を追加」を開くだけ。読み取りは始めない（理由は、そこの一番上に出ている）
    @MainActor func testFirstScreenButtonOnlyOpensAddMachineWhenKeyFailed() throws {
        let r = Rig()
        r.key.setResetFailure(.failed)
        r.settings.regenerateKey()
        r.app.setMachineListShown(false)
        r.pairing.beginFromFirstScreen()
        XCTAssertTrue(r.app.ui.showMachines && r.app.ui.addingMachine, "「PC を追加」を開く")
        XCTAssertEqual(r.pairing.step, .idle, "読み取りは始めない")
        XCTAssertEqual(r.qr.prepareCalls, 0)
    }

    /// 読み取りの準備 → 読めた → 名前と指紋の確認。確認の前には、接続を作らない。読み取りは、読めた時に止まる
    @MainActor func testScanThenConfirmShowsNameAndFingerprintWithoutConnection() async throws {
        let r = Rig()
        r.pairing.begin()
        try await waitUntil { r.pairing.step.isScanning }
        XCTAssertEqual(r.qr.starts.count, 1)
        r.qr.deliver(qrJSON())
        XCTAssertEqual(r.pairing.step, .confirmPC(name: "PC A", fingerprint: pcFingerprint(bridge: b64(32, 2)) ?? ""))
        XCTAssertEqual(r.qr.stops, 1, "読めたら、読み取りを1回止める")
        XCTAssertEqual(r.w.links.made.count, 0, "確認の前に、接続を作らない")
        XCTAssertTrue(r.pairing.inProgress)
        XCTAssertFalse(r.pairing.canBegin)
    }

    /// 正しい QR → 確認 → 登録。偽の接続で6桁が出て、paired で一覧に入る（保存は1回、接続は1つ）。PC の一覧のシートは閉じ、「<名前> を登録しました」
    @MainActor func testPairingWithFakeLinkSavesOnceAndClosesTheMachineSheet() async throws {
        let r = Rig()
        let link = try await driveToSixDigits(r)
        XCTAssertTrue(link.sent.contains { $0["type"]?.stringValue == "pair" }, "6桁の前に pair を送る")
        XCTAssertTrue(r.pairing.inProgress, "6桁の画面は、途中")
        link.emit(.message(pairedMessage()))
        try await waitUntil { r.pairing.step == .done }
        XCTAssertEqual(r.w.machines.stored.map(\.name), ["PC A"])
        XCTAssertEqual(r.w.machines.stored.count, 1, "保存は1回")
        XCTAssertEqual(r.w.links.made.count, 1, "接続は1つ")
        XCTAssertEqual(r.app.ui.toast, "PC A を登録しました")
        XCTAssertFalse(r.app.ui.showMachines || r.app.ui.addingMachine, "登録が終わると、PC の一覧のシートを閉じる")
        XCTAssertFalse(r.pairing.inProgress)
        // 送った pair の操作用の公開鍵は、確認の時に取った鍵
        let pairMessage = link.sent.first { $0["type"]?.stringValue == "pair" }
        XCTAssertEqual(pairMessage?["operate"]?.stringValue, B64.urlEncode(Data([0])))
    }

    /// 完了の後に、裏へ回った（③）が来ても、もう一度保存しない・完了の文は消さない
    @MainActor func testSweepAfterDoneKeepsDoneAndSavesOnce() async throws {
        let r = Rig()
        let link = try await driveToSixDigits(r)
        link.emit(.message(pairedMessage()))
        try await waitUntil { r.pairing.step == .done }
        r.pairing.sweep(.all)
        XCTAssertEqual(r.pairing.step, .done)
        XCTAssertEqual(r.w.machines.stored.count, 1)
        XCTAssertFalse(r.pairing.inProgress)
        XCTAssertTrue(link.log.contains("close"), "完了した後、登録用の接続は閉じている")
    }

    /// 6桁の画面で「やめる」: 接続が閉じ、6桁を持たない。やめた後の paired は何も変えない
    /// 6桁の途中で裏へ回る（sweep(.all)）: 接続を閉じ、6桁を忘れ、一覧（待機）へ戻る。その後に届いた完了の知らせで PC を増やさない
    @MainActor func testSweepWhileSixDigitsReturnsToTheListAndAddsNoPC() async throws {
        let r = Rig()
        let link = try await driveToSixDigits(r)
        r.pairing.sweep(.all)
        XCTAssertEqual(r.pairing.step, .idle, "裏へ回った後は、6桁を持たず一覧へ戻る")
        XCTAssertFalse(r.pairing.inProgress)
        XCTAssertTrue(link.log.contains("close"), "接続を閉じる")
        link.emit(.message(pairedMessage()))
        await r.w.clock.settle()
        XCTAssertEqual(r.w.machines.stored.count, 0, "裏へ回った後に届いた完了で、PC を増やさない")
        XCTAssertEqual(r.pairing.step, .idle)
    }

    @MainActor func testSixDigitCancelClosesLinkAndForgetsDigits() async throws {
        let r = Rig()
        let link = try await driveToSixDigits(r)
        r.pairing.cancel()
        XCTAssertEqual(r.pairing.step, .idle, "6桁を持たない")
        XCTAssertFalse(r.pairing.inProgress)
        XCTAssertTrue(link.log.contains("close"), "接続を閉じる")
        link.emit(.message(pairedMessage()))
        await r.w.clock.settle()   // やめた時の状態の変化の知らせは、後から届く
        XCTAssertEqual(r.w.machines.stored.count, 0)
        XCTAssertEqual(r.pairing.step, .idle)
        r.pairing.confirmPC()
        XCTAssertEqual(r.w.links.made.count, 1, "取り消した後の確認は、何もしない")
    }

    /// 名前と指紋の確認で「いいえ」: 接続を1つも作らず、QR の中身を消す（その後の確認も何もしない）
    @MainActor func testRefusingNameConfirmationCreatesNoConnection() async throws {
        let r = Rig()
        r.pairing.begin()
        try await waitUntil { r.pairing.step.isScanning }
        r.qr.deliver(qrJSON())
        r.pairing.cancel()
        XCTAssertEqual(r.pairing.step, .idle)
        XCTAssertEqual(r.w.links.made.count, 0, "接続を1つも作らない")
        r.pairing.confirmPC()
        XCTAssertEqual(r.w.links.made.count, 0, "QR の中身を消したので、確認しても作らない")
        XCTAssertEqual(r.w.machines.stored.count, 0)
    }

    /// 読めた QR の断り（S18 の入力を全部。1つの点だけを変えた入力で、ほかの理由では断られない）
    @MainActor func testInvalidQRsRejectedWithTheirReason() async throws {
        let cases: [(name: String, text: String, message: String)] = [
            ("壊れた JSON", "{", "この QR は ikesu のペアリング用ではありません"),
            ("v が 2", qrJSON { $0["v"] = .int(2) }, "この QR は ikesu のペアリング用ではありません"),
            ("http:// の中継", qrJSON { $0["relay"] = .string("http://relay.example") }, "中継の URL は wss:// で始まる必要があります"),
            ("パスつきの URL", qrJSON { $0["relay"] = .string("wss://relay.example/x") }, "この中継の URL は使えません"),
            ("room が31バイト", qrJSON { $0["room"] = .string(b64(31, 1)) }, "QR の中身の長さが合いません"),
            ("secret が31バイト", qrJSON { $0["secret"] = .string(b64(31, 5)) }, "QR の中身の長さが合いません"),
            ("タグが大文字", qrJSON { $0["tag"] = .string(String(repeating: "A", count: 64)) }, "QR のタグが不正です"),
            ("期限切れ", qrJSON(expiresIn: -10), "この QR は期限が切れています。PC でもう一度出してください"),
        ]
        for c in cases {
            let r = Rig()
            r.pairing.begin()
            try await waitUntil { r.pairing.step.isScanning }
            r.qr.deliver(c.text)
            XCTAssertEqual(r.pairing.step, .failed(c.message), c.name)
            XCTAssertEqual(r.qr.stops, 1, "\(c.name): 読み取りは1回止まる")
            XCTAssertEqual(r.w.links.made.count, 0, c.name)
        }
    }

    /// 読み取りを始められなかった（start の中から同期で失敗）: 文を出し、読み取りを1回止める。もう一度失敗が来ても、止めるのは1回
    @MainActor func testStartFailureIsOneUnavailableAndStopsOnce() async throws {
        let r = Rig()
        r.qr.syncFailure = true
        r.pairing.begin()
        try await waitUntil { if case .unavailable = r.pairing.step { return true }; return false }
        XCTAssertEqual(r.pairing.step, .unavailable("QR の読み取りを始められませんでした。貼り付けで登録してください"))
        XCTAssertEqual(r.qr.stops, 1)
        r.qr.failLast()
        XCTAssertEqual(r.qr.stops, 1, "2回目の失敗では止めない")
        XCTAssertEqual(r.pairing.step, .unavailable("QR の読み取りを始められませんでした。貼り付けで登録してください"))
    }

    /// 読み取りの途中で使えなくなった（始めた後の失敗）: 同じ文、止めるのは1回。その後に読めた文字は、受けない
    @MainActor func testFailureAfterStartIsOneUnavailableAndStopsOnce() async throws {
        let r = Rig()
        r.pairing.begin()
        try await waitUntil { r.pairing.step.isScanning }
        r.qr.failLast()
        r.qr.failLast()
        XCTAssertEqual(r.pairing.step, .unavailable("QR の読み取りを始められませんでした。貼り付けで登録してください"))
        XCTAssertEqual(r.qr.stops, 1)
        r.qr.deliver(qrJSON())
        XCTAssertEqual(r.pairing.step, .unavailable("QR の読み取りを始められませんでした。貼り付けで登録してください"), "終わった後の文字は、受けない")
        XCTAssertEqual(r.qr.stops, 1)
    }

    /// start の中から同期で文字が届いても、捨てずに受ける（確認まで進む）。止めるのは1回
    @MainActor func testSynchronousTextInsideStartIsKept() async throws {
        let r = Rig()
        r.qr.syncText = qrJSON()
        r.pairing.begin()
        try await waitUntil { r.pairing.step.isConfirmPC }
        XCTAssertEqual(r.qr.stops, 1)
    }

    /// 使えない端末・カメラの許可が無い: 文と、設定アプリを開く状態。片付け（③）で、どちらも始めた時に戻る
    @MainActor func testUnsupportedAndDeniedAreStatesClearedBySweepAll() async throws {
        let r = Rig()
        r.qr.readiness = .unsupported
        r.pairing.begin()
        try await waitUntil { if case .unavailable = r.pairing.step { return true }; return false }
        XCTAssertEqual(r.pairing.step, .unavailable("この端末では読み取れません。貼り付けで登録してください"))
        XCTAssertEqual(r.qr.starts.count, 0, "読み取りを始めない")
        r.pairing.sweep(.all)
        XCTAssertEqual(r.pairing.step, .idle, "③ で、始められなかった理由も消す")

        r.qr.readiness = .denied
        r.pairing.begin()
        try await waitUntil { r.pairing.step == .cameraDenied }
        XCTAssertEqual(r.qr.starts.count, 0)
        r.pairing.sweep(.all)
        XCTAssertEqual(r.pairing.step, .idle)
    }

    /// 準備を待っている間と読み取り中は、もう一度の「始める」は何もしない（準備も読み取りも増えない）
    @MainActor func testBeginIsRefusedWhileBusy() async throws {
        let r = Rig()
        r.qr.holdNextPrepare = true
        r.pairing.begin()
        try await waitUntil { r.qr.prepareCalls == 1 }
        XCTAssertTrue(r.pairing.inProgress, "準備を待っている間は、途中")
        XCTAssertFalse(r.pairing.canBegin)
        r.pairing.begin()
        XCTAssertEqual(r.qr.prepareCalls, 1, "準備を重ねない")
        r.qr.releasePrepare(.ready)
        try await waitUntil { r.pairing.step.isScanning }
        r.pairing.begin()
        XCTAssertEqual(r.qr.prepareCalls, 1)
        XCTAssertEqual(r.qr.starts.count, 1, "読み取りを重ねない")
    }

    /// 作り直しに失敗している間は、「始める」を押しても何もしない（準備を呼ばない）
    @MainActor func testBeginDoesNothingWhileKeyErrorIsSet() {
        let r = Rig()
        r.key.setResetFailure(.failed)
        r.settings.regenerateKey()
        r.pairing.begin()
        XCTAssertEqual(r.pairing.step, .idle)
        XCTAssertEqual(r.qr.prepareCalls, 0)
    }

    /// 鍵が取れない時の「始める」: 文を出し、始めない。片付け（③）で文は消え、鍵が取れるようになれば始められる
    @MainActor func testBeginKeyUnavailableThenRecovers() async throws {
        let r = Rig()
        r.key.setPublicFailure(.notEnrolled)
        r.pairing.begin()
        XCTAssertEqual(r.pairing.step, .unavailable("設定アプリで Face ID / Touch ID を登録してください"))
        XCTAssertNil(r.app.ui.keyError, "始められなかった文は、鍵の作り直しの印にしない")
        XCTAssertEqual(r.qr.prepareCalls, 0)
        r.pairing.sweep(.all)
        XCTAssertEqual(r.pairing.step, .idle, "裏へ回ったら、古い文は消える")
        r.key.setPublicFailure(nil)
        r.pairing.begin()
        try await waitUntil { r.qr.prepareCalls == 1 }
        XCTAssertEqual(r.qr.prepareCalls, 1)
    }

    /// 準備の返りを待つ間に、裏へ回った（③）: 準備の結果は、読み取りを始めない・文も出さない
    @MainActor func testPrepareResultAfterSweepIsIgnored() async throws {
        let r = Rig()
        r.qr.holdNextPrepare = true
        r.pairing.begin()
        try await waitUntil { r.qr.prepareCalls == 1 }
        r.pairing.sweep(.all)
        r.qr.releasePrepare(.ready)
        try await settleLong()   // 結果の返りを、起きるまで譲る（起きないことを見る）
        XCTAssertEqual(r.pairing.step, .idle)
        XCTAssertEqual(r.qr.starts.count, 0)
        XCTAssertFalse(r.pairing.inProgress)
    }


    /// 準備を待つ間に、やめた（cancel）: 進めても .idle のまま、読み取りを始めない
    @MainActor func testPrepareResultAfterCancelIsIgnored() async throws {
        let r = Rig()
        r.qr.holdNextPrepare = true
        r.pairing.begin()
        try await waitUntil { r.qr.prepareCalls == 1 }
        r.pairing.cancel()
        r.qr.releasePrepare(.ready)
        try await settleLong()
        XCTAssertEqual(r.pairing.step, .idle)
        XCTAssertEqual(r.qr.starts.count, 0)
    }

    /// 準備を待つ間にやめるたびに、待っている Task も取り消す（押した回数だけ、待ちが残らない）
    @MainActor func testCancelStopsThePrepareTaskEveryTime() async throws {
        let r = Rig()
        r.qr.waitForCancel = true
        for n in 1...3 {
            r.pairing.begin()
            try await waitUntil { r.qr.prepareCalls == n }
            r.pairing.cancel()
            try await waitUntil { r.qr.cancelled == n }
        }
        XCTAssertEqual(r.pairing.step, .idle)
        XCTAssertEqual(r.qr.starts.count, 0)
    }

    /// 始めた直後（準備が動き出す前）にやめると、準備を呼ばない（カメラの許可も聞かない）
    @MainActor func testCancelBeforePrepareStartsNeverAsks() async throws {
        let r = Rig()
        r.pairing.begin()
        r.pairing.cancel()
        try await settleLong()
        XCTAssertEqual(r.qr.prepareCalls, 0)
        XCTAssertEqual(r.pairing.step, .idle)
    }

    /// 読み取りの番号: 前の開始（A）の知らせは、次の開始（B）には使わない。A の準備が遅れて返っても、B の読み取りは壊れない
    @MainActor func testStaleReadingAfterNewStartIsIgnored() async throws {
        let r = Rig()
        // (ア) A の準備を止めたまま、やめて、B を始める。B は今すぐ返り、読み取りを始める。その後に A の準備が返っても、何も変わらない
        r.qr.holdNextPrepare = true
        r.pairing.begin()
        try await waitUntil { r.qr.prepareCalls == 1 }
        r.pairing.cancel()
        r.pairing.begin()
        try await waitUntil { r.qr.starts.count == 1 }
        r.qr.releasePrepare(.ready)
        try await settleLong()
        XCTAssertEqual(r.qr.starts.count, 1, "A の準備の返りは、読み取りを始めない")
        XCTAssertEqual(r.pairing.step, .scanning)
    }

    /// (イ) A が読み取り中 → やめる → B を始める。A の回の文字は、B の読み取りに使わない（止めた回数も増えない）
    @MainActor func testStaleTextFromOldReadingIsIgnored() async throws {
        let r = Rig()
        r.pairing.begin()
        try await waitUntil { r.pairing.step.isScanning }
        let a = r.qr.starts[0]
        r.pairing.cancel()
        XCTAssertEqual(r.qr.stops, 1)
        r.pairing.begin()
        try await waitUntil { r.qr.starts.count == 2 }
        a.onText(qrJSON())
        XCTAssertEqual(r.pairing.step, .scanning, "前の回の文字は、今の読み取りに使わない")
        XCTAssertEqual(r.qr.stops, 1, "止めた回数は増えない")
    }

    /// (ウ) A の失敗は、B の読み取りを止めない。その後で B が読めれば、確認へ進む
    @MainActor func testStaleFailureFromOldReadingIsIgnored() async throws {
        let r = Rig()
        r.pairing.begin()
        try await waitUntil { r.pairing.step.isScanning }
        let a = r.qr.starts[0]
        r.pairing.cancel()
        r.pairing.begin()
        try await waitUntil { r.qr.starts.count == 2 }
        a.onFailure()
        XCTAssertEqual(r.pairing.step, .scanning, "前の回の失敗は、今の読み取りを止めない")
        XCTAssertEqual(r.qr.stops, 1)
        r.qr.starts[1].onText(qrJSON())
        XCTAssertEqual(r.pairing.step.isConfirmPC, true)
        XCTAssertEqual(r.qr.stops, 2)
    }

    /// 読めた後・やめた後に、知らせが来ても、何も変わらず、止めた回数も増えない
    @MainActor func testLateCallbacksAfterReadOrCancelChangeNothing() async throws {
        let r = Rig()
        r.pairing.begin()
        try await waitUntil { r.pairing.step.isScanning }
        let first = r.qr.starts[0]
        r.qr.deliver(qrJSON())
        let read = r.pairing.step
        first.onText(qrJSON())
        first.onFailure()
        XCTAssertEqual(r.pairing.step, read)
        XCTAssertEqual(r.qr.stops, 1)
        r.pairing.cancel()
        first.onFailure()
        first.onText(qrJSON())
        XCTAssertEqual(r.pairing.step, .idle)
        XCTAssertEqual(r.qr.stops, 1)
    }

    /// 6桁の間に、登録の途中を③ で消す: 接続も閉じ、読み取り中の止めも済み、どちらも残らない
    @MainActor func testSweepAllDuringSixDigitsClosesAndResets() async throws {
        let r = Rig()
        let link = try await driveToSixDigits(r)
        r.pairing.sweep(.all)
        XCTAssertEqual(r.pairing.step, .idle)
        XCTAssertTrue(link.log.contains("close"))
        XCTAssertFalse(r.pairing.inProgress)
    }

    /// 6桁の間の ①（通信断）と ②（1台の鍵）では、登録の途中は残る（足す例）。そのまま登録できる
    @MainActor func testScopedSweepsDuringSixDigitsKeepRegistration() async throws {
        let r = Rig()
        let link = try await driveToSixDigits(r)
        r.pairing.sweep(.transportLost(source: "A"))
        r.pairing.sweep(.machine(source: "A", reason: .operateExpired))
        XCTAssertTrue(r.pairing.step.isSixDigits, "6桁は残る")
        link.emit(.message(pairedMessage()))
        try await waitUntil { r.pairing.step == .done }
        XCTAssertEqual(r.w.machines.stored.count, 1)
    }

    /// 接続から「error」が届いたら、その PC の文を失敗にする（6.7 の表）
    @MainActor func testPCErrorBecomesFailureText() async throws {
        let r = Rig()
        let link = try await driveToSixDigits(r)
        link.emit(.message(jmsg("error", ["message": .string("PC がこの登録を断りました")])))
        try await waitUntil { if case .failed = r.pairing.step { return true }; return false }
        XCTAssertEqual(r.pairing.step, .failed("登録できませんでした: PC がこの登録を断りました"))
        XCTAssertEqual(r.w.machines.stored.count, 0)
    }

    /// 接続が閉じた（PC が登録を終わらせた）: 理由の文。「PC を追加」は開いたまま
    @MainActor func testClosedByBridgeGivesFailureAndKeepsAddMachine() async throws {
        let r = Rig()
        let link = try await driveToSixDigits(r)
        link.finish(LinkClose(kind: .closedByBridge))
        try await waitUntil { if case .failed = r.pairing.step { return true }; return false }
        XCTAssertEqual(r.pairing.step, .failed("登録できませんでした: PC が登録を終わらせました。QR をもう一度出してください"))
        XCTAssertTrue(r.app.ui.addingMachine, "失敗のとき、「PC を追加」は閉じない")
    }

    /// 保存に失敗した（paired の後）: 文を出す。「PC を追加」は開いたまま。一覧は変わらない
    @MainActor func testSaveFailureAfterPairedGivesFailureAndKeepsAddMachine() async throws {
        let r = Rig()
        let link = try await driveToSixDigits(r)
        r.w.machines.setFails(save: true)
        link.emit(.message(pairedMessage()))
        try await waitUntil { if case .failed = r.pairing.step { return true }; return false }
        XCTAssertEqual(r.pairing.step, .failed("PC の登録を保存できませんでした。PC 側でこの端末の登録を消してから、もう一度登録してください"))
        XCTAssertTrue(r.app.ui.addingMachine)
        XCTAssertNil(r.app.ui.toast)
        XCTAssertEqual(r.w.machines.stored.count, 0)
    }

    /// 6桁の後の保存で、次の内容（paired の中身）が不正なら、保存せずに閉じる
    @MainActor func testInvalidPairedBodyIsNotSaved() async throws {
        let r = Rig()
        let link = try await driveToSixDigits(r)
        link.emit(.message(jmsg("paired", ["device": .string("x"), "tag": .string(String(repeating: "b", count: 64))])))
        try await waitUntil { if case .failed = r.pairing.step { return true }; return false }
        XCTAssertEqual(r.pairing.step, .failed("登録できませんでした: PC の返事を読めませんでした"))
        XCTAssertEqual(r.w.machines.stored.count, 0)
        XCTAssertTrue(link.log.contains("close"), "失敗した後、登録用の接続は閉じている")
    }

    /// 名前が長い PC の名前は、128 スカラーまでにして保存する（PC から来る値の上限）
    @MainActor func testPairedNameIsCappedWhenSaved() async throws {
        let r = Rig()
        let link = try await driveToSixDigits(r)
        link.emit(.message(pairedMessage(name: String(repeating: "p", count: 5_000))))
        try await waitUntil { r.pairing.step == .done }
        XCTAssertEqual(r.w.machines.stored.first?.name.unicodeScalars.count, Machine.maxNameScalars)
    }

    /// 6桁の後の「やめる」の後で届いた paired・error は、一覧にも状態にも効かない。新しい登録（B）は、B の結果だけで登録する
    @MainActor func testLateEventsFromCancelledPairingAreIgnored() async throws {
        let r = Rig()
        r.pairing.begin()
        try await waitUntil { r.pairing.step.isScanning }
        r.qr.deliver(qrJSON(name: "PC A"))
        r.pairing.confirmPC()
        let linkA = r.w.links.made[0]
        linkA.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
        try await waitUntil { r.pairing.step.isSixDigits }
        r.pairing.cancel()

        r.pairing.begin()
        try await waitUntil { r.pairing.step.isScanning }
        r.qr.deliver(qrJSON(name: "PC B"))
        r.pairing.confirmPC()
        XCTAssertEqual(r.pairing.step, .connecting, "B は接続中")
        linkA.emit(.message(pairedMessage(name: "PC A")))
        linkA.emit(.message(jmsg("error", ["message": .string("古い")])))
        try await settleLong()
        XCTAssertEqual(r.pairing.step, .connecting, "A の知らせで、B の状態は変わらない")
        XCTAssertEqual(r.w.machines.stored.count, 0)
        XCTAssertTrue(r.app.ui.addingMachine)

        let linkB = r.w.links.made[1]
        linkB.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
        try await waitUntil { r.pairing.step.isSixDigits }
        linkB.emit(.message(pairedMessage(name: "PC B")))
        try await waitUntil { r.pairing.step == .done }
        XCTAssertEqual(r.w.machines.stored.map(\.name), ["PC B"], "登録されるのは B だけ")
    }

    /// 取り消す前に、PC の paired が届いていた: 取り消した後は、一覧に入らない（同じ回の結果は捨てる）
    @MainActor func testPairedArrivedBeforeCancelIsDropped() async throws {
        let r = Rig()
        let linkA = try await driveToSixDigits(r)
        linkA.emit(.message(pairedMessage()))
        r.pairing.cancel()   // 知らせを処理する前に取り消す
        r.pairing.begin()
        try await waitUntil { r.pairing.step.isScanning }
        r.qr.deliver(qrJSON(name: "PC B"))
        r.pairing.confirmPC()
        try await waitUntil { r.w.links.made.count == 2 }
        try await settleLong()
        XCTAssertEqual(r.w.machines.stored.count, 0, "取り消した回の結果は、一覧に入らない")
        XCTAssertEqual(r.pairing.step, .connecting)
        XCTAssertTrue(r.app.ui.addingMachine)
    }

    /// 保存の直前に、鍵を作り直した: 登録に使った鍵と違うので、保存せずに閉じる
    @MainActor func testKeyRegeneratedBeforeSaveFailsWithoutSaving() async throws {
        let r = Rig()
        let link = try await driveToSixDigits(r)
        r.settings.regenerateKey()
        link.emit(.message(pairedMessage()))
        try await waitUntil { if case .failed = r.pairing.step { return true }; return false }
        XCTAssertEqual(r.pairing.step, .failed("登録に使った鍵を確認できませんでした。PC 側でこの端末の登録を消してから、もう一度登録してください"))
        XCTAssertEqual(r.w.machines.stored.count, 0)
    }

    /// 保存の直前に、鍵が無くなった: 鍵は作らず、保存もしない
    @MainActor func testKeyMissingBeforeSaveFailsAndCreatesNoKey() async throws {
        let r = Rig()
        let link = try await driveToSixDigits(r)
        r.key.setExists(false)
        let calls = r.key.publicCalls
        link.emit(.message(pairedMessage()))
        try await waitUntil { if case .failed = r.pairing.step { return true }; return false }
        XCTAssertEqual(r.pairing.step, .failed("登録に使った鍵を確認できませんでした。PC 側でこの端末の登録を消してから、もう一度登録してください"))
        XCTAssertFalse(r.key.exists, "鍵は作らない")
        XCTAssertEqual(r.key.publicCalls, calls, "鍵を取りに行かない")
        XCTAssertEqual(r.w.machines.stored.count, 0)
    }

    /// 保存の直前の読み取りが1回だけ失敗する: 読み直して保存しない。読み取りは1回だけ
    @MainActor func testKeyReadFailingOnceBeforeSaveFailsWithoutRetry() async throws {
        let r = Rig()
        let link = try await driveToSixDigits(r)
        let existingBefore = r.key.existingCalls
        r.key.failExistingOnce()
        let publicBefore = r.key.publicCalls
        link.emit(.message(pairedMessage()))
        try await waitUntil { if case .failed = r.pairing.step { return true }; return false }
        XCTAssertEqual(r.key.existingCalls - existingBefore, 1, "読むのは1回だけ")
        XCTAssertEqual(r.key.publicCalls, publicBefore, "読み直して、取り直さない")
        XCTAssertEqual(r.w.machines.stored.count, 0)
    }

    /// 6桁の間に作り直しが失敗（鍵は前のまま）: paired で、その PC は一覧に入る。接続は、鍵が直るまで作らない。直った後に作り直すと、その PC の接続を作り、自動の認証を止める
    @MainActor func testKeyRegenerateFailingDuringSixDigitsStillSavesThenConnectsAfterFix() async throws {
        let r = Rig(start: true)
        r.w.key.signing.setOutcome(.signed(Data([1])))
        let link = try await driveToSixDigits(r)
        r.key.setResetFailure(.failed)
        r.settings.regenerateKey()
        XCTAssertNotNil(r.app.ui.keyError)
        let madeBefore = r.w.links.made.count
        link.emit(.message(pairedMessage()))
        try await waitUntil { r.pairing.step == .done }
        XCTAssertEqual(r.w.machines.stored.count, 1, "鍵は前のままなので、登録は保存される")
        XCTAssertEqual(r.w.links.made.count, madeBefore, "鍵が直るまで、接続は作らない")
        r.key.setResetFailure(nil)
        r.settings.retryKey()
        let id = r.settings.rows[0].id
        try await waitUntil { r.w.links.made.count == madeBefore + 1 }
        XCTAssertTrue(r.app.connections.sources[id]?.autoUnlockSuppressed ?? false, "作り直しの後は、自動の認証を止めた状態で始める")
    }

    /// 取り消した確認（「いいえ」）が、作り直しの途中の鍵の文を消さない: 文は残る。そのまま使える
    @MainActor func testCancelKeepsKeyErrorBanner() {
        let r = Rig()
        r.key.setResetFailure(.failed)
        r.settings.regenerateKey()
        r.pairing.cancel()
        XCTAssertNotNil(r.app.ui.keyError, "取り消しは鍵の文を消さない")
        XCTAssertEqual(r.settings.deviceKey, .failed("鍵を作れませんでした。もう一度"))
    }

    /// 確認を取った後で、作り直しに失敗していたら、接続は作らず、鍵の文を使う（確認の時の鍵の取得で、文を出す）
    @MainActor func testConfirmWithKeyErrorCancelsWithoutConnection() async throws {
        let r = Rig()
        r.pairing.begin()
        try await waitUntil { r.pairing.step.isScanning }
        r.qr.deliver(qrJSON())
        r.key.setResetFailure(.failed)
        r.settings.regenerateKey()
        let publicBefore = r.key.publicCalls
        r.pairing.confirmPC()
        XCTAssertEqual(r.pairing.step, .idle)
        XCTAssertEqual(r.w.links.made.count, 0)
        XCTAssertEqual(r.key.publicCalls, publicBefore, "鍵を取りに行かない")
    }

    /// 確認の時に鍵が取れない（作れない）: 接続を作らず、その文で失敗
    @MainActor func testConfirmKeyFailureGivesFailureWithoutConnection() async throws {
        let r = Rig()
        r.pairing.begin()
        try await waitUntil { r.pairing.step.isScanning }
        r.qr.deliver(qrJSON())
        r.key.setPublicFailure(.failed)
        r.pairing.confirmPC()
        XCTAssertEqual(r.pairing.step, .failed("鍵を作れませんでした。もう一度"))
        XCTAssertEqual(r.w.links.made.count, 0)
        XCTAssertNil(r.app.ui.keyError, "確認の時の鍵の失敗は、鍵の作り直しの印にしない")
    }

    /// 確認の時に、Noise の鍵が読めない: 接続を作らず、「接続を準備できませんでした」
    @MainActor func testConfirmNoiseKeyUnreadableGivesPreparationFailure() async throws {
        let r = Rig(secrets: ThrowingSecrets())
        r.pairing.begin()
        try await waitUntil { r.pairing.step.isScanning }
        r.qr.deliver(qrJSON())
        r.pairing.confirmPC()
        XCTAssertEqual(r.pairing.step, .failed("登録できませんでした: 接続を準備できませんでした"))
        XCTAssertEqual(r.w.links.made.count, 0)
    }

    /// 登録が始まる前に、全体の片付け（③）: 読み取りも接続も止まり、読み取りの1回の止めは、1回だけ
    @MainActor func testSweepAllWhileScanningStopsReaderOnce() async throws {
        let r = Rig()
        r.pairing.begin()
        try await waitUntil { r.pairing.step.isScanning }
        r.pairing.sweep(.all)
        XCTAssertEqual(r.pairing.step, .idle)
        XCTAssertEqual(r.qr.stops, 1)
        r.pairing.sweep(.all)
        XCTAssertEqual(r.qr.stops, 1)
    }

    /// 完了・失敗の文は、③ でも消さない（次の操作で、新しく始めるまで残る）
    @MainActor func testSweepAllKeepsDoneAndFailedTexts() async throws {
        let r = Rig()
        r.pairing.begin()
        try await waitUntil { r.pairing.step.isScanning }
        r.qr.deliver("{")
        XCTAssertEqual(r.pairing.step, .failed("この QR は ikesu のペアリング用ではありません"))
        r.pairing.sweep(.all)
        XCTAssertEqual(r.pairing.step, .failed("この QR は ikesu のペアリング用ではありません"))
    }

    /// 読み取り中に、設定の「閉じる」（設定を閉じる）が来ても、読み取りは別の入口（③）で止まる。途中の状態は、③ の前には変わらない
    @MainActor func testInProgressStatesAreExactlyTheMiddleSteps() async throws {
        let r = Rig()
        XCTAssertFalse(r.pairing.inProgress)
        r.qr.holdNextPrepare = true
        r.pairing.begin()
        try await waitUntil { r.qr.prepareCalls == 1 }
        XCTAssertTrue(r.pairing.inProgress)
        r.qr.releasePrepare(.ready)
        try await waitUntil { r.pairing.step.isScanning }
        XCTAssertTrue(r.pairing.inProgress)
        r.qr.deliver(qrJSON())
        XCTAssertTrue(r.pairing.inProgress, "確認を待つ間は途中")
        r.pairing.confirmPC()
        XCTAssertTrue(r.pairing.inProgress, "接続中は途中")
        r.pairing.cancel()
        XCTAssertFalse(r.pairing.inProgress)
    }

    /// 6桁の画面を出している間は、途中（inProgress）で、QR を始められない
    @MainActor func testSixDigitsAreInProgressAndBlockBegin() async throws {
        let r = Rig()
        _ = try await driveToSixDigits(r)
        XCTAssertTrue(r.pairing.inProgress)
        XCTAssertFalse(r.pairing.canBegin)
        r.pairing.begin()
        XCTAssertEqual(r.qr.prepareCalls, 1, "途中では、もう一度始めない")
    }

    /// 同じ QR で文字が2回届いても、確認は1回だけ（2回目は捨てる）
    @MainActor func testRepeatedQRTextIsAcceptedOnce() async throws {
        let r = Rig()
        r.pairing.begin()
        try await waitUntil { r.pairing.step.isScanning }
        r.qr.deliver(qrJSON())
        r.qr.deliver(qrJSON(name: "PC Z"))
        XCTAssertEqual(r.pairing.step, .confirmPC(name: "PC A", fingerprint: pcFingerprint(bridge: b64(32, 2)) ?? ""))
        XCTAssertEqual(r.qr.stops, 1)
    }

    /// 確認を閉じるとき: 「いいえ」を押した後の確認は、もう作らない（作った数は0のまま）
    @MainActor func testSweepAllOnSixDigitsSavesNothing() async throws {
        let r = Rig()
        _ = try await driveToSixDigits(r)
        r.pairing.sweep(.all)
        XCTAssertEqual(r.w.machines.stored.count, 0)
        XCTAssertEqual(r.pairing.step, .idle)
    }

    /// 読みの確認（inProgress）と鍵の表示: 作り直しの途中では、登録の途中は変わらず（取りに行かない）
    @MainActor func testKeyErrorDoesNotChangeStep() {
        let r = Rig()
        r.key.setResetFailure(.failed)
        r.settings.regenerateKey()
        XCTAssertEqual(r.pairing.step, .idle, "鍵の文は、登録の側の文に写さない")
    }

    /// 理由の数（画面が理由へ送る合図）: 理由（許可されない・失敗）に入るたびに進む。同じ理由で続けて失敗しても進む。読み取りの途中・成功・やめるでは進まない
    @MainActor func testReasonNumberCountsReasonsOnly() async throws {
        let r = Rig()
        XCTAssertEqual(r.pairing.reasonNumber, 0)
        r.qr.readiness = .denied
        r.pairing.begin()
        try await waitUntil { r.pairing.step == .cameraDenied }
        XCTAssertEqual(r.pairing.reasonNumber, 1, "許可されない → 1")
        r.pairing.begin()
        try await waitUntil { r.pairing.reasonNumber == 2 }
        XCTAssertEqual(r.pairing.reasonNumber, 2, "同じ理由で、もう1回失敗しても進む")
        r.qr.readiness = .ready
        r.pairing.begin()
        try await waitUntil { r.pairing.step.isScanning }
        XCTAssertEqual(r.pairing.reasonNumber, 2, "読み取りの途中では進まない")
        r.qr.deliver(qrJSON())
        XCTAssertEqual(r.pairing.reasonNumber, 2, "読み取りの成功では進まない")
        r.pairing.cancel()
        XCTAssertEqual(r.pairing.reasonNumber, 2, "やめるでは進まない")
    }

    /// 1度ずつのシナリオ: 同じ PC を2回登録しても、2回目のものだけが残る（一覧の置き換え）
    @MainActor func testSecondPairingReplacesSamePC() async throws {
        let r = Rig()
        let first = try await driveToSixDigits(r)
        first.emit(.message(pairedMessage()))
        try await waitUntil { r.pairing.step == .done }
        let firstId = r.w.machines.stored.first?.id
        XCTAssertNotNil(firstId)
        r.app.openAddMachine()
        let second = try await driveToSixDigits(r)
        second.emit(.message(pairedMessage()))
        try await waitUntil { r.pairing.step == .done && r.w.machines.stored.first?.id != firstId }
        XCTAssertEqual(r.w.machines.stored.count, 1, "同じ PC は1つにまとまる")
    }

    /// 失敗（PC の error）の後も、登録用の接続は閉じている（閉じずに残すと、次の登録と並ぶ）
    @MainActor func testPCErrorClosesRegistrationLink() async throws {
        let r = Rig()
        let link = try await driveToSixDigits(r)
        link.emit(.message(jmsg("error", ["message": .string("断った")])))
        try await waitUntil { if case .failed = r.pairing.step { return true }; return false }
        XCTAssertTrue(link.log.contains("close"), "PC の error の後も、登録用の接続を閉じる")
    }

    /// 失敗の文の後に、準備を待って（③ か やめる で）戻ると、文は .idle に戻る（途中でない失敗の文は残す、の例外）
    @MainActor func testFailedTextClearedWhenBeginWaitsAndCancelled() async throws {
        let r = Rig()
        r.pairing.begin()
        try await waitUntil { r.pairing.step.isScanning }
        r.qr.deliver("{")
        XCTAssertEqual(r.pairing.step, .failed("この QR は ikesu のペアリング用ではありません"))
        r.qr.holdNextPrepare = true
        r.pairing.begin()
        try await waitUntil { r.qr.prepareCalls == 2 }
        XCTAssertTrue(r.pairing.inProgress, "準備を待っている間は途中")
        r.pairing.cancel()
        XCTAssertEqual(r.pairing.step, .idle, "準備を待っていたので、失敗の文も消す")
        r.qr.releasePrepare(.ready)
        try await settleLong()
        XCTAssertEqual(r.qr.starts.count, 1, "やめた後の準備の返りは、読み取りを始めない")
    }

    /// 同じ（③）でも、準備を待つ間は失敗の文を .idle に戻す
    @MainActor func testFailedTextClearedBySweepWhileWaiting() async throws {
        let r = Rig()
        r.pairing.begin()
        try await waitUntil { r.pairing.step.isScanning }
        r.qr.deliver("{")
        r.qr.holdNextPrepare = true
        r.pairing.begin()
        try await waitUntil { r.qr.prepareCalls == 2 }
        r.pairing.sweep(.all)
        XCTAssertEqual(r.pairing.step, .idle)
        XCTAssertFalse(r.pairing.inProgress)
    }

    /// 途中でない失敗の文・完了の文は、やめる（cancel）でも残る（準備を待っていないので）
    @MainActor func testFailedTextKeptByCancelWhenNotWaiting() async throws {
        let r = Rig()
        r.pairing.begin()
        try await waitUntil { r.pairing.step.isScanning }
        r.qr.deliver("{")
        r.pairing.cancel()
        XCTAssertEqual(r.pairing.step, .failed("この QR は ikesu のペアリング用ではありません"))
        XCTAssertFalse(r.pairing.inProgress)
    }

    /// 終わった後（失敗・完了）は、途中ではない。画面のシートを払える
    @MainActor func testFinishedStatesAreNotInProgress() async throws {
        let r = Rig()
        r.pairing.begin()
        try await waitUntil { r.pairing.step.isScanning }
        r.qr.deliver("{")
        XCTAssertFalse(r.pairing.inProgress, "失敗は途中ではない")
        XCTAssertTrue(r.pairing.canBegin, "失敗の後は、もう一度始められる")
    }

    /// 外すの確認を、無い id で出そうとしても、何も出ない
    @MainActor func testAskRemoveWithUnknownIdDoesNothing() {
        let r = Rig()
        r.settings.askRemove(id: "nope")
        XCTAssertNil(r.settings.removal)
        XCTAssertNil(r.settings.error)
    }

    /// 確認を出していない「外す」は、何も消さない
    @MainActor func testConfirmRemoveWithoutPromptKeepsRows() {
        let r = Rig()
        r.settings.pasted(linkJSON())
        r.settings.confirmPasted()
        r.settings.confirmRemove()
        XCTAssertEqual(r.settings.rows.count, 1)
        XCTAssertEqual(r.w.machines.stored.count, 1)
        XCTAssertNil(r.settings.error)
    }

    /// 一覧の「つなぎ中」の状態の文の表（awaitingOperateOK は、顔と指紋で開く前の文）
    @MainActor func testStatusTextTableForAllStates() {
        XCTAssertEqual(ScreenModel.stateText(nil), "未接続")
        XCTAssertEqual(ScreenModel.stateText(.disconnected), "未接続")
        XCTAssertEqual(ScreenModel.stateText(.connecting), "未接続")
        XCTAssertEqual(ScreenModel.stateText(.headingsOnly), "顔と指紋で開く前")
        XCTAssertEqual(ScreenModel.stateText(.awaitingOperateOK), "顔と指紋で開く前")
        XCTAssertEqual(ScreenModel.stateText(.operable), "操作できる")
    }

    /// 完了の後に、同じ paired がもう一度届いても、保存は1回（登録の実体は放してある）
    @MainActor func testPairedArrivingTwiceSavesOnce() async throws {
        let r = Rig()
        let link = try await driveToSixDigits(r)
        link.emit(.message(pairedMessage()))
        try await waitUntil { r.pairing.step == .done }
        link.emit(.message(pairedMessage()))
        try await settleLong()
        XCTAssertEqual(r.w.machines.stored.count, 1, "2回目の paired では保存しない")
        XCTAssertEqual(r.pairing.step, .done)
    }

    /// 読み取り中でないときの「読めた」は、受けない（止めない・確認へ進まない）
    @MainActor func testScannedOutsideScanningIsIgnored() {
        let r = Rig()
        r.pairing.scanned(qrJSON())
        XCTAssertEqual(r.pairing.step, .idle)
        XCTAssertEqual(r.qr.stops, 0, "読み取りを始めていないので、止めもしない")
    }

    /// 保存された bridge が読めない時の一覧の指紋は、決まった文（落とさない）
    @MainActor func testUndecodableStoredBridgeShowsFallbackFingerprint() {
        var bad = machineOf("bad")
        bad.bridge = "!!"
        let r = Rig(machines: ManyMachines([bad]))
        r.app.machinesUnread = true
        r.app.reloadMachinesIfUnread()
        XCTAssertEqual(r.settings.rows.map { $0.fingerprint }, ["指紋を読めません"])
    }

    /// 「確かめてから送る」は既定で切。入れると保存され（1）、切れば 0 に戻って保存される（読む側も同じ値で見る）
    @MainActor func testVoiceConfirmDefaultsOffAndIsSaved() {
        let prefs = MemoryPrefs()
        let r = Rig(prefs: prefs)
        XCTAssertFalse(r.settings.voiceConfirmFirst)
        XCTAssertFalse(SettingsModel.savedVoiceConfirmFirst(prefs))
        r.settings.setVoiceConfirmFirst(true)
        XCTAssertTrue(r.settings.voiceConfirmFirst)
        XCTAssertEqual(prefs.double(SettingsModel.voiceConfirmFirstKey), 1)
        XCTAssertTrue(SettingsModel.savedVoiceConfirmFirst(prefs))
        r.settings.setVoiceConfirmFirst(false)
        XCTAssertEqual(prefs.double(SettingsModel.voiceConfirmFirstKey), 0)
        XCTAssertFalse(SettingsModel.savedVoiceConfirmFirst(prefs))
    }

}

/// 一瞬の間（他の Task に順を譲る）。起きないことを見る時だけ使う（待つ時間は決めない）
@MainActor fileprivate func settleLong() async throws {
    for _ in 0..<500 { await Task.yield() }
}
