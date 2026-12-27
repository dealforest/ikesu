#if IKESU_TEST_HOOKS && targetEnvironment(simulator)
import XCTest
@testable import Ikesu
import IkesuFeatures

/// 試験用の QR の準備・読み取りと、文字起こし（UITest 構成のシミュレータだけ。設計 9.4）
@MainActor final class HookInputTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = try makeTempFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func write(_ name: String, _ text: String) throws {
        try Data(text.utf8).write(to: folder.appendingPathComponent(name))
    }

    /// ファイルが無ければ ready。ready・unsupported・denied は、その値を返す
    func testReadinessDefaultsToReadyAndReturnsEachValue() async throws {
        let scanner = HookQRScanner(directory: folder)
        let none = await scanner.prepare()
        XCTAssertEqual(none, .ready)
        try write("qr-readiness", "unsupported")
        let unsupported = await scanner.prepare()
        XCTAssertEqual(unsupported, .unsupported)
        try write("qr-readiness", "denied")
        let denied = await scanner.prepare()
        XCTAssertEqual(denied, .denied)
    }

    /// wait の間は返らず、別の値に替わったら、その値を返す
    func testReadinessWaitReturnsOnlyAfterValueChanges() async throws {
        let scanner = HookQRScanner(directory: folder)
        try write("qr-readiness", "wait")
        let task = Task { await scanner.prepare() }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(task.isCancelled)
        try write("qr-readiness", "denied")
        let value = await task.value
        XCTAssertEqual(value, .denied)
    }

    /// 読み取り: ファイルができたら、その中身を1回渡す（start の後）
    func testQRStartDeliversFileContentOnce() async throws {
        let scanner = HookQRScanner(directory: folder)
        var texts: [String] = []
        scanner.start(onText: { texts.append($0) }, onFailure: {})
        try write("qr", "ikesu-link-test")
        let delivered = await waitUntilCount(1) { texts.count }
        XCTAssertTrue(delivered)
        XCTAssertEqual(texts, ["ikesu-link-test"])
        scanner.stop()
    }

    /// 文字起こし: ファイルの中身を結果として返す。ファイルが無いときは投げる（空で聞き取れなかったことにしない）
    func testSpeechReturnsFileContentAndThrowsWhenMissing() async throws {
        let speech = HookSpeech(directory: folder)
        guard case .ready(let first) = await speech.prepare() else { return XCTFail("試験用の券が出るはず") }
        let missing = try first.start(onEvent: { _ in })
        do {
            _ = try await missing.result()
            XCTFail("ファイルが無いときは投げる")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed("試験用の文字起こしの値が無い"))
        }
        try write("speech", "こんにちは")
        guard case .ready(let second) = await speech.prepare() else { return XCTFail("試験用の券が出るはず") }
        let text = try await second.start(onEvent: { _ in }).result()
        XCTAssertEqual(text, "こんにちは")
    }

    /// 状態を見て待つ（上限1秒。決まった時間の sleep ではない）
    private func waitUntilCount(_ n: Int, _ count: () -> Int) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(1)
        while count() < n {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }
}
#endif
