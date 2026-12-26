import XCTest
import IkesuProtocol
import IkesuLink
@testable import IkesuFeatures

/// PC の一覧（登録し直し・保存の失敗・読めない一覧・選び直し・鍵の作り直しの失敗・E23・E27・置き換え）の試験。
/// ・M10。
final class MachineFlowTests: XCTestCase {
    // MARK: 道具（このファイルだけ）

    /// pcKey（room|bridge）が同じ登録。id だけが違う（同じ PC の登録し直し）
    @MainActor private func samePC(_ id: String, key: String) -> Machine {
        Machine(id: id, name: "PC \(id)", relay: "wss://relay.example", room: "room-\(key)", bridge: "bridge-\(key)", device: "dev", tag: "tag", permissions: [])
    }

    private func sentKinds(_ l: FakeLink) -> [String] { l.sent.map { $0["type"]?.stringValue ?? "?" } }

    /// 一覧の読み込みを、試行の回数で数える（失敗した試行も数える。FakeMachines は成功した分だけ記録する）
    private final class LoggedMachines: MachinePersisting {
        let inner: FakeMachines
        let rec: Recorder
        private(set) var tries = 0
        init(inner: FakeMachines, rec: Recorder) { self.inner = inner; self.rec = rec }
        func load() throws -> [Machine] {
            tries += 1
            rec.add("load-try")
            return try inner.load()
        }
        func save(_ machines: [Machine]) throws { try inner.save(machines) }
        func preserveUnreadable() throws { try inner.preserveUnreadable() }
    }

    /// 偽の一覧を通した AppModel（試行の数が見える）。鍵は作ってあり、署名は即座に返る
    @MainActor private func loggedApp() -> (AppModel, World, LoggedMachines) {
        let w = World()
        let lm = LoggedMachines(inner: w.machines, rec: w.rec)
        var d = w.deps()
        d.machines = lm
        let app = AppModel(d)
        try? w.key.reset()
        w.key.signing.setOutcome(.signed(Data([1])))
        return (app, w, lm)
    }

    /// 接続の作成の試行を数える（成功・失敗の両方）
    @MainActor private final class CountingLinks: LinkMaking {
        let inner: FakeLinks
        private(set) var attempts = 0
        init(_ inner: FakeLinks) { self.inner = inner }
        func makeLink(for machine: Machine) throws -> any RelayLinking {
            attempts += 1
            return try inner.makeLink(for: machine)
        }
        func makePairingLink(code: PairingCode, noisePrivateKey: Data) throws -> any RelayLinking {
            try inner.makePairingLink(code: code, noisePrivateKey: noisePrivateKey)
        }
    }

    /// 片付けの呼ばれた時の、一覧と判断待ちの状態を写す（片付けが呼ばれた時点で、まだ一覧に A があることを見る）
    @MainActor private final class PeekingSweeper: LockSweeping {
        weak var app: AppModel?
        let rec: Recorder
        private(set) var scopes: [SweepScope] = []
        private(set) var machinesAtCall: [[String]] = []
        private(set) var storeAtCall: [[String]] = []
        init(rec: Recorder) { self.rec = rec }
        func sweep(_ scope: SweepScope) {
            scopes.append(scope)
            machinesAtCall.append(app?.machines.map(\.id) ?? [])
            storeAtCall.append(app?.store.items.map(\.id) ?? [])
            rec.add("sweep:\(FakeSweeper.name(of: scope))")
        }
    }

    /// 判断待ちを1件、一覧に出す（snapshot を受けさせる）
    @MainActor private func snapshotWith(_ link: FakeLink, _ ids: [String]) {
        let items: [JSONValue] = ids.map { id in
            .object(["id": .string(id), "title": .string("題 \(id)"), "notify": .bool(true), "options": .array([.string("はい")])])
        }
        link.emit(.message(jmsg("snapshot", ["decisions": .array(items)])))
    }

    /// 判断待ちの回答を1つ送り中にする（snapshot → 下書き → submit）。送り先が操作できている必要がある
    @MainActor private func submittedAnswer(_ app: AppModel, _ link: FakeLink, _ decision: String) async throws {
        let remote = String(decision.split(separator: "~", maxSplits: 1).last ?? "")
        snapshotWith(link, [remote])
        try await waitFor { app.store.items.contains { $0.id == decision } }
        var d = Draft()
        d.options = ["はい"]
        app.answers.setDraft(d, for: decision)
        let item = try XCTUnwrap(app.store.items.first { $0.id == decision })
        XCTAssertNotNil(app.answers.submit(decision: item), "送れる状態で送り始める")
    }

    // MARK: M1 同じ PC を登録し直す

    /// A を見ている時: A の下書き・送信待ち・判断待ちが全部消え、a2 が末尾で見る PC になり、B は変わらず、接続は a2 の1回だけ。記録は save → 片付け → makeLink の順。
    @MainActor func testM1_reRegisterSamePCWhileViewingItRemovesOldAndMovesToNew() async throws {
        let (app, w) = startedApp()
        let sweeper = FakeSweeper(); sweeper.rec = w.rec
        app.register(sweeper)
        let a1 = try await addOperable(app, w, samePC("a1", key: "X"))
        let b = try await addOperable(app, w, machineOf("B"))
        XCTAssertEqual(app.screen.source, "a1", "最初に登録した PC を見ている")
        try await submittedAnswer(app, a1, "a1~d1")
        var draft = Draft(); draft.text = "下書き"
        app.answers.setDraft(draft, for: "a1~d2")   // 送っていない下書き（判断待ちは d2）
        snapshotWith(a1, ["d2"])
        try await waitFor { app.store.items.contains { $0.id == "a1~d2" } }
        app.answers.setDraft(draft, for: "a1~d2")
        XCTAssertEqual(app.answers.pendingCount, 1)
        let bSuppressed = app.connections.sources["B"]?.autoUnlockSuppressed
        let bAuth = app.connections.sources["B"]?.auth
        let madeBefore = w.links.made.count
        w.rec.add("MARK")

        try app.addMachine(samePC("a2", key: "X"))

        let log = w.rec.log
        let after = Array(log[(try XCTUnwrap(log.lastIndex(of: "MARK")) + 1)...])
        XCTAssertEqual(app.machines.map(\.id), ["B", "a2"], "a1 が無く、a2 が末尾")
        XCTAssertEqual(app.screen.source, "a2", "A を見ていたので、新しい登録を見続ける")
        XCTAssertEqual(app.answers.pendingCount, 0, "a1 の送信待ちが 0")
        XCTAssertEqual(app.answers.draft(for: "a1~d2"), Draft(), "a1 の下書きが無い")
        XCTAssertFalse(app.store.items.contains { $0.source == "a1" }, "store に a1 の判断待ちが無い")
        XCTAssertEqual(sweeper.scopes, [.machine(source: "a1", reason: .machineRemoved)], "偽の片付けは a1 の .machineRemoved で1回")
        XCTAssertTrue(a1.log.contains("close"), "a1 の接続が閉じている")
        XCTAssertEqual(app.connections.sources["B"]?.autoUnlockSuppressed, bSuppressed, "B の止めた印は変わらない")
        XCTAssertEqual(app.connections.sources["B"]?.auth, bAuth, "B の接続は変わらない")
        XCTAssertEqual(w.links.made.count, madeBefore + 1, "makeLink は a2 の1回だけ")
        XCTAssertEqual(after.filter { $0.hasPrefix("makeLink") }, ["makeLink:a2"])
        let save = try XCTUnwrap(after.firstIndex(of: "save"))
        let swept = try XCTUnwrap(after.firstIndex(of: "sweep:machine:a1:machineRemoved"))
        let made = try XCTUnwrap(after.firstIndex(of: "makeLink:a2"))
        XCTAssertLessThan(save, swept, "保存が片付けより先")
        XCTAssertLessThan(swept, made, "片付けの後に a2 の接続")
        _ = b
    }

    /// B を見ている時に A を登録し直す: 今見ている PC は B のまま。B の接続は作り直されない
    @MainActor func testM1_reRegisterWhileViewingOtherKeepsCurrentPC() async throws {
        let (app, w) = startedApp()
        let sweeper = FakeSweeper(); sweeper.rec = w.rec
        app.register(sweeper)
        _ = try await addOperable(app, w, samePC("a1", key: "X"))
        _ = try await addOperable(app, w, machineOf("B"))
        app.selectMachine(id: "B")
        XCTAssertEqual(app.screen.source, "B")
        let madeBefore = w.links.made.count
        try app.addMachine(samePC("a2", key: "X"))
        XCTAssertEqual(app.screen.source, "B", "B を見ている時は、B のまま")
        XCTAssertEqual(app.machines.map(\.id), ["B", "a2"])
        XCTAssertEqual(sweeper.scopes, [.machine(source: "a1", reason: .machineRemoved)])
        XCTAssertEqual(w.links.made.count, madeBefore + 1, "B の接続は作り直されず、a2 の1回だけ")
        XCTAssertEqual(app.connections.sources["B"]?.auth, .operable)
    }

    // MARK: M2 保存に失敗した時

    /// 保存が投げた: 登録も、削除も、何も変わらない（一覧・接続・下書き・送信待ち・見ている PC・片付け）。直して呼び直すと置き換わる
    @MainActor func testM2_saveFailureAddAndRemoveChangeNothingThenRetryReplaces() async throws {
        let (app, w) = startedApp()
        let sweeper = FakeSweeper(); sweeper.rec = w.rec
        app.register(sweeper)
        let a1 = try await addOperable(app, w, samePC("a1", key: "X"))
        _ = try await addOperable(app, w, machineOf("B"))
        try await submittedAnswer(app, a1, "a1~d1")
        var draft = Draft(); draft.text = "残す下書き"
        app.answers.setDraft(draft, for: "a1~d1")
        let madeBefore = w.links.made.count
        w.machines.setFails(save: true)

        XCTAssertThrowsError(try app.addMachine(samePC("a2", key: "X")))
        XCTAssertEqual(app.machines.map(\.id), ["a1", "B"], "一覧は a1 のまま")
        XCTAssertEqual(w.links.made.count, madeBefore, "接続は増えない")
        XCTAssertEqual(app.connections.sources["a1"]?.auth, .operable, "a1 の接続が開いたまま")
        XCTAssertEqual(app.answers.draft(for: "a1~d1").text, "残す下書き")
        XCTAssertEqual(app.answers.pendingCount, 1, "結果待ちの回答が残る")
        XCTAssertEqual(app.screen.source, "a1")
        XCTAssertTrue(sweeper.scopes.isEmpty, "登録された片付けは1回も呼ばれない")

        XCTAssertThrowsError(try app.removeMachine(id: "a1"))
        XCTAssertEqual(app.machines.map(\.id), ["a1", "B"], "削除も失敗した時は変わらない")
        XCTAssertTrue(sweeper.scopes.isEmpty)

        w.machines.setFails(save: false)   // 直して、呼び直す
        try app.addMachine(samePC("a2", key: "X"))
        XCTAssertEqual(app.machines.map(\.id), ["B", "a2"], "直した後は置き換わる")
        XCTAssertEqual(sweeper.scopes, [.machine(source: "a1", reason: .machineRemoved)])
    }

    // MARK: M3 一覧を読めない時

    /// 読み直し: 起動で読めない → 前面に戻るたびに読み直す（まだ読めない間は帯が残る）→ 読めたら一覧と接続が入り、帯が消える。読めた後の前面では読まない
    @MainActor func testM3_unreadableListRereadOnActiveUntilReadable() async throws {
        let (app, w, lm) = loggedApp()
        try w.machines.save([machineOf("A")])
        w.machines.setFails(load: true)
        app.start()
        XCTAssertTrue(app.machines.isEmpty)
        XCTAssertEqual(app.ui.banner?.kind, .machineList)
        XCTAssertEqual(app.ui.banner?.text, "PC の一覧を読めませんでした。設定で、PC を登録し直してください。")
        XCTAssertEqual(w.links.made.count, 0)
        await app.scenePhaseChanged(.inactive)
        await app.scenePhaseChanged(.active)   // .inactive → .active では読まない（ほかは何も始めない）
        XCTAssertEqual(lm.tries, 1, ".inactive → .active では読み直さない")
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.active)   // 裏から戻った: まだ読めない。読み直すが、帯は残る
        XCTAssertEqual(lm.tries, 2)
        XCTAssertEqual(app.ui.banner?.kind, .machineList)
        XCTAssertTrue(app.machines.isEmpty)
        w.machines.setFails(load: false)
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.active)   // 読めた: 一覧が入り、接続が作られ、帯が消える
        XCTAssertEqual(app.machines.map(\.id), ["A"])
        XCTAssertNil(app.ui.banner)
        try await waitFor { w.links.made.count == 1 }
        XCTAssertEqual(lm.tries, 3)
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.active)   // 読めた後の前面では、読まない
        XCTAssertEqual(lm.tries, 3, "読めた後は読み直さない")
    }

    /// 読めないまま足す: 先に読み直し（失敗）→ 保存されている物を上書きしないよう、コピーしてから保存する。記録は load → preserve → save の順。帯は消え、以後は読まない
    @MainActor func testM3_addWhileUnreadablePreservesThenSavesThenNoMoreReads() async throws {
        let (app, w, lm) = loggedApp()
        w.machines.setFails(load: true)
        app.start()
        w.rec.add("MARK")
        try app.addMachine(machineOf("N"))
        let log = w.rec.log
        let after = Array(log[(try XCTUnwrap(log.lastIndex(of: "MARK")) + 1)...])
        XCTAssertEqual(w.machines.preserved, 1)
        XCTAssertEqual(w.machines.stored.map(\.id), ["N"])
        XCTAssertNil(app.ui.banner, "保存できたので帯は消える")
        let loadAt = try XCTUnwrap(after.firstIndex(of: "load-try"))
        let preserveAt = try XCTUnwrap(after.firstIndex(of: "preserve"))
        let saveAt = try XCTUnwrap(after.firstIndex(of: "save"))
        XCTAssertLessThan(loadAt, preserveAt)
        XCTAssertLessThan(preserveAt, saveAt)
        let triesBefore = lm.tries
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.active)
        XCTAssertEqual(lm.tries, triesBefore, "保存できた後の前面では、読まない")
    }

    /// 読めないまま鍵を作り直す: 一覧が読めない間は、鍵を作り直さず、帯（一覧）が出たまま。読めるようになってから作り直すと、一覧に入って、自動の認証を止める
    @MainActor func testM3_regenerateKeyWhileUnreadableDoesNothingThenWorksWhenReadable() async throws {
        let w = World()
        try w.machines.save([machineOf("A")])
        let app = AppModel(w.deps())
        try? w.key.reset()
        let resets0 = w.key.resets
        w.machines.setFails(load: true)
        app.start()
        app.regenerateOperateKey()
        XCTAssertEqual(w.key.resets - resets0, 0, "読めない間は、鍵を作り直さない")
        XCTAssertEqual(app.ui.banner?.kind, .machineList)
        XCTAssertEqual(app.ui.banner?.text, "PC の一覧を読めませんでした。設定で、PC を登録し直してください。")
        XCTAssertNil(app.ui.keyError)
        w.machines.setFails(load: false)
        app.regenerateOperateKey()
        XCTAssertEqual(w.key.resets - resets0, 1)
        XCTAssertEqual(app.machines.map(\.id), ["A"], "一覧に A が入る")
        XCTAssertEqual(app.connections.sources["A"]?.autoUnlockSuppressed, true)
        XCTAssertNil(app.ui.keyError)
    }

    /// preserveUnreadable が投げる: 登録は失敗し、保存は呼ばれず、帯は残り、次の前面でまた読む
    @MainActor func testM3_preserveFailureMakesAddThrowAndRereadsOnActive() async throws {
        let (app, w, lm) = loggedApp()
        w.machines.setFails(load: true, preserve: true)
        app.start()
        XCTAssertThrowsError(try app.addMachine(machineOf("N")))
        XCTAssertTrue(w.machines.stored.isEmpty, "保存は呼ばれない")
        XCTAssertEqual(app.ui.banner?.kind, .machineList, "帯は残る")
        let tries = lm.tries
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.active)
        XCTAssertEqual(lm.tries, tries + 1, "次の前面でまた読む")
    }

    /// コピーの後で save が投げる: 登録は失敗し、帯は残り、次の前面でまた読む（空の一覧で読めた扱いにしない）
    @MainActor func testM3_saveFailureAfterCopyKeepsBannerAndRereadsOnActive() async throws {
        let (app, w, lm) = loggedApp()
        w.machines.setFails(load: true)
        app.start()
        w.machines.setFails(save: true)
        XCTAssertThrowsError(try app.addMachine(machineOf("N")))
        XCTAssertEqual(w.machines.preserved, 1, "コピーはできている")
        XCTAssertTrue(app.machines.isEmpty, "空の一覧で読めた扱いにしない")
        XCTAssertEqual(app.ui.banner?.kind, .machineList)
        let tries = lm.tries
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.active)
        XCTAssertEqual(lm.tries, tries + 1, "次の前面でまた読む")
    }

    /// 保存の直前に読めるようになっていた: 読めた一覧（A・B）に足して保存する。コピーはしない。A・B・C の接続が作られ、帯が消える
    @MainActor func testM3_readableAtSaveTimeKeepsExistingAndConnectsAll() async throws {
        let w = World()
        try w.machines.save([machineOf("A"), machineOf("B")])
        var d = w.deps()
        d.machines = LoggedMachines(inner: w.machines, rec: w.rec)
        let app = AppModel(d)
        try? w.key.reset()
        w.key.signing.setOutcome(.signed(Data([1])))
        w.machines.setFails(load: true)
        app.start()
        XCTAssertTrue(app.machines.isEmpty)
        w.machines.setFails(load: false)   // 保存の直前に読めるようになった
        w.rec.add("MARK")
        try app.addMachine(machineOf("C"))
        XCTAssertEqual(w.machines.stored.map(\.id), ["A", "B", "C"])
        XCTAssertEqual(w.machines.preserved, 0, "コピーはしない")
        XCTAssertNil(app.ui.banner)
        try await waitFor { w.rec.log.contains("makeLink:C") }
        let log = w.rec.log
        let after = Array(log[(try XCTUnwrap(log.lastIndex(of: "MARK")) + 1)...])
        XCTAssertEqual(after.filter { $0.hasPrefix("makeLink") }, ["makeLink:A", "makeLink:B", "makeLink:C"])
    }

    /// 読み直した一覧に同じ PC の古い登録（a1）がある: a2 を足すと a1 の接続は作られず、作られるのは B と a2 の2回
    @MainActor func testM3_rereadListWithOldRegistrationOfSamePCNeverConnectsOld() async throws {
        let w = World()
        try w.machines.save([samePC("a1", key: "X"), machineOf("B")])
        let app = AppModel(w.deps())
        try? w.key.reset()
        w.key.signing.setOutcome(.signed(Data([1])))
        w.machines.setFails(load: true)
        app.start()
        XCTAssertTrue(app.machines.isEmpty)
        w.machines.setFails(load: false)
        w.rec.add("MARK")
        try app.addMachine(samePC("a2", key: "X"))
        XCTAssertEqual(w.machines.stored.map(\.id), ["B", "a2"])
        try await waitFor { w.rec.log.filter { $0.hasPrefix("makeLink") }.count == 2 }
        let log = w.rec.log
        let after = Array(log[(try XCTUnwrap(log.lastIndex(of: "MARK")) + 1)...])
        XCTAssertEqual(after.filter { $0.hasPrefix("makeLink") }.sorted(), ["makeLink:B", "makeLink:a2"])
        XCTAssertFalse(after.contains("makeLink:a1"))
    }

    /// 同じ条件で save が投げる: 登録は失敗し、一覧は空のまま、接続は作られない。帯は残り、次の前面でまた読む
    @MainActor func testM3_saveFailureWhileRereadingMakesNoConnections() async throws {
        let (app, w, lm) = loggedApp()
        try w.machines.save([samePC("a1", key: "X"), machineOf("B")])
        w.machines.setFails(load: true)
        app.start()
        w.machines.setFails(load: false, save: true)
        XCTAssertThrowsError(try app.addMachine(samePC("a2", key: "X")))
        XCTAssertTrue(app.machines.isEmpty)
        XCTAssertEqual(w.links.made.count, 0, "接続は作られない")
        XCTAssertEqual(app.ui.banner?.kind, .machineList)
        let tries = lm.tries
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.active)
        XCTAssertEqual(lm.tries, tries + 1, "次の前面でまた読む")
    }

    // MARK: M4 removeMachine の順

    @MainActor func testM4_removeMachineOrderSaveThenSweepWhileStillListedThenClose() async throws {
        let (app, w) = startedApp()
        let peek = PeekingSweeper(rec: w.rec)
        peek.app = app
        app.register(peek)
        let a = try await addOperable(app, w, machineOf("A"))
        _ = try await addOperable(app, w, machineOf("B"))
        w.rec.add("MARK")
        try app.removeMachine(id: "A")
        let log = w.rec.log
        let after = Array(log[(try XCTUnwrap(log.lastIndex(of: "MARK")) + 1)...])
        let save = try XCTUnwrap(after.firstIndex(of: "save"))
        let swept = try XCTUnwrap(after.firstIndex(of: "sweep:machine:A:machineRemoved"))
        XCTAssertLessThan(save, swept, "保存の後に片付ける")
        XCTAssertEqual(after.filter { $0.hasPrefix("sweep:") }.count, 1, "片付けは1回")
        XCTAssertEqual(peek.machinesAtCall, [["A", "B"]], "片付けが呼ばれた時点で、一覧にまだ A がある")
        XCTAssertEqual(peek.scopes, [.machine(source: "A", reason: .machineRemoved)])
        XCTAssertTrue(a.log.contains("close"), "消えた PC の接続を閉じる")
        XCTAssertFalse(a.log.contains { $0.hasPrefix("shutdown") }, "shutdown は呼ばれない")
        XCTAssertFalse(app.store.items.contains { $0.source == "A" }, "終わった時、A の判断待ちが無い")
        XCTAssertEqual(app.screen.source, "B", "今見ている PC が選び直されている")
        XCTAssertEqual(w.machines.stored.map(\.id), ["B"])
    }

    // MARK: M5 今見ている PC の知らせと選び直す順

    @MainActor func testM5_selectionObserverFiresOnlyWhenPCChanges() async throws {
        let (app, w) = startedApp()
        let sel = FakeSelection(); sel.rec = w.rec
        app.register(selection: sel)
        try app.addMachine(machineOf("A"))
        try app.addMachine(machineOf("B"))
        XCTAssertEqual(app.screen.source, "A")
        XCTAssertEqual(sel.seen, ["A"], "最初の PC は nil から A に替わった時に1回")
        app.selectMachine(id: "B")
        XCTAssertEqual(sel.seen, ["A", "B"], "替わった時に1回")
        app.selectMachine(id: "B")
        XCTAssertEqual(sel.seen, ["A", "B"], "同じ PC を選んでも呼ばれない")
    }

    @MainActor func testM5_removingLastMachineNotifiesNilAndClearsSource() async throws {
        let (app, w) = startedApp()
        let sel = FakeSelection(); sel.rec = w.rec
        app.register(selection: sel)
        try app.addMachine(machineOf("A"))
        try app.removeMachine(id: "A")
        XCTAssertEqual(sel.seen.map { $0 ?? "nil" }, ["A", "nil"], "最初に A、消えたら nil")
        XCTAssertNil(app.screen.source)
    }

    /// 選び直す順（B13）: 今見ている C を消す → つながって操作できる B。A は切れている
    @MainActor func testM5_removeCurrentPrefersOperableOverDisconnected() async throws {
        let (app, w) = startedApp()
        try app.addMachine(machineOf("A"))
        let aLink = w.links.made[0]
        _ = try await addOperable(app, w, machineOf("B"))
        _ = try await addHandshaken(app, w, machineOf("C"))
        aLink.finish(LinkClose(kind: .timeout))
        try await waitFor { app.connections.sources["A"]?.auth == .disconnected }
        app.selectMachine(id: "C")
        try app.removeMachine(id: "C")
        XCTAssertEqual(app.screen.source, "B")
    }

    @MainActor func testM5_removeCurrentWithAllDisconnectedPicksFirstInList() async throws {
        let (app, w) = startedApp()
        try app.addMachine(machineOf("A"))
        let aLink = w.links.made[0]
        let bLink = try await addHandshaken(app, w, machineOf("B"))
        _ = try await addHandshaken(app, w, machineOf("C"))
        aLink.finish(LinkClose(kind: .timeout))
        bLink.finish(LinkClose(kind: .timeout))
        try await waitFor { app.connections.sources["B"]?.auth == .disconnected }
        app.selectMachine(id: "C")
        try app.removeMachine(id: "C")
        XCTAssertEqual(app.screen.source, "A", "一覧の最初")
    }

    @MainActor func testM5_removeCurrentPrefersConnectedLockedOverDisconnected() async throws {
        let (app, w) = startedApp()
        try app.addMachine(machineOf("A"))
        let aLink = w.links.made[0]
        _ = try await addHandshaken(app, w, machineOf("B"))   // つながっているが鍵（見出しだけ）
        _ = try await addHandshaken(app, w, machineOf("C"))
        aLink.finish(LinkClose(kind: .timeout))
        try await waitFor { app.connections.sources["A"]?.auth == .disconnected }
        app.selectMachine(id: "C")
        try app.removeMachine(id: "C")
        XCTAssertEqual(app.screen.source, "B")
    }

    // MARK: M6 鍵を作れなかった

    /// 作れなかった: 接続が無くなり（各 PC の auth が .disconnected）、本文が無く、ui.keyError が入る。前面へ戻っても・回線が戻っても、接続は作られない
    @MainActor func testM6_failedResetLeavesNoConnectionsBodiesOrNewLinks() async throws {
        let (app, w) = startedApp()
        _ = try await addOperable(app, w, machineOf("A"))
        _ = try await addOperable(app, w, machineOf("B"))
        w.key.setFailures(publicSPKI: nil, reset: .failed)
        app.regenerateOperateKey()
        XCTAssertEqual(app.connections.sources["A"]?.auth, .disconnected)
        XCTAssertEqual(app.connections.sources["B"]?.auth, .disconnected)
        XCTAssertFalse(app.connections.canReadBody(source: "A"))
        XCTAssertEqual(app.ui.keyError, "鍵を作れませんでした。もう一度")
        let madeBefore = w.links.made.count
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.active)
        w.path.emit(false)
        w.path.emit(true)
        await w.clock.settle()
        XCTAssertEqual(w.links.made.count, madeBefore, "鍵が作れない間は、どの接続も作らない")
    }

    /// 直すと PC ごとに1つつながり、ui.keyError が消える
    @MainActor func testM6_fixedResetConnectsEachPCOnceAndClearsKeyError() async throws {
        let (app, w) = startedApp()
        _ = try await addOperable(app, w, machineOf("A"))
        _ = try await addOperable(app, w, machineOf("B"))
        w.key.setFailures(publicSPKI: nil, reset: .failed)
        app.regenerateOperateKey()
        w.rec.add("MARK")
        w.key.setFailures(publicSPKI: nil, reset: nil)
        app.regenerateOperateKey()
        XCTAssertNil(app.ui.keyError)
        try await waitFor { w.links.made.count == 4 }
        let log = w.rec.log
        let after = Array(log[(try XCTUnwrap(log.lastIndex(of: "MARK")) + 1)...])
        XCTAssertEqual(after.filter { $0 == "makeLink:A" }.count, 1, "A は1つ")
        XCTAssertEqual(after.filter { $0 == "makeLink:B" }.count, 1, "B は1つ")
    }

    /// 前の作り直しの帯を残さない: 作り直しに成功して帯（.key）が出た後で、失敗すると、帯は残らず、keyError に文が入る
    @MainActor func testM6_failureAfterSuccessLeavesNoOldKeyBanner() async throws {
        let (app, w) = startedApp()
        app.regenerateOperateKey()
        XCTAssertEqual(app.ui.banner?.kind, .key)
        w.key.setFailures(publicSPKI: nil, reset: .failed)
        app.regenerateOperateKey()
        XCTAssertNil(app.ui.banner, "前の帯は消えている")
        XCTAssertEqual(app.ui.keyError, "鍵を作れませんでした。もう一度")
    }

    /// 鍵が無い時に作り直す: 鍵を作り、鍵が有るようになり、keyError は nil
    @MainActor func testM6_regenerateWithoutKeyCreatesIt() async throws {
        let (app, w) = startedApp(key: false)
        XCTAssertFalse(w.key.exists)
        app.regenerateOperateKey()
        XCTAssertEqual(w.key.resets, 1)
        XCTAssertTrue(w.key.exists)
        XCTAssertNil(app.ui.keyError)
    }

    /// 失敗の後に足した PC も、次の作り直しで自動の認証を止める
    @MainActor func testM6_machineAddedAfterFailureIsSuppressedByNextRegenerate() async throws {
        let (app, w) = startedApp()
        w.key.setFailures(publicSPKI: nil, reset: .failed)
        app.regenerateOperateKey()
        try app.addMachine(machineOf("A"))
        w.key.setFailures(publicSPKI: nil, reset: nil)
        app.regenerateOperateKey()
        XCTAssertEqual(app.connections.sources["A"]?.autoUnlockSuppressed, true)
    }

    /// reset() が呼ばれた時点で、変更の前に生きていた接続は閉じ終わっている（見る所は偽の鍵の reset の中）
    @MainActor func testM6_connectionsAreClosedBeforeKeyResetRuns() async throws {
        let w = World()
        let probe = ProbeKey(inner: w.key)
        var d = w.deps()
        d.operateKey = probe
        let app = AppModel(d)
        try? w.key.reset()
        w.key.signing.setOutcome(.signed(Data([1])))
        app.start()
        _ = try await addOperable(app, w, machineOf("A"))
        let gen = app.connections.sources["A"]?.generation ?? -1
        let a = w.links.made[0]
        var seen: (closed: Bool, auth: AuthState?, sendOK: Bool)?
        probe.beforeReset = {
            seen = (a.log.contains("close"), app.connections.sources["A"]?.auth,
                    app.connections.send(jmsg("ping"), to: "A", generation: gen))
        }
        app.regenerateOperateKey()
        let s = try XCTUnwrap(seen)
        XCTAssertTrue(s.closed, "reset の前に、生きていた接続が閉じている")
        XCTAssertEqual(s.auth, .disconnected)
        XCTAssertFalse(s.sendOK, "その接続への送信は false")
    }

    // MARK: M7 E23

    /// 4つの状態の接続が全部閉じ直され、片付けが PC ごとに1回、全部の autoUnlockSuppressed が true、握手しても sign は増えない
    @MainActor func testM7_regenerateClosesAllStatesSweepsEachPCOnceSuppressesAll() async throws {
        let (app, w) = startedApp()
        let sweeper = FakeSweeper(); sweeper.rec = w.rec
        app.register(sweeper)
        let a = try await addOperable(app, w, machineOf("A"))   // 操作できる
        app.connections.suppressAutoUnlock(source: "B")
        let b = try await addHandshaken(app, w, machineOf("B"))   // 見出しだけ（止めている）
        _ = try await addHandshaken(app, w, machineOf("C"))
        let c = w.links.made[2]
        _ = c
        // 出す所: 見ている A の画面を1つ開く
        let t = FakeTerminal(w.rec)
        app.attachTerminal(t)
        t.onSize?(80, 24)
        try await waitFor { sentKinds(a).contains("screen_open") }
        a.emit(.message(jmsg("screen_opened", ["screen": .int(1), "terminal_reply": .bool(false)])))
        try await waitFor { app.screen.screenId == 1 }
        let signs = w.key.signing.calls
        app.regenerateOperateKey()
        XCTAssertTrue(a.log.contains("close") && b.log.contains("close") && c.log.contains("close"), "全部の接続が閉じ直される")
        XCTAssertNil(app.screen.screenId, "画面が消える")
        for id in ["A", "B", "C"] {
            XCTAssertFalse(app.connections.canReadBody(source: id), "\(id) の本文が無い")
            XCTAssertEqual(app.connections.sources[id]?.autoUnlockSuppressed, true, "\(id) は止められている")
            XCTAssertEqual(sweeper.scopes.filter { $0 == .machine(source: id, reason: .keyRegenerated) }.count, 1, "\(id) の片付けは1回")
        }
        XCTAssertEqual(sweeper.scopes.count, 3)
        // 握手しても、止められているので署名は増えない
        let newLinks = Array(w.links.made.suffix(3))
        for l in newLinks { l.emit(.ready(handshakeHash: Data(repeating: 4, count: 64))) }
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, signs, "握手しても sign は 0回増える")
    }

    /// つなぎ直しが E27 になった時の帯: 送信中の回答を持つ PC で、作り直しのつなぎ直しが失敗すると、送信中の回答の文の帯になる（鍵の文ではない）
    @MainActor func testM7_reconnectFailureAfterRegenerateShowsAnswerBanner() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("A"))
        try await submittedAnswer(app, a, "A~d1")
        XCTAssertEqual(app.answers.pendingCount, 1)
        w.links.makeError = FakeFailure()
        app.regenerateOperateKey()
        XCTAssertEqual(app.answers.pendingCount, 0)
        XCTAssertEqual(app.ui.banner?.text, "送信中だった回答が PC に届いたか分かりません。PC で確かめてください")
        XCTAssertNotEqual(app.ui.banner?.kind, .key)
        XCTAssertEqual(app.ui.banner?.kind, .answer)
    }

    // MARK: M8 E27 の中身と、試し直し

    /// E27 の PC: auth が .disconnected、lastClose が .setupFailed、lastError に理由、本文が残らない。ほかの PC は操作できる
    @MainActor func testM8_E27SetsDisconnectedLastCloseErrorDropsBody() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("A"))
        _ = try await addOperable(app, w, machineOf("B"))
        w.links.makeError = FakeFailure()
        a.finish(LinkClose(kind: .timeout))   // 見ている A が切れる
        try await waitFor { app.connections.sources["A"]?.auth == .disconnected }
        w.path.emit(false)
        w.path.emit(true)   // つなぎ直し（作れない）
        try await waitFor { app.connections.sources["A"]?.lastClose == .setupFailed }
        XCTAssertEqual(app.connections.sources["A"]?.auth, .disconnected)
        XCTAssertEqual(app.connections.sources["A"]?.lastError, String(describing: FakeFailure()))
        XCTAssertFalse(app.connections.canReadBody(source: "A"))
        XCTAssertEqual(app.connections.sources["B"]?.auth, .operable, "ほかの PC は操作できる")
    }

    /// 送った時の中身も残らない: 送信待ちの回答がある PC が切れ、つなぎ直しが失敗すると、送信待ちも下書きも捨て、帯の文が出る。原因を直して認証が通っても、答えは1通も出ない
    @MainActor func testM8_E27DropsSubmittedAnswerDraftAndNeverResends() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("A"))
        try await submittedAnswer(app, a, "A~d1")
        var draft = Draft(); draft.text = "消える下書き"
        app.answers.setDraft(draft, for: "A~d2")
        // 判断待ちの無い snapshot（送信待ちの中身は残る）→ 切れる → つなぎ直しが失敗
        snapshotWith(a, [])
        try await waitFor { app.store.items.isEmpty }
        XCTAssertNotNil(app.answers.submittedDecision(for: "A~d1"))
        a.finish(LinkClose(kind: .timeout))
        try await waitFor { app.connections.sources["A"]?.auth == .disconnected }
        w.links.makeError = FakeFailure()
        w.path.emit(false)
        w.path.emit(true)
        try await waitFor { app.ui.banner != nil }
        XCTAssertNil(app.answers.submittedDecision(for: "A~d1"))
        XCTAssertEqual(app.answers.pendingCount, 0, "送信待ちも捨てる")
        XCTAssertEqual(app.answers.draft(for: "A~d2"), Draft(), "下書きも無い")
        XCTAssertEqual(app.ui.banner?.text, "送信中だった回答が PC に届いたか分かりません。PC で確かめてください")
        // 原因を直して認証が通っても、答えは送り直さない
        w.links.makeError = nil
        app.connections.connectDisconnected()
        try await waitFor { w.links.made.count > 0 && w.links.made.last?.log.contains("start") == true }
        let again = try XCTUnwrap(w.links.made.last)
        again.emit(.ready(handshakeHash: Data(repeating: 8, count: 64)))
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly || app.connections.sources["A"]?.auth == .awaitingOperateOK }
        await w.clock.settle()
        XCTAssertFalse(sentKinds(again).contains("answer"), "答えは1通も出ない")
    }

    /// 送信待ちが無い E27 では、帯は出ない（送った中身が無いので、文は出さない）
    @MainActor func testM8_E27WithoutPendingShowsNoAnswerBanner() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("A"))
        w.links.makeError = FakeFailure()
        a.finish(LinkClose(kind: .timeout))
        try await waitFor { app.connections.sources["A"]?.auth == .disconnected }
        w.path.emit(false)
        w.path.emit(true)
        try await waitFor { app.connections.sources["A"]?.lastClose == .setupFailed }
        XCTAssertNil(app.ui.banner)
    }

    /// ③ の後の E27: 送信中に裏へ回って（再接続待ちで残る）、前面へ戻ると、つなぎ直しが失敗する → 待ちは 0、帯は送信の文。もう一度裏→前面で失敗しても、帯は出し直さない
    @MainActor func testM8_E27AfterBackgroundShowsBannerOnceAndNotAgain() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("A"))
        try await submittedAnswer(app, a, "A~d1")
        await app.scenePhaseChanged(.background)
        XCTAssertEqual(app.answers.pendingCount, 1, "裏へ回った時は、送信待ちが再接続待ちで残る")
        w.links.makeError = FakeFailure()
        await app.scenePhaseChanged(.active)
        try await waitFor { app.ui.banner != nil }
        XCTAssertEqual(app.answers.pendingCount, 0)
        XCTAssertEqual(app.ui.banner?.text, "送信中だった回答が PC に届いたか分かりません。PC で確かめてください")
        app.dismissBanner()
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.active)
        await w.clock.settle()
        XCTAssertNil(app.ui.banner, "2回目の E27 では、帯を出し直さない")
    }

    /// E20・E27 の PC は、.inactive → .active を3回くり返しても、接続を作らない（試し直さない）
    @MainActor func testM8_E27PCNotRetriedByInactiveActiveRepeats() async throws {
        let w = World()
        let counting = CountingLinks(w.links)
        var d = w.deps()
        d.links = counting
        let app = AppModel(d)
        try? w.key.reset()
        w.key.signing.setOutcome(.signed(Data([1])))
        app.start()
        w.links.makeError = FakeFailure()
        try app.addMachine(machineOf("A"))   // E27（作れない）
        let after = counting.attempts
        for _ in 0..<3 {
            await app.scenePhaseChanged(.inactive)
            await app.scenePhaseChanged(.active)
        }
        await w.clock.settle()
        XCTAssertEqual(counting.attempts, after, ".inactive → .active の3回で、試さない")
        XCTAssertEqual(app.connections.sources["A"]?.lastClose, .setupFailed)
    }

    /// 裏から戻ると、E27 の PC は1回だけ試す（作れなければ、また E27 のまま）
    @MainActor func testM8_E27PCRetriedOnceAfterBackgroundReturn() async throws {
        let w = World()
        let counting = CountingLinks(w.links)
        var d = w.deps()
        d.links = counting
        let app = AppModel(d)
        try? w.key.reset()
        w.key.signing.setOutcome(.signed(Data([1])))
        app.start()
        w.links.makeError = FakeFailure()
        try app.addMachine(machineOf("A"))
        let before = counting.attempts
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.active)
        await w.clock.settle()
        XCTAssertEqual(counting.attempts, before + 1, "裏から戻ると、1回だけ試す")
    }

    /// 取り消しの印は、握手まで立つ: 取り消された PC（E20）→ 裏 → 前面 → つなぎ直しが応答の期限で終わる → 鍵の作り直しが成功 → makeLink は増えない
    @MainActor func testM8_revokedMarkStaysUntilHandshakeAcrossRegenerate() async throws {
        let w = World()
        let counting = CountingLinks(w.links)
        var d = w.deps()
        d.links = counting
        let app = AppModel(d)
        try? w.key.reset()
        w.key.signing.setOutcome(.signed(Data([1])))
        app.start()
        let a = try await addOperable(app, w, machineOf("A"))
        a.finish(LinkClose(kind: .revoked))   // E20
        try await waitFor { app.connections.sources["A"]?.auth == .disconnected }
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.active)
        await w.clock.settle()
        let made = counting.attempts
        app.regenerateOperateKey()
        await w.clock.settle()
        XCTAssertEqual(counting.attempts, made, "取り消しの PC は、作り直しでも勝手に作り直さない（握手まで印が残る）")
    }

    // MARK: M9 置き場の掃除

    /// 24時間を過ぎた物だけ、1時間の掃除で消える。前面へ戻った時の掃除でも、期限切れだけが消える（待ちの時計 clock と、期限の時刻 now は別の物）
    @MainActor func testM9_expiredMediaRemovedOnlyByDeadlineOnHourlyAndActive() async throws {
        let w = World()
        var clockBox = Date(timeIntervalSince1970: 1_000_000)
        var d = w.deps()
        let nowBox = NowBox(clockBox)
        d.now = { nowBox.value }
        let app = AppModel(d)
        try? w.key.reset()
        // 期限内の材料 X（t0）・Y（t0 + 1時間）を置く
        let x = try putMedia(app, id: "X", at: clockBox, nowBox: nowBox)
        clockBox = clockBox.addingTimeInterval(3600)
        let y = try putMedia(app, id: "Y", at: clockBox, nowBox: nowBox)
        XCTAssertTrue(FileManager.default.fileExists(atPath: x.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: y.path))
        app.start()   // 起動の掃除では、どちらも残る
        XCTAssertTrue(FileManager.default.fileExists(atPath: x.path), "起動の掃除では、期限内の X は残る")
        XCTAssertTrue(FileManager.default.fileExists(atPath: y.path), "起動の掃除では、期限内の Y は残る")
        try await w.clock.untilWaiting(1)   // start の後は、1時間ごとの掃除の待ちが1つ
        // X だけが24時間を過ぎる（X は t0 + 24時間、Y は t0 + 25時間）
        nowBox.value = Date(timeIntervalSince1970: 1_000_000).addingTimeInterval(24 * 3600 + 1)
        w.clock.advance(by: .seconds(3600))
        try await until { !FileManager.default.fileExists(atPath: x.path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: x.path), "1時間の掃除で、期限を過ぎた X は消える")
        XCTAssertTrue(FileManager.default.fileExists(atPath: y.path), "期限内の Y は残る")
        // Y も過ぎる。前面へ戻った時の掃除で、Y が消える
        nowBox.value = Date(timeIntervalSince1970: 1_000_000).addingTimeInterval(25 * 3600 + 1)
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.active)
        XCTAssertFalse(FileManager.default.fileExists(atPath: y.path), "前面へ戻った時の掃除で、期限切れの Y が消える")
    }

    /// start() の後、共有の写しの置き場（share/）の下は空（前の起動の分を消す）。前面に戻っても、置いてある写しは残る
    @MainActor func testM9_startEmptiesShareAndActiveKeepsCopies() async throws {
        let w = World()
        let app = AppModel(w.deps())
        try? w.key.reset()
        let t0 = Date()
        _ = try putMedia(app, id: "Z", at: t0, nowBox: NowBox(t0))
        let share = w.mediaRoot.appendingPathComponent("share", isDirectory: true)
        let leftover = share.appendingPathComponent("old", isDirectory: true)
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
        try Data([9]).write(to: leftover.appendingPathComponent("leftover.bin"))
        app.start()
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: share.path)) ?? []
        XCTAssertEqual(remaining, [], "start() の後、share/ の下は空")
        let copy = try XCTUnwrap(try app.mediaStore.exportCopy(id: "Z"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.active)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path), "前面に戻っても、置いてある写しは残る")
    }

    // MARK: M10 start と sceneAttached を2回

    /// start() の2回目は何もしない: 経路の監視は1回、一覧は1回だけ読む、接続は増えない
    @MainActor func testM10_startTwiceStartsPathOnceLoadsOnceAndConnectsNothingNew() async throws {
        let (app, w) = startedApp()
        try app.addMachine(machineOf("A"))
        try await waitFor { w.links.made.count == 1 }
        let loads = w.rec.log.filter { $0 == "load" }.count
        app.start()
        app.start()
        XCTAssertEqual(w.path.starts, 1, "経路の監視は1回")
        XCTAssertEqual(w.rec.log.filter { $0 == "load" }.count, loads, "一覧は読み直さない")
        XCTAssertEqual(w.links.made.count, 1, "接続は増えない")
    }

    /// sceneAttached は呼ぶたびに、渡された収録の値で覆いを決め直す
    @MainActor func testM10_sceneAttachedTwiceRedecidesCover() async throws {
        let (app, w) = startedApp()
        app.sceneAttached(capture: .unknown)
        XCTAssertTrue(app.covered, "前面でない間は覆う")
        await app.scenePhaseChanged(.active)
        XCTAssertTrue(app.covered, "収録の状態が分からない間は覆う")
        app.sceneAttached(capture: .inactive)
        XCTAssertFalse(app.covered, "前面で、収録中でないと分かったら外す")
        XCTAssertFalse(w.cover.isShown)
        app.sceneAttached(capture: .active)
        XCTAssertTrue(app.covered, "収録中になったら覆う（2回目の sceneAttached で決め直す）")
        XCTAssertEqual(w.cover.isShown, true)
    }


    // MARK: M8 の送り直し（取り込み後の確認）

    /// 送り先の接続を、PC ごとに失敗させられる接続の作り手（ほかは FakeLinks と同じ）
    @MainActor private final class FailingFor: LinkMaking {
        let inner: FakeLinks
        var failing: Set<String> = []
        init(_ inner: FakeLinks) { self.inner = inner }
        func makeLink(for machine: Machine) throws -> any RelayLinking {
            if failing.contains(machine.id) { throw FakeFailure() }
            return try inner.makeLink(for: machine)
        }
        func makePairingLink(code: PairingCode, noisePrivateKey: Data) throws -> any RelayLinking {
            try inner.makePairingLink(code: code, noisePrivateKey: noisePrivateKey)
        }
    }

    /// A と B を操作できる状態にし、両方で回答を送り中にする
    @MainActor private func resendSetup() async throws -> (AppModel, World, FailingFor, FakeLink, FakeLink) {
        let w = World()
        let failing = FailingFor(w.links)
        var d = w.deps()
        d.links = failing
        let app = AppModel(d)
        try? w.key.reset()
        w.key.signing.setOutcome(.signed(Data([1])))
        app.start()
        let a = try await addOperable(app, w, machineOf("A"))
        let b = try await addOperable(app, w, machineOf("B"))
        try await submittedAnswer(app, a, "A~d1")
        try await submittedAnswer(app, b, "B~d1")
        return (app, w, failing, a, b)
    }

    /// 両方の接続を切り、A のつなぎ直しだけ失敗させる。B は握手と operate_ok の後に、回答を1通送り直す。A の分は、確認待ちでも出ない
    @MainActor private func resendScenario(_ app: AppModel, _ w: World, _ failing: FailingFor, _ a: FakeLink, _ b: FakeLink, unknownForA: Bool) async throws {
        if unknownForA {
            let seq = try XCTUnwrap(a.sent.first { $0["type"]?.stringValue == "answer" }?["sequence"]?.stringValue)
            a.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("unknown")])))
            await w.clock.settle()
            XCTAssertEqual(app.answers.pendingCount, 2, "確認待ちは、まだ残っている")
        }
        a.finish(LinkClose(kind: .timeout))
        b.finish(LinkClose(kind: .timeout))
        try await waitFor { app.connections.sources["A"]?.auth == .disconnected && app.connections.sources["B"]?.auth == .disconnected }
        failing.failing = ["A"]
        w.path.emit(false)
        w.path.emit(true)
        try await waitFor { app.ui.banner != nil }
        XCTAssertEqual(app.ui.banner?.text, "送信中だった回答が PC に届いたか分かりません。PC で確かめてください")
        XCTAssertEqual(app.answers.pendingCount, 1, "A の分は捨て、B の分だけ残る")
        XCTAssertNil(app.answers.submittedDecision(for: "A~d1"))
        XCTAssertNotNil(app.answers.submittedDecision(for: "B~d1"))
        try await waitFor { w.links.made.count == 3 }   // 作れたのは B の新しい接続だけ（A は失敗）
        let b2 = w.links.made[2]
        b2.emit(.ready(handshakeHash: Data(repeating: 6, count: 64)))
        try await waitFor { app.connections.sources["B"]?.auth == .headingsOnly || app.connections.sources["B"]?.auth == .awaitingOperateOK }
        app.unlockTapped()   // B の認証を出す（握手だけでは出ない）
        try await waitFor { sentKinds(b2).contains("operate") }
        b2.emit(.message(jmsg("operate_ok")))
        try await waitFor { app.connections.sources["B"]?.auth == .operable }
        try await waitFor { sentKinds(b2).contains("answer") }
        await w.clock.settle()
        XCTAssertEqual(sentKinds(b2).filter { $0 == "answer" }.count, 1, "B の回答はちょうど1通")
        XCTAssertEqual(w.links.made.count, 3, "A の接続は作られない")
        XCTAssertEqual(sentKinds(a).filter { $0 == "answer" }.count, 1, "A の回答は、最初の1通だけ")
    }

    @MainActor func testM8_resendSurvivingPCAnswerOnceWhenOtherPCLinkFails() async throws {
        let (app, w, failing, a, b) = try await resendSetup()
        try await resendScenario(app, w, failing, a, b, unknownForA: false)
        XCTAssertEqual(app.answers.pendingCount, 1, "送り直した後も、B の分は結果待ちの1件だけ")
    }

    @MainActor func testM8_resendSurvivingPCAnswerOnceWhenFailingPCAnswerIsUnknown() async throws {
        let (app, w, failing, a, b) = try await resendSetup()
        try await resendScenario(app, w, failing, a, b, unknownForA: true)
        XCTAssertEqual(app.answers.pendingCount, 1, "送り直した後も、B の分は結果待ちの1件だけ")
    }

}

/// 鍵の作り直しの前に、試験が差し込める偽の鍵（中身は FakeOperateKey）。reset が呼ばれた時に beforeReset を、MainActor で1回呼ぶ
private final class ProbeKey: OperateKeyProviding {
    let inner: FakeOperateKey
    var beforeReset: (@MainActor () -> Void)?
    init(inner: FakeOperateKey) { self.inner = inner }
    func publicSPKI() throws -> Data { try inner.publicSPKI() }
    func signer() -> any OperateSigning { inner.signer() }
    func reset() throws {
        let hook = beforeReset
        MainActor.assumeIsolated { hook?() }
        try inner.reset()
    }
    var exists: Bool { inner.exists }
    func existingSPKI() -> Data? { inner.existingSPKI() }
}

/// 偽の時刻の箱（SecureMediaStore・AppModel の期限が読む）
private final class NowBox {
    var value: Date
    init(_ value: Date) { self.value = value }
}

/// 材料（中身が1バイト）を1つ、置き場に置く。戻り値は中身のファイル
@MainActor private func putMedia(_ app: AppModel, id: String, at: Date, nowBox: NowBox) throws -> URL {
    nowBox.value = at
    let t = try app.mediaStore.openTemp(for: id)
    try t.handle.write(contentsOf: Data([1, 2, 3]))
    try t.handle.close()
    return try app.mediaStore.commit(id: id, name: "\(id).png", mime: "image/png", kind: "image")

}
