import XCTest
@testable import IkesuClientCore

final class ClientViewResolutionTests: XCTestCase {
    func testDecodeClientViewListJSON() throws {
        let json = """
        {
          "id": "mac-client:views",
          "result": {
            "type": "client_view_list",
            "views": [
              {
                "client_id": 16,
                "machine_id": "local",
                "session": "default",
                "workspace_id": "s102",
                "pane_ids": ["p30"],
                "workspace_pane_ids": ["p25", "p30"],
                "focused": null
              },
              {
                "client_id": 17,
                "machine_id": "local",
                "session": "default",
                "workspace_id": "s127",
                "pane_ids": ["p16", "p8"],
                "workspace_pane_ids": ["p16", "p26", "p7", "p8"],
                "focused": true
              }
            ]
          }
        }
        """.data(using: .utf8)!

        let decoded = try JSONDecoder().decode(ClientViewListEnvelope.self, from: json)
        XCTAssertEqual(decoded.result.views.count, 2)
        XCTAssertEqual(decoded.result.views[0].clientID, 16)
        XCTAssertNil(decoded.result.views[0].focused)
        XCTAssertEqual(decoded.result.views[1].clientID, 17)
        XCTAssertEqual(decoded.result.views[1].workspaceID, "s127")
        XCTAssertEqual(decoded.result.views[1].paneIDs, ["p16", "p8"])
        XCTAssertEqual(decoded.result.views[1].focused, true)
    }

    func testActiveClientViewResolverLocksToOwnNewcomerAndRecoversOnReconnect() {
        var resolver = ActiveClientViewResolver()
        resolver.recordPreLaunchClientIDs([16])

        // Only pre-existing client visible before embedded TUI connects -> fallback without locking onto 16.
        let initial = resolver.resolve(views: [
            ClientViewItem(clientID: 16, workspaceID: "s130", paneIDs: ["p17"], focused: true)
        ])
        XCTAssertEqual(initial?.clientID, 16)
        XCTAssertNil(resolver.ownClientID)

        // New embedded client 17 connects -> locks onto 17.
        let locked = resolver.resolve(views: [
            ClientViewItem(clientID: 16, workspaceID: "s130", paneIDs: ["p17"], focused: false),
            ClientViewItem(clientID: 17, workspaceID: "s127", paneIDs: ["p16", "p8"], focused: true)
        ])
        XCTAssertEqual(locked?.clientID, 17)
        XCTAssertEqual(resolver.ownClientID, 17)

        // Even when client 17 loses focus (focused: false, client 16 focused: true), still tracks 17.
        let unfocusedOwn = resolver.resolve(views: [
            ClientViewItem(clientID: 16, workspaceID: "s130", paneIDs: ["p17"], focused: true),
            ClientViewItem(clientID: 17, workspaceID: "s102", paneIDs: ["p30"], focused: false)
        ])
        XCTAssertEqual(unfocusedOwn?.clientID, 17)
        XCTAssertEqual(unfocusedOwn?.workspaceID, "s102")

        // If client 17 disconnects and new client 18 connects, re-locks onto 18.
        let reconnected = resolver.resolve(views: [
            ClientViewItem(clientID: 16, workspaceID: "s130", paneIDs: ["p17"], focused: true),
            ClientViewItem(clientID: 18, workspaceID: "s116", paneIDs: ["p21"], focused: nil)
        ])
        XCTAssertEqual(reconnected?.clientID, 18)
        XCTAssertEqual(resolver.ownClientID, 18)
    }

    func testSelectWorkspacePrefersActiveViewOverServerFocused() {
        let workspaces = [
            WorkspaceItem(workspaceID: "s130", label: "HoelAI（漫画企画・制作）", focused: true),
            WorkspaceItem(workspaceID: "s127", label: "mimamorin-web", focused: false)
        ]
        let view = ClientViewItem(clientID: 17, workspaceID: "s127", paneIDs: ["p16"], focused: true)

        let selected = ActiveClientViewResolver.selectWorkspace(workspaces: workspaces, activeView: view)
        XCTAssertEqual(selected?.workspaceID, "s127")
        XCTAssertEqual(selected?.label, "mimamorin-web")
    }

    func testFilterVisiblePanesFollowsClientViewPaneOrder() {
        let ws = WorkspaceItem(workspaceID: "s127", label: "mimamorin-web", focused: false, activeTabID: "s127:t1")
        let panes = [
            PaneItem(paneID: "p8", workspaceID: "s127", tabID: "s127:t1", focused: false, agent: "codex"),
            PaneItem(paneID: "p16", workspaceID: "s127", tabID: "s127:t1", focused: true, agent: "claude"),
            PaneItem(paneID: "p26", workspaceID: "s127", tabID: "s127:t2", focused: false, agent: "claude")
        ]
        let view = ClientViewItem(clientID: 17, workspaceID: "s127", paneIDs: ["p16", "p8"], focused: true)

        let filtered = ActiveClientViewResolver.filterVisiblePanes(panes: panes, focusedWorkspace: ws, activeView: view)
        XCTAssertEqual(filtered.map(\.paneID), ["p16", "p8"])
    }
}
