import Foundation
import Observation
import IkesuProtocol
/// failed の文は「登録できませんでした: <理由>」（K/Pairing.kt:65-69）。**paired を受け入れる前に接続が閉じたら failed**。理由は LinkClose から決める:
/// PC が閉じた（1000 closed by bridge など）=「PC が登録を終わらせました。QR をもう一度出してください」、期限（.timeout）=「PC から返事がありません」、401 =「この QR は使えません。PC でもう一度出してください」、ほかは「接続が切れました」
public enum PairingState: Equatable, Sendable { case connecting, confirm(sas: String), done(Machine), failed(String) }

/// 登録の流れ（設計 8.4・6.7、K/Pairing.kt:18-84）。接続は LinkMaking で作り、握手の後 pair を送り、6桁を出し、paired を受けて Machine を作る。
@MainActor @Observable public final class PairingFlow {
    /// 登録の途中だけ持つ値（QR の中身・秘密・鍵）。やめた時・終わった時に捨てる。secret は読めなければ nil（start が失敗にする）
    private struct Pending {
        let code: PairingCode
        let secret: Data?
        let deviceName: String
        let operateSPKI: Data
        let noisePrivateKey: Data
    }

    @ObservationIgnored private let links: any LinkMaking
    @ObservationIgnored private let newMachineId: () -> String
    @ObservationIgnored private var pending: Pending?
    @ObservationIgnored private var link: (any RelayLinking)?
    /// 今の回の番号。やめた・終わった・接続を作り直すたびに進め、古い回から届く知らせを捨てる
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var started = false
    @ObservationIgnored private var stopped = false

    public private(set) var state: PairingState = .connecting

    public init(code: PairingCode, deviceName: String, noisePrivateKey: Data, operateSPKI: Data, links: any LinkMaking,
                newMachineId: @escaping () -> String) {   // 時計は受けない（期限は、接続 RelayLink の側が持つ）。**登録する PC の名前は、paired の name が先、無ければ QR の name**（K と同じ）
        self.links = links
        self.newMachineId = newMachineId
        self.pending = Pending(code: code, secret: B64.urlDecode(code.secret), deviceName: deviceName,
                               operateSPKI: operateSPKI, noisePrivateKey: noisePrivateKey)
    }

    public func start() {
        guard !started, !stopped, let p = pending else { return }
        started = true
        guard p.secret != nil else { finish(.failed(Self.prepareFailed), closeLink: false); return }
        let made: any RelayLinking
        do {
            made = try links.makePairingLink(code: p.code, noisePrivateKey: p.noisePrivateKey)
        } catch {
            finish(.failed(Self.prepareFailed), closeLink: false)
            return
        }
        link = made
        let g = generation
        Task { [weak self] in await self?.run(made, g) }
        made.start()
    }

    /// 接続を閉じ、QR の中身と6桁を捨てる。この後は、その回の ready・paired・error・closed を全部無視する（state を変えない・何も送らない）。
    /// 2回呼んでも同じ。終わった（.done・.failed）後は何もしない。
    public func cancel() {
        guard !isFinished else { return }
        stopped = true
        let l = link
        link = nil
        pending = nil
        generation += 1
        state = .connecting
        l?.close()
    }

    private static let prepareFailed = "登録できませんでした: 接続を準備できませんでした"
    private static let dataFailed = "登録できませんでした: PC の返事を読めませんでした"
    private static let cutFailed = "登録できませんでした: 接続が切れました"
    private static let failPrefix = "登録できませんでした: "

    private var isFinished: Bool {
        switch state {
        case .done, .failed: return true
        case .connecting, .confirm: return false
        }
    }

    /// 知らせを順に読む。読むたびに、回の番号が今のものかを確かめる（待っている間に cancel・次の回が起きうる）
    private func run(_ l: any RelayLinking, _ g: Int) async {
        for await event in l.events {
            guard g == generation else { return }
            switch event {
            case .ready(let hash): ready(hash, g)
            case .message(let json): message(json, g)
            }
        }
        let close = await l.closed()
        guard g == generation else { return }
        closed(close)
    }

    private func ready(_ hash: Data, _ g: Int) {
        guard g == generation, case .connecting = state, let p = pending, let secret = p.secret, let l = link else { return }
        let proof = RelayMath.pairProof(secret: secret, hash: hash)
        let msg = Outgoing.pair(proof: proof, name: p.deviceName, operateSPKI: p.operateSPKI)
        guard l.send(msg) else {
            finish(.failed(Self.cutFailed), closeLink: true)
            return
        }
        state = .confirm(sas: RelayMath.sas(secret: secret, hash: hash))
    }

    private func message(_ json: JSONValue, _ g: Int) {
        guard g == generation, !isFinished else { return }
        switch json["type"]?.stringValue {
        case "error":
            let text = json["message"]?.stringValue ?? ""
            finish(.failed(Self.failPrefix + (text.isEmpty ? "接続が切れました" : text)), closeLink: true)
        case "paired":
            guard case .confirm = state else { return }
            accept(json)
        default:
            return
        }
    }

    /// paired の中身を確かめてから Machine を作る。断ったら何も保存せず閉じる（device は 16 バイト・tag は小文字の16進 64 桁・permissions は知っている値の配列）
    private func accept(_ json: JSONValue) {
        guard let p = pending else { return }
        guard let device = json["device"]?.stringValue,
              B64.isCanonicalURL(device), B64.urlDecode(device, count: 16) != nil,
              let tag = json["tag"]?.stringValue, isLowerHex64(tag),
              let permissions = permissionList(json["permissions"]),
              let name = pcName(json["name"], fallback: p.code.name)
        else {
            finish(.failed(Self.dataFailed), closeLink: true)
            return
        }
        let m = Machine(id: newMachineId(), name: name, relay: p.code.relay, room: p.code.room, bridge: p.code.bridge,
                        device: device, tag: tag, permissions: permissions)
        finish(.done(m), closeLink: true)
    }

    private func closed(_ c: LinkClose) {
        guard !isFinished else { return }
        let reason: String
        if c.kind == .timeout {
            reason = "PC から返事がありません"
        } else if c.kind == .unauthorized || c.httpStatus == 401 {
            reason = "この QR は使えません。PC でもう一度出してください"
        } else if c.kind == .closedByBridge {
            reason = "PC が登録を終わらせました。QR をもう一度出してください"
        } else {
            reason = "接続が切れました"
        }
        finish(.failed(Self.failPrefix + reason), closeLink: false)
    }

    /// 終わりの状態を入れて、今の回を無効にする。closeLink が true なら、まだ開いている接続を閉じる
    private func finish(_ s: PairingState, closeLink: Bool) {
        let l = link
        link = nil
        pending = nil
        generation += 1
        state = s
        if closeLink { l?.close() }
    }
}

/// 知っている権限の値だけを受ける。無い（欠け）なら空の配列。null や型違い・知らない値は nil（断る）
private let knownPermissions: Set<String> = ["notify", "answer", "screen", "input"]

private func permissionList(_ v: JSONValue?) -> [String]? {
    switch v {
    case nil:
        return []
    case .array(let items)?:
        // 同じ権限は1つにする（最初に出た順）。知らない値は、重複の有無に関わらず断る
        var out: [String] = []
        var seen = Set<String>()
        for item in items {
            guard let s = item.stringValue, knownPermissions.contains(s) else { return nil }
            if seen.insert(s).inserted { out.append(s) }
        }
        return out
    default:
        return nil
    }
}

/// 登録する PC の名前。無い・空なら QR の name。文字列でなければ nil（断る）
private func pcName(_ v: JSONValue?, fallback: String) -> String? {
    switch v {
    case nil:
        return fallback
    case .string(let s)?:
        return s.isEmpty ? fallback : s
    default:
        return nil
    }
}

/// 小文字の16進 64 桁。文字の数ではなくバイトで数える（結合文字・全角の数字を見落とさない）
private func isLowerHex64(_ s: String) -> Bool {
    let bytes = s.utf8
    return bytes.count == 64 && bytes.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
}
