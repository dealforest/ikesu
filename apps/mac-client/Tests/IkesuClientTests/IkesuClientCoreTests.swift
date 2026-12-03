import XCTest
@testable import IkesuClientCore

final class IkesuClientCoreTests: XCTestCase {
    func testDecodeWorkspaceListJSON() throws {
        let json = """
        {
          "id": "cli:workspace:list",
          "result": {
            "type": "workspace_list",
            "workspaces": [
              {
                "workspace_id": "s102",
                "label": "ikesu（試作）",
                "focused": true,
                "agent_status": "working",
                "active_tab_id": "s102:t530",
                "pane_count": 2,
                "worktree": {
                  "checkout_path": "/tmp/ikesu",
                  "repo_name": "ikesu",
                  "repo_root": "/tmp/ikesu"
                }
              },
              {
                "workspace_id": "s125",
                "label": "docs",
                "focused": false,
                "agent_status": "idle",
                "active_tab_id": "s125:t672",
                "pane_count": 1
              }
            ]
          }
        }
        """.data(using: .utf8)!

        let env = try JSONDecoder().decode(WorkspaceListEnvelope.self, from: json)
        XCTAssertEqual(env.result.workspaces.count, 2)
        XCTAssertEqual(env.result.workspaces[0].workspaceID, "s102")
        XCTAssertTrue(env.result.workspaces[0].focused)
        XCTAssertEqual(env.result.workspaces[0].worktree?.repoName, "ikesu")
        XCTAssertNil(env.result.workspaces[1].worktree)
    }

    func testDecodeDecisionWatchCreatedAndResolved() throws {
        let createdLine = """
        {"event":"created","machine":{"id":"local","label":"local"},"decision":{"decision_id":"dec_123","kind":"ask","title":"続行しますか？","body":"確認URL http://localhost:5173/preview を見てください","options":[{"id":"approve","label":"承認","role":"primary","description":"次へ進みます"},{"id":"reject","label":"差し戻し","role":"cancel"}],"allow_text":true,"multi_select":false,"origin":{"workspace_label":"ikesu","tab_label":"main","pane_id":"p1","agent":"codex"},"status":"pending"}}
        """.data(using: .utf8)!

        let created = try JSONDecoder().decode(DecisionWatchEvent.self, from: createdLine)
        XCTAssertEqual(created.event, "created")
        XCTAssertEqual(created.decision?.decisionID, "dec_123")
        XCTAssertEqual(created.decision?.options.count, 2)
        XCTAssertEqual(created.decision?.origin?.workspaceLabel, "ikesu")
        XCTAssertEqual(created.decision?.firstReferencedURL, "http://localhost:5173/preview")

        let resolvedLine = """
        {"event":"resolved","machine":{"id":"local","label":"local"},"decision":{"decision_id":"dec_123","title":"続行しますか？","options":[],"allow_text":false,"multi_select":false,"status":"answered"}}
        """.data(using: .utf8)!
        let resolved = try JSONDecoder().decode(DecisionWatchEvent.self, from: resolvedLine)
        XCTAssertEqual(resolved.event, "resolved")
        XCTAssertEqual(resolved.decision?.status, "answered")
    }

    func testURLNormalizer() {
        XCTAssertNil(URLNormalizer.normalize("   "))
        XCTAssertEqual(URLNormalizer.normalize("localhost:5173/app"), "http://localhost:5173/app")
        XCTAssertEqual(URLNormalizer.normalize("127.0.0.1:8080"), "http://127.0.0.1:8080")
        XCTAssertEqual(URLNormalizer.normalize("/tmp/test.html"), "file:///tmp/test.html")
        XCTAssertEqual(URLNormalizer.normalize("example.com"), "https://example.com")
        XCTAssertEqual(URLNormalizer.normalize("https://github.com/kazuph/ikesu"), "https://github.com/kazuph/ikesu")
    }

    func testWorkspaceURLStorePersistsAndReloads() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("urls.json")

        let store1 = WorkspaceURLStore(fileURL: fileURL)
        store1.setURLString("http://localhost:5173", for: "ws-1")
        store1.setURLString("https://example.com", for: "ws-2")

        let store2 = WorkspaceURLStore(fileURL: fileURL)
        XCTAssertEqual(store2.urlString(for: "ws-1"), "http://localhost:5173")
        XCTAssertEqual(store2.urlString(for: "ws-2"), "https://example.com")
        XCTAssertNil(store2.urlString(for: "ws-3"))
    }

    func testThemeLoaderParsesTokyoNightCustomAndLightTheme() {
        let toml = """
        [theme]
          auto_switch = false
          name = "tokyo-night"
          [theme.custom]
            overlay0 = "#737aa2"
            overlay1 = "#a9b1d6"
            panel_bg = "transparent"
            surface0 = "#24283c"
            surface_dim = "#16161e"
        """
        let dark = IkesuThemeLoader.load(fromConfigTOML: toml)
        XCTAssertEqual(dark.name, "tokyo-night")
        XCTAssertTrue(dark.isDark)
        XCTAssertEqual(dark.chromeBG, ThemeColor(r: 0x16, g: 0x16, b: 0x1e))
        XCTAssertEqual(dark.terminalBG, ThemeColor(r: 0x1a, g: 0x1b, b: 0x26))
        XCTAssertEqual(dark.surface, ThemeColor(r: 0x24, g: 0x28, b: 0x3c))
        XCTAssertEqual(dark.subtle, ThemeColor(r: 0xa9, g: 0xb1, b: 0xd6))

        let light = IkesuThemeLoader.load(fromConfigTOML: "[theme]\nname = \"tokyo-night-day\"\n")
        XCTAssertEqual(light.name, "tokyo-night-day")
        XCTAssertFalse(light.isDark)
        XCTAssertEqual(light.chromeBG, ThemeColor(r: 0xe1, g: 0xe2, b: 0xe7))
    }
}
