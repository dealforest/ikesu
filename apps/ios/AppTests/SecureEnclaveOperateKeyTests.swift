import XCTest
import CryptoKit
@testable import Ikesu
import IkesuLink
import IkesuFeatures

/// 操作用の鍵の、読み取りの口の試験（偽の Keychain で試す）。鍵を作る所は、シミュレータでは生体認証つきの鍵を作れないので、作る失敗だけを試す。
final class SecureEnclaveOperateKeyTests: XCTestCase {
    private struct Boom: Error {}

    /// 項目が無い → exists は false（無いと確かめた時だけ）。existingSPKI は nil。作らない・書かない
    func testMissingItemIsNotExistingAndNothingIsWritten() {
        let secrets = MemorySecrets()
        let key = SecureEnclaveOperateKey(secrets: secrets, makeRecord: { throw OperateKeyFailure.failed })
        XCTAssertFalse(key.exists)
        XCTAssertNil(key.existingSPKI())
        XCTAssertEqual(secrets.writes, 0)
    }

    /// 読み取りが投げた → exists は true（「鍵が無い」にしない）、existingSPKI は nil、publicSPKI は投げる、signer の sign は unavailable（認証を出さない）、書き込みは 0 回
    func testReadFailureIsNotMissing() async throws {
        let secrets = MemorySecrets()
        secrets.readError = true
        let key = SecureEnclaveOperateKey(secrets: secrets, makeRecord: { XCTFail("読めない時は鍵を作らない"); throw OperateKeyFailure.failed })
        XCTAssertTrue(key.exists)
        XCTAssertNil(key.existingSPKI())
        XCTAssertThrowsError(try key.publicSPKI()) { error in
            XCTAssertEqual(error as? OperateKeyFailure, .failed)
        }
        do {
            _ = try await key.signer().sign(Data([1]), reason: "試験")
            XCTFail("読めない鍵で署名できてはいけない")
        } catch {
            XCTAssertEqual(error as? OperateSignError, .unavailable(SecureEnclaveSigner.unreadableText))
        }
        XCTAssertEqual(secrets.writes, 0)
    }

    /// 中身が壊れた項目 → exists は true、publicSPKI は投げる、書き込みは 0 回。existingSPKI は nil
    func testBrokenItemIsNotOverwritten() throws {
        let secrets = MemorySecrets()
        let broken = Data("壊れた中身".utf8)
        secrets.items[OperateRecord.itemName] = broken
        // 作る所は成功する（作れないから書かなかった、と区別する）
        let key = SecureEnclaveOperateKey(secrets: secrets, makeRecord: { realRecord() })
        XCTAssertTrue(key.exists)
        XCTAssertNil(key.existingSPKI())
        XCTAssertThrowsError(try key.publicSPKI()) { error in
            XCTAssertEqual(error as? OperateKeyFailure, .failed)
        }
        XCTAssertEqual(secrets.writes, 0)
        XCTAssertEqual(secrets.items[OperateRecord.itemName], broken)
    }

    /// JSON として読めても、鍵として成り立たない項目（空・鍵でない公開鍵・別の曲線・後ろに余り）は、壊れた物として扱う: 公開鍵を返さず、上書きもしない
    func testReadableButInvalidRecordsAreRejectedAndNotOverwritten() throws {
        let good = P256.Signing.PrivateKey().publicKey.derRepresentation
        let bad: [(String, OperateRecord)] = [
            ("両方が空", OperateRecord(dataRepresentation: Data(), spki: Data())),
            ("公開鍵が空", OperateRecord(dataRepresentation: Data([1]), spki: Data())),
            ("本体が空", OperateRecord(dataRepresentation: Data(), spki: good)),
            ("公開鍵でない", OperateRecord(dataRepresentation: Data([1]), spki: Data(repeating: 7, count: 91))),
            ("別の曲線", OperateRecord(dataRepresentation: Data([1]), spki: P384.Signing.PrivateKey().publicKey.derRepresentation)),
            ("後ろに余り", OperateRecord(dataRepresentation: Data([1]), spki: good + Data([0]))),
        ]
        for (name, record) in bad {
            let secrets = MemorySecrets()
            let stored = try JSONEncoder().encode(record)
            secrets.items[OperateRecord.itemName] = stored
            let key = SecureEnclaveOperateKey(secrets: secrets, makeRecord: { realRecord() })
            XCTAssertThrowsError(try key.publicSPKI(), name) { XCTAssertEqual($0 as? OperateKeyFailure, .failed, name) }
            XCTAssertNil(key.existingSPKI(), name)
            XCTAssertTrue(key.exists, name)
            XCTAssertEqual(secrets.items[OperateRecord.itemName], stored, name)
        }
    }

    /// 1つの項目から、公開鍵（SPKI）が返る。exists・existingSPKI・publicSPKI は同じ値
    func testOneItemHoldsKeyAndPublicKeyTogether() throws {
        let secrets = MemorySecrets()
        let spki = P256.Signing.PrivateKey().publicKey.derRepresentation
        let record = OperateRecord(dataRepresentation: Data([1, 2, 3]), spki: spki)
        secrets.items[OperateRecord.itemName] = try JSONEncoder().encode(record)
        let key = SecureEnclaveOperateKey(secrets: secrets, makeRecord: { throw OperateKeyFailure.failed })
        XCTAssertTrue(key.exists)
        XCTAssertEqual(key.existingSPKI(), spki)
        XCTAssertEqual(try key.publicSPKI(), spki)
        XCTAssertEqual(secrets.writes, 0)
    }

    /// 作れない（作る所が失敗）→ publicSPKI は投げ、書き込みは 0 回（片方だけ残る状態は起きない）。失敗の種類を比べる
    func testCreationFailureWritesNothing() {
        let secrets = MemorySecrets()
        let key = SecureEnclaveOperateKey(secrets: secrets, makeRecord: { throw OperateKeyFailure.notEnrolled })
        XCTAssertThrowsError(try key.publicSPKI()) { error in
            XCTAssertEqual(error as? OperateKeyFailure, .notEnrolled)
        }
        XCTAssertThrowsError(try key.reset()) { error in
            XCTAssertEqual(error as? OperateKeyFailure, .notEnrolled)
        }
        XCTAssertEqual(secrets.writes, 0)
        XCTAssertNil(secrets.items[OperateRecord.itemName])
    }

    /// 作れたが書けない → 公開鍵を返さずに投げる（保存されていない鍵を、PC に登録させない）。作り直しも同じで、前の鍵が残る
    func testWriteFailureIsReportedAndOldKeyRemains() throws {
        let secrets = MemorySecrets()
        secrets.writeError = true
        let key = SecureEnclaveOperateKey(secrets: secrets, makeRecord: { realRecord() })
        XCTAssertThrowsError(try key.publicSPKI()) { error in
            XCTAssertEqual(error as? OperateKeyFailure, .failed)
        }
        XCTAssertNil(secrets.items[OperateRecord.itemName])
        let old = realRecord()
        secrets.items[OperateRecord.itemName] = try JSONEncoder().encode(old)
        XCTAssertThrowsError(try key.reset()) { error in
            XCTAssertEqual(error as? OperateKeyFailure, .failed)
        }
        XCTAssertEqual(key.existingSPKI(), old.spki)
    }

    /// 鍵が無ければ、1回だけ作って書き、次からは書いた物を読む。作り直すと、新しい公開鍵に替わる
    func testKeyIsCreatedOnceThenReadAndReplacedByReset() throws {
        let secrets = MemorySecrets()
        let key = SecureEnclaveOperateKey(secrets: secrets, makeRecord: { realRecord() })   // 作るたびに違う鍵
        let first = try key.publicSPKI()
        XCTAssertEqual(try key.publicSPKI(), first)
        XCTAssertEqual(secrets.writes, 1)
        try key.reset()
        let second = try key.publicSPKI()
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(try key.publicSPKI(), second)
        XCTAssertEqual(secrets.writes, 2)
    }

    /// 本物の作り方（Secure Enclave）は、シミュレータでは生体認証つきの鍵を作れない（確かめた）→ 作る所で失敗し、何も書かない
    func testRealSecureEnclaveCreationFailsOnSimulatorAndWritesNothing() {
        let secrets = MemorySecrets()
        let key = SecureEnclaveOperateKey(secrets: secrets)
        XCTAssertThrowsError(try key.publicSPKI()) { error in
            XCTAssertTrue(error is OperateKeyFailure, "失敗の種類は OperateKeyFailure")
        }
        XCTAssertEqual(secrets.writes, 0)
    }

    /// 署名の役: 鍵の本体が無い（nil）→ 認証を出さずに unavailable
    func testSignerWithoutKeyDataIsUnavailableWithoutPrompt() async {
        let signer = SecureEnclaveSigner(keyData: nil)
        do {
            _ = try await signer.sign(Data([1]), reason: "試験")
            XCTFail("投げるべき")
        } catch {
            XCTAssertEqual(error as? OperateSignError, .unavailable(SecureEnclaveSigner.unreadableText))
        }
    }

    /// 署名の見分け: 利用者がやめた → cancelled。鍵の参照が無い → keyInvalidated。ほか → unavailable
    func testSignErrorClassification() {
        XCTAssertEqual(SecureEnclaveSigner.classify(LAErrorStub.userCancel), .cancelled)
        XCTAssertEqual(SecureEnclaveSigner.classify(NSError(domain: NSOSStatusErrorDomain, code: Int(errSecItemNotFound))), .keyInvalidated)
        XCTAssertEqual(SecureEnclaveSigner.classify(Boom()), .unavailable(SecureEnclaveSigner.unreadableText))
    }
}

/// 形の正しい記録（呼ぶたびに違う鍵。鍵の本体は、空でなければよい）
private func realRecord() -> OperateRecord {
    OperateRecord(dataRepresentation: Data([1]), spki: P256.Signing.PrivateKey().publicKey.derRepresentation)
}

/// LAError の userCancel を作る（LAError の初期化子は公開されていないので、NSError で同じ domain と code を作る）
private enum LAErrorStub {
    static var userCancel: Error {
        NSError(domain: "com.apple.LocalAuthentication", code: -2)
    }
}
