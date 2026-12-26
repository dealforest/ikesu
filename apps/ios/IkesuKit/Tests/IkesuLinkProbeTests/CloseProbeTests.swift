import XCTest
import CryptoKit
import IkesuProtocol
@testable import IkesuLink

/// P1（設計 7.6「切れた理由の見分け」・9.2）: 本物の中継に URLSessionWebSocketTask で直接つないで、
/// 断られた・閉じられた時に、HTTP の状態・番号・理由が実際にどう読めるかを確かめる。
/// 相手（隔離した中継・PC 2組）は `check.d/p1.sh` が立て、場所を IKESU_IOS_E2E_ENV（env.json）で渡す。
/// 読んだ値（読み直す前の closeCode・closeReason と、読み直した後の番号・理由）は出力に書き、設計の表と比べる。
/// 鍵・QR・6桁は、この試験の中だけで作り、出力に書かない。
final class CloseProbeTests: XCTestCase {
    /// env.json の中身（鍵は入っていない）
    private struct Env {
        let dir: String
        let run: String
    }

    /// `devices-add` の結果（ikesu-link の1行）
    private struct Link {
        let relay: String
        let room: String
        let device: String
        let tag: String
    }

    /// 1回のつなぎの結果（HTTP の状態・読み直す前後の番号と理由・分類）
    private struct Attempt {
        let httpStatus: Int?
        let rawCode: Int
        let rawReason: String?
        let code: Int?
        let reason: String?
        let kind: LinkCloseKind
    }

    private func env() throws -> Env {
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["IKESU_IOS_E2E_ENV"], "IKESU_IOS_E2E_ENV が無い（check.d/p1.sh が渡す）")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any])
        return Env(dir: try XCTUnwrap(json["dir"] as? String), run: try XCTUnwrap(json["run"] as? String))
    }

    /// 見張りに命令を1つ送る（run.sh --do）。標準出力の最後の行を返す
    private func command(_ e: Env, _ args: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [e.run, "--do"] + args
        process.environment = ["IKESU_E2E_DIR": e.dir, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin"]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "命令 \(args.first ?? "") が失敗")
        return String(decoding: data, as: UTF8.self).split(separator: "\n").last.map(String.init) ?? ""
    }

    private func base64url(_ d: Data) -> String {
        d.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// 端末を1つ登録する（公開鍵だけを渡す。秘密の鍵はこの試験の中で捨てる）
    private func registerDevice(_ e: Env, name: String) throws -> Link {
        let noise = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let operate = P256.Signing.PrivateKey().publicKey.derRepresentation
        let line: [String: Any] = ["v": 1, "kind": "ikesu-device", "name": name,
                                   "noise": base64url(noise), "operate": base64url(operate)]
        let text = String(decoding: try JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]), as: UTF8.self)
        let out = try command(e, ["devices-add", "A", text])
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any], "devices-add の結果が JSON でない")
        return Link(relay: try XCTUnwrap(obj["relay"] as? String),
                    room: try XCTUnwrap(obj["room"] as? String),
                    device: try XCTUnwrap(obj["device"] as? String),
                    tag: try XCTUnwrap(obj["tag"] as? String))
    }

    /// 登録した端末でつなぐ。`devices add` は、bridge が1秒ごとに見に行って中継へ伝えるので、それまでは 403 で断られる。
    /// 伝わるまで（上限10秒）つなぎ直す。QR の登録では、bridge が中継へ伝えてから「登録できた」を送るので、この待ちは無い
    private func attemptRegistered(_ label: String, _ url: URL, tag: String, afterOpen: @escaping () throws -> Void) async throws -> Attempt {
        let deadline = ContinuousClock.now + .seconds(10)
        while true {
            let result = try await attempt(label, url, tag: tag, afterOpen: afterOpen)
            if result.httpStatus != 403 || ContinuousClock.now >= deadline { return result }
            try await Task.sleep(for: .milliseconds(200))   // 断られた後に、つなぎ直しを連打しない
        }
    }

    /// つないで、断られるか閉じられるまで読む。`afterOpen` は、開いた後・閉じるのを読む前に呼ぶ（取り消しなど）
    private func attempt(_ label: String, _ url: URL, tag: String, afterOpen: (() throws -> Void)? = nil) async throws -> Attempt {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("IKESU-RELAY \(tag)", forHTTPHeaderField: "Authorization")
        let task = session.webSocketTask(with: request)
        task.resume()
        var opened = true
        do {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                task.sendPing { error in
                    if let error { c.resume(throwing: error) } else { c.resume() }
                }
            }
        } catch {
            opened = false   // 401・403 は、開く前に断られる
        }
        if opened, let afterOpen { try afterOpen() }
        if opened { _ = try? await task.receive() }   // 閉じられるまで読む（失敗で終わる）

        let status = (task.response as? HTTPURLResponse)?.statusCode
        let rawReason = task.closeReason.map { String(decoding: $0, as: UTF8.self) }
        let read = WebSocketCloseInfo.read(closeCode: task.closeCode.rawValue, closeReason: task.closeReason)
        let httpStatus = status == 101 ? nil : status
        let kind = LinkClose.classify(code: read.code, httpStatus: httpStatus, closeReason: read.reason)
        print("P1 \(label): httpStatus=\(httpStatus.map(String.init) ?? "nil") closeCode=\(task.closeCode.rawValue) closeReason=\(rawReason ?? "nil") → 番号=\(read.code.map(String.init) ?? "nil") 理由=\(read.reason ?? "nil") 分類=\(kind)")
        return Attempt(httpStatus: httpStatus, rawCode: task.closeCode.rawValue, rawReason: rawReason,
                       code: read.code, reason: read.reason, kind: kind)
    }

    func testRealRelayReportsCloseReasonsAsTheDesignTable() async throws {
        let e = try env()
        let first = try registerDevice(e, name: "probe-first")
        let url = try XCTUnwrap(RelayEndpoint.appURL(machine: Machine(id: "p", name: "A", relay: first.relay, room: first.room, bridge: "", device: first.device, tag: first.tag, permissions: [])))

        // (a) タグが違う: 401（タグの検査が先）
        let wrong = String(repeating: "0", count: 64)
        let a = try await attempt("(a) 間違ったタグ", url, tag: wrong)
        XCTAssertEqual(a.httpStatus, 401)
        XCTAssertEqual(a.kind, .unauthorized)

        // (c) つないだ後に取り消す: 1008 device revoked（1000 と 1008 のどちらが先かは、ここでは分けて見ない）
        let c = try await attemptRegistered("(c) つないだ後に取り消す", url, tag: first.tag, afterOpen: {
            _ = try self.command(e, ["revoke", "A", first.device])
        })
        XCTAssertEqual(c.code, 1008)
        XCTAssertEqual(c.reason, "device revoked")
        XCTAssertEqual(c.kind, .revoked)

        // (b) 取り消した端末の、正しいタグ: 403（タグは正しいが、許可の一覧に無い）
        let b = try await attempt("(b) 取り消した端末", url, tag: first.tag)
        guard b.httpStatus == 403 else {
            XCTFail("(b) の 403 が読めない（httpStatus=\(b.httpStatus.map(String.init) ?? "nil")）。取り消しを見分けられないので、ここで止めて親に報告する")
            return
        }
        XCTAssertEqual(b.kind, .revoked)

        // (d) bridge を止める: 1001・1012・1013 のどれか（1012・1013 は、番号が理由の頭に入る）
        let second = try registerDevice(e, name: "probe-second")
        let url2 = try XCTUnwrap(RelayEndpoint.appURL(machine: Machine(id: "q", name: "A", relay: second.relay, room: second.room, bridge: "", device: second.device, tag: second.tag, permissions: [])))
        defer { _ = try? command(e, ["start-bridge", "A"]) }
        let d = try await attemptRegistered("(d) bridge を止める", url2, tag: second.tag, afterOpen: {
            _ = try self.command(e, ["stop-bridge", "A"])
        })
        XCTAssertTrue([1001, 1012, 1013].contains(d.code ?? -1), "番号が 1001・1012・1013 のどれでもない: \(d.code.map(String.init) ?? "nil")")
        XCTAssertEqual(d.kind, .bridgeAway)
    }
}
