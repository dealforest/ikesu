import XCTest

/// 本物の相手（中継・bridge・ikesu サーバー）を使う UI テストの親。E1 だけが流す（設計 9.3）。
/// 環境変数 IKESU_E2E_DIR（`run.sh --env-only` の一時フォルダ）が無いときは、飛ばさずに失敗にする。
/// 試験の前に、画面を縦向きにする（前の試験が横向きのまま落ちても、次は縦で始まる）。
@MainActor
class E2ECase: XCTestCase {
    /// 相手の一時フォルダ（run.sh が書く env.json・session.env・hooks・a・b がある所）
    private(set) var e2eDirectory: URL!
    /// 見張り（run.sh --watch）への命令の受け渡し
    private(set) var bridge: HostBridge!

    override func setUp() async throws {
        continueAfterFailure = false
        guard let path = ProcessInfo.processInfo.environment["IKESU_E2E_DIR"], !path.isEmpty else {
            XCTFail("IKESU_E2E_DIR が無い（E1 の段取りで渡す。このターゲットは E1 だけが流す）")
            throw E2ECaseError.missingDirectory
        }
        e2eDirectory = URL(fileURLWithPath: path, isDirectory: true)
        bridge = HostBridge(directory: e2eDirectory)
        XCUIDevice.shared.orientation = .portrait
    }
}

enum E2ECaseError: Error {
    case missingDirectory
}
