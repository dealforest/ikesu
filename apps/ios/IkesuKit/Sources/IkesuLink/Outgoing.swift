import Foundation
import IkesuProtocol
public enum Outgoing {   // どれも JSONValue を返す。キーは設計 8.1 の表のとおり（足しも引きもしない）
    public static func pair(proof: Data, name: String, operateSPKI: Data) -> JSONValue {
        .object(["type": .string("pair"), "proof": .string(B64.urlEncode(proof)), "name": .string(name), "operate": .string(B64.urlEncode(operateSPKI))])
    }
    public static func operate(hashes: [Data], signatureDER: Data) -> JSONValue {
        .object(["type": .string("operate"), "hashes": .array(hashes.map { .string(B64.urlEncode($0)) }), "sig": .string(B64.urlEncode(signatureDER))])
    }
    public static func operateEnd() -> JSONValue {
        .object(["type": .string("operate_end")])
    }
    public static func answer(id: String, options: [String], text: String, images: [Data], sequence: String) -> JSONValue {
        .object([
            "type": .string("answer"), "id": .string(id),
            "options": .array(options.map { .string($0) }), "text": .string(text),
            "images": .array(images.map { .string(B64.stdEncode($0)) }), "sequence": .string(sequence),
        ])
    }
    public static func later(id: String) -> JSONValue {
        .object(["type": .string("later"), "id": .string(id)])
    }
    public static func mediaFetch(requestId: String, decisionId: String, key: String) -> JSONValue {   // 判断待ちから。decisionId は Decision.remoteId
        .object(["type": .string("media_fetch"), "request_id": .string(requestId), "decision_id": .string(decisionId), "key": .string(key)])
    }
    public static func mediaFetch(requestId: String, path: String) -> JSONValue {   // パスから
        .object(["type": .string("media_fetch"), "request_id": .string(requestId), "path": .string(path)])
    }
    public static func mediaCancel(requestId: String) -> JSONValue {
        .object(["type": .string("media_cancel"), "request_id": .string(requestId)])
    }
    public static func screenOpen(cols: Int, rows: Int) -> JSONValue {
        .object(["type": .string("screen_open"), "cols": .int(Int64(cols)), "rows": .int(Int64(rows))])
    }
    public static func screenResize(screen: Int, cols: Int, rows: Int) -> JSONValue {
        .object(["type": .string("screen_resize"), "screen": .int(Int64(screen)), "cols": .int(Int64(cols)), "rows": .int(Int64(rows))])
    }
    public static func screenInput(screen: Int, data: Data, beat: Int) -> JSONValue {
        .object(["type": .string("screen_input"), "screen": .int(Int64(screen)), "beat": .int(Int64(beat)), "data": .string(B64.stdEncode(data))])
    }
    public static func screenReply(screen: Int, data: Data, beat: Int) -> JSONValue {
        .object(["type": .string("screen_reply"), "screen": .int(Int64(screen)), "beat": .int(Int64(beat)), "data": .string(B64.stdEncode(data))])
    }
    public static func screenFile(screen: Int, name: String, data: Data, beat: Int) -> JSONValue {
        .object(["type": .string("screen_file"), "screen": .int(Int64(screen)), "beat": .int(Int64(beat)), "name": .string(name), "data": .string(B64.stdEncode(data))])
    }
    public static func screenClose(screen: Int) -> JSONValue {
        .object(["type": .string("screen_close"), "screen": .int(Int64(screen))])
    }
}
