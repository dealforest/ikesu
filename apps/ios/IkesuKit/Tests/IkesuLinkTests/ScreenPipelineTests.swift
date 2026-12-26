import XCTest
import IkesuCore
import IkesuLink

/// 合図の切り出しと守りを、ScreenSession と同じ順（NativeUiScanner.scan → TerminalInputFilter.filter）に通す試験
final class ScreenPipelineTests: XCTestCase {
    /// OSC 7767 の合図（ESC ] 7767 ; ikesu-ui ; <base64> BEL）
    private func signal(_ json: String) -> [UInt8] {
        [0x1B] + Array("]7767;ikesu-ui;".utf8) + Array(Data(json.utf8).base64EncodedString().utf8) + [0x07]
    }

    /// 合図を含む入力は、合図が signals に出て、画面の側に OSC 7767 が残らない
    func testSignalIsRemovedFromScreenBytes() {
        let json = #"{"kind":"none"}"#
        let input = Data(Array("ab".utf8) + signal(json) + Array("cd".utf8))
        var scanner = NativeUiScanner()
        var filter = TerminalInputFilter()
        let (signals, screen) = scanner.scan(input)
        let shown = filter.filter(screen)
        XCTAssertEqual(signals.count, 1)
        XCTAssertEqual(signals.first?.string("kind"), "none")
        XCTAssertEqual(String(decoding: shown, as: UTF8.self), "abcd")
        XCTAssertFalse(String(decoding: shown, as: UTF8.self).contains("7767"))
    }

    /// 合図の途中で切って渡しても、同じ結果（合図は1つ、画面には残らない）
    func testSignalSplitAcrossChunksGivesSameResult() {
        let json = #"{"kind":"none"}"#
        let all = Data(Array("ab".utf8) + signal(json) + Array("cd".utf8))
        for cut in 1..<(all.count - 1) {
            var scanner = NativeUiScanner()
            var filter = TerminalInputFilter()
            var signals: [String] = []
            var shown = Data()
            for part in [all.prefix(cut), all.suffix(from: cut)] {
                let (s, screen) = scanner.scan(Data(part))
                signals += s.map { $0.string("kind") }
                shown += filter.filter(screen)
            }
            XCTAssertEqual(signals, ["none"], "cut=\(cut)")
            XCTAssertEqual(String(decoding: shown, as: UTF8.self), "abcd", "cut=\(cut)")
        }
    }
}
