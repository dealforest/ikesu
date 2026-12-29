import Foundation

public struct WorkspaceListEnvelope: Codable, Equatable {
    public let id: String?
    public let result: WorkspaceListResult

    public init(id: String? = nil, result: WorkspaceListResult) {
        self.id = id
        self.result = result
    }
}

public struct WorkspaceListResult: Codable, Equatable {
    public let type: String?
    public let workspaces: [WorkspaceItem]

    public init(type: String? = nil, workspaces: [WorkspaceItem]) {
        self.type = type
        self.workspaces = workspaces
    }
}

public struct WorkspaceWorktree: Codable, Equatable {
    public let checkoutPath: String?
    public let repoName: String?
    public let repoRoot: String?

    enum CodingKeys: String, CodingKey {
        case checkoutPath = "checkout_path"
        case repoName = "repo_name"
        case repoRoot = "repo_root"
    }

    public init(checkoutPath: String? = nil, repoName: String? = nil, repoRoot: String? = nil) {
        self.checkoutPath = checkoutPath
        self.repoName = repoName
        self.repoRoot = repoRoot
    }
}

public struct WorkspaceItem: Codable, Equatable {
    public let workspaceID: String
    public let label: String
    public let focused: Bool
    public let agentStatus: String?
    public let activeTabID: String?
    public let paneCount: Int?
    public let worktree: WorkspaceWorktree?

    enum CodingKeys: String, CodingKey {
        case workspaceID = "workspace_id"
        case label
        case focused
        case agentStatus = "agent_status"
        case activeTabID = "active_tab_id"
        case paneCount = "pane_count"
        case worktree
    }

    public init(
        workspaceID: String,
        label: String,
        focused: Bool,
        agentStatus: String? = nil,
        activeTabID: String? = nil,
        paneCount: Int? = nil,
        worktree: WorkspaceWorktree? = nil
    ) {
        self.workspaceID = workspaceID
        self.label = label
        self.focused = focused
        self.agentStatus = agentStatus
        self.activeTabID = activeTabID
        self.paneCount = paneCount
        self.worktree = worktree
    }
}

public struct DecisionMachine: Codable, Equatable {
    public let id: String
    public let label: String

    public init(id: String, label: String) {
        self.id = id
        self.label = label
    }
}

public struct DecisionOption: Codable, Equatable {
    public let id: String
    public let label: String
    public let role: String
    public let description: String?
    public let preview: String?
    /// Options sharing a non-empty group are alternatives of one choice (the
    /// hours of a space grant), shown as one pulldown plus one button (groupLabel).
    public let group: String?
    public let groupLabel: String?

    enum CodingKeys: String, CodingKey {
        case id, label, role, description, preview, group
        case groupLabel = "group_label"
    }

    public init(id: String, label: String, role: String, description: String? = nil, preview: String? = nil, group: String? = nil, groupLabel: String? = nil) {
        self.id = id
        self.label = label
        self.role = role
        self.description = description
        self.preview = preview
        self.group = group
        self.groupLabel = groupLabel
    }
}

public struct DecisionOrigin: Codable, Equatable {
    public let workspaceLabel: String?
    public let tabLabel: String?
    public let paneID: String?
    public let agent: String?
    public let command: String?
    public let reason: String?

    enum CodingKeys: String, CodingKey {
        case workspaceLabel = "workspace_label"
        case tabLabel = "tab_label"
        case paneID = "pane_id"
        case agent
        case command
        case reason
    }

    public init(
        workspaceLabel: String? = nil,
        tabLabel: String? = nil,
        paneID: String? = nil,
        agent: String? = nil,
        command: String? = nil,
        reason: String? = nil
    ) {
        self.workspaceLabel = workspaceLabel
        self.tabLabel = tabLabel
        self.paneID = paneID
        self.agent = agent
        self.command = command
        self.reason = reason
    }
}

public struct DecisionPayload: Codable, Equatable {
    public let decisionID: String
    public let kind: String?
    public let title: String
    public let body: String?
    public let options: [DecisionOption]
    public let allowText: Bool
    public let multiSelect: Bool
    public let origin: DecisionOrigin?
    public let status: String

    enum CodingKeys: String, CodingKey {
        case decisionID = "decision_id"
        case kind
        case title
        case body
        case options
        case allowText = "allow_text"
        case multiSelect = "multi_select"
        case origin
        case status
    }

    public init(
        decisionID: String,
        kind: String? = nil,
        title: String,
        body: String? = nil,
        options: [DecisionOption],
        allowText: Bool = false,
        multiSelect: Bool = false,
        origin: DecisionOrigin? = nil,
        status: String = "pending"
    ) {
        self.decisionID = decisionID
        self.kind = kind
        self.title = title
        self.body = body
        self.options = options
        self.allowText = allowText
        self.multiSelect = multiSelect
        self.origin = origin
        self.status = status
    }

    /// Extracts the first HTTP(S) URL found in the decision body or option descriptions.
    public var firstReferencedURL: String? {
        if let body, let found = URLNormalizer.extractFirstHTTPURL(from: body) {
            return found
        }
        for option in options {
            if let desc = option.description, let found = URLNormalizer.extractFirstHTTPURL(from: desc) {
                return found
            }
        }
        return nil
    }
}

public struct DecisionWatchEvent: Codable, Equatable {
    public let event: String
    public let machine: DecisionMachine?
    public let decision: DecisionPayload?
    public let reason: String?

    public init(event: String, machine: DecisionMachine? = nil, decision: DecisionPayload? = nil, reason: String? = nil) {
        self.event = event
        self.machine = machine
        self.decision = decision
        self.reason = reason
    }
}

public struct BrowserStateModel: Codable, Equatable {
    public let open: Bool
    public let side: String
    public let url: String
    public let workspaceID: String?
    public let workspaceURLs: [String: String]?
    public let reloadSeq: UInt64
    public let revision: UInt64

    enum CodingKeys: String, CodingKey {
        case open
        case side
        case url
        case workspaceID = "workspace_id"
        case workspaceURLs = "workspace_urls"
        case reloadSeq = "reload_seq"
        case revision
    }

    public init(
        open: Bool,
        side: String,
        url: String,
        workspaceID: String? = nil,
        workspaceURLs: [String: String]? = nil,
        reloadSeq: UInt64 = 0,
        revision: UInt64 = 0
    ) {
        self.open = open
        self.side = side
        self.url = url
        self.workspaceID = workspaceID
        self.workspaceURLs = workspaceURLs
        self.reloadSeq = reloadSeq
        self.revision = revision
    }
}

public struct BrowserWatchEvent: Codable, Equatable {
    public let event: String
    public let action: String?
    public let browser: BrowserStateModel

    public init(event: String, action: String? = nil, browser: BrowserStateModel) {
        self.event = event
        self.action = action
        self.browser = browser
    }
}

public struct ClientViewListEnvelope: Codable, Equatable {
    public let id: String?
    public let result: ClientViewListResult

    public init(id: String? = nil, result: ClientViewListResult) {
        self.id = id
        self.result = result
    }
}

public struct ClientViewListResult: Codable, Equatable {
    public let type: String?
    public let views: [ClientViewItem]

    public init(type: String? = nil, views: [ClientViewItem]) {
        self.type = type
        self.views = views
    }
}

public struct ClientViewItem: Codable, Equatable {
    public let clientID: Int
    public let machineID: String?
    public let session: String?
    public let workspaceID: String
    public let paneIDs: [String]
    public let workspacePaneIDs: [String]?
    public let focused: Bool?
    /// IKESU_DESKTOP_APP_INSTANCE of the Ikesu.app window that runs this terminal; nil for other terminals.
    public let desktopApp: String?

    enum CodingKeys: String, CodingKey {
        case clientID = "client_id"
        case machineID = "machine_id"
        case session
        case workspaceID = "workspace_id"
        case paneIDs = "pane_ids"
        case workspacePaneIDs = "workspace_pane_ids"
        case focused
        case desktopApp = "desktop_app"
    }

    public init(
        clientID: Int,
        machineID: String? = nil,
        session: String? = nil,
        workspaceID: String,
        paneIDs: [String] = [],
        workspacePaneIDs: [String]? = nil,
        focused: Bool? = nil,
        desktopApp: String? = nil
    ) {
        self.clientID = clientID
        self.machineID = machineID
        self.session = session
        self.workspaceID = workspaceID
        self.paneIDs = paneIDs
        self.workspacePaneIDs = workspacePaneIDs
        self.focused = focused
        self.desktopApp = desktopApp
    }
}

public struct ActiveClientViewResolver {
    public private(set) var preLaunchClientIDs: Set<Int> = []
    public private(set) var ownClientID: Int?
    /// The IKESU_DESKTOP_APP_INSTANCE this app gave its terminal. A view that carries it is this app's terminal,
    /// whatever its client_id: the id changes whenever the terminal reconnects (a client upgrade, a server handoff),
    /// and after a handoff the new server numbers clients from 1 again. Guessing by client_id then could pick
    /// another terminal and keep the browser on that terminal's space (2026-12-17).
    public let ownInstance: String?

    public init(ownInstance: String? = nil) {
        self.ownInstance = ownInstance
    }

    public mutating func recordPreLaunchClientIDs(_ ids: [Int]) {
        preLaunchClientIDs.formUnion(ids)
    }

    public mutating func resolve(views: [ClientViewItem]) -> ClientViewItem? {
        guard !views.isEmpty else {
            ownClientID = nil
            return nil
        }
        if let instance = ownInstance, !instance.isEmpty {
            if let own = views.first(where: { $0.desktopApp == instance }) {
                ownClientID = own.clientID
                return own
            }
            // Another app's terminal is never ours. Until our terminal reports (an older ikesu does not), fall back
            // to the guess among the rest.
            let others = views.filter { ($0.desktopApp ?? "").isEmpty }
            if others.count != views.count {
                return resolveByClientID(views: others)
            }
        }
        return resolveByClientID(views: views)
    }

    private mutating func resolveByClientID(views: [ClientViewItem]) -> ClientViewItem? {
        guard !views.isEmpty else {
            ownClientID = nil
            return nil
        }

        if let own = ownClientID {
            if let match = views.first(where: { $0.clientID == own }) {
                return match
            }
            ownClientID = nil
        }

        let newcomers = views.filter { !preLaunchClientIDs.contains($0.clientID) }
        if !newcomers.isEmpty {
            let chosen = newcomers
                .filter { $0.focused == true }
                .max(by: { $0.clientID < $1.clientID })
                ?? newcomers.max(by: { $0.clientID < $1.clientID })!
            ownClientID = chosen.clientID
            return chosen
        }

        if let focusedView = views
            .filter({ $0.focused == true })
            .max(by: { $0.clientID < $1.clientID }) {
            return focusedView
        }
        return views.max(by: { $0.clientID < $1.clientID })
    }

    public static func selectWorkspace(workspaces: [WorkspaceItem], activeView: ClientViewItem?) -> WorkspaceItem? {
        if let wsID = activeView?.workspaceID,
           !wsID.isEmpty,
           let matched = workspaces.first(where: { $0.workspaceID == wsID }) {
            return matched
        }
        return workspaces.first(where: { $0.focused }) ?? workspaces.first
    }

    public static func filterVisiblePanes(
        panes: [PaneItem],
        focusedWorkspace: WorkspaceItem,
        activeView: ClientViewItem?
    ) -> [TabPaneTarget] {
        if let visibleIDs = activeView?.paneIDs, !visibleIDs.isEmpty {
            let byID = Dictionary(uniqueKeysWithValues: panes.map { ($0.paneID, $0) })
            let matched = visibleIDs.compactMap { paneID -> TabPaneTarget? in
                guard let pane = byID[paneID] else { return nil }
                let display = TabPaneTarget.makeDisplayLabel(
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
            if !matched.isEmpty {
                return matched
            }
        }
        return TabPaneTarget.filterActiveTabPanes(panes: panes, focusedWorkspace: focusedWorkspace)
    }

    public static func resolveActiveTabID(
        visiblePanes: [TabPaneTarget],
        focusedWorkspace: WorkspaceItem
    ) -> String {
        if let focusedTab = visiblePanes.first(where: { $0.focused && !$0.tabID.isEmpty })?.tabID {
            return focusedTab
        }
        if let firstTab = visiblePanes.first(where: { !$0.tabID.isEmpty })?.tabID {
            return firstTab
        }
        return focusedWorkspace.activeTabID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

public enum BrowserScope: String, Codable {
    case space, tab
}

public struct BrowserTabContext: Equatable, Hashable {
    public let workspaceID: String
    public let workspaceLabel: String
    public let tabID: String

    public let scope: BrowserScope

    public var key: String {
        scope == .space || tabID.isEmpty ? workspaceID : "\(workspaceID)::\(tabID)"
    }

    public init(workspaceID: String, workspaceLabel: String, tabID: String, scope: BrowserScope = .space) {
        self.scope = scope
        self.workspaceID = workspaceID
        self.workspaceLabel = workspaceLabel
        self.tabID = tabID
    }
}

public struct AttentionBadgeState: Equatable {
    public private(set) var pendingDecisionIDs: Set<String> = []
    public private(set) var bellActive: Bool = false

    public init(pendingDecisionIDs: Set<String> = [], bellActive: Bool = false) {
        self.pendingDecisionIDs = pendingDecisionIDs
        self.bellActive = bellActive
    }

    public var pendingCount: Int {
        pendingDecisionIDs.count
    }

    public var isHighlighted: Bool {
        pendingCount > 0 || bellActive
    }

    public var dockBadgeLabel: String? {
        if pendingCount > 0 {
            return "\(pendingCount)"
        }
        if bellActive {
            return "•"
        }
        return nil
    }

    public var tooltipText: String {
        if pendingCount > 0 {
            return "判断待ちが \(pendingCount) 件あります（クリックで表示）"
        }
        if bellActive {
            return "ターミナル通知・ベルがあります"
        }
        return "通知・判断待ちはありません"
    }

    @discardableResult
    public mutating func applyDecisionEvent(_ event: DecisionWatchEvent) -> Bool {
        let machineID = (event.machine?.id.isEmpty == false) ? event.machine!.id : "local"
        switch event.event {
        case "created", "updated", "decision_created", "decision_updated":
            guard let d = event.decision else { return false }
            let key = "\(machineID):\(d.decisionID)"
            if d.status != "pending" {
                pendingDecisionIDs.remove(key)
                return false
            }
            let inserted = pendingDecisionIDs.insert(key).inserted
            return inserted
        case "resolved", "decision_resolved", "cancelled", "expired":
            if let d = event.decision {
                pendingDecisionIDs.remove("\(machineID):\(d.decisionID)")
            }
            return false
        case "machine_down":
            let prefix = "\(machineID):"
            pendingDecisionIDs = pendingDecisionIDs.filter { !$0.hasPrefix(prefix) }
            return false
        default:
            return false
        }
    }

    public mutating func ringBell() {
        bellActive = true
    }

    public mutating func clearBellOnFocus() {
        bellActive = false
    }
}
