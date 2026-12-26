import XCTest
import Darwin
import IkesuProtocol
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
}
