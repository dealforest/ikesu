import AppKit
import Carbon
import GhosttyKit
import IkesuClientCore

private extension NSScreen {
    var ikesuDisplayID: UInt32 {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}

private extension NSEvent {
    static func ghosttyMods(from flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
        var mods: UInt32 = GHOSTTY_MODS_NONE.rawValue
        if flags.contains(.shift) { mods |= GHOSTTY_MODS_SHIFT.rawValue }
        if flags.contains(.control) { mods |= GHOSTTY_MODS_CTRL.rawValue }
        if flags.contains(.option) { mods |= GHOSTTY_MODS_ALT.rawValue }
        if flags.contains(.command) { mods |= GHOSTTY_MODS_SUPER.rawValue }
        if flags.contains(.capsLock) { mods |= GHOSTTY_MODS_CAPS.rawValue }

        let raw = flags.rawValue
        if raw & UInt(NX_DEVICERSHIFTKEYMASK) != 0 { mods |= GHOSTTY_MODS_SHIFT_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERCTLKEYMASK) != 0 { mods |= GHOSTTY_MODS_CTRL_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERALTKEYMASK) != 0 { mods |= GHOSTTY_MODS_ALT_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERCMDKEYMASK) != 0 { mods |= GHOSTTY_MODS_SUPER_RIGHT.rawValue }
        return ghostty_input_mods_e(mods)
    }

    static func appKitModifiers(from mods: ghostty_input_mods_e) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if mods.rawValue & GHOSTTY_MODS_SHIFT.rawValue != 0 { flags.insert(.shift) }
        if mods.rawValue & GHOSTTY_MODS_CTRL.rawValue != 0 { flags.insert(.control) }
        if mods.rawValue & GHOSTTY_MODS_ALT.rawValue != 0 { flags.insert(.option) }
        if mods.rawValue & GHOSTTY_MODS_SUPER.rawValue != 0 { flags.insert(.command) }
        return flags
    }

    var ghosttyCharacters: String? {
        guard let characters else { return nil }
        if characters.count == 1, let scalar = characters.unicodeScalars.first {
            if scalar.value < 0x20 {
                return self.characters(byApplyingModifiers: modifierFlags.subtracting(.control))
            }
            if scalar.value >= 0xF700 && scalar.value <= 0xF8FF {
                return nil
            }
        }
        return characters
    }

    func makeGhosttyKeyEvent(
        action: ghostty_input_action_e,
        translationMods: NSEvent.ModifierFlags? = nil
    ) -> ghostty_input_key_s {
        var ev = ghostty_input_key_s()
        ev.action = action
        ev.keycode = UInt32(keyCode)
        ev.text = nil
        ev.composing = false
        ev.mods = NSEvent.ghosttyMods(from: modifierFlags)
        ev.consumed_mods = NSEvent.ghosttyMods(
            from: (translationMods ?? modifierFlags).subtracting([.control, .command])
        )
        ev.unshifted_codepoint = 0
        if type == .keyDown || type == .keyUp,
           let chars = characters(byApplyingModifiers: []),
           let scalar = chars.unicodeScalars.first {
            ev.unshifted_codepoint = scalar.value
        }
        return ev
    }
}

private func scrollMomentum(from phase: NSEvent.Phase) -> UInt8 {
    switch phase {
    case .began: return 1
    case .stationary: return 2
    case .changed: return 3
    case .ended: return 4
    case .cancelled: return 5
    case .mayBegin: return 6
    default: return 0
    }
}

final class GhosttyTerminalView: NSView, NSTextInputClient {
    private let theme: IkesuTheme
    private(set) var surface: ghostty_surface_t?

    private struct PendingStart {
        let executable: String
        let args: [String]
        let environment: [String]?
        let currentDirectory: String?
    }

    private var pendingStart: PendingStart?
    private var didReportTermination = false
    private var lastSubmittedPixelSize: NSSize = .zero
    private var currentCursor: NSCursor = .iBeam
    private var markedText = NSMutableAttributedString()
    private var keyTextAccumulator: [String]?
    private var lastPerformKeyTimestamp: TimeInterval?
    private var focusState = false
    private weak var observedWindow: NSWindow?

    var onProcessExited: ((Int32?) -> Void)?
    var onFontZoomBindingAction: ((String) -> Void)?
    var onFontZoomStepsChanged: ((Int) -> Void)?
    var onControlTabAction: ((GhosttyControlTabAction) -> Void)?
    var onNavigationHint: (() -> Void)?
    private(set) var fontZoomSteps: Int

    init(theme: IkesuTheme, initialFontZoomSteps: Int = 0) {
        self.theme = theme
        self.fontZoomSteps = TerminalFontZoomPolicy.clamped(initialFontZoomSteps)
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        trackingAreas.forEach { removeTrackingArea($0) }
        if let surface {
            ghostty_surface_free(surface)
        }
    }

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: currentCursor)
    }

    func applyCursorShape(_ shape: ghostty_action_mouse_shape_e) {
        let next: NSCursor
        switch shape {
        case GHOSTTY_MOUSE_SHAPE_DEFAULT:
            next = .arrow
        case GHOSTTY_MOUSE_SHAPE_TEXT, GHOSTTY_MOUSE_SHAPE_VERTICAL_TEXT:
            next = .iBeam
        case GHOSTTY_MOUSE_SHAPE_POINTER:
            next = .pointingHand
        case GHOSTTY_MOUSE_SHAPE_EW_RESIZE, GHOSTTY_MOUSE_SHAPE_COL_RESIZE, GHOSTTY_MOUSE_SHAPE_W_RESIZE, GHOSTTY_MOUSE_SHAPE_E_RESIZE:
            next = .resizeLeftRight
        case GHOSTTY_MOUSE_SHAPE_NS_RESIZE, GHOSTTY_MOUSE_SHAPE_ROW_RESIZE, GHOSTTY_MOUSE_SHAPE_N_RESIZE, GHOSTTY_MOUSE_SHAPE_S_RESIZE:
            next = .resizeUpDown
        case GHOSTTY_MOUSE_SHAPE_CROSSHAIR:
            next = .crosshair
        case GHOSTTY_MOUSE_SHAPE_GRAB:
            next = .openHand
        case GHOSTTY_MOUSE_SHAPE_GRABBING:
            next = .closedHand
        default:
            next = .arrow
        }
        currentCursor = next
        window?.invalidateCursorRects(for: self)
    }

    func handleTitleChange(_ title: String) {
        // Window title continues to follow the session name set by AppDelegate.
        _ = title
    }

    func notifyProcessExited(exitCode: Int32?) {
        guard !didReportTermination else { return }
        didReportTermination = true
        onProcessExited?(exitCode)
    }

    @MainActor
    func configureAndStart(
        executable: String,
        args: [String],
        environment: [String]?,
        currentDirectory: String?
    ) {
        pendingStart = PendingStart(
            executable: executable,
            args: args,
            environment: environment,
            currentDirectory: currentDirectory
        )
        didReportTermination = false
        createSurfaceIfReady()
    }

    @MainActor
    func terminateSurface() {
        pendingStart = nil
        guard let existing = surface else { return }
        surface = nil
        ghostty_surface_free(existing)
    }

    @MainActor
    private func createSurfaceIfReady() {
        guard surface == nil,
              let pending = pendingStart,
              let window,
              bounds.width > 0,
              bounds.height > 0 else {
            return
        }

        // Pre-warm IME input context so the first keystroke has zero latency.
        _ = self.inputContext

        guard let app = GhosttyRuntime.shared.prepare(
            theme: theme,
            executable: pending.executable,
            args: pending.args
        ) else {
            return
        }

        var cfg = ghostty_surface_config_new()
        cfg.platform_tag = GHOSTTY_PLATFORM_MACOS
        cfg.platform = ghostty_platform_u(
            macos: ghostty_platform_macos_s(nsview: Unmanaged.passUnretained(self).toOpaque())
        )
        cfg.userdata = Unmanaged.passUnretained(self).toOpaque()
        cfg.scale_factor = Double(window.backingScaleFactor)
        cfg.font_size = 0
        cfg.wait_after_command = false
        cfg.context = GHOSTTY_SURFACE_CONTEXT_SPLIT

        let created: ghostty_surface_t?
        if let dir = pending.currentDirectory, !dir.isEmpty {
            created = dir.withCString { dirPtr in
                cfg.working_directory = dirPtr
                return ghostty_surface_new(app, &cfg)
            }
        } else {
            created = ghostty_surface_new(app, &cfg)
        }

        guard let created else {
            NSLog("IkesuClient: ghostty_surface_new failed")
            return
        }

        self.surface = created
        updateBackingScaleAndDisplay()
        if let restoreBinding = TerminalFontZoomPolicy.restoreBindingAction(forSteps: fontZoomSteps) {
            _ = ghostty_surface_binding_action(created, restoreBinding, UInt(restoreBinding.utf8.count))
        }
        syncSurfaceSize()
        let focused = (window.firstResponder === self)
        focusState = focused
        ghostty_surface_set_focus(created, focused)
        ghostty_surface_refresh(created)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()

        if let prev = observedWindow {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: prev)
        }
        observedWindow = window
        if let window {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowDidChangeScreen),
                name: NSWindow.didChangeScreenNotification,
                object: window
            )
        }

        MainActor.assumeIsolated {
            createSurfaceIfReady()
            updateBackingScaleAndDisplay()
            syncSurfaceSize()
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        MainActor.assumeIsolated {
            createSurfaceIfReady()
            syncSurfaceSize()
        }
    }

    override func layout() {
        super.layout()
        MainActor.assumeIsolated {
            createSurfaceIfReady()
            syncSurfaceSize()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateBackingScaleAndDisplay()
        syncSurfaceSize()
    }

    @objc private func windowDidChangeScreen(_ notification: Notification) {
        updateBackingScaleAndDisplay()
    }

    private func updateBackingScaleAndDisplay() {
        if let window {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.contentsScale = window.backingScaleFactor
            CATransaction.commit()
        }
        guard let surface else { return }
        if let screen = window?.screen {
            ghostty_surface_set_display_id(surface, screen.ikesuDisplayID)
        }
        if bounds.width > 0, bounds.height > 0 {
            let backing = convertToBacking(bounds)
            let xScale = Double(backing.width / bounds.width)
            let yScale = Double(backing.height / bounds.height)
            ghostty_surface_set_content_scale(surface, xScale, yScale)
        } else if let window {
            let scale = Double(window.backingScaleFactor)
            ghostty_surface_set_content_scale(surface, scale, scale)
        }
    }

    private func syncSurfaceSize() {
        guard let surface, bounds.width > 0, bounds.height > 0 else { return }
        let backingSize = convertToBacking(bounds.size)
        guard backingSize.width > 0, backingSize.height > 0 else { return }
        let rounded = NSSize(width: floor(backingSize.width), height: floor(backingSize.height))
        guard rounded != lastSubmittedPixelSize else { return }
        lastSubmittedPixelSize = rounded
        ghostty_surface_set_size(surface, UInt32(rounded.width), UInt32(rounded.height))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .inVisibleRect, .activeAlways],
            owner: self,
            userInfo: nil
        ))
    }

    // MARK: - Focus

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result {
            focusState = true
            if let surface {
                ghostty_surface_set_focus(surface, true)
            }
        }
        return result
    }

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result {
            focusState = false
            if let surface {
                ghostty_surface_set_focus(surface, false)
            }
        }
        return result
    }

    // MARK: - Menu Actions

    @objc func copy(_ sender: Any?) {
        guard let surface else { return }
        let action = "copy_to_clipboard"
        _ = ghostty_surface_binding_action(surface, action, UInt(action.utf8.count))
    }

    @objc func paste(_ sender: Any?) {
        guard let surface else { return }
        let action = "paste_from_clipboard"
        _ = ghostty_surface_binding_action(surface, action, UInt(action.utf8.count))
    }

    override func selectAll(_ sender: Any?) {
        guard let surface else { return }
        let action = "select_all"
        _ = ghostty_surface_binding_action(surface, action, UInt(action.utf8.count))
    }

    // MARK: - Mouse & Scroll

    /// When Command is held, synthesize Shift for libghostty mouse events so
    /// Cmd+Click bypasses TUI mouse reporting (allowing Cmd+Click to open links
    /// in the in-app browser, while real Shift+Cmd+Click opens externally).
    private func ghosttyMouseMods(for flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
        let effective = flags.contains(.command) ? flags.union(.shift) : flags
        return NSEvent.ghosttyMods(from: effective)
    }

    private func sendMousePos(with event: NSEvent) {
        guard let surface else { return }
        let local = convert(event.locationInWindow, from: nil)
        let topLeft = GhosttyMouseCoordinate.topLeftPoint(localPoint: local, boundsHeight: bounds.height)
        ghostty_surface_mouse_pos(
            surface,
            Double(topLeft.x),
            Double(topLeft.y),
            ghosttyMouseMods(for: event.modifierFlags)
        )
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        GhosttyRuntime.shared.lastMouseClickHadShift = event.modifierFlags.contains(.shift)
        sendMousePos(with: event)
        guard let surface else { return }
        _ = ghostty_surface_mouse_button(
            surface,
            GHOSTTY_MOUSE_PRESS,
            GHOSTTY_MOUSE_LEFT,
            ghosttyMouseMods(for: event.modifierFlags)
        )
    }

    override func mouseUp(with event: NSEvent) {
        GhosttyRuntime.shared.lastMouseClickHadShift = event.modifierFlags.contains(.shift)
        sendMousePos(with: event)
        guard let surface else { return }
        _ = ghostty_surface_mouse_button(
            surface,
            GHOSTTY_MOUSE_RELEASE,
            GHOSTTY_MOUSE_LEFT,
            ghosttyMouseMods(for: event.modifierFlags)
        )
        onNavigationHint?()
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendMousePos(with: event)
        guard let surface else {
            super.rightMouseDown(with: event)
            return
        }
        if ghostty_surface_mouse_button(
            surface,
            GHOSTTY_MOUSE_PRESS,
            GHOSTTY_MOUSE_RIGHT,
            NSEvent.ghosttyMods(from: event.modifierFlags)
        ) {
            return
        }
        super.rightMouseDown(with: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        sendMousePos(with: event)
        guard let surface else {
            super.rightMouseUp(with: event)
            return
        }
        if ghostty_surface_mouse_button(
            surface,
            GHOSTTY_MOUSE_RELEASE,
            GHOSTTY_MOUSE_RIGHT,
            NSEvent.ghosttyMods(from: event.modifierFlags)
        ) {
            return
        }
        super.rightMouseUp(with: event)
    }

    private func mouseButton(for event: NSEvent) -> ghostty_input_mouse_button_e {
        switch event.buttonNumber {
        case 0: return GHOSTTY_MOUSE_LEFT
        case 1: return GHOSTTY_MOUSE_RIGHT
        case 2: return GHOSTTY_MOUSE_MIDDLE
        case 3: return GHOSTTY_MOUSE_FOUR
        case 4: return GHOSTTY_MOUSE_FIVE
        case 5: return GHOSTTY_MOUSE_SIX
        default: return GHOSTTY_MOUSE_UNKNOWN
        }
    }

    override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendMousePos(with: event)
        guard let surface else { return }
        _ = ghostty_surface_mouse_button(
            surface,
            GHOSTTY_MOUSE_PRESS,
            mouseButton(for: event),
            NSEvent.ghosttyMods(from: event.modifierFlags)
        )
    }

    override func otherMouseUp(with event: NSEvent) {
        sendMousePos(with: event)
        guard let surface else { return }
        _ = ghostty_surface_mouse_button(
            surface,
            GHOSTTY_MOUSE_RELEASE,
            mouseButton(for: event),
            NSEvent.ghosttyMods(from: event.modifierFlags)
        )
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        sendMousePos(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        guard let surface, NSEvent.pressedMouseButtons == 0 else { return }
        ghostty_surface_mouse_pos(
            surface,
            -1,
            -1,
            NSEvent.ghosttyMods(from: event.modifierFlags)
        )
    }

    override func mouseMoved(with event: NSEvent) {
        sendMousePos(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        sendMousePos(with: event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        sendMousePos(with: event)
    }

    override func otherMouseDragged(with event: NSEvent) {
        sendMousePos(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let surface else { return }
        var x = Double(event.scrollingDeltaX)
        var y = Double(event.scrollingDeltaY)
        let precision = event.hasPreciseScrollingDeltas
        if precision {
            x *= 2.0
            y *= 2.0
        }
        let mods = GhosttyScrollModsEncoder.encode(
            precision: precision,
            momentum: scrollMomentum(from: event.momentumPhase)
        )
        ghostty_surface_mouse_scroll(surface, x, y, mods)
    }

    // MARK: - Keyboard & IME

    @discardableResult
    func performFontZoomAction(_ action: BrowserZoomAction) -> Bool {
        let nextSteps = TerminalFontZoomPolicy.apply(action, to: fontZoomSteps)
        if action != .reset && nextSteps == fontZoomSteps {
            return true
        }
        if nextSteps != fontZoomSteps {
            fontZoomSteps = nextSteps
            onFontZoomStepsChanged?(nextSteps)
        }

        let binding: String
        switch action {
        case .zoomIn:
            binding = "increase_font_size:1"
        case .zoomOut:
            binding = "decrease_font_size:1"
        case .reset:
            binding = "reset_font_size"
        }
        onFontZoomBindingAction?(binding)
        guard let surface else { return onFontZoomBindingAction != nil }
        return ghostty_surface_binding_action(surface, binding, UInt(binding.utf8.count))
    }

    func controlTabAction(for event: NSEvent) -> GhosttyControlTabAction? {
        guard event.type == .keyDown else { return nil }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        return GhosttyControlTabPolicy.action(
            keyCode: event.keyCode,
            hasControl: mods.contains(.control),
            hasShift: mods.contains(.shift),
            hasCommand: mods.contains(.command),
            hasOption: mods.contains(.option)
        )
    }

    func isControlTabEvent(_ event: NSEvent) -> Bool {
        controlTabAction(for: event) != nil
    }

    @discardableResult
    func handleControlTab(_ event: NSEvent) -> Bool {
        guard let tabAction = controlTabAction(for: event) else { return false }
        onControlTabAction?(tabAction)
        guard let surface else { return onControlTabAction != nil }
        var keyEv = event.makeGhosttyKeyEvent(
            action: event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS,
            translationMods: []
        )
        keyEv.consumed_mods = GHOSTTY_MODS_NONE
        keyEv.text = nil
        if ghostty_surface_key(surface, keyEv) {
            onNavigationHint?()
            return true
        }
        let seq = tabAction.kittyEscapeSequence
        seq.withCString { ptr in
            ghostty_surface_text(surface, ptr, UInt(seq.utf8.count))
        }
        onNavigationHint?()
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              focusState || window?.firstResponder === self else {
            return false
        }

        // Handle Ghostty font zoom (⌘+ / ⌘= / ⌘- / ⌘0) while letting menu Command shortcuts route normally.
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods.contains(.command) {
            if let action = BrowserZoomPolicy.action(
                characters: event.characters,
                charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                hasCommand: mods.contains(.command),
                hasControl: mods.contains(.control),
                hasOption: mods.contains(.option),
                hasShift: mods.contains(.shift),
                keyCode: event.keyCode
            ) {
                return performFontZoomAction(action)
            }
            return false
        }

        if isControlTabEvent(event) {
            return handleControlTab(event)
        }

        // Ctrl+/ should map to Ctrl+_ without triggering an AppKit beep.
        if event.charactersIgnoringModifiers == "/",
           mods == [.control] {
            lastPerformKeyTimestamp = event.timestamp
            return false
        }

        return false
    }

    override func keyDown(with event: NSEvent) {
        guard let surface else {
            interpretKeyEvents([event])
            return
        }

        let translationModsGhostty = NSEvent.appKitModifiers(
            from: ghostty_surface_key_translation_mods(
                surface,
                NSEvent.ghosttyMods(from: event.modifierFlags)
            )
        )
        var translationMods = event.modifierFlags
        for flag in [NSEvent.ModifierFlags.shift, .control, .option, .command] {
            if translationModsGhostty.contains(flag) {
                translationMods.insert(flag)
            } else {
                translationMods.remove(flag)
            }
        }

        let translationEvent: NSEvent
        if translationMods == event.modifierFlags {
            translationEvent = event
        } else {
            translationEvent = NSEvent.keyEvent(
                with: event.type,
                location: event.locationInWindow,
                modifierFlags: translationMods,
                timestamp: event.timestamp,
                windowNumber: event.windowNumber,
                context: nil,
                characters: event.characters(byApplyingModifiers: translationMods) ?? "",
                charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
                isARepeat: event.isARepeat,
                keyCode: event.keyCode
            ) ?? event
        }

        let markedTextBefore = markedText.length > 0
        keyTextAccumulator = []
        defer { keyTextAccumulator = nil }

        interpretKeyEvents([translationEvent])
        syncPreedit(clearIfNeeded: markedTextBefore)

        let action = event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS
        if let list = keyTextAccumulator, !list.isEmpty {
            for text in list {
                _ = sendKeyAction(action, event: event, translationEvent: translationEvent, text: text)
            }
        } else {
            _ = sendKeyAction(
                action,
                event: event,
                translationEvent: translationEvent,
                text: translationEvent.ghosttyCharacters,
                composing: markedText.length > 0 || markedTextBefore
            )
        }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods.contains(.command) || mods.contains(.control) {
            onNavigationHint?()
        }
    }

    override func keyUp(with event: NSEvent) {
        _ = sendKeyAction(GHOSTTY_ACTION_RELEASE, event: event)
    }

    override func flagsChanged(with event: NSEvent) {
        let modMask: UInt32?
        switch event.keyCode {
        case 0x39: modMask = GHOSTTY_MODS_CAPS.rawValue
        case 0x38, 0x3C: modMask = GHOSTTY_MODS_SHIFT.rawValue
        case 0x3B, 0x3E: modMask = GHOSTTY_MODS_CTRL.rawValue
        case 0x3A, 0x3D: modMask = GHOSTTY_MODS_ALT.rawValue
        case 0x37, 0x36: modMask = GHOSTTY_MODS_SUPER.rawValue
        default: modMask = nil
        }

        guard let modMask else {
            super.flagsChanged(with: event)
            return
        }

        if hasMarkedText() {
            return
        }

        let mods = NSEvent.ghosttyMods(from: event.modifierFlags)
        var action: ghostty_input_action_e = GHOSTTY_ACTION_RELEASE
        if mods.rawValue & modMask != 0 {
            let sidePressed: Bool
            switch event.keyCode {
            case 0x3C: sidePressed = event.modifierFlags.rawValue & UInt(NX_DEVICERSHIFTKEYMASK) != 0
            case 0x3E: sidePressed = event.modifierFlags.rawValue & UInt(NX_DEVICERCTLKEYMASK) != 0
            case 0x3D: sidePressed = event.modifierFlags.rawValue & UInt(NX_DEVICERALTKEYMASK) != 0
            case 0x36: sidePressed = event.modifierFlags.rawValue & UInt(NX_DEVICERCMDKEYMASK) != 0
            default: sidePressed = true
            }
            if sidePressed {
                action = GHOSTTY_ACTION_PRESS
            }
        }

        _ = sendKeyAction(action, event: event)
    }

    @discardableResult
    private func sendKeyAction(
        _ action: ghostty_input_action_e,
        event: NSEvent,
        translationEvent: NSEvent? = nil,
        text: String? = nil,
        composing: Bool = false
    ) -> Bool {
        guard let surface else { return false }
        var keyEv = event.makeGhosttyKeyEvent(
            action: action,
            translationMods: translationEvent?.modifierFlags
        )
        keyEv.composing = composing

        if let text, !text.isEmpty, let firstByte = text.utf8.first, firstByte >= 0x20 {
            return text.withCString { ptr in
                keyEv.text = ptr
                return ghostty_surface_key(surface, keyEv)
            }
        }
        return ghostty_surface_key(surface, keyEv)
    }

    private func syncPreedit(clearIfNeeded: Bool = true) {
        guard let surface else { return }
        if markedText.length > 0 {
            let str = markedText.string
            let len = str.utf8CString.count
            if len > 0 {
                str.withCString { ptr in
                    ghostty_surface_preedit(surface, ptr, UInt(len - 1))
                }
            }
        } else if clearIfNeeded {
            ghostty_surface_preedit(surface, nil, 0)
        }
    }

    // MARK: - NSTextInputClient

    func hasMarkedText() -> Bool {
        markedText.length > 0
    }

    func markedRange() -> NSRange {
        guard markedText.length > 0 else { return NSRange(location: NSNotFound, length: 0) }
        return NSRange(location: 0, length: markedText.length)
    }

    func selectedRange() -> NSRange {
        guard let surface else { return NSRange(location: NSNotFound, length: 0) }
        var text = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &text) else {
            return NSRange(location: NSNotFound, length: 0)
        }
        defer { ghostty_surface_free_text(surface, &text) }
        return NSRange(location: Int(text.offset_start), length: Int(text.offset_len))
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        switch string {
        case let attr as NSAttributedString:
            markedText = NSMutableAttributedString(attributedString: attr)
        case let str as String:
            markedText = NSMutableAttributedString(string: str)
        default:
            break
        }
        if keyTextAccumulator == nil {
            syncPreedit()
        }
    }

    func unmarkText() {
        if markedText.length > 0 {
            markedText.mutableString.setString("")
            syncPreedit()
        }
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        []
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard let surface, range.length > 0 else { return nil }
        var text = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &text) else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }
        guard let ptr = text.text else { return nil }
        return NSAttributedString(string: String(cString: ptr))
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        guard let surface else { return }
        let chars: String
        switch string {
        case let attr as NSAttributedString:
            chars = attr.string
        case let str as String:
            chars = str
        default:
            return
        }

        unmarkText()

        if var acc = keyTextAccumulator {
            acc.append(chars)
            keyTextAccumulator = acc
            return
        }

        chars.withCString { ptr in
            ghostty_surface_text(surface, ptr, UInt(chars.utf8.count))
        }
    }

    func characterIndex(for point: NSPoint) -> Int {
        0
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let surface else {
            return NSRect(origin: bounds.origin, size: .zero)
        }
        var x: Double = 0
        var y: Double = 0
        var width: Double = 0
        var height: Double = 0
        ghostty_surface_ime_point(surface, &x, &y, &width, &height)
        let viewRect = NSRect(x: x, y: bounds.height - y, width: width, height: max(height, 16))
        let winRect = convert(viewRect, to: nil)
        return window?.convertToScreen(winRect) ?? winRect
    }

    override func doCommand(by selector: Selector) {
        if let lastPerformKeyTimestamp,
           let current = NSApp.currentEvent,
           lastPerformKeyTimestamp == current.timestamp {
            NSApp.sendEvent(current)
            return
        }
    }
}

@MainActor
final class GhosttyTerminalSurface: @preconcurrency TerminalSurface {
    private let terminalView: GhosttyTerminalView
    var onProcessTerminated: ((Int32?) -> Void)?
    var onNavigationHint: (() -> Void)? {
        get { terminalView.onNavigationHint }
        set { terminalView.onNavigationHint = newValue }
    }

    var view: NSView { terminalView }

    init(
        theme: IkesuTheme = IkesuThemeLoader.palette(named: "tokyo-night"),
        initialFontZoomSteps: Int = 0,
        onFontZoomStepsChanged: ((Int) -> Void)? = nil
    ) {
        self.terminalView = GhosttyTerminalView(theme: theme, initialFontZoomSteps: initialFontZoomSteps)
        self.terminalView.onFontZoomStepsChanged = onFontZoomStepsChanged
        self.terminalView.onProcessExited = { [weak self] code in
            self?.onProcessTerminated?(code)
        }
    }

    func start(executable: String, args: [String], environment: [String]?, currentDirectory: String?) {
        terminalView.configureAndStart(
            executable: executable,
            args: args,
            environment: environment,
            currentDirectory: currentDirectory
        )
    }

    func focus() {
        terminalView.window?.makeFirstResponder(terminalView)
    }

    func terminate() {
        terminalView.terminateSurface()
    }
}
