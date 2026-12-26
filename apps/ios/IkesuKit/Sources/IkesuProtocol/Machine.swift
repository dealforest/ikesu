import Foundation
public struct Machine: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name, relay, room, bridge, device, tag: String
    public var permissions: [String]
    public var pcKey: String { room + "|" + bridge }   // room + "|" + bridge。同じ PC かどうかの判定だけに使う。id には使わない
    /// 名前の上限（Unicode スカラーの数）。判断待ちの行は PC 名を行の数だけ複製するので、長い名前を入れない
    public static let maxNameScalars = 128

    /// 名前は先頭 maxNameScalars 個のスカラーまでに切る（結合文字の途中で切れても、文字列は正しく作られる）。
    /// init(from:) も通るので、保存済み・受信した名前も同じに切られる
    public init(id: String, name: String, relay: String, room: String, bridge: String, device: String, tag: String, permissions: [String]) {
        self.id = id
        self.name = String(String.UnicodeScalarView(name.unicodeScalars.prefix(Machine.maxNameScalars)))
        self.relay = relay
        self.room = room
        self.bridge = bridge
        self.device = device
        self.tag = tag
        self.permissions = permissions
    }

    /// 読む時も init(id:…) を通す（名前の上限を、保存済みの物にも効かせる）
    private enum CodingKeys: String, CodingKey { case id, name, relay, room, bridge, device, tag, permissions }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(String.self, forKey: .id),
                  name: try c.decode(String.self, forKey: .name),
                  relay: try c.decode(String.self, forKey: .relay),
                  room: try c.decode(String.self, forKey: .room),
                  bridge: try c.decode(String.self, forKey: .bridge),
                  device: try c.decode(String.self, forKey: .device),
                  tag: try c.decode(String.self, forKey: .tag),
                  permissions: try c.decode([String].self, forKey: .permissions))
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
