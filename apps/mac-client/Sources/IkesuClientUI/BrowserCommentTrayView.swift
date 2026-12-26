import AppKit
import IkesuClientCore

private final class CommentRowView: NSView {
    private let comment: BrowserReviewComment
    private let theme: IkesuTheme
    var onSelect: ((BrowserReviewComment) -> Void)?
    var onRemove: ((UUID) -> Void)?

    init(comment: BrowserReviewComment, theme: IkesuTheme) {
        self.comment = comment
        self.theme = theme
        super.init(frame: .zero)
        setupUI()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI() {
        wantsLayer = true
        layer?.backgroundColor = theme.terminalBG.nsColor.cgColor
        layer?.cornerRadius = 6
        setContentHuggingPriority(.init(1), for: .horizontal)
        setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let scene = comment.selection.sceneTime == nil ? nil : comment.selection.heading
        let source = comment.selection.location?.label ?? scene ?? "「\(comment.selection.quote.trimmingCharacters(in: .whitespacesAndNewlines))」"
        let count = comment.attachments.count
        let quotePreview = NSTextField(labelWithString: count > 0 ? "📎 \(count)枚 · \(source)" : source)
        quotePreview.font = .systemFont(ofSize: 10.5, weight: .medium)
        quotePreview.textColor = theme.subtle.nsColor
        quotePreview.lineBreakMode = .byTruncatingTail
        quotePreview.maximumNumberOfLines = 1
        quotePreview.setContentHuggingPriority(.init(1), for: .horizontal)
        quotePreview.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let commentLabel = NSTextField(wrappingLabelWithString: comment.comment)
        commentLabel.font = .systemFont(ofSize: 11.5)
        commentLabel.textColor = theme.text.nsColor
        commentLabel.lineBreakMode = .byTruncatingTail
        commentLabel.maximumNumberOfLines = 2
        commentLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        commentLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let textStack = NSStackView(views: [quotePreview, commentLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.setHuggingPriority(.init(1), for: .horizontal)
        textStack.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let deleteButton = NSButton(title: "×", target: self, action: #selector(removeTapped))
        deleteButton.bezelStyle = .rounded
        deleteButton.controlSize = .mini
        deleteButton.toolTip = "このコメントを削除"
        deleteButton.contentTintColor = theme.subtle.nsColor
        deleteButton.setContentHuggingPriority(.required, for: .horizontal)
        deleteButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let rowStack = NSStackView(views: [textStack, deleteButton])
        rowStack.orientation = .horizontal
        rowStack.alignment = .centerY
        rowStack.spacing = 8
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rowStack)

        NSLayoutConstraint.activate([
            rowStack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            rowStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            rowStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            rowStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            textStack.widthAnchor.constraint(greaterThanOrEqualToConstant: 40)
        ])

        let click = NSClickGestureRecognizer(target: self, action: #selector(rowClicked))
        addGestureRecognizer(click)
    }

    @objc private func rowClicked() {
        onSelect?(comment)
    }

    @objc private func removeTapped() {
        onRemove?(comment.id)
    }
}

private final class FlippedListStackView: NSStackView {
    override var isFlipped: Bool { true }
}

final class BrowserCommentTrayView: NSView {
    var onSendAll: ((_ targetPaneID: String?) -> Void)?
    var onRemoveComment: ((UUID) -> Void)?
    var onClearAll: (() -> Void)?
    var onSelectComment: ((BrowserReviewComment) -> Void)?
    var onSelectTargetPane: ((String) -> Void)?

    private(set) var comments: [BrowserReviewComment] = []
    private(set) var tabPanes: [TabPaneTarget] = []
    private var selectedPaneID: String?
    private var isSending = false
    private var statusMessage: (success: Bool, text: String)?
    private var statusClearWorkItem: DispatchWorkItem?

    private let theme: IkesuTheme
    private let rootStack = NSStackView()
    private let countBadge = NSTextField(labelWithString: "")
    let targetPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let clearButton = NSButton(title: "クリア", target: nil, action: nil)
    let sendAllButton = NSButton(title: "まとめて AI に送る", target: nil, action: nil)
    private let listScrollView = NSScrollView()
    private let listStack = FlippedListStackView()
    private let statusLabel = NSTextField(labelWithString: "")

    private var heightConstraint: NSLayoutConstraint?
    private var rootBottomConstraint: NSLayoutConstraint?
    private var listHeightConstraint: NSLayoutConstraint?

    var isTargetPickerVisible: Bool {
        !targetPopup.isHidden
    }

    init(theme: IkesuTheme = IkesuThemeLoader.palette(named: "tokyo-night")) {
        self.theme = theme
        super.init(frame: .zero)
        setupUI()
    }

    override init(frame frameRect: NSRect) {
        self.theme = IkesuThemeLoader.palette(named: "tokyo-night")
        super.init(frame: frameRect)
        setupUI()
    }

    required init?(coder: NSCoder) {
        self.theme = IkesuThemeLoader.palette(named: "tokyo-night")
        super.init(coder: coder)
        setupUI()
    }

    private func setupUI() {
        wantsLayer = true
        layer?.backgroundColor = theme.surface.nsColor.cgColor
        setContentHuggingPriority(.init(1), for: .horizontal)
        setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let topBorder = NSView()
        topBorder.wantsLayer = true
        topBorder.layer?.backgroundColor = theme.divider.nsColor.cgColor
        topBorder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(topBorder)

        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 6
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        rootStack.setHuggingPriority(.init(1), for: .horizontal)
        rootStack.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        addSubview(rootStack)

        countBadge.font = .systemFont(ofSize: 11.5, weight: .bold)
        countBadge.textColor = theme.accent.nsColor
        countBadge.setContentHuggingPriority(.required, for: .horizontal)

        targetPopup.controlSize = .small
        targetPopup.font = .systemFont(ofSize: 11)
        targetPopup.target = self
        targetPopup.action = #selector(targetSelectionChanged)
        targetPopup.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        targetPopup.setContentCompressionResistancePriority(.init(250), for: .horizontal)

        clearButton.bezelStyle = .rounded
        clearButton.controlSize = .small
        clearButton.target = self
        clearButton.action = #selector(clearTapped)
        clearButton.setContentHuggingPriority(.required, for: .horizontal)

        sendAllButton.bezelStyle = .rounded
        sendAllButton.controlSize = .small
        sendAllButton.bezelColor = theme.accent.nsColor
        sendAllButton.target = self
        sendAllButton.action = #selector(sendAllTapped)
        sendAllButton.setContentHuggingPriority(.required, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let headerRow = NSStackView(views: [countBadge, spacer, targetPopup, clearButton, sendAllButton])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 6
        headerRow.setHuggingPriority(.init(1), for: .horizontal)
        headerRow.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 5
        listStack.translatesAutoresizingMaskIntoConstraints = false

        listScrollView.hasVerticalScroller = true
        listScrollView.drawsBackground = false
        listScrollView.borderType = .noBorder
        listScrollView.translatesAutoresizingMaskIntoConstraints = false
        listScrollView.documentView = listStack

        statusLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.maximumNumberOfLines = 2
        statusLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        rootStack.addArrangedSubview(headerRow)
        rootStack.addArrangedSubview(listScrollView)
        rootStack.addArrangedSubview(statusLabel)

        headerRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
        listScrollView.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
        statusLabel.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
        listStack.widthAnchor.constraint(equalTo: listScrollView.contentView.widthAnchor).isActive = true

        let zeroHeight = heightAnchor.constraint(equalToConstant: 0)
        zeroHeight.priority = .required
        self.heightConstraint = zeroHeight

        let rootBottom = rootStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8)
        self.rootBottomConstraint = rootBottom

        let listHeight = listScrollView.heightAnchor.constraint(equalToConstant: 0)
        self.listHeightConstraint = listHeight

        NSLayoutConstraint.activate([
            topBorder.topAnchor.constraint(equalTo: topAnchor),
            topBorder.leadingAnchor.constraint(equalTo: leadingAnchor),
            topBorder.trailingAnchor.constraint(equalTo: trailingAnchor),
            topBorder.heightAnchor.constraint(equalToConstant: 1),

            rootStack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            listHeight,
            zeroHeight
        ])

        render()
    }

    func updateComments(_ newComments: [BrowserReviewComment]) {
        comments = newComments
        render()
    }

    func updateTabPanes(_ panes: [TabPaneTarget], selectedPaneID: String?) {
        tabPanes = panes
        self.selectedPaneID = targetPopup.applyTabPanes(panes, selectedPaneID: selectedPaneID)
        // Show target pane dropdown strictly when comments are present and 2+ panes exist in the same tab.
        targetPopup.isHidden = comments.isEmpty || (panes.count <= 1)
        updateActionStates()
    }

    func setSending(_ sending: Bool) {
        isSending = sending
        updateActionStates()
    }

    func showStatus(success: Bool, message: String) {
        statusClearWorkItem?.cancel()
        statusMessage = (success, message)
        render()
        let item = DispatchWorkItem { [weak self] in
            self?.statusMessage = nil
            self?.render()
        }
        statusClearWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + (success ? 3.5 : 6.0), execute: item)
    }

    private func render() {
        let hasComments = !comments.isEmpty
        let hasStatus = (statusMessage != nil)
        guard hasComments || hasStatus else {
            isHidden = true
            rootStack.isHidden = true
            rootBottomConstraint?.isActive = false
            heightConstraint?.isActive = true
            return
        }

        heightConstraint?.isActive = false
        rootBottomConstraint?.isActive = true
        rootStack.isHidden = false
        isHidden = false

        for view in listStack.arrangedSubviews {
            listStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        if hasComments {
            countBadge.stringValue = "💬 レビューコメント (\(comments.count)件)"
            countBadge.isHidden = false
            clearButton.isHidden = false
            sendAllButton.isHidden = false
            targetPopup.isHidden = (tabPanes.count <= 1)
            listScrollView.isHidden = false

            for item in comments {
                let row = CommentRowView(comment: item, theme: theme)
                row.onSelect = { [weak self] selected in
                    self?.onSelectComment?(selected)
                }
                row.onRemove = { [weak self] id in
                    self?.onRemoveComment?(id)
                }
                listStack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
            }
            listStack.layoutSubtreeIfNeeded()
            let contentHeight = max(36, min(132, listStack.fittingSize.height))
            listHeightConstraint?.constant = contentHeight
        } else {
            countBadge.isHidden = true
            targetPopup.isHidden = true
            clearButton.isHidden = true
            sendAllButton.isHidden = true
            listScrollView.isHidden = true
            listHeightConstraint?.constant = 0
        }

        if let statusMessage {
            statusLabel.stringValue = statusMessage.text
            statusLabel.textColor = statusMessage.success ? theme.accent.nsColor : .systemRed
            statusLabel.isHidden = false
        } else {
            statusLabel.isHidden = true
        }

        updateActionStates()
    }

    private func updateActionStates() {
        let targetID = targetPopup.selectedPaneID ?? TabPaneTarget.resolveTargetPaneID(preferred: selectedPaneID, candidates: tabPanes)
        sendAllButton.isEnabled = !isSending && !comments.isEmpty && targetID != nil
        sendAllButton.title = isSending ? "送信中..." : "まとめて AI に送る"
        clearButton.isEnabled = !isSending && !comments.isEmpty
    }

    @objc private func targetSelectionChanged() {
        if let paneID = targetPopup.selectedPaneID {
            selectedPaneID = paneID
            onSelectTargetPane?(paneID)
        }
        updateActionStates()
    }

    @objc private func sendAllTapped() {
        let targetID = targetPopup.selectedPaneID ?? TabPaneTarget.resolveTargetPaneID(preferred: selectedPaneID, candidates: tabPanes)
        onSendAll?(targetID)
    }

    @objc private func clearTapped() {
        onClearAll?()
    }
}
