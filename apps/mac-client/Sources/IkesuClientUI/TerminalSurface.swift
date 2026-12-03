import AppKit

/// Abstraction boundary for the embedded terminal engine.
/// Implemented first with SwiftTerm and designed to swap to libghostty later.
public protocol TerminalSurface: AnyObject {
    var view: NSView { get }
    var onProcessTerminated: ((Int32?) -> Void)? { get set }

    func start(executable: String, args: [String], environment: [String]?, currentDirectory: String?)
    func focus()
    func terminate()
}
