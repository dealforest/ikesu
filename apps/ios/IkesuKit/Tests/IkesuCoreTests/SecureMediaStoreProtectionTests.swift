import Foundation
import XCTest
@testable import IkesuCore

/// 使った計算の時間（待ちを含まない）。ほかの仕事でディスクが混んでいても、件数に比例しない読み直しだけを見つける
private func cpuTime(_ work: () -> Void) -> Duration {
    let start = cpuNow()
    work()
    return cpuNow() - start
}

// 置き場の保護（SecureMediaStore）の試験。保護の設定は差し替え口で失敗させる（iOS の失敗と同じ形）。
// 失敗したら、置き場に1つもファイルが残らないこと（情報・作りかけ・動かした後・共有の写し・フォルダ）。
final class SecureMediaStoreProtectionTests: XCTestCase {
    private struct ProtectFailure: Error, Equatable {}

    /// 試験の状態（保護の差し替え口から読み書きする）
    private final class Flags {
        var failure: ((URL) -> Bool)? = nil
        var rootCalls = 0
    }

    private var root: URL!
    private var flags: Flags!
    private var store: SecureMediaStore!
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ikesu-protect-\(UUID().uuidString)", isDirectory: true)
        flags = Flags()
        makeStore()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeStore(now: Date? = nil) {
        let fixed = now ?? t0
        let flags = flags!
        store = SecureMediaStore(root: root, now: { fixed }, protect: { [flags, root = root!] url in
            if url == root { flags.rootCalls += 1 }
            if let fail = flags.failure, fail(url) { throw ProtectFailure() }
        })
    }

    /// 置き場の下の、ファイル（フォルダは除く）の一覧（名前の並び）
    private func files() -> [String] {
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        var out: [String] = []
        for case let url as URL in e {
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == false {
                out.append(url.path.replacingOccurrences(of: root.path + "/", with: ""))
            }
        }
        return out.sorted()
    }

    /// 作りかけ（tempURL）を書く。commit の前に使う
    private func writeTemp(_ id: String) throws {
        try Data("abc".utf8).write(to: store.tempURL(for: id))
    }

    /// 失敗させた commit が、投げて、置き場に1つもファイルを残さないこと
    // 失敗させて commit を呼び、結果（投げた物・残った物・索引に残った物）だけを返す。比べるのは各試験の本体で行う
    private func commitAfterProtectionFailure(_ fail: @escaping (URL) -> Bool) throws -> (thrown: Error?, leftFiles: [String], indexed: Bool) {
        try writeTemp("a1")
        flags.failure = fail
        var thrown: Error?
        do {
            _ = try store.commit(id: "a1", name: "x.png", mime: "image/png", kind: "image")
        } catch {
            thrown = error
        }
        let left: [String] = files()
        let indexed: Bool = store.lookup(id: "a1") != nil
        return (thrown: thrown, leftFiles: left, indexed: indexed)
    }

    func testCommitWithInfoProtectionFailureLeavesNothing() throws {
        let r = try commitAfterProtectionFailure { $0.pathExtension == "json" }
        XCTAssertEqual(r.thrown as? ProtectFailure, ProtectFailure())
        XCTAssertTrue(r.leftFiles.isEmpty, "失敗したら、置き場に1つもファイルが残らない")
        XCTAssertFalse(r.indexed)
    }

    func testCommitWithPartialProtectionFailureLeavesNothing() throws {
        let r = try commitAfterProtectionFailure { $0.pathExtension == "part" }
        XCTAssertEqual(r.thrown as? ProtectFailure, ProtectFailure())
        XCTAssertTrue(r.leftFiles.isEmpty, "失敗したら、置き場に1つもファイルが残らない")
        XCTAssertFalse(r.indexed)
    }

    func testCommitWithMovedFileProtectionFailureLeavesNothing() throws {
        // 動かした後（置き場の中身）だけ失敗する: 中身も、情報も、作りかけも残さない
        let r = try commitAfterProtectionFailure { $0.pathExtension == "png" }
        XCTAssertEqual(r.thrown as? ProtectFailure, ProtectFailure())
        XCTAssertTrue(r.leftFiles.isEmpty, "失敗したら、置き場に1つもファイルが残らない")
        XCTAssertFalse(r.indexed)
    }

    func testCommitWithFolderProtectionFailureLeavesNothing() throws {
        let name = root.lastPathComponent
        let r = try commitAfterProtectionFailure { $0.hasDirectoryPath && $0.lastPathComponent == name }
        XCTAssertEqual(r.thrown as? ProtectFailure, ProtectFailure())
        XCTAssertTrue(r.leftFiles.isEmpty, "失敗したら、置き場に1つもファイルが残らない")
        XCTAssertFalse(r.indexed)
    }

    /// 置き場に1つ入れてから、共有の写しを作る所で保護を失敗させる。返すのは、投げた物・前後の一覧・残った共有のフォルダ
    private func exportAfterProtectionFailure(_ fail: @escaping (URL) -> Bool) throws -> (thrown: Error?, before: [String], after: [String], kept: [String]) {
        try writeTemp("b2")
        _ = try store.commit(id: "b2", name: "y.png", mime: "image/png", kind: "image")
        let before = files()
        flags.failure = fail
        var thrown: Error?
        do { _ = try store.exportCopy(id: "b2") } catch { thrown = error }
        let share = root.appendingPathComponent("share", isDirectory: true)
        return (thrown, before, files(), (try? FileManager.default.contentsOfDirectory(atPath: share.path)) ?? [])
    }

    func testExportCopyWithFolderProtectionFailureLeavesNoCopy() throws {
        let r = try exportAfterProtectionFailure { $0.path.contains("/share/") && $0.lastPathComponent != "y.png" }
        XCTAssertEqual(r.thrown as? ProtectFailure, ProtectFailure())
        XCTAssertEqual(r.after, r.before, "置き場の元の物は残り、写しは無い")
        XCTAssertEqual(r.kept, [], "作った共有のフォルダは消えている")
    }

    func testExportCopyWithCopyProtectionFailureLeavesNoCopy() throws {
        let r = try exportAfterProtectionFailure { $0.path.contains("/share/") && $0.lastPathComponent == "y.png" }
        XCTAssertEqual(r.thrown as? ProtectFailure, ProtectFailure())
        XCTAssertEqual(r.after, r.before, "置き場の元の物は残り、写しは無い")
        XCTAssertEqual(r.kept, [], "作った共有のフォルダは消えている")
    }

    // 情報が指す中身が無い時は、同じ id の、拡張子の違う中身も一緒に消す
    func testPruneRemovesOtherDataOfARecordWithoutItsFile() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let json = #"{"name":"f.png","mime":"image/png","kind":"image","storedAt":\#(t0.timeIntervalSince1970),"expiresAt":\#(t0.timeIntervalSince1970 + 3600)}"#
        try Data(json.utf8).write(to: root.appendingPathComponent("d5.json"))
        try Data([0x41]).write(to: root.appendingPathComponent("d5.jpg"))
        store.prune()
        XCTAssertEqual(files(), [])
    }

    // 置き場のフォルダは、既にあっても使うたびに保護を設定し直す（失敗すれば commit は投げる）
    func testRootIsProtectedAgainOnEveryUse() throws {
        try writeTemp("c3")
        _ = try store.commit(id: "c3", name: "z.png", mime: "image/png", kind: "image")
        let afterFirst = flags.rootCalls
        XCTAssertGreaterThanOrEqual(afterFirst, 1)
        try writeTemp("c4")
        _ = try store.commit(id: "c4", name: "w.png", mime: "image/png", kind: "image")
        XCTAssertGreaterThan(flags.rootCalls, afterFirst, "既にあるフォルダも、2回目の commit で設定し直す")
    }

    // prune は、一覧を1回だけ作って消す（件数に比例して読み直さない）。5,000 件が一斉に期限切れ → 2秒以内で全部消える
    func testPruneRemovesFiveThousandExpiredItemsWithinTwoSeconds() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let expires = t0.addingTimeInterval(24 * 3600).timeIntervalSince1970
        let storedAt = t0.timeIntervalSince1970
        let dir = root!
        // 準備は同時に書く（1つずつ書くと、混んだ Mac で5秒を超えた）。失敗は、下の件数の確かめで見つかる
        DispatchQueue.concurrentPerform(iterations: 5_000) { i in
            let json = #"{"name":"f.png","mime":"image/png","kind":"image","storedAt":\#(storedAt),"expiresAt":\#(expires)}"#
            try? Data(json.utf8).write(to: dir.appendingPathComponent("p\(i).json"))
            try? Data([0x41]).write(to: dir.appendingPathComponent("p\(i).png"))
        }
        XCTAssertEqual(files().count, 10_000)
        makeStore(now: t0.addingTimeInterval(24 * 3600 + 1))   // 期限切れの後の時刻
        let elapsed = cpuTime { store.prune() }
        XCTAssertLessThan(elapsed, .seconds(2))
        XCTAssertEqual(files(), [], "期限切れは全部消える")
    }

    // MARK: 作りかけ（openTemp）の保護

    func testOpenTempWithFolderProtectionFailureLeavesNothing() throws {
        flags.failure = { [root = root!] in $0 == root }
        XCTAssertThrowsError(try store.openTemp(for: "t1")) { XCTAssertEqual($0 as? ProtectFailure, ProtectFailure()) }
        XCTAssertEqual(files(), [], "フォルダの保護に失敗したら、作りかけも作らない")
    }

    func testOpenTempWithFileProtectionFailureRemovesThePart() throws {
        flags.failure = { $0.pathExtension == "part" }
        XCTAssertThrowsError(try store.openTemp(for: "t2")) { XCTAssertEqual($0 as? ProtectFailure, ProtectFailure()) }
        XCTAssertEqual(files(), [], "作りかけの保護に失敗したら、作りかけを消して投げる")
    }

    func testOpenTempReplacesAStalePartWithAnEmptyOne() throws {
        try Data("old-bytes".utf8).write(to: store.tempURL(for: "t3"))
        let opened = try store.openTemp(for: "t3")
        try opened.handle.write(contentsOf: Data([1, 2]))
        try opened.handle.close()
        XCTAssertEqual(try Data(contentsOf: opened.url), Data([1, 2]), "前の作りかけは作り直す（前の中身は残らない）")
        XCTAssertEqual(files().count, 1)
        XCTAssertTrue(files().allSatisfy { $0.hasSuffix("t3.part") })
    }

    func testOpenTempHandleWritesOnlyAfterProtectionSucceeds() throws {
        let opened = try store.openTemp(for: "t4")
        defer { try? opened.handle.close() }
        XCTAssertEqual(opened.url.lastPathComponent, "t4.part")
        XCTAssertEqual(try Data(contentsOf: opened.url), Data())
    }

    // 期限切れを1件見るたびに、置き場の一覧を読まない（情報と中身だけを消す）。2,000 件を順に lookup しても1秒以内に全部消える
    func testLookupOfTwoThousandExpiredItemsRemovesEachWithinOneSecond() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let expires = t0.addingTimeInterval(24 * 3600).timeIntervalSince1970
        for i in 0..<2_000 {
            let json = #"{"name":"f.png","mime":"image/png","kind":"image","storedAt":\#(t0.timeIntervalSince1970),"expiresAt":\#(expires)}"#
            try Data(json.utf8).write(to: root.appendingPathComponent("e\(i).json"))
            try Data([0x41]).write(to: root.appendingPathComponent("e\(i).png"))
            try Data([0x42]).write(to: root.appendingPathComponent("e\(i).webp"))   // ほかの拡張子の残り（lookup は触らない）
        }
        makeStore(now: t0.addingTimeInterval(24 * 3600 + 1))
        let elapsed = cpuTime {
            for i in 0..<2_000 {
                XCTAssertNil(store.lookup(id: "e\(i)"))
            }
        }
        XCTAssertLessThan(elapsed, .seconds(1))
        let left = files()
        XCTAssertEqual(left.count, 2_000, "lookup は情報と中身だけを消し、残りは prune に任せる")
        XCTAssertTrue(left.allSatisfy { $0.hasSuffix(".webp") })
        store.prune()
        XCTAssertEqual(files(), [], "prune が残りを消す")
    }
}
