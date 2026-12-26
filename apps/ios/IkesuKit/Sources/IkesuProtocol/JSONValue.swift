import Foundation
/// JSON の読み取りの上限に当たった理由（JSONSerialization に渡す前に断る）
public enum JSONLimitError: Error, Equatable {
    case tooManyElements
    /// 生の NUL（0x00）がある。JSON は文字列の中にも生の NUL を置けないので、UTF-8 以外（UTF-16・UTF-32）の入力として断る
    case notUTF8
}

public enum JSONValue: Equatable, Sendable {
    case null, bool(Bool), int(Int64), double(Double), string(String), array([JSONValue]), object([String: JSONValue])

    /// 既定の上限（文字列の外の `[`・`{`・`,` の数）
    static let defaultMaxElements = 1_000_000

    public init(parsing data: Data) throws {
        try self.init(parsing: data, maxElements: JSONValue.defaultMaxElements)
    }

    /// 試験用の上限を指定できる版（internal）。文字列の外の `[`・`{`・`,` を1回の走査で数え、maxElements を超えたら投げる。
    /// 文字列の中（`\"` の逃がしを含む）の記号は数えない。
    /// 生の NUL が1つでもあれば、JSONSerialization に渡す前に `notUTF8` で断る。要素数の数え方（バイト単位）と
    /// 後段の解析が同じ文字コード（UTF-8）を読むことを、この検査で保証する。
    init(parsing data: Data, maxElements: Int) throws {
        if data.contains(0x00) { throw JSONLimitError.notUTF8 }
        var count = 0
        var inString = false
        var escaped = false
        for byte in data {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == 0x5C {   // \
                    escaped = true
                } else if byte == 0x22 {   // "
                    inString = false
                }
            } else {
                switch byte {
                case 0x22:
                    inString = true
                case 0x5B, 0x7B, 0x2C:     // [ { ,
                    count += 1
                    if count > maxElements { throw JSONLimitError.tooManyElements }
                default:
                    break
                }
            }
        }
        let any = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        self = JSONValue.from(any)
    }

    // NSNumber の中身で型を分ける。真偽値は CFBoolean、浮動小数は "d"/"f"、それ以外は整数。
    private static func from(_ any: Any) -> JSONValue {
        switch any {
        case is NSNull:
            return .null
        case let s as String:
            return .string(s)
        case let a as [Any]:
            return .array(a.map(from))
        case let o as [String: Any]:
            return .object(o.mapValues(from))
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
            let type = String(cString: n.objCType)
            if type == "d" || type == "f" { return .double(n.doubleValue) }
            if type == "Q", n.uint64Value > UInt64(Int64.max) { return .double(n.doubleValue) }
            return .int(n.int64Value)
        default:
            return .null
        }
    }

    /// 持っているメモリのおおよその量（バイト）。数・真偽値・null は 0、文字列は UTF-8 の長さ。
    /// 配列は要素1つにつき 32 と、その中身。オブジェクトは項目1つにつき 64 と、キーの長さと、その中身。
    /// 配列とオブジェクトは、自分自身の分として 32 を足す。足し算はあふれない（上限に当たれば Int.max）
    public var estimatedMemory: Int {
        switch self {
        case .null, .bool, .int, .double: return 0
        case .string(let s): return s.utf8.count
        case .array(let a):
            return Self.addSaturated(32, a.reduce(0) { Self.addSaturated($0, Self.addSaturated(32, $1.estimatedMemory)) })
        case .object(let o):
            return Self.addSaturated(32, o.reduce(0) { sum, item in
                Self.addSaturated(sum, Self.addSaturated(64, Self.addSaturated(item.key.utf8.count, item.value.estimatedMemory)))
            })
        }
    }

    static func addSaturated(_ a: Int, _ b: Int) -> Int {   // internal（試験で、あふれた時の値を確かめる）
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? Int.max : sum
    }

    public func serialized() -> Data {   // キーは並べ替える（.sortedKeys）。スラッシュを逃がさない
        // PANIC: 中身は JSON で表せる型だけ（NaN と無限大は JSON で表せないが、読み取りでは作られず、アプリが作る値にも無い）
        try! JSONSerialization.data(withJSONObject: any,
                                    options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes])
    }

    private var any: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return NSNumber(value: b)
        case .int(let i): return NSNumber(value: i)
        case .double(let d): return NSNumber(value: d)
        case .string(let s): return s
        case .array(let a): return a.map { $0.any }
        case .object(let o): return o.mapValues { $0.any }
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    public var stringValue: String? {   // .string だけ
        if case .string(let s) = self { return s }
        return nil
    }

    public var intValue: Int64? {   // .int、または小数部が 0 の .double。**Int64 に入らない値（1e30 など）は nil**（Int64(exactly:) で変える。Int64(d) は、範囲の外で落ちる）
        switch self {
        case .int(let i): return i
        case .double(let d): return Int64(exactly: d)
        default: return nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public func string(_ key: String) -> String { self[key]?.stringValue ?? "" }   // 無い・型が違うなら ""（Kotlin の optString）
    public func int(_ key: String, _ fallback: Int64 = 0) -> Int64 { self[key]?.intValue ?? fallback }
    public func bool(_ key: String) -> Bool { self[key]?.boolValue ?? false }
    public func array(_ key: String) -> [JSONValue] { self[key]?.arrayValue ?? [] }
}
