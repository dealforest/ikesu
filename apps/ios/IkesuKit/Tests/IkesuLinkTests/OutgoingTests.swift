import Foundation
import XCTest
import IkesuProtocol
@testable import IkesuLink

/// 設計 8.1 の表（送るキーの唯一の置き場）。メッセージ → キーの集合。
private let keyTable: [String: Set<String>] = [
    "pair": ["type", "proof", "name", "operate"],
    "operate": ["type", "hashes", "sig"],
    "operate_end": ["type"],
    "answer": ["type", "id", "options", "text", "images", "sequence"],
    "later": ["type", "id"],
    "media_fetch（判断待ちから）": ["type", "request_id", "decision_id", "key"],
    "media_fetch（パスから）": ["type", "request_id", "path"],
    "media_cancel": ["type", "request_id"],
    "screen_open": ["type", "cols", "rows"],
    "screen_resize": ["type", "screen", "cols", "rows"],
    "screen_input": ["type", "screen", "beat", "data"],
    "screen_reply": ["type", "screen", "beat", "data"],
    "screen_file": ["type", "screen", "beat", "name", "data"],
    "screen_close": ["type", "screen"],
]

private func objectKeys(_ value: JSONValue) -> Set<String> {
    guard case .object(let fields) = value else { return [] }
    return Set(fields.keys)
}

/// Outgoing の公開の関数を1つ残らず呼び、書き出した JSON のキーの集合を表と比べる。
/// 関数の数はソースの宣言の数と比べる（関数を足して表に行を足さないと落ちる）。
final class OutgoingTests: XCTestCase {
    private func allCalls() -> [(name: String, value: JSONValue)] {
        [
            ("pair", Outgoing.pair(proof: Data([1, 2, 3]), name: "iPhone (iPhone18,1)", operateSPKI: Data([0xfb, 0xff]))),
            ("operate", Outgoing.operate(hashes: [Data([0xfb, 0xff])], signatureDER: Data([0x30, 0x01]))),
            ("operate_end", Outgoing.operateEnd()),
            ("answer", Outgoing.answer(id: "d1", options: ["a"], text: "t", images: [Data([0xfb, 0xff])], sequence: "s1")),
            ("later", Outgoing.later(id: "d1")),
            ("media_fetch（判断待ちから）", Outgoing.mediaFetch(requestId: "r1", decisionId: "d1", key: "k1")),
            ("media_fetch（パスから）", Outgoing.mediaFetch(requestId: "r1", path: "/tmp/x.png")),
            ("media_cancel", Outgoing.mediaCancel(requestId: "r1")),
            ("screen_open", Outgoing.screenOpen(cols: 80, rows: 24)),
            ("screen_resize", Outgoing.screenResize(screen: 3, cols: 100, rows: 30)),
            ("screen_input", Outgoing.screenInput(screen: 3, data: Data([0x61]), beat: 7)),
            ("screen_reply", Outgoing.screenReply(screen: 3, data: Data([0x1b]), beat: 7)),
            ("screen_file", Outgoing.screenFile(screen: 3, name: "a.txt", data: Data([0x41]), beat: 7)),
            ("screen_close", Outgoing.screenClose(screen: 3)),
        ]
    }

    func testEveryPublicFunctionMatchesTheKeyTable() throws {
        let calls = allCalls()
        // 表の行ごとに、呼んだ関数の type が表の名前と合い、キーの集合が表と完全に同じ
        let types = calls.map { $0.value["type"]?.stringValue ?? "" }
        XCTAssertEqual(calls.count, keyTable.count, "表の行の数と、呼んだ関数の数が違う")
        XCTAssertEqual(Set(types).count, 13, "type は 13 種類（media_fetch は2つの形）")
        for call in calls {
            let expected = keyTable[call.name]
            XCTAssertNotNil(expected, "表に無い関数: \(call.name)")
            XCTAssertEqual(objectKeys(call.value), expected, "キーの集合が表と違う: \(call.name)")
        }
    }

    /// 送る中身を、丸ごと比べる（列と行・番号と心拍の取り違え、base64 の種類の取り違えを見つける。引数は全部違う値にする）
    func testEveryMessageOnTheWire() {
        let odd = Data([0xfb, 0xff])   // 標準の base64 は "+/8="、URL 用は "-_8"
        let wire: [(JSONValue, String)] = [
            (Outgoing.pair(proof: odd, name: "n", operateSPKI: odd + [1]), #"{"name":"n","operate":"-_8B","proof":"-_8","type":"pair"}"#),
            (Outgoing.operate(hashes: [odd, Data([1])], signatureDER: odd), #"{"hashes":["-_8","AQ"],"sig":"-_8","type":"operate"}"#),
            (Outgoing.operateEnd(), #"{"type":"operate_end"}"#),
            (Outgoing.answer(id: "d", options: ["z", "a"], text: "t/\n", images: [odd, Data([1])], sequence: "q"),
             #"{"id":"d","images":["+/8=","AQ=="],"options":["z","a"],"sequence":"q","text":"t/\n","type":"answer"}"#),
            (Outgoing.later(id: "d"), #"{"id":"d","type":"later"}"#),
            (Outgoing.mediaFetch(requestId: "r", decisionId: "d", key: "k"), #"{"decision_id":"d","key":"k","request_id":"r","type":"media_fetch"}"#),
            (Outgoing.mediaFetch(requestId: "r", path: "/tmp/x"), #"{"path":"/tmp/x","request_id":"r","type":"media_fetch"}"#),
            (Outgoing.mediaCancel(requestId: "r"), #"{"request_id":"r","type":"media_cancel"}"#),
            (Outgoing.screenOpen(cols: 80, rows: 24), #"{"cols":80,"rows":24,"type":"screen_open"}"#),
            (Outgoing.screenResize(screen: 3, cols: 80, rows: 24), #"{"cols":80,"rows":24,"screen":3,"type":"screen_resize"}"#),
            (Outgoing.screenInput(screen: 3, data: odd, beat: 7), #"{"beat":7,"data":"+/8=","screen":3,"type":"screen_input"}"#),
            (Outgoing.screenReply(screen: 3, data: odd, beat: 7), #"{"beat":7,"data":"+/8=","screen":3,"type":"screen_reply"}"#),
            (Outgoing.screenFile(screen: 3, name: "f", data: odd, beat: 7), #"{"beat":7,"data":"+/8=","name":"f","screen":3,"type":"screen_file"}"#),
            (Outgoing.screenClose(screen: 3), #"{"screen":3,"type":"screen_close"}"#),
        ]
        XCTAssertEqual(wire.count, keyTable.count)
        for (value, expected) in wire { XCTAssertEqual(value.serializedString(), expected) }
    }

    func testPublicFunctionCountMatchesTheSourceDeclarations() throws {
        // 試験は #filePath から Sources/IkesuLink/Outgoing.swift を読む。公開の関数の宣言の数 = 表の行の数。
        let here = URL(fileURLWithPath: #filePath)
        let source = here.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/IkesuLink/Outgoing.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        let declared = text.components(separatedBy: "\n").filter { $0.contains("public static func") }.count
        XCTAssertEqual(declared, keyTable.count, "Outgoing の公開の関数が増えた・減った。表（8.1）と試験の呼び出しを直す")
    }

    func testAnswerWithEmptyArraysKeepsBothKeys() {
        let value = Outgoing.answer(id: "d", options: [], text: "", images: [], sequence: "q")
        XCTAssertEqual(value["options"], .array([]))
        XCTAssertEqual(value["images"], .array([]))
        XCTAssertTrue(value.serializedString().contains("\"images\":[]"))
        XCTAssertTrue(value.serializedString().contains("\"options\":[]"))
    }

    func testAnswerImageIsStandardBase64WithoutNameOrMime() {
        let value = Outgoing.answer(id: "d", options: ["1"], text: "x", images: [Data([0xfb, 0xff])], sequence: "q")
        XCTAssertEqual(value["images"], .array([.string("+/8=")]))
        XCTAssertEqual(objectKeys(value), keyTable["answer"])
    }

    func testOperateHashesAreBase64URL() {
        let value = Outgoing.operate(hashes: [Data([0xfb, 0xff])], signatureDER: Data([0xfb, 0xff]))
        XCTAssertEqual(value["hashes"], .array([.string("-_8")]))
        XCTAssertEqual(value["sig"], .string("-_8"))
    }

    func testBeatIsAnIntegerOnTheWire() {
        let value = Outgoing.screenInput(screen: 3, data: Data([0x61]), beat: 7)
        XCTAssertEqual(value["beat"], .int(7))
        let text = value.serializedString()
        XCTAssertTrue(text.contains("\"beat\":7"), text)
        XCTAssertFalse(text.contains("7.0"), text)
    }

    func testScreenNumbersAreIntegers() {
        let value = Outgoing.screenResize(screen: 5, cols: 120, rows: 40)
        XCTAssertEqual(value["screen"], .int(5))
        XCTAssertEqual(value["cols"], .int(120))
        XCTAssertEqual(value["rows"], .int(40))
    }

    func testScreenOpenAndResizeHaveNoBeat() {
        XCTAssertNil(Outgoing.screenOpen(cols: 80, rows: 24)["beat"])
        XCTAssertNil(Outgoing.screenResize(screen: 1, cols: 80, rows: 24)["beat"])
    }

    func testMediaFetchFromDecisionCarriesRemoteIdNotComposedKey() {
        let value = Outgoing.mediaFetch(requestId: "r-1", decisionId: "d-9", key: "img_1")
        XCTAssertEqual(value["decision_id"], .string("d-9"))
        XCTAssertEqual(value["key"], .string("img_1"))
        XCTAssertEqual(value["request_id"], .string("r-1"))
    }
}

private extension JSONValue {
    func serializedString() -> String { String(decoding: serialized(), as: UTF8.self) }
}
