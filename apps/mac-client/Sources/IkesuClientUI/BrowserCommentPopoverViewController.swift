import AppKit
import IkesuClientCore

extension NSPopUpButton {
    /// Populates the popup menu with active-tab panes and selects the resolved target pane ID.
    func applyTabPanes(_ panes: [TabPaneTarget], selectedPaneID: String?) -> String? {
        removeAllItems()
        for pane in panes {
            let item = NSMenuItem(title: pane.displayLabel, action: nil, keyEquivalent: "")
            item.representedObject = pane.paneID
            menu?.addItem(item)
        }
        let resolved = TabPaneTarget.resolveTargetPaneID(preferred: selectedPaneID, candidates: panes)
        if let resolved,
           let idx = itemArray.firstIndex(where: { ($0.representedObject as? String) == resolved }) {
            selectItem(at: idx)
        }
        return resolved
    }

    var selectedPaneID: String? {
        selectedItem?.representedObject as? String
    }
}

private final class CommentInputTextView: NSTextView {
    var onSubmitAdd: (() -> Void)?
    var onSubmitSendNow: (() -> Void)?
    var onCancelShortcut: (() -> Void)?
    var placeholderText: String = "" {
        didSet { needsDisplay = true }
    }
    var placeholderColor: NSColor = .secondaryLabelColor {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholderText.isEmpty else { return }
        let origin = textContainerOrigin
        let padding = textContainer?.lineFragmentPadding ?? 0
        let drawOrigin = NSPoint(x: origin.x + padding, y: origin.y)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.systemFont(ofSize: 12.5),
            .foregroundColor: placeholderColor
        ]
        (placeholderText as NSString).draw(at: drawOrigin, withAttributes: attrs)
    }

    override func keyDown(with event: NSEvent) {
        if !hasMarkedText() {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let isReturn = event.keyCode == 36 || event.keyCode == 76
            if isReturn && flags.contains(.command) {
                if flags.contains(.shift) {
                    onSubmitAdd?()
                } else {
                    onSubmitSendNow?()
                }
                return
            }
            if event.keyCode == 53 && flags.isEmpty {
                onCancelShortcut?()
                return
            }
        }
        super.keyDown(with: event)
    }
}

final class BrowserCommentPopoverViewController: NSViewController, NSTextViewDelegate {
    private let selection: BrowserSelectionContext
    private let theme: IkesuTheme
    private var tabPanes: [TabPaneTarget] = []
    private var selectedPaneID: String?

    var onAddComment: ((BrowserSelectionContext, String) -> Void)?
    var onSendNow: ((BrowserSelectionContext, String, String?) -> Void)?
    var onSelectTargetPane: ((String) -> Void)?
    var onCancel: (() -> Void)?

    let titleLabel = NSTextField(labelWithString: "選択箇所にコメント")
    let locationLabel = NSTextField(labelWithString: "")
    let quoteContainer = NSView()
    let quoteLabel = NSTextField(wrappingLabelWithString: "")
    let targetRow = NSStackView()
    let targetLabel = NSTextField(labelWithString: "送信先:")
    let targetPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let cancelButton = NSButton(title: "キャンセル", target: nil, action: nil)
    let addButton = NSButton(title: "コメントを追加", target: nil, action: nil)
    let sendNowButton = NSButton(title: "今すぐ AI に送る", target: nil, action: nil)

    private let commentTextView = CommentInputTextView()

    var isTargetPickerVisible: Bool {
        !targetRow.isHidden
    }

    var placeholderOrigin: NSPoint {
        let origin = commentTextView.textContainerOrigin
        let padding = commentTextView.textContainer?.lineFragmentPadding ?? 0
        return NSPoint(x: origin.x + padding, y: origin.y)
    }

    init(
        selection: BrowserSelectionContext,
        tabPanes: [TabPaneTarget],
        selectedPaneID: String?,
        theme: IkesuTheme = IkesuThemeLoader.palette(named: "tokyo-night")
    ) {
        self.selection = selection
        self.tabPanes = tabPanes
        self.selectedPaneID = selectedPaneID
        self.theme = theme
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 390, height: 260))
        root.wantsLayer = true
        root.layer?.backgroundColor = theme.surface.nsColor.cgColor

        let trimmedQuote = selection.quote.trimmingCharacters(in: .whitespacesAndNewlines)
        titleLabel.stringValue = trimmedQuote.isEmpty ? "この位置にコメント" : "選択箇所にコメント"
        titleLabel.font = .systemFont(ofSize: 13, weight: .bold)
        titleLabel.textColor = theme.text.nsColor

        locationLabel.font = .systemFont(ofSize: 11, weight: .medium)
        locationLabel.textColor = theme.subtle.nsColor
        locationLabel.lineBreakMode = .byTruncatingTail
        locationLabel.maximumNumberOfLines = 1
        var locParts = [selection.heading, selection.selector]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if locParts.isEmpty, let px = selection.pageX, let py = selection.pageY {
            locParts.append("座標 (\(Int(px.rounded())), \(Int(py.rounded())))")
        }
        let locText = locParts.joined(separator: " · ")
        locationLabel.stringValue = locText
        locationLabel.isHidden = locText.isEmpty

        let headerStack = NSStackView(views: [titleLabel, locationLabel])
        headerStack.orientation = .vertical
        headerStack.alignment = .leading
        headerStack.spacing = 2

        quoteContainer.wantsLayer = true
        quoteContainer.layer?.backgroundColor = theme.terminalBG.nsColor.cgColor
        quoteContainer.layer?.borderColor = theme.divider.nsColor.cgColor
        quoteContainer.layer?.borderWidth = 1
        quoteContainer.layer?.cornerRadius = 6
        quoteContainer.translatesAutoresizingMaskIntoConstraints = false

        quoteLabel.font = .systemFont(ofSize: 11.5)
        quoteLabel.textColor = theme.subtle.nsColor
        quoteLabel.maximumNumberOfLines = 3
        quoteLabel.lineBreakMode = .byTruncatingTail
        quoteLabel.stringValue = trimmedQuote
        quoteLabel.translatesAutoresizingMaskIntoConstraints = false
        quoteContainer.addSubview(quoteLabel)
        quoteContainer.isHidden = trimmedQuote.isEmpty

        NSLayoutConstraint.activate([
            quoteLabel.leadingAnchor.constraint(equalTo: quoteContainer.leadingAnchor, constant: 10),
            quoteLabel.trailingAnchor.constraint(equalTo: quoteContainer.trailingAnchor, constant: -10),
            quoteLabel.topAnchor.constraint(equalTo: quoteContainer.topAnchor, constant: 7),
            quoteLabel.bottomAnchor.constraint(equalTo: quoteContainer.bottomAnchor, constant: -7)
        ])

        let textScroll = NSScrollView()
        textScroll.hasVerticalScroller = true
        textScroll.borderType = .bezelBorder
        textScroll.drawsBackground = true
        textScroll.backgroundColor = theme.terminalBG.nsColor
        textScroll.translatesAutoresizingMaskIntoConstraints = false

        commentTextView.isRichText = false
        commentTextView.isAutomaticQuoteSubstitutionEnabled = false
        commentTextView.isAutomaticDashSubstitutionEnabled = false
        commentTextView.font = .systemFont(ofSize: 12.5)
        commentTextView.backgroundColor = theme.terminalBG.nsColor
        commentTextView.textColor = theme.text.nsColor
        commentTextView.insertionPointColor = theme.text.nsColor
        commentTextView.textContainerInset = NSSize(width: 6, height: 6)
        commentTextView.placeholderText = "AIへのコメント・修正指示を入力..."
        commentTextView.placeholderColor = theme.subtle.nsColor.withAlphaComponent(0.7)
        commentTextView.isVerticallyResizable = true
        commentTextView.isHorizontallyResizable = false
        commentTextView.autoresizingMask = [.width]
        commentTextView.textContainer?.widthTracksTextView = true
        commentTextView.delegate = self
        commentTextView.onSubmitAdd = { [weak self] in self?.addTapped() }
        commentTextView.onSubmitSendNow = { [weak self] in self?.sendNowTapped() }
        commentTextView.onCancelShortcut = { [weak self] in self?.cancelTapped() }
        textScroll.documentView = commentTextView

        targetLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        targetLabel.textColor = theme.subtle.nsColor
        targetLabel.setContentHuggingPriority(.required, for: .horizontal)

        targetPopup.controlSize = .small
        targetPopup.font = .systemFont(ofSize: 11.5)
        targetPopup.target = self
        targetPopup.action = #selector(targetSelectionChanged)
        targetPopup.setContentHuggingPriority(.init(1), for: .horizontal)
        targetPopup.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        targetRow.orientation = .horizontal
        targetRow.alignment = .centerY
        targetRow.spacing = 6
        targetRow.addArrangedSubview(targetLabel)
        targetRow.addArrangedSubview(targetPopup)

        cancelButton.bezelStyle = .rounded
        cancelButton.controlSize = .regular
        cancelButton.target = self
        cancelButton.action = #selector(cancelTapped)

        addButton.bezelStyle = .rounded
        addButton.controlSize = .regular
        addButton.toolTip = "コメント一覧に追加してページ上にマークを残す (⌘⇧↩)"
        addButton.target = self
        addButton.action = #selector(addTapped)

        sendNowButton.bezelStyle = .rounded
        sendNowButton.controlSize = .regular
        sendNowButton.bezelColor = theme.accent.nsColor
        sendNowButton.title = "今すぐ AI に送る ⌘↩"
        sendNowButton.toolTip = "このコメントだけを今すぐ対象ペインへ送信 (⌘↩)"
        sendNowButton.target = self
        sendNowButton.action = #selector(sendNowTapped)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)

        let buttonRow = NSStackView(views: [cancelButton, spacer, addButton, sendNowButton])
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY
        buttonRow.spacing = 8

        let stack = NSStackView(views: [headerStack, quoteContainer, textScroll, targetRow, buttonRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 390),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),

            headerStack.widthAnchor.constraint(equalTo: stack.widthAnchor),
            quoteContainer.widthAnchor.constraint(equalTo: stack.widthAnchor),
            textScroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            textScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 78),
            targetRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttonRow.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])

        self.view = root
        updateTabPanes(tabPanes, selectedPaneID: selectedPaneID)
        updateActionButtons()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(commentTextView)
    }

    func updateTabPanes(_ panes: [TabPaneTarget], selectedPaneID: String?) {
        self.tabPanes = panes
        self.selectedPaneID = targetPopup.applyTabPanes(panes, selectedPaneID: selectedPaneID)
        // Show target pane dropdown strictly when there are 2 or more panes in the same tab.
        targetRow.isHidden = (panes.count <= 1)
        updateActionButtons()
    }

    func setDraftText(_ text: String) {
        commentTextView.string = text
        textDidChange(Notification(name: NSText.didChangeNotification, object: commentTextView))
    }

    func sendInputKeyDown(_ event: NSEvent) {
        commentTextView.keyDown(with: event)
    }

    func textDidChange(_ notification: Notification) {
        commentTextView.needsDisplay = true
        updateActionButtons()
    }

    private func updateActionButtons() {
        let trimmed = commentTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasComment = !trimmed.isEmpty
        addButton.isEnabled = hasComment
        sendNowButton.isEnabled = hasComment && (resolvedSelectedPaneID != nil)
    }

    private var resolvedSelectedPaneID: String? {
        targetPopup.selectedPaneID ?? TabPaneTarget.resolveTargetPaneID(preferred: selectedPaneID, candidates: tabPanes)
    }

    @objc private func targetSelectionChanged() {
        if let paneID = targetPopup.selectedPaneID {
            selectedPaneID = paneID
            onSelectTargetPane?(paneID)
        }
        updateActionButtons()
    }

    @objc private func cancelTapped() {
        onCancel?()
    }

    @objc private func addTapped() {
        let trimmed = commentTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onAddComment?(selection, trimmed)
    }

    @objc private func sendNowTapped() {
        let trimmed = commentTextView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let targetID = resolvedSelectedPaneID
        guard targetID != nil else { return }
        onSendNow?(selection, trimmed, targetID)
    }
}
