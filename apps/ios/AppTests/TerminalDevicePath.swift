import Foundation
import IkesuCore

/// 試験の道具: 端末へ渡す列を、切り出し（NativeUiScanner）→ 守り（TerminalInputFilter）の順に通す。
/// 本番の道は IkesuLink の ScreenSession が持つ。ここでは、画像の上限を小さくできるように、守りの設定を選べる。
struct TerminalDevicePath: ~Copyable {
    private var scanner = NativeUiScanner()
    private var filter: TerminalInputFilter

    init(limits: TerminalInputFilter.Limits = .init()) {
        filter = TerminalInputFilter(limits: limits)
    }

    /// 受けたバイト列を、端末へ渡してよい列にする
    mutating func bytes(_ raw: [UInt8]) -> [UInt8] {
        Array(filter.filter(scanner.scan(Data(raw)).screen))
    }

    /// 端末の大きさ（Kitty の表示の上限に使う）
    mutating func setTerminalSize(cols: Int, rows: Int) {
        filter.setTerminalSize(cols: cols, rows: rows)
    }

    /// 守りだけを作り直す（切り出しは持ち越す）
    mutating func resetFilter() {
        filter.reset()
    }
}
