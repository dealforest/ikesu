import Foundation
import IkesuProtocol
import IkesuFeatures

/// PC の一覧のファイルを読む・書く・退避するときの失敗（中身は持たない。設計 7.6）
enum MachineFileError: Error, Equatable {
    case unreadable      // ファイルを開けない（読み取りが投げた）
    case notJSON         // JSON でない
    case notArray        // いちばん外が配列でない
    case allUnreadable   // 空でない配列なのに、1件も読めない（古い形だけ等）
    case preserveTargetIsFolder   // 退避先にフォルダがある（退避しない）
    case writeFailed     // 一時ファイルを書けない・置き換えられない
}

struct MachineFileStore: MachinePersisting {
    let url: URL

    /// url と同じフォルダの、名前の決まった1つ（machines.unreadable.json）
    var unreadableURL: URL {
        url.deletingLastPathComponent().appendingPathComponent("machines.unreadable.json")
    }

    /// ファイルが無ければ空。**投げるのは**: 読めない、JSON でない、いちばん外が配列でない、**空でない配列なのに1件も読めない**。`[]` は正常な空。一部の要素だけ読めないときは、読めた分を返す（MachineList.decode と同じ捨て方）。
    /// MachineList.decode は壊れていても [] を返すので、**その前に、JSONSerialization で外側の形と要素の数を見る**（decode の結果だけで決めない）。ファイルには触らない
    func load() throws -> [Machine] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw MachineFileError.unreadable
        }
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw MachineFileError.notJSON
        }
        guard let items = root as? [Any] else { throw MachineFileError.notArray }
        let list = MachineList.decode(data)
        if !items.isEmpty && list.isEmpty { throw MachineFileError.allUnreadable }
        return list
    }

    /// 同じフォルダの一時ファイルに書き、保護とバックアップからの除外を付けてから、原子的に url と置き換える。**途中で失敗したら、一時ファイルを消して投げ、url のファイルはそのまま**
    func save(_ machines: [Machine]) throws {
        let temp = url.appendingPathExtension("tmp")
        let fm = FileManager.default
        do {
            Self.clearStaleFile(temp)
            try MachineList.encode(machines).write(to: temp)
            try Self.protect(temp)
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: temp)
            } else {
                try fm.moveItem(at: temp, to: url)
            }
            try Self.protect(url)
        } catch {
            Self.clearStaleFile(temp)
            throw MachineFileError.writeFailed
        }
    }

    /// url のファイルを unreadableURL へコピーする（url は動かさない・消さない）。先に一時の名前へコピーし、元と同じ保護（completeUntilFirstUserAuthentication）とバックアップからの除外を付けてから、unreadableURL と置き換える。失敗したら投げる（前の unreadableURL はそのまま）
    func preserveUnreadable() throws {
        let fm = FileManager.default
        var isFolder: ObjCBool = false
        if fm.fileExists(atPath: unreadableURL.path, isDirectory: &isFolder), isFolder.boolValue {
            throw MachineFileError.preserveTargetIsFolder
        }
        let temp = unreadableURL.appendingPathExtension("tmp")
        do {
            Self.clearStaleFile(temp)
            try fm.copyItem(at: url, to: temp)
            try Self.protect(temp)
            if fm.fileExists(atPath: unreadableURL.path) {
                _ = try fm.replaceItemAt(unreadableURL, withItemAt: temp)
            } else {
                try fm.moveItem(at: temp, to: unreadableURL)
            }
            try Self.protect(unreadableURL)
        } catch {
            Self.clearStaleFile(temp)
            throw MachineFileError.writeFailed
        }
    }

    /// 自分が作った一時ファイルだけを消す（フォルダは消さない）
    private static func clearStaleFile(_ file: URL) {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isFolder), !isFolder.boolValue else { return }
        try? FileManager.default.removeItem(at: file)
    }

    /// 保護（completeUntilFirstUserAuthentication）とバックアップからの除外を付ける
    private static func protect(_ file: URL) throws {
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: file.path)
        var target = file
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
    }
}
