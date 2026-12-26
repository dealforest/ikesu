import Foundation
public struct Machine: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name, relay, room, bridge, device, tag: String
    public var permissions: [String]
    public var pcKey: String { room + "|" + bridge }   // room + "|" + bridge。同じ PC かどうかの判定だけに使う。id には使わない
    public init(id: String, name: String, relay: String, room: String, bridge: String, device: String, tag: String, permissions: [String]) {
        self.id = id
        self.name = name
        self.relay = relay
        self.room = room
        self.bridge = bridge
        self.device = device
        self.tag = tag
        self.permissions = permissions
    }
}
public enum MachineList {
    public static func adding(_ m: Machine, to list: [Machine]) -> [Machine] {   // 同じ id・同じ pcKey のものを除いて、末尾に足す（K/Machines.kt:80。id は新しいものになる = 前の登録の下書きや置き場を引き継がない）
        list.filter { $0.id != m.id && $0.pcKey != m.pcKey } + [m]
    }

    public static func encode(_ list: [Machine]) -> Data {
        do {
            return try JSONEncoder().encode(list)
        } catch {
            // PANIC: 中身は文字列だけの Codable（Machine）。符号化が失敗するのは、プログラムの誤りだけ
            preconditionFailure("Machine の符号化に失敗: \(error)")
        }
    }

    /// 1件ずつ読む。壊れた要素（id・permissions の無い古い形など）は、その要素だけ捨てる。
    /// 配列として読めなければ []。
    public static func decode(_ data: Data) -> [Machine] {   // 壊れていれば []
        guard case .array(let items) = (try? JSONValue(parsing: data)) ?? .null else { return [] }
        let decoder = JSONDecoder()
        return items.compactMap { item in
            try? decoder.decode(Machine.self, from: item.serialized())
        }
    }
}
