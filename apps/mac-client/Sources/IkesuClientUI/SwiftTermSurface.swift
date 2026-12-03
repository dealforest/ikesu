import AppKit
import IkesuClientCore
import SwiftTerm

final class IkesuTerminalView: LocalProcessTerminalView {
    var onSendBytes: (([UInt8]) -> Void)?
    private var preciseScrollAccumulator: CGFloat = 0
    private var pointerMonitor: Any?

    override init(frame: CGRect) {
        super.init(frame: frame)
        installPointerMonitor()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        installPointerMonitor()
    }

    deinit {
        if let pointerMonitor {
            NSEvent.removeMonitor(pointerMonitor)
        }
    }

    private func installPointerMonitor() {
        pointerMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .scrollWheel]) { [weak self] event in
            guard let self else { return event }
            return self.handleMonitoredEvent(event)
        }
    }

    private func handleMonitoredEvent(_ event: NSEvent) -> NSEvent? {
        guard let window = self.window, event.window === window else { return event }
        let localPoint = convert(event.locationInWindow, from: nil)
        guard bounds.contains(localPoint), shouldReportMouse(for: event) else {
            return event
        }
        switch event.type {
        case .mouseMoved:
            if getTerminal().mouseMode == .anyEvent {
                sendMouseMotionEvent(buttonCode: 3, with: event)
                return nil
            }
            return event
        case .scrollWheel:
            if forwardScrollWheel(with: event) {
                return nil
            }
            return event
        default:
            return event
        }
    }

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if let onSendBytes {
            onSendBytes(Array(data))
        }
        if process.running {
            super.send(source: source, data: data)
        }
    }

    func shouldReportMouse(for event: NSEvent) -> Bool {
        let terminal = getTerminal()
        guard allowMouseReporting, terminal.mouseMode != .off else {
            return false
        }
        if !terminal.mouseShiftCapture && event.modifierFlags.contains(.shift) {
            return false
        }
        return true
    }

    private func hitResult(for event: NSEvent) -> MouseHitResult {
        let localPoint = convert(event.locationInWindow, from: nil)
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let terminal = getTerminal()
        let fallbackWidth = max(1, Int(round(8.0 * scale)))
        let fallbackHeight = max(1, Int(round(16.0 * scale)))
        let cellPx = cellSizeInPixels(source: terminal) ?? (width: fallbackWidth, height: fallbackHeight)
        return MouseCoordinateMapper.map(
            localPoint: localPoint,
            bounds: bounds.size,
            backingScale: scale,
            cellSizeInPixels: cellPx,
            cols: terminal.cols,
            rows: terminal.rows
        )
    }

    private func sendMouseButtonEvent(button: XTermMouseButton, release: Bool, with event: NSEvent) {
        let terminal = getTerminal()
        let hit = hitResult(for: event)
        let flags = event.modifierFlags
        let encoded = terminal.encodeButton(
            button: button.rawValue,
            release: release,
            shift: flags.contains(.shift),
            meta: flags.contains(.option),
            control: flags.contains(.control)
        )
        terminal.sendEvent(
            buttonFlags: encoded,
            x: hit.col,
            y: hit.row,
            pixelX: hit.pixelX,
            pixelY: hit.pixelY
        )
    }

    private func sendMouseMotionEvent(buttonCode: Int, with event: NSEvent) {
        let terminal = getTerminal()
        let hit = hitResult(for: event)
        let flags = event.modifierFlags
        var encoded = buttonCode
        if terminal.mouseMode.sendsModifiers() {
            if flags.contains(.shift) { encoded |= 4 }
            if flags.contains(.option) { encoded |= 8 }
            if flags.contains(.control) { encoded |= 16 }
        }
        terminal.sendMotion(
            buttonFlags: encoded,
            x: hit.col,
            y: hit.row,
            pixelX: hit.pixelX,
            pixelY: hit.pixelY
        )
    }

    private func reportsPress(_ mode: Terminal.MouseMode) -> Bool {
        mode == .vt200 || mode == .buttonEventTracking || mode == .anyEvent
    }

    private func reportsButtonMotion(_ mode: Terminal.MouseMode) -> Bool {
        mode == .buttonEventTracking || mode == .anyEvent
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let mode = getTerminal().mouseMode
        if shouldReportMouse(for: event), reportsPress(mode) {
            sendMouseButtonEvent(button: .left, release: false, with: event)
            return
        }
        super.mouseDown(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        let mode = getTerminal().mouseMode
        if shouldReportMouse(for: event), mode != .off {
            sendMouseButtonEvent(button: .left, release: true, with: event)
            return
        }
        super.mouseUp(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        let mode = getTerminal().mouseMode
        if shouldReportMouse(for: event), reportsButtonMotion(mode) {
            sendMouseMotionEvent(buttonCode: XTermMouseButton.left.rawValue, with: event)
            return
        }
        super.mouseDragged(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let mode = getTerminal().mouseMode
        if shouldReportMouse(for: event), reportsPress(mode) {
            sendMouseButtonEvent(button: .right, release: false, with: event)
            return
        }
        super.rightMouseDown(with: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        let mode = getTerminal().mouseMode
        if shouldReportMouse(for: event), mode != .off {
            sendMouseButtonEvent(button: .right, release: true, with: event)
            return
        }
        super.rightMouseUp(with: event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        let mode = getTerminal().mouseMode
        if shouldReportMouse(for: event), reportsButtonMotion(mode) {
            sendMouseMotionEvent(buttonCode: XTermMouseButton.right.rawValue, with: event)
            return
        }
        super.rightMouseDragged(with: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let mode = getTerminal().mouseMode
        if shouldReportMouse(for: event), reportsPress(mode) {
            sendMouseButtonEvent(button: .middle, release: false, with: event)
            return
        }
        super.otherMouseDown(with: event)
    }

    override func otherMouseUp(with event: NSEvent) {
        let mode = getTerminal().mouseMode
        if shouldReportMouse(for: event), mode != .off {
            sendMouseButtonEvent(button: .middle, release: true, with: event)
            return
        }
        super.otherMouseUp(with: event)
    }

    override func otherMouseDragged(with event: NSEvent) {
        let mode = getTerminal().mouseMode
        if shouldReportMouse(for: event), reportsButtonMotion(mode) {
            sendMouseMotionEvent(buttonCode: XTermMouseButton.middle.rawValue, with: event)
            return
        }
        super.otherMouseDragged(with: event)
    }

    private func forwardScrollWheel(with event: NSEvent) -> Bool {
        if event.scrollingDeltaY == 0 {
            return true
        }
        let terminal = getTerminal()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let cellPx = cellSizeInPixels(source: terminal) ?? (width: Int(round(8.0 * scale)), height: Int(round(16.0 * scale)))
        let cellPtH = max(1.0, CGFloat(cellPx.height) / max(1.0, scale))

        let lines: Int
        if event.hasPreciseScrollingDeltas {
            preciseScrollAccumulator += event.scrollingDeltaY
            lines = Int(preciseScrollAccumulator / cellPtH)
            preciseScrollAccumulator -= CGFloat(lines) * cellPtH
        } else {
            preciseScrollAccumulator = 0
            let rounded = Int(event.scrollingDeltaY.rounded())
            lines = rounded != 0 ? rounded : (event.scrollingDeltaY > 0 ? 1 : -1)
        }
        guard lines != 0 else { return true }

        let hit = hitResult(for: event)
        let button = lines > 0 ? 4 : 5
        let flags = event.modifierFlags
        let buttonFlags = terminal.encodeButton(
            button: button,
            release: false,
            shift: flags.contains(.shift),
            meta: flags.contains(.option),
            control: flags.contains(.control)
        )
        for _ in 0..<abs(lines) {
            terminal.sendEvent(
                buttonFlags: buttonFlags,
                x: hit.col,
                y: hit.row,
                pixelX: hit.pixelX,
                pixelY: hit.pixelY
            )
        }
        return true
    }
}

final class SwiftTermSurface: NSObject, TerminalSurface, LocalProcessTerminalViewDelegate {
    private let terminalView: IkesuTerminalView
    var onProcessTerminated: ((Int32?) -> Void)?

    var view: NSView { terminalView }

    override init() {
        self.terminalView = IkesuTerminalView(frame: .zero)
        super.init()
        applyTheme(IkesuThemeLoader.palette(named: "tokyo-night"))
    }

    init(theme: IkesuTheme) {
        self.terminalView = IkesuTerminalView(frame: .zero)
        super.init()
        applyTheme(theme)
    }

    private func applyTheme(_ theme: IkesuTheme) {
        terminalView.processDelegate = self
        terminalView.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        terminalView.nativeBackgroundColor = theme.terminalBG.nsColor
        terminalView.nativeForegroundColor = theme.text.nsColor
    }

    func start(executable: String, args: [String], environment: [String]?, currentDirectory: String?) {
        terminalView.startProcess(
            executable: executable,
            args: args,
            environment: environment,
            execName: nil,
            currentDirectory: currentDirectory
        )
    }

    func focus() {
        terminalView.window?.makeFirstResponder(terminalView)
    }

    func terminate() {
        terminalView.terminate()
    }

    // MARK: - LocalProcessTerminalViewDelegate

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        DispatchQueue.main.async { [weak source] in
            if !title.isEmpty {
                source?.window?.title = title
            }
        }
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        DispatchQueue.main.async { [weak self] in
            self?.onProcessTerminated?(exitCode)
        }
    }
}
