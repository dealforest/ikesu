import CryptoKit
import XCTest

/// 土台の試験（アプリの画面に頼らない）: 見張りへの命令・期限・シナリオの初めの掃除・ホームへ出て戻る。
/// 相手（run.sh --env-only）が要るのは E2ECase の setUp で確かめる。ここでは、画面の識別子は見ない（root.content だけ）。
@MainActor
final class HostBridgeTests: E2ECase {
    private var fixtures: Fixtures {
        Fixtures(bridge: bridge, directory: e2eDirectory)
    }

    /// 命令の結果が返る: pane-list A は rc 0 で、JSON が返る
    func testCommandReturnsResult() throws {
        let r = try bridge.run(["pane-list", "A"])
        XCTAssertEqual(r.rc, 0, "pane-list A が失敗: \(r.err)")
        XCTAssertNotNil(try? JSONSerialization.jsonObject(with: Data(r.out.utf8)), "JSON で返らない: \(r.out)")
    }

    /// 知らない命令は失敗として返る（rc が 0 でなく、理由が err に出る。値なし・空文字で成功にしない）
    func testUnknownCommandFails() throws {
        let r = try bridge.run(["no-such-command"])
        XCTAssertNotEqual(r.rc, 0, "知らない命令が成功した")
        XCTAssertTrue(r.err.contains("知らない命令"), "理由が返っていない: \(r.err)")
    }

    /// 期限までに返らなければ失敗になる。読み手はいるが、完了の印を書かない偽の見張りで確かめる（決まった時間の sleep は使わない）
    func testMissingResultFailsAtDeadline() throws {
        let fake = FileManager.default.temporaryDirectory
            .appendingPathComponent("ike-deadline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fake, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fake) }
        let cmd = fake.appendingPathComponent("cmd").path
        XCTAssertEqual(mkfifo(cmd, 0o600), 0)
        // 読み手を1つ開けたままにする（書き込みが ENXIO で失敗しないように）。完了の印は作らない
        let reader = open(cmd, O_RDONLY | O_NONBLOCK)
        XCTAssertGreaterThanOrEqual(reader, 0)
        defer { close(reader) }

        let slow = HostBridge(directory: fake, deadline: 0.3)
        XCTAssertThrowsError(try slow.run(["pane-list", "A"])) { error in
            XCTAssertEqual(error as? HostBridge.Failure, .timedOut, "期限切れが timedOut にならない: \(error)")
        }
    }

    /// reset の後に、前の ask の判断待ちが list A に無い（前の試験の状態が残らない）
    func testResetRemovesPendingAsk() throws {
        try fixtures.resetHost()
        try fixtures.ask("s4")
        XCTAssertTrue(try fixtures.waitForPending(title: "S4 判断", pc: "A", within: 30),
                      "ask の判断待ちが list A に出ない")
        try fixtures.resetHost()
        XCTAssertFalse(try fixtures.pendingTitles("A").contains("S4 判断"),
                       "reset の後も、前の判断待ちが list A に残っている")
    }

    /// 組の選択肢の判断待ち（API で作る物）も、答えの前は pending、答えた後は選んだ選択肢が返る
    func testAnswerOfGroupedAsk() throws {
        try fixtures.resetHost()
        try fixtures.ask("s5-2")
        XCTAssertTrue(try fixtures.waitForPending(title: "S5 時間を選ぶ", pc: "A", within: 30))
        XCTAssertEqual(try bridge.run(["answer-of", "s5-2"]).out.trimmingCharacters(in: .whitespacesAndNewlines), "pending")
        XCTAssertEqual(try bridge.run(["answer", "s5-2", "space_3h"]).rc, 0)
        let lines = try bridge.run(["answer-of", "s5-2"]).out.split(whereSeparator: \.isNewline).map(String.init)
        XCTAssertEqual(lines.first, "answered rc=0")
        let json = try XCTUnwrap(lines.dropFirst().first)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let decision = try XCTUnwrap((root["result"] as? [String: Any])?["decision"] as? [String: Any])
        XCTAssertEqual((decision["answer"] as? [String: Any])?["option_id"] as? String, "space_3h")
    }

    /// 登録（devices-add）の返事から、貼り付ける1行が取り出せる（試験が作った鍵で、本物の PC に登録する）
    func testDevicesAddReturnsTheLinkLine() throws {
        try fixtures.resetHost()
        func b64u(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let noise = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let operate = P256.Signing.PrivateKey().publicKey.derRepresentation
        let device = "{\"v\":1,\"kind\":\"ikesu-device\",\"name\":\"e2e\",\"noise\":\"\(b64u(noise))\",\"operate\":\"\(b64u(operate))\"}"
        let r = try bridge.run(["devices-add", "A", device])
        XCTAssertEqual(r.rc, 0, "devices-add が失敗: \(r.err)")
        let link = try Fixtures.linkText(fromCLIOutput: r.out)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(link.utf8)) as? [String: Any])
        XCTAssertEqual(object["kind"] as? String, "ikesu-link")
        XCTAssertEqual(object["name"] as? String, "A", "登録した PC の名前")
        let devices = try bridge.run(["devices", "A"])
        XCTAssertTrue(devices.out.contains("e2e"), "PC の登録の一覧に出ない: \(devices.out)")
        // 形の違う返事は、文字として通さない
        XCTAssertThrowsError(try Fixtures.linkText(fromCLIOutput: "{\"result\":{\"link\":\"x\"}}"))
        XCTAssertThrowsError(try Fixtures.linkText(fromCLIOutput: ""))
    }

    /// S14 用の HTML を PC に置ける（相手の番号が埋まっている）。置いただけでは、HTTP サーバーに要求は届かない
    func testPuttingTheProbePageFillsThePort() throws {
        try fixtures.resetHost()
        let before = try bridge.run(["http-requests"]).out
        let put = try bridge.run(["put", "A", "s14", "html-probe-all"])
        XCTAssertEqual(put.rc, 0, "put が失敗: \(put.err)")
        let page = try bridge.run(["read", "A", "s14.html"]).out
        XCTAssertTrue(page.contains("IKESU-PROBE-END"))
        XCTAssertNotNil(page.range(of: #"http://127\.0\.0\.1:[0-9]+""#, options: .regularExpression), "番号が埋まっていない")
        XCTAssertFalse(page.contains("@HTTP_PORT@"))
        XCTAssertEqual(try bridge.run(["http-requests"]).out, before)
    }

    /// ホームへ出て戻る: 前にいる間は root.content が見えていて、裏へ回ると前面を離れ、戻ると覆いに隠れず見える
    /// （覆いの出し方そのものは AppTests の PrivacyCoverWindowTests が見る。ここは前面の状態で見る）
    func testHomeAndBackKeepsRootContent() throws {
        try fixtures.resetHost()
        let app = fixtures.launchFresh()
        let root = app.descendants(matching: .any)["root.content"]
        XCTAssertTrue(root.waitForExistence(timeout: 10))
        XCTAssertTrue(root.isHittable, "起こした直後に、覆いに隠れている")

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10), "ホームへ出ても裏に回らない")

        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "戻っても前面に出ない")
        XCTAssertTrue(root.waitForExistence(timeout: 10))
        XCTAssertTrue(root.isHittable, "戻った後も、覆いに隠れている")
    }
}
