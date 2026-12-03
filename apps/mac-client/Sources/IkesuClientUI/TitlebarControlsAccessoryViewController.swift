import AppKit
import IkesuClientCore

final class TitlebarControlsAccessoryViewController: NSTitlebarAccessoryViewController {
    let bellButton = NSButton()
    let swapButton = NSButton()
    let toggleBrowserButton = NSButton()
    private let theme: IkesuTheme

    var onBellClicked: (() -> Void)?
    var onSwapPanes: (() -> Void)?
    var onToggleBrowser: (() -> Void)?

    init(theme: IkesuTheme = IkesuThemeLoader.palette(named: "tokyo-night")) {
        self.theme = theme
        super.init(nibName: nil, bundle: nil)
        self.layoutAttribute = .trailing
    }

    required init?(coder: NSCoder) {
        self.theme = IkesuThemeLoader.palette(named: "tokyo-night")
        super.init(coder: coder)
        self.layoutAttribute = .trailing
    }

    override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 112, height: 28))
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)

        bellButton.image = NSImage(systemSymbolName: "bell", accessibilityDescription: "通知と判断待ち")?.withSymbolConfiguration(symbolConfig)
        bellButton.title = ""
        bellButton.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        bellButton.imagePosition = .imageOnly
        bellButton.isBordered = false
        bellButton.contentTintColor = theme.subtle.nsColor
        bellButton.toolTip = "通知・判断待ちはありません"
        bellButton.target = self
        bellButton.action = #selector(bellTapped)
        bellButton.translatesAutoresizingMaskIntoConstraints = false

        swapButton.image = NSImage(systemSymbolName: "arrow.left.arrow.right", accessibilityDescription: "左右ペインを入れ替え")?.withSymbolConfiguration(symbolConfig)
        swapButton.title = ""
        swapButton.imagePosition = .imageOnly
        swapButton.isBordered = false
        swapButton.contentTintColor = theme.text.nsColor
        swapButton.toolTip = "左右ペインを入れ替え (⇧⌘\\)"
        swapButton.target = self
        swapButton.action = #selector(swapTapped)
        swapButton.translatesAutoresizingMaskIntoConstraints = false

        toggleBrowserButton.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: "ブラウザペインを表示/非表示")?.withSymbolConfiguration(symbolConfig)
        toggleBrowserButton.title = ""
        toggleBrowserButton.imagePosition = .imageOnly
        toggleBrowserButton.isBordered = false
        toggleBrowserButton.contentTintColor = theme.text.nsColor
        toggleBrowserButton.toolTip = "ブラウザペインを表示/非表示 (⌘\\)"
        toggleBrowserButton.target = self
        toggleBrowserButton.action = #selector(toggleTapped)
        toggleBrowserButton.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(bellButton)
        container.addSubview(swapButton)
        container.addSubview(toggleBrowserButton)

        NSLayoutConstraint.activate([
            bellButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 26),
            bellButton.heightAnchor.constraint(equalToConstant: 22),
            bellButton.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 4),
            bellButton.centerYAnchor.constraint(equalTo: container.centerYAnchor),

            swapButton.widthAnchor.constraint(equalToConstant: 26),
            swapButton.heightAnchor.constraint(equalToConstant: 22),
            swapButton.leadingAnchor.constraint(equalTo: bellButton.trailingAnchor, constant: 4),
            swapButton.centerYAnchor.constraint(equalTo: container.centerYAnchor),

            toggleBrowserButton.widthAnchor.constraint(equalToConstant: 26),
            toggleBrowserButton.heightAnchor.constraint(equalToConstant: 22),
            toggleBrowserButton.leadingAnchor.constraint(equalTo: swapButton.trailingAnchor, constant: 4),
            toggleBrowserButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            toggleBrowserButton.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])

        self.view = container
    }

    func updateState(isBrowserOnLeft: Bool, isBrowserCollapsed: Bool) {
        let symbolName = isBrowserOnLeft ? "sidebar.left" : "sidebar.right"
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        toggleBrowserButton.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "ブラウザペインを表示/非表示")?.withSymbolConfiguration(symbolConfig)
        toggleBrowserButton.contentTintColor = isBrowserCollapsed ? theme.subtle.nsColor : theme.text.nsColor
    }

    func updateAttention(pendingCount: Int, bellActive: Bool, tooltip: String) {
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        let active = pendingCount > 0 || bellActive
        let symbolName = active ? "bell.badge.fill" : "bell"
        bellButton.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "通知と判断待ち")?.withSymbolConfiguration(symbolConfig)
        if pendingCount > 0 {
            bellButton.contentTintColor = .systemRed
            bellButton.title = " \(pendingCount)"
            bellButton.imagePosition = .imageLeading
        } else if bellActive {
            bellButton.contentTintColor = .systemOrange
            bellButton.title = ""
            bellButton.imagePosition = .imageOnly
        } else {
            bellButton.contentTintColor = theme.subtle.nsColor
            bellButton.title = ""
            bellButton.imagePosition = .imageOnly
        }
        bellButton.toolTip = tooltip
    }

    @objc private func bellTapped() {
        onBellClicked?()
    }

    @objc private func swapTapped() {
        onSwapPanes?()
    }

    @objc private func toggleTapped() {
        onToggleBrowser?()
    }
}
