#if IKESU_TEST_HOOKS && !targetEnvironment(simulator)
#error("IKESU_TEST_HOOKS_DEVICE_BUILD: 試験用の差し込み口は実機向けにビルドできません")
#endif
#if IKESU_TEST_HOOKS && targetEnvironment(simulator)
import Foundation
import OSLog
import Security
import SwiftUI
import IkesuProtocol

/// 試験用の差し込み口の入口（設計 9.4）。このフォルダの中だけに置く。
/// 働くのは、起動時の環境変数 IKESU_HOOK_DIR があるときだけ（UI テストが渡す受け渡しのフォルダ）。
enum TestHooks {
    /// 働くときに必ず記録へ出す目印（配布する実行ファイルには入らない = 差し込み口が入った実行ファイルには必ず残る）
    static let presentMark = "IKESU_TEST_HOOKS_PRESENT_7f3a9c"

    /// 受け渡しのフォルダ（IKESU_HOOK_DIR）。無ければ nil
    static var directory: URL? {
        ProcessInfo.processInfo.environment["IKESU_HOOK_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// 環境変数 IKESU_HOOK_DIR があるときだけ true。true のとき、目印を記録へ出す
    static var enabled: Bool {
        let on = directory != nil
        if on {
            Logger(subsystem: "com.kazuph.ikesu", category: "test-hooks").notice("\(presentMark, privacy: .public)")
        }
        return on
    }

    /// 画面の列の幅（IKESU_HOOK_COLUMN_WIDTH、pt）。無ければ nil。iPhone では文字を最大にしても「小さすぎ」が出ないので、狭い列を作るために使う
    static var columnWidth: CGFloat? {
        ProcessInfo.processInfo.environment["IKESU_HOOK_COLUMN_WIDTH"].flatMap(Double.init).map { CGFloat($0) }
    }

    /// 接続先の方針。ws://127.0.0.1 などを許す。**許す引数を true にしてよいのは、このファイルだけ**（検査が見る）
    static var urlPolicy: RelayURLPolicy { RelayURLPolicy(allowInsecureLoopback: true) }

    /// IKESU_HOOK_RESET=1 なら、Keychain の自分のサービスの項目・PC の一覧（読めなかった一覧の写しを含む）・メディアの置き場・設定を消してから始める（設計 9.4）。
    /// base は Application Support。storage(base:) より前に呼ぶ
    static func resetIfRequested(service: String, base: URL) throws {
        guard ProcessInfo.processInfo.environment["IKESU_HOOK_RESET"] == "1" else { return }
        let fm = FileManager.default
        let items: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        let status = SecItemDelete(items as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError(status: status)
        }
        for name in ["machines.json", "machines.json.tmp", "machines.unreadable.json", "machines.unreadable.json.tmp"] {
            let file = base.appendingPathComponent(name)
            if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
        }
        let media = base.appendingPathComponent(Live.mediaFolderName, isDirectory: true)
        if fm.fileExists(atPath: media.path) { try fm.removeItem(at: media) }
        if let bundleID = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: bundleID)
        }
    }
}

extension View {
    /// 試験用の列の幅を掛ける（IKESU_HOOK_COLUMN_WIDTH がある時だけ。無ければ何もしない）
    @ViewBuilder func testHookWidth() -> some View {
        if let w = TestHooks.columnWidth { frame(width: w) } else { self }
    }
}
#endif

