import XCTest
import IkesuProtocol
import IkesuCore
import IkesuLink

/// ScreenSession の試験の共通の土台（偽の接続・偽の時計）。試験のファイルは、これを継いで、試験だけを書く
@MainActor
class ScreenSessionTestCase: XCTestCase {
    /// handle の戻り値（届いた順。採用しない・無視は nil）
    var notices: [ScreenSession.Notice?] = []

    /// 試験の土台: 機械 ids を全部操作できる状態にし、画面を今の PC（ids[0]）に選ぶ。合図・出来事は、ScreenSession へ届ける
    func fixture(_ ids: [String] = ["A"]) async throws -> (Rig, ScreenSession) {
        let rig = Rig()
        let s = ScreenSession(connections: rig.cm, clock: rig.clock)
        rig.cm.onEvent = { [unowned rig] e in
            rig.events.append(e)
            if case .message(let src, let gen, let json) = e {
                self.notices.append(s.handle(message: json, source: src, generation: gen))
            }
        }
        rig.cm.setForeground(true)
        rig.cm.setMachines(ids.map { rig.mach($0) })
        for (i, id) in ids.enumerated() {
            try await makeOperable(rig, id, rig.links.made[i])
        }
        s.select(source: ids[0])
        return (rig, s)
    }

    /// 偽の PC から1通届け、ScreenSession が処理し終えるまで待つ
    func deliver(_ rig: Rig, _ link: FakeLink, _ json: JSONValue) async throws {
        let before = rig.events.count
        link.emit(.message(json))
        try await rig.until { rig.events.count > before }
    }

    func screenOpened(_ n: Int64 = 5) -> JSONValue { cmsg("screen_opened", ["screen": .int(n)]) }
    func screenClosed(_ n: Int64) -> JSONValue { cmsg("screen_closed", ["screen": .int(n)]) }
    func screenData(_ n: Int64, _ bytes: Data) -> JSONValue {
        cmsg("screen_data", ["screen": .int(n), "data": .string(B64.stdEncode(bytes))])
    }

    /// OSC 7767 の合図（ESC ] 7767 ; ikesu-ui ; <base64 の JSON> BEL）
    func signal(_ json: String) -> Data {
        var d = Data([0x1B]) + Data("]7767;ikesu-ui;".utf8)
        d += Data(Data(json.utf8).base64EncodedString().utf8)
        d += Data([0x07])
        return d
    }
    static let menu3 = #"{"kind":"menu","title":"pick","items":[{"label":"a","detail":"","separator":false,"disabled":false},{"label":"b","detail":"","separator":false,"disabled":false},{"label":"c","detail":"","separator":false,"disabled":false}],"sel":0,"filterable":false}"#
    static let dialogInput = #"{"kind":"dialog","title":"t","detail":"d","lines":[],"input":"","confirm":"ok","cancel":"no"}"#
    static let dialogNoInput = #"{"kind":"dialog","title":"t","detail":"d","lines":[],"confirm":"ok","cancel":"no"}"#

    /// 送った通のうち、受け付けられた物の type
    func acceptedTypes(_ link: FakeLink) -> [String] { link.accepted.map { $0.string("type") } }
    func acceptedCount(_ link: FakeLink, _ type: String) -> Int { acceptedTypes(link).filter { $0 == type }.count }
    /// 受け付けられた screen_input の中身（バイト）
    func acceptedInputs(_ link: FakeLink) -> [Data] {
        link.accepted.filter { $0.string("type") == "screen_input" }.map { B64.stdDecode($0.string("data")) ?? Data() }
    }

    /// 画面を開いた状態（PC A・番号 5・大きさ 80×24）
    func openScreen(_ rig: Rig, _ s: ScreenSession, _ link: FakeLink, n: Int64 = 5) async throws {
        s.viewSize(cols: 80, rows: 24)
        XCTAssertEqual(acceptedCount(link, "screen_open"), 1, "開く要求が1つ出る")
        try await deliver(rig, link, screenOpened(n))
        XCTAssertEqual(s.screenId, Int(n))
    }

    /// ScreenSession の知らせを、偽の接続への呼び出し（rig.trace の "L0:…"）と同じ1本の記録に並べる（順を比べる試験で使う）
    func traceCallbacks(_ rig: Rig, _ s: ScreenSession) {
        let trace = rig.trace
        s.onReset = { [unowned s] in let src = s.source ?? "-"; trace.withLock { $0.append("S:reset(\(src))") } }
        s.onScreenBytes = { d in trace.withLock { $0.append("S:bytes(\(String(decoding: d, as: UTF8.self)))") } }
        s.onHeldFileDropped = { [unowned s] in let src = s.source ?? "-"; trace.withLock { $0.append("S:heldDropped(\(src))") } }
        s.onFilesUnconfirmed = { trace.withLock { $0.append("S:unconfirmed") } }
        s.onFileSaved = { p in trace.withLock { $0.append("S:saved(\(p))") } }
        s.onProgressTimedOut = { trace.withLock { $0.append("S:timedOut") } }
    }
    /// 上の記録のうち、ScreenSession の知らせだけ
    func callbacks(_ rig: Rig) -> [String] { rig.traceSnapshot().filter { $0.hasPrefix("S:") } }
}
