import XCTest
import Darwin
import IkesuProtocol
import IkesuFeatures
@testable import Ikesu

/// 本物のファイルで試す（一時フォルダに machines.json を置く。終わりに一時フォルダを消す）
@MainActor final class MachineFileStoreTests: XCTestCase {
    private var folder: URL!
    private var file: URL!

    override func setUp() async throws {
        folder = try makeTempFolder()
        file = folder.appendingPathComponent("machines.json")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private var store: MachineFileStore { MachineFileStore(url: file) }

    private func machine(_ id: String) -> Machine {
        Machine(id: id, name: "PC \(id)", relay: "wss://relay.example", room: "cm9vbQ", bridge: "YnJpZGdl",
                device: "ZGV2aWNl", tag: String(repeating: "a", count: 64), permissions: ["screen"])
    }

    private func write(_ text: String) throws {
        try Data(text.utf8).write(to: file)
    }

    /// 1. 投げる3つ（JSON でない・いちばん外が配列でない・空でない配列なのに1件も読めない）。ファイルは変わらない
    func testBrokenContentsThrowAndFileIsUnchanged() throws {
        let cases = ["{{{", "{}", #"[{"x":1}]"#]
        for text in cases {
            try write(text)
            XCTAssertThrowsError(try store.load(), "投げるべき: \(text)")
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), text, "ファイルを変えない: \(text)")
        }
    }

    /// 2. [] は正常な空（投げない）。ファイルが無いのも空
    func testEmptyArrayAndMissingFileLoadAsEmpty() throws {
        try write("[]")
        XCTAssertEqual(try store.load(), [])
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(try store.load(), [])
    }

    /// 3. 読める登録1つと、id の無い古い形の要素1つ → 読める1つだけ（投げない）。古い形だけ → 投げる
    func testPartiallyReadableListKeepsTheReadableOne() throws {
        let good = try JSONEncoder().encode(machine("A"))
        let goodText = String(decoding: good, as: UTF8.self)
        try write("[\(goodText),{\"name\":\"古い\",\"relay\":\"wss://old\"}]")
        let loaded = try store.load()
        XCTAssertEqual(loaded.map(\.id), ["A"])
    }

    func testOnlyOldShapeThrows() throws {
        try write(#"[{"name":"古い","relay":"wss://old"}]"#)
        XCTAssertThrowsError(try store.load())
    }

    /// 4. 退避の後に保存が失敗する → 投げ、元も退避も壊れた中身のまま、次の load がまた投げる
    func testSaveAfterPreserveFailureKeepsBothFilesAndNextLoadThrows() throws {
        let broken = "{{{"
        try write(broken)
        try store.preserveUnreadable()
        XCTAssertEqual(try String(contentsOf: store.unreadableURL, encoding: .utf8), broken)
        // 一時ファイルの名前の場所にフォルダを置いて、保存を失敗させる
        let blocker = file.appendingPathExtension("tmp")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
        XCTAssertThrowsError(try store.save([machine("A")]))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), broken)
        XCTAssertEqual(try String(contentsOf: store.unreadableURL, encoding: .utf8), broken)
        XCTAssertThrowsError(try store.load())
    }

    /// 5. 退避先にフォルダがあると preserveUnreadable が投げ、元のファイルは変わらない。保存の後の load は、その一覧を返す。保護の属性が元と同じ
    func testPreserveTargetFolderThrowsAndSaveThenLoadRoundTrips() throws {
        try write("{{{")
        try FileManager.default.createDirectory(at: store.unreadableURL, withIntermediateDirectories: true)
        XCTAssertThrowsError(try store.preserveUnreadable())
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "{{{")
        try FileManager.default.removeItem(at: store.unreadableURL)

        try store.save([machine("A"), machine("B")])
        XCTAssertEqual(try store.load().map(\.id), ["A", "B"])
        // 保護の属性は、シミュレータでは読み戻せない（データ保護が効かない）。設定の呼び出しが通ること・元と同じことだけを見る（実機の確認項目）
        let values = try file.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    /// 退避のコピーは、保護と除外が元と同じ
    func testPreservedCopyHasSameProtectionAndExclusion() throws {
        try write("{{{")
        try store.preserveUnreadable()
        // 保護の属性は、シミュレータでは読み戻せない（nil）。元と同じ値になることだけを見る（実際の値は実機で確かめる）
        let original = try FileManager.default.attributesOfItem(atPath: file.path)[.protectionKey] as? FileProtectionType
        let copy = try FileManager.default.attributesOfItem(atPath: store.unreadableURL.path)[.protectionKey] as? FileProtectionType
        XCTAssertEqual(copy, original)
        XCTAssertEqual(try store.unreadableURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "{{{", "元は動かさない")
    }

    /// 今だけファイルを確かめられない（フォルダに入れない）→ 空の一覧にせずに投げる。直ると、元の一覧が読める
    func testUnreachableFolderIsNotAnEmptyList() throws {
        let inner = folder.appendingPathComponent("中", isDirectory: true)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        let hidden = MachineFileStore(url: inner.appendingPathComponent("machines.json"))
        try hidden.save([machine("A")])
        XCTAssertEqual(chmod(inner.path, 0), 0)
        defer { _ = chmod(inner.path, 0o700) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: hidden.url.path), "前提: 有るのに、無いと答える")
        XCTAssertThrowsError(try hidden.load()) { error in
            XCTAssertEqual(error as? MachineFileError, .unreadable)
        }
        XCTAssertEqual(chmod(inner.path, 0o700), 0)
        XCTAssertEqual(try hidden.load().map(\.id), ["A"])
    }

    /// 起動の時に読めなかった後で直ってから PC を足すと、前からの登録が残る（空の一覧で上書きしない）
    func testAddingAfterUnreachableStartKeepsExistingMachines() throws {
        let inner = folder.appendingPathComponent("中", isDirectory: true)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        let hidden = inner.appendingPathComponent("machines.json")
        try MachineFileStore(url: hidden).save([machine("A")])
        XCTAssertEqual(chmod(inner.path, 0), 0)
        defer { _ = chmod(inner.path, 0o700) }
        let app = AppModel(makeTestDependencies(cover: PrivacyCoverWindow(), secrets: MemorySecrets(),
                                                operateKey: SecureEnclaveOperateKey(secrets: MemorySecrets()),
                                                machinesFile: hidden, mediaRoot: folder))
        app.start()
        XCTAssertEqual(app.machines, [])
        XCTAssertEqual(chmod(inner.path, 0o700), 0)
        var added = machine("B")
        added.bridge = "YnJpZGdlMg"
        try app.addMachine(added)
        XCTAssertEqual(try MachineFileStore(url: hidden).load().map(\.id), ["A", "B"])
    }

    /// 書いた後の置き換えで失敗したら、一時ファイル（登録の中身が入っている）は残らず、元のファイルは変わらない
    func testFailedReplaceLeavesNoTempFile() throws {
        try store.save([machine("A")])
        XCTAssertEqual(chflags(file.path, UInt32(UF_IMMUTABLE)), 0)   // 置き換えられないファイルにする
        defer { _ = chflags(file.path, 0) }
        XCTAssertThrowsError(try store.save([machine("B")])) { error in
            XCTAssertEqual(error as? MachineFileError, .writeFailed)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.appendingPathExtension("tmp").path))
        XCTAssertEqual(try store.load().map(\.id), ["A"])
    }

    /// 除外の印が無いファイル（前の版・戻した物）に保存しても、保存した後は、バックアップから除外されている
    func testSaveOverUnmarkedFileIsExcludedFromBackup() throws {
        try write("[]")
        XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, false)
        try store.save([machine("A")])
        let fresh = URL(fileURLWithPath: file.path)   // 前に読んだ値が残っていない URL で読む
        XCTAssertEqual(try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    /// 書き始められない時も、ほかの物（フォルダ）は消さない
    func testFailedSaveLeavesNoTempFile() throws {
        let blocker = file.appendingPathExtension("tmp")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
        XCTAssertThrowsError(try store.save([machine("A")]))
        var isFolder: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: blocker.path, isDirectory: &isFolder), "ほかの物（フォルダ）は消さない")
        XCTAssertTrue(isFolder.boolValue)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// 印（保護とバックアップからの除外）は、一時ファイルがまだ空の時に付ける（途中でアプリが落ちても、印の無い中身が残らない）。保存も、退避も
    func testMarksAreSetWhileTheTempFileIsStillEmpty() throws {
        try write("こわれている")
        let seen = Recorder()
        let watched = MachineFileStore(url: file, mark: { temp in
            seen.add("\(temp.lastPathComponent):\(try Data(contentsOf: temp).count)")
        })
        try watched.preserveUnreadable()
        try watched.save([machine("A")])
        XCTAssertEqual(seen.log, ["machines.unreadable.json.tmp:0", "machines.json.tmp:0"], "名前:その時の大きさ")
        XCTAssertEqual(try String(contentsOf: store.unreadableURL, encoding: .utf8), "こわれている")
        XCTAssertEqual(try store.load().map(\.id), ["A"])
    }

    /// 印を付けられなければ、書かずに投げる（元のファイルはそのまま・一時ファイルは残らない）
    func testUnmarkableTempFileIsNotWritten() throws {
        try store.save([machine("A")])
        let broken = MachineFileStore(url: file, mark: { _ in throw CocoaError(.fileWriteNoPermission) })
        XCTAssertThrowsError(try broken.save([machine("B")])) { XCTAssertEqual($0 as? MachineFileError, .writeFailed) }
        XCTAssertThrowsError(try broken.preserveUnreadable()) { XCTAssertEqual($0 as? MachineFileError, .writeFailed) }
        XCTAssertEqual(try store.load().map(\.id), ["A"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["machines.json"])
    }
}
