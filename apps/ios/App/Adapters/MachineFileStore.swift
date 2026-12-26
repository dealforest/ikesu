import Foundation
import Darwin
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
    /// 書く前の一時ファイルに付ける印。試験が、付ける時にまだ空か・付けられない時に、差し替えて見る
    var mark: @Sendable (URL) throws -> Void = { try MachineFileStore.protect($0) }

    /// url と同じフォルダの、名前の決まった1つ（machines.unreadable.json）
    var unreadableURL: URL {
        url.deletingLastPathComponent().appendingPathComponent("machines.unreadable.json")
    }

    /// ファイルが無ければ空。**投げるのは**: 読めない、JSON でない、いちばん外が配列でない、**空でない配列なのに1件も読めない**。`[]` は正常な空。一部の要素だけ読めないときは、読めた分を返す（MachineList.decode と同じ捨て方）。
    /// MachineList.decode は壊れていても [] を返すので、**その前に、JSONSerialization で外側の形と要素の数を見る**（decode の結果だけで決めない）。ファイルには触らない
    func load() throws -> [Machine] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []   // 無いと確かめられた時だけ、空。FileManager.fileExists は、確かめられない時（フォルダに入れない等）も false を返すので使わない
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

    /// 同じフォルダに空の一時ファイルを作り、**保護とバックアップからの除外を付けてから中身を書き**、原子的に url と置き換える（印は、置き換えたファイルに付いたまま。途中でアプリが落ちても、印の無い中身は残らない）。**置き換えが、失敗しうる最後の処理**: 投げた時は、必ず url のファイルはそのまま。一時ファイルは消す
    func save(_ machines: [Machine]) throws {
        let temp = url.appendingPathExtension("tmp")
        do {
            try write(MachineList.encode(machines), to: temp)
            try Self.replace(url, with: temp)
        } catch {
            Self.clearStaleFile(temp)
            throw MachineFileError.writeFailed
        }
    }

    /// url のファイルを unreadableURL へコピーする（url は動かさない・消さない）。save と同じ手順（空の一時ファイルに、保護とバックアップからの除外を付けてから、元のバイト列を書く）で、unreadableURL と置き換える。失敗したら投げる（前の unreadableURL はそのまま）
    func preserveUnreadable() throws {
        let fm = FileManager.default
        var isFolder: ObjCBool = false
        if fm.fileExists(atPath: unreadableURL.path, isDirectory: &isFolder), isFolder.boolValue {
            throw MachineFileError.preserveTargetIsFolder
        }
        let temp = unreadableURL.appendingPathExtension("tmp")
        do {
            try write(Data(contentsOf: url), to: temp)
            try Self.replace(unreadableURL, with: temp)
        } catch {
            Self.clearStaleFile(temp)
            throw MachineFileError.writeFailed
        }
    }

    /// 空の一時ファイルを作り、印を付けてから、中身を書く（同じファイルに書き足すので、印はそのまま残る）
    private func write(_ data: Data, to temp: URL) throws {
        Self.clearStaleFile(temp)
        guard FileManager.default.createFile(atPath: temp.path, contents: nil) else { throw MachineFileError.writeFailed }
        try mark(temp)
        let handle = try FileHandle(forWritingTo: temp)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try handle.synchronize()
    }

    /// 置き換える（rename 1回。相手が無ければ、その名前にする）。置き換わるか、何も変わらないかのどちらか
    private static func replace(_ target: URL, with temp: URL) throws {
        guard rename(temp.path, target.path) == 0 else { throw MachineFileError.writeFailed }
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
