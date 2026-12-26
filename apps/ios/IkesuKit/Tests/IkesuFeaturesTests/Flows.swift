import Foundation
import IkesuProtocol
import IkesuCore
import IkesuLink
import IkesuFeatures

// 試験の材料。IkesuFeaturesTests の全部と、アプリの側の試験（AppTests。project.yml が、このファイルも入れる）が使う。
// 公開の口だけを使う（@testable を付けない。アプリの側の試験からは、内部の口が見えない）

/// 登録 ID ごとに別の PC（room|bridge が違う）。同じ room|bridge は、同じ PC の登録し直しになる
@MainActor func machineOf(_ id: String, name: String? = nil) -> Machine {   // name を省くと「PC <id>」
    Machine(id: id, name: name ?? "PC \(id)", relay: "wss://relay.example", room: "room-\(id)", bridge: "bridge-\(id)", device: "dev", tag: "tag", permissions: [])
}

func jmsg(_ type: String, _ extra: [String: JSONValue] = [:]) -> JSONValue {
    var o = extra
    o["type"] = .string(type)
    return .object(o)
}

/// 他の Task に順を譲る（起きないことを見る時。待つ時間は決めない）
@MainActor func settle() async { for _ in 0..<200 { await Task.yield() } }

/// 条件が成り立つまで、他の Task に順を譲って待つ（上限は回数。成り立てば早く戻る）。成り立たなければ失敗
@MainActor func waitFor(_ cond: () -> Bool) async throws {
    for _ in 0..<200_000 {   // 状態が成り立てば、すぐ戻る。負荷が高い時の順番待ちの余裕
        if cond() { return }
        await Task.yield()
    }
    if !cond() { throw FakeFailure() }
}

/// 起動済みの AppModel（鍵あり・PC は無い）。鍵を作ってから start する
@MainActor func startedApp(key: Bool = true) -> (AppModel, World) {
    let w = World()
    let app = AppModel(w.deps())
    if key { try? w.key.reset() }
    w.key.signing.setOutcome(.signed(Data([1])))   // 空の署名は、接続が「使えない」と返す（CM の決まり）
    app.start()
    return (app, w)
}

/// PC を登録して接続を作らせ、握手まで進める。前面にいて鍵があれば、握手の後に認証が1回出る
@MainActor func addHandshaken(_ app: AppModel, _ w: World, _ m: Machine) async throws -> FakeLink {
    let before = w.links.made.count
    try app.addMachine(m)
    try await waitFor { w.links.made.count > before }
    let link = w.links.made[before]
    link.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
    try await waitFor { app.connections.sources[m.id]?.auth == .headingsOnly || app.connections.sources[m.id]?.auth == .awaitingOperateOK }
    return link
}

/// 握手の後、認証の operate が送られ、operate_ok で操作できる状態まで進める
@MainActor func addOperable(_ app: AppModel, _ w: World, _ m: Machine) async throws -> FakeLink {
    let link = try await addHandshaken(app, w, m)
    app.unlockTapped()   // 2台目以降は、握手だけでは認証が出ない（印が無い）ので、(a) で出す
    try await waitFor { link.sent.contains { $0["type"]?.stringValue == "operate" } }
    link.emit(.message(jmsg("operate_ok")))
    try await waitFor { app.connections.sources[m.id]?.auth == .operable }
    return link
}

/// 1台を操作できる状態にし、画面を1つ開く（番号は 1）。端末は弱く持たれるので、呼ぶ側が terminal を生かしておく
@MainActor func addOperableWithScreen(_ app: AppModel, _ w: World, _ id: String, terminal: any TerminalRendering, name: String? = nil) async throws -> FakeLink {
    let link = try await addOperable(app, w, machineOf(id, name: name))
    app.attachTerminal(terminal)
    terminal.onSize?(80, 24)
    try await waitFor { link.sent.contains { $0["type"]?.stringValue == "screen_open" } }
    link.emit(.message(jmsg("screen_opened", ["screen": .int(1), "terminal_reply": .bool(false)])))
    try await waitFor { app.screen.screenId == 1 }
    return link
}
