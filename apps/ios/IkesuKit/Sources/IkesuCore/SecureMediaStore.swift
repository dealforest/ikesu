import CryptoKit
import Foundation

/// 置き場の中で、作りかけの取り込みの途中で止まった時の、片方だけ残った状態を見つけるための内部の失敗。
enum MediaStoreError: Error { case noTempFile }

/// 置き場の作り（Application Support の下の1つの場所。例外は無い: 保存の入口は commit だけ）:
/// `<id>.json`（情報）・`<id>.<拡張子>`（中身）・`<id>.part`（作りかけ）・`share/<UUID>/<名前>`（共有用の写し）。
/// id は英数字・`_`・`-` 以外を `_` に変えて使う（パスの外へ出さない）。
public final class SecureMediaStore {   // スレッドの保護は持たない。MainActor か1つの Task から使う
    public static let ttl: TimeInterval = 24 * 3600
    public static let maxBytes: Int64 = 250 * 1024 * 1024
    public static let orphanTmp: TimeInterval = 30 * 60

    private let root: URL
    private let now: () -> Date
    /// 保護の設定（バックアップから除く・complete）の差し替え口。既定は defaultProtect（iOS は失敗を投げ、macOS は失敗を無視する）
    private let protect: (URL) throws -> Void

    /// 情報のファイル（`<id>.json`）の中身。時刻は Unix の秒
    private struct Record: Codable {
        let name: String
        let mime: String
        let kind: String
        let storedAt: Double
        let expiresAt: Double
    }

    private enum Part { case info, partial, data }

    public init(root: URL, now: @escaping () -> Date = Date.init) {
        self.root = root
        self.now = now
        self.protect = Self.defaultProtect
    }

    /// 試験用（internal）。保護の設定を差し替えられる
    init(root: URL, now: @escaping () -> Date, protect: @escaping (URL) throws -> Void) {
        self.root = root
        self.now = now
        self.protect = protect
    }

    public static func cacheId(source: String, key: String) -> String {   // hex(SHA-256(source ‖ 0x00 ‖ key))
        var data = Data(source.utf8)
        data.append(0)
        data.append(contentsOf: key.utf8)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func sanitizeFilename(_ name: String) -> String {
        let base = (name.components(separatedBy: "/").last ?? "").components(separatedBy: "\\").last ?? ""
        let bad = Set("/:*?\"<>|")
        var out = ""
        for scalar in base.unicodeScalars {
            if scalar.value <= 0x1f || (0x7f...0x9f).contains(scalar.value) || scalar.properties.isBidiControl
                || scalar.value == 0x2028 || scalar.value == 0x2029 || bad.contains(Character(scalar)) {   // 向きを変える文字は、拡張子を別の物に見せられる
                out.append("_")
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        let name = shortened(out.trimmingCharacters(in: .whitespacesAndNewlines))   // 切った後に「.」だけになることもあるので、確かめるのは最後
        return name.isEmpty || name == "." || name == ".." ? "ikesu-file" : name
    }

    /// 長すぎる名前を、拡張子を残して切る（長いままだと、共有の写しを作れない）。
    /// APFS に入るのは、文字を分解した形（が → か + 濁点）の UTF-16 で 255 まで（実測）。その数え方で 240 までにする
    private static func shortened(_ name: String) -> String {
        func size(_ s: some StringProtocol) -> Int { s.decomposedStringWithCanonicalMapping.utf16.count }
        let limit = 240
        guard size(name) > limit else { return name }
        var tail = name.lastIndex(of: ".").map { name[$0...] } ?? ""
        if size(tail) > 20 { tail = "" }   // 拡張子ではない
        var left = limit - size(tail)
        let head = name.dropLast(tail.count).prefix {
            left -= size(String($0))
            return left >= 0
        }
        return (head.isEmpty ? "ikesu-file" : String(head)) + tail
    }

    public func tempURL(for id: String) -> URL {
        ensureRoot()
        return root.appendingPathComponent("\(Self.safeID(id)).part")
    }

    /// 取得の途中の作りかけ（`<id>.part`）を、保護してから開く。順: フォルダを作って保護する → 前の作りかけを消す →
    /// 空の作りかけを作る → それを保護する → 書き込み用のハンドルを開く。どこかで失敗したら、作りかけを消して投げる
    /// （保護できない作りかけに、1バイトも書かせない）。呼び出し側は、返ったハンドルにだけ書く
    public func openTemp(for id: String) throws -> (url: URL, handle: FileHandle) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: root.path) {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
        }
        try protect(root)
        let url = root.appendingPathComponent("\(Self.safeID(id)).part")
        try? fm.removeItem(at: url)
        try Data().write(to: url)
        do {
            try protect(url)
            let handle = try FileHandle(forWritingTo: url)
            return (url, handle)
        } catch {
            try? fm.removeItem(at: url)
            throw error
        }
    }

    /// 置き場のファイルの拡張子。**届いた MIME と種類から決めた一覧だけを使い、届いた名前からは取らない**（一覧は bridge の internal/bridge/android/media_fetch.go:31-50 の10種類。一覧に無ければ "bin"）
    public static func fileExtension(mime: String, kind: String) -> String {
        switch (kind, mime.lowercased()) {
        case ("image", "image/png"): return "png"
        case ("image", "image/jpeg"): return "jpg"
        case ("image", "image/gif"): return "gif"
        case ("image", "image/webp"): return "webp"
        case ("video", "video/mp4"): return "mp4"
        case ("video", "video/quicktime"): return "mov"
        case ("video", "video/x-m4v"): return "m4v"
        case ("video", "video/webm"): return "webm"
        case ("video", "video/ogg"): return "ogv"
        case ("html", "text/html"): return "html"
        default: return "bin"
        }
    }

    /// 作りかけ（tempURL）を置き場へ移す。順: 情報を書く → 作りかけを動かす。途中で止まっても、片方だけなら lookup は無いものとし、prune が消す。最後に prune を呼ぶ。
    /// 保護の設定に失敗したら、情報・作りかけ・動かした後のファイルを全部消して、失敗を投げる（置き場の保護は、使うたびに設定し直す）
    public func commit(id: String, name: String, mime: String, kind: String) throws -> URL {
        ensureRoot()
        let fm = FileManager.default
        let temp = tempURL(for: id)
        guard fm.fileExists(atPath: temp.path) else { throw MediaStoreError.noTempFile }
        removeEntry(id)
        let storedAt = now()
        let record = Record(
            name: Self.sanitizeFilename(name), mime: mime, kind: kind,
            storedAt: storedAt.timeIntervalSince1970,
            expiresAt: storedAt.addingTimeInterval(Self.ttl).timeIntervalSince1970)
        let info = infoURL(id)
        let dest = dataURL(id, mime: mime, kind: kind)
        do {
            try protect(root)
            try JSONEncoder().encode(record).write(to: info, options: .atomic)
            try protect(info)
            try protect(temp)
            try fm.moveItem(at: temp, to: dest)
            try protect(dest)
        } catch {
            removeEntry(id)
            try? fm.removeItem(at: temp)
            throw error
        }
        prune()
        return dest
    }

    /// 期限を過ぎていれば、その場で消して nil。情報とファイルの両方がある時だけ返す
    public func lookup(id: String) -> (url: URL, name: String, mime: String, kind: String, expires: Date)? {
        guard let record = readRecord(id) else { return nil }
        let url = dataURL(id, mime: record.mime, kind: record.kind)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let expires = Date(timeIntervalSince1970: record.expiresAt)
        if now() >= expires {
            // もう分かっている情報と中身だけを消す（置き場の一覧は読まない）。ほかの拡張子の残りは prune に任せる
            try? FileManager.default.removeItem(at: infoURL(id))
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return (url, record.name, record.mime, record.kind, expires)
    }

    /// 共有するとき: sanitizeFilename を通した元の名前の**写し**を、置き場の下の一時の場所（share/<UUID>/<名前>）に作って返す。期限切れ・無ければ nil
    public func exportCopy(id: String) throws -> URL? {
        guard let found = lookup(id: id) else { return nil }
        let dir = root.appendingPathComponent("share", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try protect(dir)
            let copy = dir.appendingPathComponent(Self.sanitizeFilename(found.name))
            try FileManager.default.copyItem(at: found.url, to: copy)
            try protect(copy)
            return copy
        } catch {
            try? FileManager.default.removeItem(at: dir)   // 作った共有のフォルダ（中の写しも）を消して、投げる
            throw error
        }
    }

    public func removeExportCopies() {   // 呼ぶのは3つだけ: 次に共有する時（ViewerModel.shareURL の最初）・ビューアを閉じる時（ViewerModel.close。片付けが、開いているビューアを実際に閉じたときも、ここを通る）・起動時の1回（AppModel.start）
        try? FileManager.default.removeItem(at: root.appendingPathComponent("share", isDirectory: true))
    }

    /// 24時間を過ぎたもの、250 MB を超えた分（古い順）、30分より古い作りかけ。**共有用の写しには触らない**（共有の途中に消さない）
    public func prune() {
        let fm = FileManager.default
        let current = now()
        let all = files()   // 一覧は1回だけ作る（消す時は、id ごとの中身の一覧を使う。件数に比例して読み直さない）
        var ids = Set<String>()
        var dataFiles: [String: [URL]] = [:]
        for url in all {
            let (part, id) = Self.classify(url)
            switch part {
            case .partial:
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if current.timeIntervalSince(modified ?? current) >= Self.orphanTmp {
                    try? fm.removeItem(at: url)
                }
            case .info:
                ids.insert(id)
            case .data:
                ids.insert(id)
                dataFiles[id, default: []].append(url)
            }
        }
        var valid: [(id: String, storedAt: Double, size: Int64)] = []
        for id in ids {
            guard let record = readRecord(id),
                  current < Date(timeIntervalSince1970: record.expiresAt) else {
                removeEntry(id, knownData: dataFiles[id] ?? [])
                continue
            }
            let main = dataURL(id, mime: record.mime, kind: record.kind)
            guard fm.fileExists(atPath: main.path) else {
                removeEntry(id, knownData: dataFiles[id] ?? [])
                continue
            }
            for url in dataFiles[id] ?? [] where url.lastPathComponent != main.lastPathComponent {
                try? fm.removeItem(at: url)
            }
            let size = (try? fm.attributesOfItem(atPath: main.path))?[.size] as? Int64 ?? 0
            valid.append((id, record.storedAt, size))
        }
        var total = valid.reduce(Int64(0)) { $0 + $1.size }
        for item in valid.sorted(by: { $0.storedAt < $1.storedAt }) where total > Self.maxBytes {
            removeEntry(item.id, knownData: dataFiles[item.id] ?? [])
            total -= item.size
        }
    }

    public func removeAll() {   // 置き場の全部（情報・中身・作りかけ・共有の写し）
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: 中の仕組み

    /// 置き場のフォルダを作り、保護を設定し直す（既にあっても、使うたびに）。ここでの失敗は無視する（commit は投げる）
    private func ensureRoot() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: root.path) {
            try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        }
        try? protect(root)
    }

    /// 置き場の直下のファイル（フォルダは除く）
    private func files() -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return urls.filter { !((try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false) }
    }

    private func readRecord(_ id: String) -> Record? {
        guard let data = try? Data(contentsOf: infoURL(id)) else { return nil }
        return try? JSONDecoder().decode(Record.self, from: data)
    }

    /// その id の情報と中身（拡張子は問わない）を消す。knownData を渡すと、その中身の一覧だけを消す（prune は id ごとの一覧を1回作ってある）
    private func removeEntry(_ id: String, knownData: [URL]? = nil) {
        let fm = FileManager.default
        try? fm.removeItem(at: infoURL(id))
        let data: [URL]
        if let knownData {
            data = knownData
        } else {
            let target = Self.safeID(id)
            data = files().filter { url in
                let (part, found) = Self.classify(url)
                return part == .data && found == target
            }
        }
        for url in data {
            try? fm.removeItem(at: url)
        }
    }

    private func infoURL(_ id: String) -> URL {
        root.appendingPathComponent("\(Self.safeID(id)).json")
    }

    private func dataURL(_ id: String, mime: String, kind: String) -> URL {
        root.appendingPathComponent("\(Self.safeID(id)).\(Self.fileExtension(mime: mime, kind: kind))")
    }

    /// ファイル名から、種類と id を決める（拡張子の前の部分。id に `.` は含まれない）
    private static func classify(_ url: URL) -> (Part, String) {
        let name = url.lastPathComponent
        if name.hasSuffix(".part") { return (.partial, String(name.dropLast(5))) }
        if name.hasSuffix(".json") { return (.info, String(name.dropLast(5))) }
        return (.data, String(name.prefix { $0 != "." }))
    }

    private static func safeID(_ id: String) -> String {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
        let mapped = id.map { allowed.contains($0) ? $0 : "_" }
        return mapped.isEmpty ? "_" : String(mapped)
    }

    /// 置き場のファイルに、保護の印（バックアップから除く・complete）を付ける既定の実装。
    /// iOS では失敗を投げる。macOS の試験では属性の設定が失敗するので、失敗は無視する（今と同じ）
    private static func defaultProtect(_ url: URL) throws {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var target = url
        let attributes: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.complete]
        #if os(iOS)
        try target.setResourceValues(values)
        try FileManager.default.setAttributes(attributes, ofItemAtPath: url.path)
        #else
        try? target.setResourceValues(values)
        try? FileManager.default.setAttributes(attributes, ofItemAtPath: url.path)
        #endif
    }
}
