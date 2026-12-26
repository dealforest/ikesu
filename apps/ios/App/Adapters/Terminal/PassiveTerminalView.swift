import UIKit
import SwiftTerm
/// 操作を受けない端末の部品。SwiftTerm 1.11.2 の TerminalView は、第一応答者とフォーカスを常に受けるので、2つを false に変える
final class PassiveTerminalView: TerminalView {
    override var canBecomeFirstResponder: Bool { false }
    override var canBecomeFocused: Bool { false }
}
