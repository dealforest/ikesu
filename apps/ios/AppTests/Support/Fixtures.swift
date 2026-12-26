import Foundation
import UIKit
import IkesuProtocol
import IkesuLink
import IkesuFeatures
@testable import Ikesu

/// 試験用の Keychain（メモリ）。読み取り・書き込みを、失敗させられる
final class MemorySecrets: SecretStoring {
    var items: [String: Data] = [:]
    var readError = false
    var writeError = false
    var writes = 0
    var deletes = 0
    func read(_ key: String) throws -> Data? {
        if readError { throw KeychainError(status: errSecInteractionNotAllowed) }
        return items[key]
    }
    func write(_ key: String, _ value: Data) throws {
        if writeError { throw KeychainError(status: errSecInteractionNotAllowed) }
        writes += 1
        items[key] = value
    }
    func delete(_ key: String) throws {
        deletes += 1
        items[key] = nil
    }
}

/// 試験用の設定（メモリ）
final class MemoryPreferences: PreferencesStoring {
    var values: [String: Double] = [:]
    func double(_ key: String) -> Double? { values[key] }
    func set(_ value: Double, _ key: String) { values[key] = value }
}

@MainActor final class FakePath: PathMonitoring {
    var onChange: ((Bool) -> Void)?
    func start() {}
    func stop() {}
}

@MainActor final class FakeBackground: BackgroundTasking {
    func begin(_ name: String, expiration: @escaping @MainActor () -> Void) -> Int { 1 }
    func end(_ id: Int) {}
}

@MainActor final class FakePasteboard: PasteboardAccessing {
    var string: String?
    func setString(_ s: String) { string = s }
}

@MainActor final class FakeURLs: URLOpening {
    var opened: [URL] = []
    func open(_ url: URL) { opened.append(url) }
}

/// 境界を試験用の偽物に替えた Dependencies（鍵と保存先だけ、呼び出し側が選ぶ）
@MainActor func makeTestDependencies(cover: any PrivacyCovering,
                                     secrets: any SecretStoring,
                                     operateKey: any OperateKeyProviding,
                                     machinesFile: URL,
                                     mediaRoot: URL) -> Dependencies {
    Dependencies(
        secrets: secrets,
        operateKey: operateKey,
        machines: MachineFileStore(url: machinesFile),
        preferences: MemoryPreferences(),
        path: FakePath(),
        background: FakeBackground(),
        pasteboard: FakePasteboard(),
        urls: FakeURLs(),
        cover: cover,
        qr: NoQRScanner(),
        speech: NoSpeech(),
        links: LiveLinks(identity: DeviceIdentity(secrets: secrets), policy: RelayURLPolicy()),
        clock: ContinuousClock(),
        mediaRoot: mediaRoot,
        urlPolicy: RelayURLPolicy(),
        deviceName: "テスト (test)",
        newId: { UUID().uuidString },
        now: { Date() })
}

/// 試験の一時フォルダ（作って、終わったら消す。ほかの物は触らない）
func makeTempFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("ikesu-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}
