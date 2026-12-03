import Foundation

public struct PaneListEnvelope: Codable, Equatable {
    public let id: String?
    public let result: PaneListResult

    public init(id: String? = nil, result: PaneListResult) {
        self.id = id
        self.result = result
    }
}

public struct PaneListResult: Codable, Equatable {
    public let type: String?
    public let panes: [PaneItem]

    public init(type: String? = nil, panes: [PaneItem]) {
        self.type = type
        self.panes = panes
    }
}

public struct PaneItem: Codable, Equatable {
    public let paneID: String
    public let workspaceID: String
    public let tabID: String
    public let focused: Bool
    public let agent: String?
    public let displayAgent: String?
    public let agentStatus: String?
    public let label: String?
    public let title: String?
    public let terminalTitleStripped: String?
    public let cwd: String?

    enum CodingKeys: String, CodingKey {
        case paneID = "pane_id"
        case workspaceID = "workspace_id"
        case tabID = "tab_id"
        case focused
        case agent
        case displayAgent = "display_agent"
        case agentStatus = "agent_status"
        case label
        case title
        case terminalTitleStripped = "terminal_title_stripped"
        case cwd
    }

    public init(
        paneID: String,
        workspaceID: String,
        tabID: String,
        focused: Bool,
        agent: String? = nil,
        displayAgent: String? = nil,
        agentStatus: String? = nil,
        label: String? = nil,
        title: String? = nil,
        terminalTitleStripped: String? = nil,
        cwd: String? = nil
    ) {
        self.paneID = paneID
        self.workspaceID = workspaceID
        self.tabID = tabID
        self.focused = focused
        self.agent = agent
        self.displayAgent = displayAgent
        self.agentStatus = agentStatus
        self.label = label
        self.title = title
        self.terminalTitleStripped = terminalTitleStripped
        self.cwd = cwd
    }
}

public struct TabPaneTarget: Equatable, Hashable {
    public let paneID: String
    public let workspaceID: String
    public let tabID: String
    public let focused: Bool
    public let agent: String?
    public let agentStatus: String?
    public let label: String?
    public let displayLabel: String

    public init(
        paneID: String,
        workspaceID: String,
        tabID: String,
        focused: Bool,
        agent: String? = nil,
        agentStatus: String? = nil,
        label: String? = nil,
        displayLabel: String? = nil
    ) {
        self.paneID = paneID
        self.workspaceID = workspaceID
        self.tabID = tabID
        self.focused = focused
        self.agent = agent
        self.agentStatus = agentStatus
        self.label = label
        self.displayLabel = displayLabel ?? Self.makeDisplayLabel(
            paneID: paneID,
            focused: focused,
            agent: agent,
            displayAgent: nil,
            agentStatus: agentStatus,
            label: label,
            title: nil,
            terminalTitleStripped: nil
        )
    }

    public static func makeDisplayLabel(
        paneID: String,
        focused: Bool,
        agent: String?,
        displayAgent: String?,
        agentStatus: String?,
        label: String?,
        title: String?,
        terminalTitleStripped: String?
    ) -> String {
        let role: String = {
            for candidate in [label, displayAgent, agent] {
                if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                    return trimmed
                }
            }
            for titleCandidate in [title, terminalTitleStripped] {
                if let trimmed = titleCandidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                    if trimmed.count > 24 {
                        return String(trimmed.prefix(23)) + "…"
                    }
                    return trimmed
                }
            }
            return "shell"
        }()

        var out = "\(paneID) · \(role)"
        if let status = agentStatus?.trimmingCharacters(in: .whitespacesAndNewlines),
           !status.isEmpty,
           status != "unknown" {
            out += " (\(status))"
        }
        if focused {
            out += " ★"
        }
        return out
    }

    public static func filterActiveTabPanes(
        panes: [PaneItem],
        focusedWorkspace: WorkspaceItem
    ) -> [TabPaneTarget] {
        let activeTabID = focusedWorkspace.activeTabID?.trimmingCharacters(in: .whitespacesAndNewlines)
        return panes.compactMap { pane in
            guard pane.workspaceID == focusedWorkspace.workspaceID else { return nil }
            if let activeTabID, !activeTabID.isEmpty, pane.tabID != activeTabID {
                return nil
            }
            let display = makeDisplayLabel(
                paneID: pane.paneID,
                focused: pane.focused,
                agent: pane.agent,
                displayAgent: pane.displayAgent,
                agentStatus: pane.agentStatus,
                label: pane.label,
                title: pane.title,
                terminalTitleStripped: pane.terminalTitleStripped
            )
            return TabPaneTarget(
                paneID: pane.paneID,
                workspaceID: pane.workspaceID,
                tabID: pane.tabID,
                focused: pane.focused,
                agent: pane.agent,
                agentStatus: pane.agentStatus,
                label: pane.label,
                displayLabel: display
            )
        }
    }

    public static func resolveTargetPaneID(
        preferred: String?,
        candidates: [TabPaneTarget]
    ) -> String? {
        if let preferred, candidates.contains(where: { $0.paneID == preferred }) {
            return preferred
        }
        return candidates.first(where: { $0.focused })?.paneID ?? candidates.first?.paneID
    }
}

public struct BrowserSelectionContext: Codable, Equatable {
    public let quote: String
    public let pageURL: String
    public let pageTitle: String
    public let heading: String?
    public let selector: String?
    public let contextBefore: String?
    public let contextAfter: String?
    public let pageX: Double?
    public let pageY: Double?

    public init(
        quote: String,
        pageURL: String,
        pageTitle: String,
        heading: String? = nil,
        selector: String? = nil,
        contextBefore: String? = nil,
        contextAfter: String? = nil,
        pageX: Double? = nil,
        pageY: Double? = nil
    ) {
        self.quote = quote
        self.pageURL = pageURL
        self.pageTitle = pageTitle
        self.heading = heading
        self.selector = selector
        self.contextBefore = contextBefore
        self.contextAfter = contextAfter
        self.pageX = pageX
        self.pageY = pageY
    }
}

public struct BrowserReviewComment: Equatable, Identifiable {
    public let id: UUID
    public let createdAt: Date
    public let selection: BrowserSelectionContext
    public let comment: String

    public init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        selection: BrowserSelectionContext,
        comment: String
    ) {
        self.id = id
        self.createdAt = createdAt
        self.selection = selection
        self.comment = comment
    }
}

public enum BrowserCommentPromptFormatter {
    public static func format(comments: [BrowserReviewComment]) -> String {
        guard !comments.isEmpty else { return "" }
        if comments.count == 1 {
            return formatSingle(comments[0])
        }
        return formatBatch(comments)
    }

    private static func formatSingle(_ item: BrowserReviewComment) -> String {
        var lines: [String] = []
        lines.append("[ブラウザレビューコメント]")
        let pageHeader = formattedPageHeader(title: item.selection.pageTitle, url: item.selection.pageURL)
        if !pageHeader.isEmpty {
            lines.append("対象ページ: \(pageHeader)")
        }
        if let location = formattedLocation(heading: item.selection.heading, selector: item.selection.selector) {
            lines.append("箇所: \(location)")
        }
        let trimmedQuote = item.selection.quote.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedQuote.isEmpty {
            lines.append("選択箇所:")
            lines.append(contentsOf: quotedLines(trimmedQuote))
        } else if let px = item.selection.pageX, let py = item.selection.pageY {
            lines.append("座標: (\(Int(px.rounded())), \(Int(py.rounded())))")
        } else {
            lines.append("選択箇所:")
            lines.append(contentsOf: quotedLines(item.selection.quote))
        }
        if let surrounding = formattedSurrounding(selection: item.selection) {
            lines.append("前後文脈: \(surrounding)")
        }
        lines.append("コメント:")
        lines.append(item.comment.trimmingCharacters(in: .whitespacesAndNewlines))
        return lines.joined(separator: "\n")
    }

    private static func formatBatch(_ items: [BrowserReviewComment]) -> String {
        var lines: [String] = []
        lines.append("[ブラウザレビューコメント (\(items.count)件)]")

        let uniqueURLs = Set(items.map { $0.selection.pageURL })
        let shareSinglePage = (uniqueURLs.count == 1)
        if shareSinglePage {
            let first = items[0].selection
            let pageHeader = formattedPageHeader(title: first.pageTitle, url: first.pageURL)
            if !pageHeader.isEmpty {
                lines.append("対象ページ: \(pageHeader)")
            }
        }

        for (index, item) in items.enumerated() {
            lines.append("")
            let sectionLabel = formattedLocation(heading: item.selection.heading, selector: item.selection.selector)
                ?? "コメント \(index + 1)"
            lines.append("### \(index + 1). \(sectionLabel)")
            if !shareSinglePage {
                let pageHeader = formattedPageHeader(title: item.selection.pageTitle, url: item.selection.pageURL)
                if !pageHeader.isEmpty {
                    lines.append("対象ページ: \(pageHeader)")
                }
            }
            let trimmedQuote = item.selection.quote.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedQuote.isEmpty {
                lines.append("選択箇所:")
                lines.append(contentsOf: quotedLines(trimmedQuote))
            } else if let px = item.selection.pageX, let py = item.selection.pageY {
                lines.append("座標: (\(Int(px.rounded())), \(Int(py.rounded())))")
            } else {
                lines.append("選択箇所:")
                lines.append(contentsOf: quotedLines(item.selection.quote))
            }
            if let surrounding = formattedSurrounding(selection: item.selection) {
                lines.append("前後文脈: \(surrounding)")
            }
            lines.append("コメント:")
            lines.append(item.comment.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        return lines.joined(separator: "\n")
    }

    private static func formattedPageHeader(title: String, url: String) -> String {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (cleanTitle.isEmpty, cleanURL.isEmpty) {
        case (false, false):
            return "\(cleanTitle) (\(cleanURL))"
        case (false, true):
            return cleanTitle
        case (true, false):
            return cleanURL
        case (true, true):
            return ""
        }
    }

    private static func formattedLocation(heading: String?, selector: String?) -> String? {
        let h = heading?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let s = selector?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch (h.isEmpty, s.isEmpty) {
        case (false, false):
            return "\(h) (\(s))"
        case (false, true):
            return h
        case (true, false):
            return s
        case (true, true):
            return nil
        }
    }

    private static func quotedLines(_ quote: String) -> [String] {
        let trimmed = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [">"] }
        return trimmed
            .components(separatedBy: .newlines)
            .map { "> \($0)" }
    }

    private static func formattedSurrounding(selection: BrowserSelectionContext) -> String? {
        let trimmedQuote = selection.quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedQuote.count < 40 else { return nil }
        let before = selection.contextBefore?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let after = selection.contextAfter?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !before.isEmpty || !after.isEmpty else { return nil }
        let prefix = before.isEmpty ? "" : "...\(before) "
        let suffix = after.isEmpty ? "" : " \(after)..."
        return "\(prefix)【\(trimmedQuote)】\(suffix)"
    }
}
