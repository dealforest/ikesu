import Foundation
import Observation
import IkesuProtocol
import IkesuCore
public struct Decision: Identifiable, Equatable, Sendable {
    public let source: String   // PC の登録の UUID
    public let raw: JSONValue
    public var id: String   // "<source>~<元の id>"。分けるときは最初の "~" で切る
    public var remoteId: String   // PC 側の id（送るときに使う）
    public var headingOnly: Bool
    public var readOnly: Bool   // 切れた後に残した表示
    /// PC が「知らせる」と付けた物か（一覧の1件の値。無ければ true。真偽値・"true"/"false" を読む）
    public var notify: Bool {
        switch raw["notify"] {
        case .bool(let value)?: return value
        case .string(let text)?: return text.caseInsensitiveCompare("false") != .orderedSame
        default: return true
        }
    }
    public init(source: String, raw: JSONValue, id: String, remoteId: String, headingOnly: Bool, readOnly: Bool) {
        self.source = source
        self.raw = raw
        self.id = id
        self.remoteId = remoteId
        self.headingOnly = headingOnly
        self.readOnly = readOnly
    }
}
@MainActor @Observable public final class DecisionStore {
    /// 受けた時刻（ms）。作成時刻が「今より1分を超えて未来」かを見るのに使う（本番はアプリの時計。試験は固定）
    @ObservationIgnored private let nowMs: () -> Int64
    public init(nowMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        self.nowMs = nowMs
    }
    /// PC の登録 → 判断待ちの id（"<source>~<元の id>"。Decision.id と同じ）→ 作成時刻（ms）。PC が notice で送った値だけ。届いた時刻は入れない。
    /// PC ごとに分けて持つ（id の文字で前方一致を見ない。結合文字で始まる id でも、外した PC の分は消える）。画面が読むので、変わったら知らせる
    private var createdBySource: [String: [String: Int64]] = [:]
    /// この判断待ちの作成時刻（ms）。無い・無効なら nil（U6）
    public func createdMs(for decision: Decision) -> Int64? { createdBySource[decision.source]?[decision.id] }
    public private(set) var items: [Decision] = []
    /// 今の一覧の id（全部の PC）。items を作り直す時にだけ作る（回答の結果ごとに一覧を数え直さない）。画面は読まない（変化は知らせない）
    @ObservationIgnored public private(set) var ids: Set<String> = []
    // 元の値（PC ごと。見せる一覧は、ここから items を作り直す）。画面は items だけを読む
    @ObservationIgnored private var rawBySource: [String: [JSONValue]] = [:]
    @ObservationIgnored private var sourceOrder: [String] = []   // Kotlin の linkedMapOf と同じ: 初めて入れた順。外したら末尾に戻る

    /// 見出しだけ（notice）。閲覧のみで残している本文は消さず、見出しだけ合わせる（設計 7.6 E2）。
    public func applyNotice(source: String, machineName: String, message: JSONValue) {
        let incoming = Self.normalize(message, source: source, machineName: machineName, notice: true)
        let current = rawBySource[source] ?? []
        let merged = ReadRetentionPolicy.mergeNoticePreservingReadOnly(current: current, incomingNoticeItems: incoming)
        // 作成時刻は、この notice の値で置く（無い・無効なら、その id の値は消す）。一覧に無い id は入れない。並べ直しは1回だけ（時刻を入れた後の並びを出す）
        let live = Set(merged.map { $0.string("id") })
        var times: [(id: String, ms: Int64?)] = []
        var seen = Set<String>()
        for original in message.array("decisions") {
            let remote = original.string("id")
            let id = source + "~" + remote
            guard !remote.isEmpty, seen.insert(remote).inserted, live.contains(id) else { continue }
            times.append((id, Self.validCreated(original["created_unix_ms"], nowMs: nowMs())))
        }
        store(source, merged, times: times)
    }
    /// 全部（snapshot）。この PC の一覧を入れ替える。
    public func applySnapshot(source: String, machineName: String, message: JSONValue) {
        store(source, Self.normalize(message, source: source, machineName: machineName, notice: false))
    }
    /// 中身を捨て、見出しだけにする。見出しだけにした項目の kind は agent_prompt にする（K/DecisionService.kt:127）
    public func lock(source: String) {
        guard let raws = rawBySource[source] else { return }
        store(source, raws.map { raw in
            .object([
                "id": .string(raw.string("id")),
                "source": .string(raw.string("source")),
                "raw_title": .string(raw.string("raw_title")),
                "kind": .string("agent_prompt"),
                "locked": .bool(true),
                "notify": .bool(Self.flag(raw, "notify", default: false)),
                "location": .string(raw.string("location")),
                "options": .array([]),
            ])
        })
    }
    /// 切れた後も読める本文を、閲覧のみとして残す（ReadRetentionPolicy を使う）。
    public func markReadOnly(source: String) {
        guard let raws = rawBySource[source] else { return }
        store(source, ReadRetentionPolicy.markOfflineReadOnly(raws))
    }
    /// PC の登録を外す（取り消し・PC を消した・置き換えた）。見出しも消す。
    public func remove(source: String) {
        rawBySource[source] = nil
        sourceOrder.removeAll { $0 == source }
        createdBySource[source] = nil
        rebuild()
    }

    private func store(_ source: String, _ raws: [JSONValue], times: [(id: String, ms: Int64?)] = []) {
        if rawBySource[source] == nil { sourceOrder.append(source) }
        rawBySource[source] = raws
        // notice の時刻を入れ（nil は消す）、一覧に無くなった id の時刻は消す（同じ id がまた来ても、時刻が無ければ nil）。そのあと1回だけ並べ直す
        let live = Set(raws.map { $0.string("id") })
        var table = createdBySource[source] ?? [:]
        for time in times { table[time.id] = time.ms }
        createdBySource[source] = table.filter { live.contains($0.key) }
        rebuild()
    }

    /// 作成時刻として使える値（数で、0 より大きく、今より1分を超えて未来でない）。それ以外は nil
    private static func validCreated(_ value: JSONValue?, nowMs: Int64) -> Int64? {
        guard let ms = value?.intValue, ms > 0, ms <= nowMs + 60_000 else { return nil }
        return ms
    }

    /// 並び: PC ごとのまとまりは初めて入れた順。その中は、作成時刻がある物を古い順、無い物は後ろに、同じ時刻どうし・無い物どうしは id の順（届いた順に頼らない）
    private func rebuild() {
        items = sourceOrder.flatMap { source in
            Self.ordered(rawBySource[source] ?? [], times: createdBySource[source] ?? [:]).map { raw -> Decision in
                let id = raw.string("id")
                return Decision(
                    source: source, raw: raw, id: id,
                    remoteId: String(decoding: id.utf8.dropFirst(source.utf8.count + 1), as: UTF8.self),   // "~" の直後に結合文字があっても、"~" だけを切る
                    headingOnly: raw.bool("locked"), readOnly: raw.bool("offline_readonly"))
            }
        }
        ids = Set(items.map(\.id))
    }

    private static func ordered(_ raws: [JSONValue], times: [String: Int64]) -> [JSONValue] {
        raws.sorted { a, b in
            let ia = a.string("id"), ib = b.string("id")
            switch (times[ia], times[ib]) {
            case let (x?, y?): return x != y ? x < y : ia < ib
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return ia < ib
            }
        }
    }

    /// PC から届いた一覧を、表示用の項目に直す（Kotlin の updateDecisions と同じ）。
    /// decisions が配列でなければ空の一覧。項目は、オブジェクトで、id が空でない文字列のものだけ使う。
    /// 同じ id の2つ目以降は捨てる（一覧の id を一意に保つ。Kotlin の決まりは無いので、ここで決めた）。
    private static func normalize(_ message: JSONValue, source: String, machineName: String, notice: Bool) -> [JSONValue] {
        var seen = Set<String>()   // 画面の一覧が id を見分けるのと同じ、Swift の == で比べる
        var out: [JSONValue] = []
        for original in message.array("decisions") {
            guard case .object(var fields) = original else { continue }
            let remote = original.string("id")
            if remote.isEmpty || !seen.insert(remote).inserted { continue }
            if notice {
                fields = [
                    "raw_title": .string(original.string("title")),
                    "kind": .string("agent_prompt"),
                    "locked": .bool(true),
                    "notify": .bool(flag(original, "notify", default: true)),
                    "location": .string(([machineName] + originPlace(original["origin"] ?? .null)).joined(separator: "｜")),
                    "options": .array([]),
                ]
            } else {
                fields["location"] = .string(machineName + "｜" + original.string("location"))
            }
            fields["id"] = .string(source + "~" + remote)
            fields["source"] = .string(source)
            out.append(.object(fields))
        }
        return out
    }

    /// notice の origin: オブジェクトなら workspace_label と pane_id、文字列ならそれ。空は除く。
    private static func originPlace(_ origin: JSONValue) -> [String] {
        switch origin {
        case .object:
            return [origin.string("workspace_label"), origin.string("pane_id")].filter { !$0.isEmpty }
        case .string(let text):
            return text.isEmpty ? [] : [text]
        default:
            return []
        }
    }

    /// Kotlin の optBoolean と同じ: 真偽値、または "true"・"false"（大文字小文字を問わない）。ほかは既定値。
    private static func flag(_ item: JSONValue, _ key: String, default fallback: Bool) -> Bool {
        switch item[key] {
        case .bool(let value)?: return value
        case .string(let text)?:
            if text.caseInsensitiveCompare("true") == .orderedSame { return true }
            if text.caseInsensitiveCompare("false") == .orderedSame { return false }
            return fallback
        default: return fallback
        }
    }
}
