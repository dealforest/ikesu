#if IKESU_TEST_HOOKS && targetEnvironment(simulator)
import XCTest
import CryptoKit
@testable import Ikesu
import IkesuLink
import IkesuFeatures

/// 試験用の鍵と署名の役（UITest 構成のシミュレータだけ）。認証の結果はファイルで決める（設計 9.4）
final class HookOperateKeyTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = try makeTempFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func setBiometry(_ value: String) throws {
        try Data(value.utf8).write(to: folder.appendingPathComponent("biometry"))
    }

    private func logLines() -> Int {
        let text = (try? String(contentsOf: folder.appendingPathComponent("biometry.log"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").count
    }

    private func signer(_ key: HookOperateKey) -> any OperateSigning { key.signer() }

    /// 4つの結果: approve → 署名が公開鍵で検証できる。cancel → cancelled。invalidated → keyInvalidated。wait → 書き換えると返る
    func testApproveSignsAndVerifies() async throws {
        let secrets = MemorySecrets()
        let key = HookOperateKey(secrets: secrets, directory: folder)
        let spki = try key.publicSPKI()
        try setBiometry("approve")
        let message = Data("握手の証明".utf8)
        let sig = try await signer(key).sign(message, reason: "試験")
        let pub = try P256.Signing.PublicKey(derRepresentation: spki)
        XCTAssertTrue(pub.isValidSignature(try P256.Signing.ECDSASignature(derRepresentation: sig), for: message))
    }

    func testCancelReturnsCancelled() async throws {
        let key = HookOperateKey(secrets: MemorySecrets(), directory: folder)
        _ = try key.publicSPKI()
        try setBiometry("cancel")
        do {
            _ = try await signer(key).sign(Data([1]), reason: "試験")
            XCTFail("cancel は投げる")
        } catch {
            XCTAssertEqual(error as? OperateSignError, .cancelled)
        }
    }

    func testInvalidatedReturnsKeyInvalidated() async throws {
        let key = HookOperateKey(secrets: MemorySecrets(), directory: folder)
        _ = try key.publicSPKI()
        try setBiometry("invalidated")
        do {
            _ = try await signer(key).sign(Data([1]), reason: "試験")
            XCTFail("invalidated は投げる")
        } catch {
            XCTAssertEqual(error as? OperateSignError, .keyInvalidated)
        }
    }

    /// wait の間は返らず、ファイルを approve に書き換えると返る（待つ上限は、Task の取り消し・試験の期限で止める）
    func testWaitReturnsOnlyAfterFileChanges() async throws {
        let key = HookOperateKey(secrets: MemorySecrets(), directory: folder)
        _ = try key.publicSPKI()
        try setBiometry("wait")
        let target = signer(key)
        let message = Data("握手の証明".utf8)
        let task = Task { try await target.sign(message, reason: "試験") }
        // 返っていないこと（待っている）を、記録の行で確かめる（署名の要求は1回ぶん記録される）
        let deadline = ContinuousClock.now + .seconds(5)
        while logLines() < 1, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(logLines(), 1, "署名を求めたら、記録が1行増える（待っている）")
        try setBiometry("approve")
        let sig = try await withDeadline(seconds: 5) { try await task.value }
        XCTAssertFalse(sig.isEmpty)
    }

    /// 求められた回数だけ biometry.log に行が増える
    func testEachRequestAddsOneLogLine() async throws {
        let key = HookOperateKey(secrets: MemorySecrets(), directory: folder)
        _ = try key.publicSPKI()
        try setBiometry("approve")
        XCTAssertEqual(logLines(), 0)
        _ = try await signer(key).sign(Data([1]), reason: "試験")
        XCTAssertEqual(logLines(), 1)
        _ = try await signer(key).sign(Data([2]), reason: "試験")
        XCTAssertEqual(logLines(), 2)
    }

    /// 鍵の3つの場合: (1) もう1つ作っても同じ公開鍵 (2) reset で変わる (3) その後にもう1つ作ると、(2) の新しい方と同じ
    func testKeyStabilityAcrossInstancesAndReset() throws {
        let secrets = MemorySecrets()
        let first = try HookOperateKey(secrets: secrets, directory: folder).publicSPKI()
        let again = try HookOperateKey(secrets: secrets, directory: folder).publicSPKI()
        XCTAssertEqual(again, first)

        let key = HookOperateKey(secrets: secrets, directory: folder)
        try key.reset()
        let afterReset = try key.publicSPKI()
        XCTAssertNotEqual(afterReset, first)

        let later = try HookOperateKey(secrets: secrets, directory: folder).publicSPKI()
        XCTAssertEqual(later, afterReset)
    }
}

/// 期限つきで待つ（Task が返らなければ、試験を失敗にする）
private func withDeadline<T: Sendable>(seconds: Double, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            throw CancellationError()
        }
        guard let first = try await group.next() else { throw CancellationError() }
        group.cancelAll()
        return first
    }
}
#endif
