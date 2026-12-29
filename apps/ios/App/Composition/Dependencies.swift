import Foundation
import UIKit
import IkesuProtocol
import IkesuLink
import IkesuFeatures

/// 接続の作り方（本物）。URL は RelayEndpoint だけで作り、タグは machine.tag、Noise の鍵は DeviceIdentity から読む。
/// 作れないときは LinkMakeError を投げる（空の URL・空の鍵で接続を作らない）。値を返すだけで、接続を始めない（start は呼ばない）。
/// 中継の URL は、保存済みの登録の物も、ここで policy を通す（読み取った時に通っていても、一覧のファイルの中身は信じない。平文の ws へタグを送らない）
@MainActor final class LiveLinks: LinkMaking {
    let identity: DeviceIdentity
    let policy: RelayURLPolicy
    init(identity: DeviceIdentity, policy: RelayURLPolicy) {
        self.identity = identity
        self.policy = policy
    }

    func makeLink(for machine: Machine) throws -> any RelayLinking {
        guard policy.accepts(machine.relay), let url = RelayEndpoint.appURL(machine: machine) else { throw LinkMakeError.badURL }
        guard let room = B64.urlDecode(machine.room, count: 32),
              let bridge = B64.urlDecode(machine.bridge, count: 32) else { throw LinkMakeError.badKey }
        let noise = try noiseKey()
        return RelayLink(url: url, tag: machine.tag, room: room, bridgePublicKey: bridge, staticPrivateKey: noise)
    }

    func makePairingLink(code: PairingCode, noisePrivateKey: Data) throws -> any RelayLinking {
        guard policy.accepts(code.relay), let url = RelayEndpoint.pairURL(code: code) else { throw LinkMakeError.badURL }
        guard let room = B64.urlDecode(code.room, count: 32),
              let bridge = B64.urlDecode(code.bridge, count: 32) else { throw LinkMakeError.badKey }
        guard noisePrivateKey.count == 32 else { throw LinkMakeError.keyUnavailable("Noise の鍵の長さが違う") }
        return RelayLink(url: url, tag: code.tag, room: room, bridgePublicKey: bridge, staticPrivateKey: noisePrivateKey)
    }

    private func noiseKey() throws -> Data {
        do {
            return try identity.noisePrivateKey()
        } catch {
            throw LinkMakeError.keyUnavailable(String(describing: error))
        }
    }
}

/// 保存先（登録の一覧のファイルと、メディアの置き場）
struct Storage: Equatable { let machinesFile: URL; let mediaRoot: URL }

/// 起動の失敗（Info.plist の設定が無い など）
enum LiveError: Error, Equatable {
    case keychainServiceMissing
}

enum Live {
    static let machinesFileName = "machines.json"
    static let mediaFolderName = "media"

    /// base（Application Support）の下に、登録の一覧のファイルの場所とメディアの置き場を用意する。フォルダを作れなければ投げる（空のパスで進まない）
    static func storage(base: URL) throws -> Storage {
        let fm = FileManager.default
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        let media = base.appendingPathComponent(mediaFolderName, isDirectory: true)
        try fm.createDirectory(at: media, withIntermediateDirectories: true)
        return Storage(machinesFile: base.appendingPathComponent(machinesFileName), mediaRoot: media)
    }

    /// 本物の部品を組み立てる。試験用の差し込み口は、`#if IKESU_TEST_HOOKS && targetEnvironment(simulator)` の中で、TestHooks.enabled のときだけ選ぶ（この関数の1か所だけ）
    @MainActor static func dependencies(cover: PrivacyCoverWindow) throws -> Dependencies {
        guard let service = Bundle.main.object(forInfoDictionaryKey: "IkesuKeychainService") as? String,
              !service.isEmpty else {
            throw LiveError.keychainServiceMissing
        }
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        #if IKESU_TEST_HOOKS && targetEnvironment(simulator)
        if TestHooks.enabled {
            try TestHooks.resetIfRequested(service: service, base: base)
        }
        #endif
        let files = try storage(base: base)
        let secrets = KeychainStore(service: service)
        let identity = DeviceIdentity(secrets: secrets)

        #if IKESU_TEST_HOOKS && targetEnvironment(simulator)
        let hooked = TestHooks.enabled
        let operate: any OperateKeyProviding = hooked ? HookOperateKey(secrets: secrets, directory: TestHooks.directory) : SecureEnclaveOperateKey(secrets: secrets)
        let qr: any QRScanning = hooked ? HookQRScanner(directory: TestHooks.directory) : Live.qr()
        let speech: any SpeechRecognizing = hooked ? SpeechAnalyzerAdapter(platform: HookAnalyzerPlatform(directory: TestHooks.directory)) : Live.speech()
        let policy: RelayURLPolicy = hooked ? TestHooks.urlPolicy : RelayURLPolicy()
        #else
        let operate: any OperateKeyProviding = SecureEnclaveOperateKey(secrets: secrets)
        let qr: any QRScanning = Live.qr()
        let speech: any SpeechRecognizing = Live.speech()
        let policy = RelayURLPolicy()
        #endif

        let reminders: any ReminderScheduling = UnavailableReminders()   // 通知の本物（LocalNotifications）は番号 6 で入れる
        return Dependencies(
            secrets: secrets,
            operateKey: operate,
            machines: MachineFileStore(url: files.machinesFile),
            preferences: UserDefaultsAdapter(),
            path: NWPathMonitorAdapter(),
            background: UIApplicationBackgroundTask(),
            pasteboard: UIPasteboardAdapter(),
            urls: UIApplicationURLOpener(),
            cover: cover,
            qr: qr,
            speech: speech,
            reminders: reminders,
            links: LiveLinks(identity: identity, policy: policy),
            clock: ContinuousClock(),
            mediaRoot: files.mediaRoot,
            urlPolicy: policy,
            deviceName: deviceName(),
            newId: { UUID().uuidString },
            now: { Date() })
    }

    /// 端末の名前（「<機種の種類> (<機種の識別子>)」。例 iPhone (iPhone18,1)。利用者が付けた名前は使わない）
    @MainActor static func deviceName() -> String {
        "\(UIDevice.current.model) (\(machineIdentifier()))"
    }

    /// uname の machine（機種の識別子）。シミュレータでは arm64 など
    static func machineIdentifier() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

// 試験用の差し込み口が無い組み立てでは、画面の列の幅の呼び出しを何もしない（呼び出し側の形は変えない）
#if !(IKESU_TEST_HOOKS && targetEnvironment(simulator))
import SwiftUI
extension View {
    func testHookWidth() -> some View { self }
}
#endif

/// 通知の本物が入るまでの仮。許可は「失敗」を返し、予約はしない（番号 6 で消す）
@MainActor final class UnavailableReminders: ReminderScheduling {
    func prepare() async -> ReminderPermission { .failed }
    func add(after: Duration) async -> Bool { false }
    func cancelPending() {}
    func clearDelivered() {}
}
