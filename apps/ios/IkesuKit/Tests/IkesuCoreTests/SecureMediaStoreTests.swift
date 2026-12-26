import Foundation
import IkesuCore
import XCTest

/// テストの時計。待たずに時間を進める。
private final class TestClock {
    var now: Date
    init(_ now: Date) { self.now = now }
}

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
private let day: TimeInterval = 24 * 3600

final class SecureMediaStoreTests: XCTestCase {
    private var root: URL!
    private var clock: TestClock!
    private var store: SecureMediaStore!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ikesu-sms-\(UUID().uuidString)", isDirectory: true)
        clock = TestClock(t0)
        store = SecureMediaStore(root: root, now: { [clock] in clock!.now })
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: 名前と拡張子

    func testCacheIdIsHexSHA256OfSourceNulKey() {
        XCTAssertEqual(SecureMediaStore.cacheId(source: "pc1", key: "path:/tmp/a"),
                       "da728cbb1a74c6e0f073a6a15d7295b4833ad0f7cd0a67c4a59f81b766cc3de6")
    }

    func testSanitizeFilenameKeepsOnlyTheLastNameAndRemovesBadCharacters() {
        XCTAssertEqual(SecureMediaStore.sanitizeFilename("../dir/レポート.html"), "レポート.html")
        XCTAssertEqual(SecureMediaStore.sanitizeFilename("dir\\file.mp4"), "file.mp4")
        XCTAssertEqual(SecureMediaStore.sanitizeFilename("a:b*c?.png"), "a_b_c_.png")
        XCTAssertEqual(SecureMediaStore.sanitizeFilename("name\u{7}.txt"), "name_.txt")
        XCTAssertEqual(SecureMediaStore.sanitizeFilename("  x  "), "x")
        XCTAssertEqual(SecureMediaStore.sanitizeFilename(""), "ikesu-file")
        XCTAssertEqual(SecureMediaStore.sanitizeFilename("."), "ikesu-file")
        XCTAssertEqual(SecureMediaStore.sanitizeFilename(".."), "ikesu-file")
        for dots in [".", ".."] {
            XCTAssertEqual(SecureMediaStore.sanitizeFilename(dots + "e" + String(repeating: "\u{301}", count: 300)), "ikesu-file", "長さで切った後に、点だけが残る")
        }
        for hidden in ["\u{202E}", "\u{2066}", "\u{200F}", "\u{61C}", "\u{85}", "\u{2028}", "\u{2029}"] {
            XCTAssertEqual(SecureMediaStore.sanitizeFilename("photo\(hidden)gpj.exe"), "photo_gpj.exe", "向きや行を変える文字は残さない")
        }
        XCTAssertEqual(SecureMediaStore.sanitizeFilename("👩‍👩‍👧.png"), "👩‍👩‍👧.png", "絵文字をつなぐ文字は残す")
    }

    /// 長すぎる名前は、拡張子を残して切る。切った名前のファイルは、どの種類の文字でも本当に作れる（切らないと作れない）
    func testSanitizeFilenameShortensLongNamesSoTheyCanBeCreated() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("name-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for unit in ["a", "が", "각", "漢", "👩‍👩‍👧‍👦"] {
            let long = String(repeating: unit, count: 400) + ".png"
            let name = SecureMediaStore.sanitizeFilename(long)
            XCTAssertTrue(name.hasSuffix(unit + ".png"), "字の途中では切らない（\(unit)）")
            XCTAssertThrowsError(try Data().write(to: folder.appendingPathComponent(long)), "前提: 切らなければ作れない")
            XCTAssertNoThrow(try Data().write(to: folder.appendingPathComponent(name)), unit)
        }
        XCTAssertEqual(SecureMediaStore.sanitizeFilename(String(repeating: "a", count: 236) + ".png"), String(repeating: "a", count: 236) + ".png", "上限ちょうど（240）は切らない")
        XCTAssertEqual(SecureMediaStore.sanitizeFilename(String(repeating: "a", count: 237) + ".png"), String(repeating: "a", count: 236) + ".png")
        XCTAssertEqual(SecureMediaStore.sanitizeFilename("a." + String(repeating: "b", count: 300)).utf16.count, 240, "長い拡張子は、拡張子とみなさない")
        XCTAssertEqual(SecureMediaStore.sanitizeFilename("e" + String(repeating: "\u{301}", count: 300) + ".png"), "ikesu-file.png", "1つの字だけで長い")
    }

    func testFileExtensionFollowsTheTenKnownTypesOnly() {
        XCTAssertEqual(SecureMediaStore.fileExtension(mime: "image/png", kind: "image"), "png")
        XCTAssertEqual(SecureMediaStore.fileExtension(mime: "image/jpeg", kind: "image"), "jpg")
        XCTAssertEqual(SecureMediaStore.fileExtension(mime: "image/gif", kind: "image"), "gif")
        XCTAssertEqual(SecureMediaStore.fileExtension(mime: "image/webp", kind: "image"), "webp")
        XCTAssertEqual(SecureMediaStore.fileExtension(mime: "video/mp4", kind: "video"), "mp4")
        XCTAssertEqual(SecureMediaStore.fileExtension(mime: "video/quicktime", kind: "video"), "mov")
        XCTAssertEqual(SecureMediaStore.fileExtension(mime: "video/x-m4v", kind: "video"), "m4v")
        XCTAssertEqual(SecureMediaStore.fileExtension(mime: "video/webm", kind: "video"), "webm")
        XCTAssertEqual(SecureMediaStore.fileExtension(mime: "video/ogg", kind: "video"), "ogv")
        XCTAssertEqual(SecureMediaStore.fileExtension(mime: "text/html", kind: "html"), "html")
        XCTAssertEqual(SecureMediaStore.fileExtension(mime: "video/avi", kind: "video"), "bin")
        XCTAssertEqual(SecureMediaStore.fileExtension(mime: "image/png", kind: "video"), "bin")
    }

    // MARK: 保存と開く

    func testCommitThenLookupReturnsSanitizedNameAndContent() throws {
        _ = try writeTemp("aa", Data("hello".utf8))
        let stored = try store.commit(id: "aa", name: "../dir/レポート.html", mime: "text/html", kind: "html")
        XCTAssertEqual(stored.lastPathComponent, "aa.html")
        let found = try XCTUnwrap(store.lookup(id: "aa"))
        XCTAssertEqual(found.url, stored)
        XCTAssertEqual(found.name, "レポート.html")
        XCTAssertEqual(found.mime, "text/html")
        XCTAssertEqual(found.kind, "html")
        XCTAssertEqual(found.expires, t0.addingTimeInterval(day))
        XCTAssertEqual(try Data(contentsOf: found.url), Data("hello".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.tempURL(for: "aa").path), "作りかけは残らない")
    }

    func testCommitKeepsFileInsideRootWithMediaExtension() throws {
        _ = try writeTemp("vid", Data([1, 2, 3]))
        let stored = try store.commit(id: "vid", name: "evil.sh", mime: "video/mp4", kind: "video")
        XCTAssertEqual(stored.lastPathComponent, "vid.mp4")
        XCTAssertEqual(stored.deletingLastPathComponent().resolvingSymlinksInPath().path,
                       root.resolvingSymlinksInPath().path)
    }

    func testCommitUsesBinForUnknownMime() throws {
        _ = try writeTemp("x1", Data([9]))
        let stored = try store.commit(id: "x1", name: "a.bin", mime: "application/zip", kind: "html")
        XCTAssertEqual(stored.lastPathComponent, "x1.bin")
    }

    func testCommitReplacesAnEarlierItemWithTheSameID() throws {
        _ = try writeTemp("dup", Data("old".utf8))
        _ = try store.commit(id: "dup", name: "a.png", mime: "image/png", kind: "image")
        _ = try writeTemp("dup", Data("new".utf8))
        _ = try store.commit(id: "dup", name: "a.png", mime: "image/png", kind: "image")
        let found = try XCTUnwrap(store.lookup(id: "dup"))
        XCTAssertEqual(try Data(contentsOf: found.url), Data("new".utf8))
    }

    func testCommitThrowsWhenTempFileIsMissing() {
        XCTAssertThrowsError(try store.commit(id: "none", name: "a.png", mime: "image/png", kind: "image"))
    }

    func testLookupIsNilAtTheExactTTLBoundaryAndRemovesTheFile() throws {
        _ = try writeTemp("ttl", Data([1]))
        let stored = try store.commit(id: "ttl", name: "a.png", mime: "image/png", kind: "image")
        clock.now = t0.addingTimeInterval(day - 1)
        XCTAssertNotNil(store.lookup(id: "ttl"))
        clock.now = t0.addingTimeInterval(day)
        XCTAssertNil(store.lookup(id: "ttl"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stored.path))
    }

    func testLookupIsNilForInfoOnlyAndFileOnlyStates() throws {
        _ = try writeTemp("info", Data([1]))
        let infoOnly = try store.commit(id: "info", name: "a.png", mime: "image/png", kind: "image")
        try FileManager.default.removeItem(at: infoOnly)
        XCTAssertNil(store.lookup(id: "info"))

        _ = try writeTemp("file", Data([2]))
        let fileOnly = try store.commit(id: "file", name: "b.png", mime: "image/png", kind: "image")
        try removeJSONFiles()
        XCTAssertNil(store.lookup(id: "file"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileOnly.path))
    }

    func testPruneRemovesInfoOnlyAndFileOnlyStates() throws {
        _ = try writeTemp("info", Data([1]))
        let infoOnly = try store.commit(id: "info", name: "a.png", mime: "image/png", kind: "image")
        try FileManager.default.removeItem(at: infoOnly)
        store.prune()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])

        _ = try writeTemp("file", Data([2]))
        _ = try store.commit(id: "file", name: "b.png", mime: "image/png", kind: "image")
        try removeJSONFiles()
        store.prune()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    // MARK: 掃除

    func testPruneRemovesExpiredItemsAndStaleTempsOnly() throws {
        _ = try writeTemp("old", Data([1]))
        let old = try store.commit(id: "old", name: "a.png", mime: "image/png", kind: "image")
        clock.now = t0.addingTimeInterval(2 * 3600)
        _ = try writeTemp("fresh", Data([2]))
        let fresh = try store.commit(id: "fresh", name: "b.png", mime: "image/png", kind: "image")

        let now = t0.addingTimeInterval(day + 1)
        let staleTemp = store.tempURL(for: "stale")
        try Data([3]).write(to: staleTemp)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-31 * 60)],
                                              ofItemAtPath: staleTemp.path)
        let freshTemp = store.tempURL(for: "newtemp")
        try Data([4]).write(to: freshTemp)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-29 * 60)],
                                              ofItemAtPath: freshTemp.path)

        clock.now = now
        store.prune()
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleTemp.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshTemp.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        XCTAssertNotNil(store.lookup(id: "fresh"))
    }

    func testCommitPrunesExpiredItems() throws {
        _ = try writeTemp("a", Data([1]))
        let first = try store.commit(id: "a", name: "a.png", mime: "image/png", kind: "image")
        clock.now = t0.addingTimeInterval(day + 1)
        _ = try writeTemp("b", Data([2]))
        _ = try store.commit(id: "b", name: "b.png", mime: "image/png", kind: "image")
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
    }

    func testCommitRemovesOldestItemsOverTheTotalCap() throws {
        let size: UInt64 = 100 * 1024 * 1024
        var urls: [URL] = []
        for index in 0..<3 {
            clock.now = t0.addingTimeInterval(TimeInterval(index))
            let id = "big\(index)"
            let temp = store.tempURL(for: id)
            XCTAssertTrue(FileManager.default.createFile(atPath: temp.path, contents: nil))
            let handle = try FileHandle(forWritingTo: temp)
            try handle.truncate(atOffset: size)
            try handle.close()
            urls.append(try store.commit(id: id, name: "big.png", mime: "image/png", kind: "image"))
        }
        XCTAssertNil(store.lookup(id: "big0"), "250 MB を超えたので、一番古いものが消える")
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls[0].path))
        XCTAssertNotNil(store.lookup(id: "big1"))
        XCTAssertNotNil(store.lookup(id: "big2"))
    }

    // MARK: 共有用の写し

    func testExportCopyUsesOriginalNameAndSurvivesPruneUntilRemoved() throws {
        _ = try writeTemp("share", Data("hello".utf8))
        _ = try store.commit(id: "share", name: "../レポート.html", mime: "text/html", kind: "html")
        let copy = try XCTUnwrap(store.exportCopy(id: "share"))
        XCTAssertEqual(copy.lastPathComponent, "レポート.html")
        XCTAssertEqual(try Data(contentsOf: copy), Data("hello".utf8))

        clock.now = t0.addingTimeInterval(day + 1)
        store.prune()
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path), "掃除は共有用の写しに触らない")

        store.removeExportCopies()
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    }

    /// 上限（50 MiB）の動画でも、写しは中身を読み書きしない複製で終わる（画面を止めない）
    func testExportCopyOfTheLargestVideoIsImmediate() throws {
        _ = try writeTemp("big", Data(count: 50 << 20))
        _ = try store.commit(id: "big", name: "v.mp4", mime: "video/mp4", kind: "video")
        let copy = try XCTUnwrap(store.exportCopy(id: "big"))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: copy.path)[.size] as? Int, 50 << 20)
        // 時間ではなく、中身を共有しているかを OS に聞く（1バイトずつ写したファイルは false になる。下が対照）
        XCTAssertEqual(try copy.resourceValues(forKeys: [.mayShareFileContentKey]).mayShareFileContent, true)
        let plain = root.appendingPathComponent("plain.mp4")
        try Data(contentsOf: copy).write(to: plain)
        XCTAssertEqual(try plain.resourceValues(forKeys: [.mayShareFileContentKey]).mayShareFileContent, false, "対照: 読んで書いた写し")
    }

    func testExportCopyIsNilForUnknownOrExpiredID() throws {
        XCTAssertNil(try store.exportCopy(id: "nothing"))
        _ = try writeTemp("late", Data([1]))
        _ = try store.commit(id: "late", name: "a.png", mime: "image/png", kind: "image")
        clock.now = t0.addingTimeInterval(day)
        XCTAssertNil(try store.exportCopy(id: "late"))
    }

    func testRemoveAllDeletesEverything() throws {
        _ = try writeTemp("all", Data([1]))
        _ = try store.commit(id: "all", name: "a.png", mime: "image/png", kind: "image")
        _ = try store.exportCopy(id: "all")
        store.removeAll()
        XCTAssertNil(store.lookup(id: "all"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    // MARK: helpers

    /// 作りかけのファイルを、取り込みの口（tempURL）に書く。
    private func writeTemp(_ id: String, _ data: Data) throws -> URL {
        let url = store.tempURL(for: id)
        try data.write(to: url)
        return url
    }

    /// 情報のファイルだけを消して、「ファイルだけ残った」状態を作る。
    private func removeJSONFiles() throws {
        for name in try FileManager.default.contentsOfDirectory(atPath: root.path) where name.hasSuffix(".json") {
            try FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
    }
}
