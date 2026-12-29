import XCTest
import CryptoKit
import Foundation
import os
import IkesuProtocol
import IkesuLink
@testable import IkesuFeatures

/// 試験の中の秘密の保存。書いた回数と、読めない・書けないの失敗を、試験から選べる（偽物 FakeSecrets には、この口が無い）
private final class CountingSecrets: SecretStoring {
    struct State: Sendable {
        var items: [String: Data] = [:]
        var writes = 0
        var readFails = false
        var writeFails = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var writes: Int { state.withLock { $0.writes } }
    func item(_ key: String) -> Data? { state.withLock { $0.items[key] } }
    func put(_ key: String, _ value: Data) { state.withLock { $0.items[key] = value } }
    func setFails(read: Bool? = nil, write: Bool? = nil) {
        state.withLock { s in
            if let read { s.readFails = read }
            if let write { s.writeFails = write }
        }
    }
    func read(_ key: String) throws -> Data? {
        try state.withLock { s in
            if s.readFails { throw FakeFailure() }
            return s.items[key]
        }
    }
    func write(_ key: String, _ value: Data) throws {
        try state.withLock { s in
            if s.writeFails { throw FakeFailure() }
            s.items[key] = value
            s.writes += 1
        }
    }
    func delete(_ key: String) throws { state.withLock { $0.items[key] = nil } }
}

final class DeviceIdentityTests: XCTestCase {
    private let keyName = DeviceIdentity.noiseKeyName

    func testDeviceIdentityCreatesAndStoresKeyWhenAbsent() throws {
        let secrets = CountingSecrets()
        let identity = DeviceIdentity(secrets: secrets)
        let key = try identity.noisePrivateKey()
        XCTAssertEqual(key.count, 32)
        XCTAssertEqual(secrets.item(keyName), key)
        XCTAssertEqual(secrets.writes, 1)
    }

    func testDeviceIdentityReturnsSameKeyOnSecondCall() throws {
        let secrets = CountingSecrets()
        let identity = DeviceIdentity(secrets: secrets)
        let first = try identity.noisePrivateKey()
        let second = try identity.noisePrivateKey()
        XCTAssertEqual(first, second)
        XCTAssertEqual(secrets.writes, 1, "作るのは1回だけ。2回目は読むだけ")
    }

    func testDeviceIdentityReadsExistingKeyWithoutWriting() throws {
        let secrets = CountingSecrets()
        let existing = Data(repeating: 0x11, count: 32)
        secrets.put(keyName, existing)
        let identity = DeviceIdentity(secrets: secrets)
        XCTAssertEqual(try identity.noisePrivateKey(), existing)
        XCTAssertEqual(secrets.writes, 0)
    }

    func testDeviceIdentityRejectsBrokenKeyWithoutOverwriting() throws {
        // 32 バイトより1つ少ない・1つ多い（ちょうどと1超えの両方）。どちらも、上書きせずに投げる
        for size in [31, 33] {
            let secrets = CountingSecrets()
            let broken = Data(repeating: 0x22, count: size)
            secrets.put(keyName, broken)
            let identity = DeviceIdentity(secrets: secrets)
            XCTAssertThrowsError(try identity.noisePrivateKey(), "size \(size)") { error in
                XCTAssertEqual(error as? DeviceIdentityError, .broken)
            }
            XCTAssertEqual(secrets.item(keyName), broken, "壊れた鍵を、新しい鍵で上書きしない（size \(size)）")
            XCTAssertEqual(secrets.writes, 0)
        }
    }

    func testDeviceIdentityDoesNotCreateKeyWhenReadFails() throws {
        let secrets = CountingSecrets()
        secrets.setFails(read: true)
        let identity = DeviceIdentity(secrets: secrets)
        XCTAssertThrowsError(try identity.noisePrivateKey()) { error in
            XCTAssertEqual(error as? DeviceIdentityError, .unreadable)
        }
        XCTAssertEqual(secrets.writes, 0, "読めなかった時に、新しい鍵を作って書かない")
        XCTAssertNil(secrets.item(keyName))
    }

    func testDeviceIdentityThrowsUnwritableAndRecoversWhenWriteFails() throws {
        let secrets = CountingSecrets()
        secrets.setFails(write: true)
        let identity = DeviceIdentity(secrets: secrets)
        XCTAssertThrowsError(try identity.noisePrivateKey()) { error in
            XCTAssertEqual(error as? DeviceIdentityError, .unwritable)
        }
        XCTAssertNil(secrets.item(keyName))
        XCTAssertEqual(secrets.writes, 0)
        secrets.setFails(write: false)
        let key = try identity.noisePrivateKey()
        XCTAssertEqual(secrets.item(keyName), key, "書けるように戻ると、次の呼び出しで作って書く")
    }

    func testDeviceIdentityPublicKeyIsDerivedFromPrivateKey() throws {
        let secrets = CountingSecrets()
        let identity = DeviceIdentity(secrets: secrets)
        let priv = try identity.noisePrivateKey()
        let pub = try identity.noisePublicKey()
        let expected = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: priv).publicKey.rawRepresentation
        XCTAssertEqual(pub, expected)
        XCTAssertEqual(pub.count, 32)
    }

    func testDeviceIdentityDeviceLineMatchesManualLink() throws {
        let secrets = CountingSecrets()
        let identity = DeviceIdentity(secrets: secrets)
        let spki = Data(repeating: 0x33, count: 91)
        let line = try identity.deviceLine(name: "iPhone (iPhone18,1)", operateSPKI: spki)
        let expected = ManualLink.deviceLine(name: "iPhone (iPhone18,1)", noisePublicKey: try identity.noisePublicKey(), operateSPKI: spki)
        XCTAssertEqual(line, expected)
        let json = try JSONValue(parsing: Data(line.utf8))
        XCTAssertEqual(json["kind"]?.stringValue, "ikesu-device")
        XCTAssertEqual(json["name"]?.stringValue, "iPhone (iPhone18,1)")
    }

    func testDeviceIdentityFingerprintUsesNoisePublicKey() throws {
        let secrets = CountingSecrets()
        let identity = DeviceIdentity(secrets: secrets)
        let fp = try identity.fingerprint()
        XCTAssertEqual(fp, RelayMath.fingerprint(try identity.noisePublicKey()))
        XCTAssertEqual(fp.split(separator: ":").count, 8)
        // RelayMath の決まった値（0 の 32 バイトの指紋）。指紋の計算は、この1か所（前の段）
        XCTAssertEqual(RelayMath.fingerprint(Data(repeating: 0, count: 32)), "66:68:7a:ad:f8:62:bd:77")
    }
}

/// 偽物の試験。偽物の中身（呼ばれた順・止める・投げる・時計）が、ここで決めたとおりに動くことを確かめる。
/// 試験の材料は、World（Fakes.swift）と、そのまま同じ物
@MainActor
final class FakesTests: XCTestCase {
    private func machine(_ id: String) -> Machine {
        Machine(id: id, name: "PC", relay: "wss://relay.example", room: "r", bridge: "b", device: "d", tag: "t", permissions: [])
    }
    private func message(_ type: String) -> JSONValue { .object(["type": .string(type)]) }

    func testFakesRecordCallsInOneOrderAcrossFakes() throws {
        let w = World()
        _ = w.background.begin("task", expiration: {})
        try w.machines.save([machine("m1")])
        w.cover.show(message: nil)
        let link = try w.links.makeLink(for: machine("m1"))
        _ = link.send(message("screen_open"))
        w.background.end(1)
        XCTAssertEqual(w.rec.log, ["begin", "save", "cover.show", "makeLink:m1", "send:screen_open", "end:1"])
    }

    func testFakeMachinesFailedSaveRecordsNothingAndChangesNothing() throws {
        let w = World()
        w.machines.setFails(save: true)
        XCTAssertThrowsError(try w.machines.save([machine("m1")]))
        XCTAssertEqual(w.machines.stored, [])
        XCTAssertEqual(w.rec.log, [], "投げさせた save は、記録に何も足さない")
        w.machines.setFails(save: false)
        try w.machines.save([machine("m1")])
        XCTAssertEqual(w.machines.stored, [machine("m1")])
        XCTAssertEqual(w.rec.log, ["save"])
    }

    func testFakeMachinesFailedLoadAndPreserveRecordNothing() throws {
        let w = World()
        w.machines.setFails(load: true, preserve: true)
        XCTAssertThrowsError(try w.machines.load())
        XCTAssertThrowsError(try w.machines.preserveUnreadable())
        XCTAssertEqual(w.machines.preserved, 0)
        XCTAssertEqual(w.rec.log, [])
    }

    func testFakeLinkShutdownReturnsOnlyAfterRelease() async throws {
        let link = FakeLink()
        let clock = FakeClock()
        let returned = OSAllocatedUnfairLock(initialState: false)
        link.holdShutdown(true)
        let task = Task {
            await link.shutdown(final: [.object(["type": .string("screen_close")])], deadline: .seconds(2))
            returned.withLock { $0 = true }
        }
        try await until { link.log.contains("shutdown:screen_close") }
        await clock.settle()
        XCTAssertFalse(returned.withLock { $0 }, "試験が放すまで、shutdown は返らない")
        link.releaseShutdown()
        try await until { returned.withLock { $0 } }
        await task.value
        XCTAssertTrue(returned.withLock { $0 })
    }

    func testFakeLinkClosedWaitsAndKeepsFirstValue() async {
        let link = FakeLink()
        let waiting = Task { await link.closed() }
        link.finish(LinkClose(kind: .other))
        let first = await waiting.value
        XCTAssertEqual(first.kind, .other)
        link.finish(LinkClose(kind: .local))
        let again = await link.closed()
        XCTAssertEqual(again.kind, .other, "終わりは1回だけ決まる。2回目の finish は値を変えない")
    }

    func testFakeLinkRefusedSendStillRecordsTheMessage() {
        let link = FakeLink()
        link.setAccepts(false)
        XCTAssertFalse(link.send(message("answer")))
        XCTAssertEqual(link.sent.count, 1, "断った通も sent に残る（送ろうとした通）")
        link.setAccepts(true)
        XCTAssertTrue(link.send(message("answer")))
        XCTAssertEqual(link.sent.count, 2)
    }

    func testFakeLinksFailedMakeRecordsNothing() throws {
        let w = World()
        w.links.makeError = FakeFailure()
        XCTAssertThrowsError(try w.links.makeLink(for: machine("m1")))
        XCTAssertEqual(w.links.made.count, 0)
        XCTAssertEqual(w.rec.log, [], "投げた makeLink は、接続も記録も作らない")
    }

    func testFakeOperateKeyResetChangesPublicKeyEachTime() throws {
        let w = World()
        let first = try w.key.publicSPKI()
        try w.key.reset()
        let second = try w.key.publicSPKI()
        try w.key.reset()
        let third = try w.key.publicSPKI()
        XCTAssertNotEqual(first, second, "reset のたびに公開鍵が替わる")
        XCTAssertNotEqual(second, third)
        XCTAssertEqual(w.key.resets, 2)
        XCTAssertTrue(w.key.exists)
        XCTAssertEqual(w.rec.log, ["key.reset", "key.reset"])
    }

    func testFakeOperateKeyFailedResetCountsButKeepsExistsOff() throws {
        let w = World()
        w.key.setFailures(publicSPKI: nil, reset: .notEnrolled)
        XCTAssertThrowsError(try w.key.reset()) { error in
            XCTAssertEqual(error as? OperateKeyFailure, .notEnrolled)
        }
        XCTAssertEqual(w.key.resets, 1)
        XCTAssertFalse(w.key.exists, "作り直しに失敗した鍵は、無いまま")
        w.key.setFailures(publicSPKI: nil, reset: nil)
        try w.key.reset()
        XCTAssertTrue(w.key.exists)
    }

    func testFakeOperateKeyFailedPublicSPKIThrowsTheChosenFailure() {
        let w = World()
        w.key.setFailures(publicSPKI: .failed, reset: nil)
        XCTAssertThrowsError(try w.key.publicSPKI()) { error in
            XCTAssertEqual(error as? OperateKeyFailure, .failed)
        }
        XCTAssertFalse(w.key.exists)
    }

    func testFakeSignerHoldsAndResolvesTheOldestFirst() async throws {
        let w = World()
        let signing = w.key.signing
        signing.setHold(true)
        let first = Task { try await signing.sign(Data(), reason: "a") }
        try await until { signing.calls == 1 }
        let second = Task { try await signing.sign(Data(), reason: "b") }
        try await until { signing.calls == 2 }
        XCTAssertEqual(signing.pendingCount, 2)
        XCTAssertTrue(signing.resolveNext(.cancelled), "一番古い署名が返る")
        do {
            _ = try await first.value
            XCTFail("cancelled で返した署名は、投げる")
        } catch {
            XCTAssertEqual(error as? OperateSignError, .cancelled)
        }
        XCTAssertTrue(signing.resolveNext(.signed(Data([1]))))
        let got = try await second.value
        XCTAssertEqual(got, Data([1]))
        XCTAssertFalse(signing.resolveNext(.cancelled), "待っている物が無ければ false")
    }

    func testFakeSignerUnavailableThrowsItsReason() async {
        let w = World()
        w.key.signing.setOutcome(.unavailable("鍵を読めませんでした"))
        do {
            _ = try await w.key.signer().sign(Data(), reason: "x")
            XCTFail("使えない署名は投げる")
        } catch {
            XCTAssertEqual(error as? OperateSignError, .unavailable("鍵を読めませんでした"))
        }
        XCTAssertEqual(w.key.signing.calls, 1)
    }

    func testFakeClockLeavesNoWaitingSleepAfterAdvance() async throws {
        let clock = FakeClock()
        let sleeper = Task { try await clock.sleep(until: clock.now.advanced(by: .seconds(1)), tolerance: nil) }
        try await clock.untilWaiting(1)
        XCTAssertEqual(clock.waiting, 1)
        clock.advance(by: .seconds(1))
        try await sleeper.value
        XCTAssertEqual(clock.waiting, 0, "期限が来た待ちは、残らない")
        XCTAssertEqual(clock.started, 1)
    }

    func testFakeClockUntilWaitingFailsAtTheLimit() async {
        let clock = FakeClock()
        do {
            try await clock.untilWaiting(1, timeout: .milliseconds(50))
            XCTFail("待ちが来ないまま上限を過ぎたら投げる")
        } catch {
            XCTAssertTrue(error is FakeClock.WaitTimeout)
        }
    }

    func testFakeBackgroundEndUsesTheIdThatBeginReturned() {
        let w = World()
        var fired = 0
        let first = w.background.begin("a") { fired += 1 }
        let second = w.background.begin("b") { fired += 10 }
        XCTAssertNotEqual(first, second)
        w.background.expireNow()
        XCTAssertEqual(fired, 10, "期限は、最後に begin で渡された物を起こす")
        w.background.end(first)
        XCTAssertEqual(w.rec.log, ["begin", "begin", "end:\(first)"])
    }

    func testFakeQRDeliversOnlyWhileReadingIsOn() {
        let w = World()
        var texts: [String] = []
        w.qr.start(onText: { texts.append($0) }, onFailure: {})
        w.qr.deliver("a")
        w.qr.stop()
        w.qr.deliver("b")
        w.qr.start(onText: { texts.append($0) }, onFailure: {})
        w.qr.deliver("c")
        XCTAssertEqual(texts, ["a", "c"], "止めた後の知らせ（b）は届かない。始め直した読み取りは、新しい閉包へ届く")
        XCTAssertEqual(w.qr.starts, 2)
    }

    func testFakeSpeechFailedStartLeavesNotRunning() async throws {
        let w = World()
        w.speech.startFailure = .noAudio
        guard case .ready(let failing) = await w.speech.prepare() else { return XCTFail("券が出るはず") }
        XCTAssertThrowsError(try failing.start(onEvent: { _ in })) { error in
            XCTAssertEqual(error as? SpeechFailure, .noAudio)
        }
        XCTAssertFalse(w.speech.running)
        w.speech.startFailure = nil
        guard case .ready(let ticket) = await w.speech.prepare() else { return XCTFail("券が出るはず") }
        _ = try ticket.start(onEvent: { _ in })
        XCTAssertTrue(w.speech.running)
        XCTAssertEqual(w.rec.log, ["speech.start"], "投げた start は記録しない")
    }

    func testFakeSweeperAndSelectionRecordTheirCalls() {
        let w = World()
        let sweeper = FakeSweeper()
        sweeper.rec = w.rec
        let selection = FakeSelection()
        selection.rec = w.rec
        sweeper.sweep(.all)
        sweeper.sweep(.machine(source: "a", reason: .machineRemoved))
        selection.selectedMachineChanged(to: nil)
        XCTAssertEqual(sweeper.scopes, [.all, .machine(source: "a", reason: .machineRemoved)])
        XCTAssertEqual(w.rec.log, ["sweep:all", "sweep:machine:a:machineRemoved", "select:nil"])
    }
}
