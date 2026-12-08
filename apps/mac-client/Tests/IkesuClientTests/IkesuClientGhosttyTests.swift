import AppKit
import CoreGraphics
import Darwin
import XCTest
@testable import IkesuClientCore
@testable import IkesuClientUI

final class IkesuClientGhosttyTests: XCTestCase {
    func testGhosttyConfigOverlayBuilderDirectAndShellCommands() {
        let theme = IkesuThemeLoader.palette(named: "tokyo-night")
        let directCfg = GhosttyConfigOverlayBuilder.build(
            theme: theme,
            executable: "/Users/kazuph/.local/bin/ikesu",
            args: ["--session", "mac-proto"],
            termName: "xterm-ghostty",
            terminfoDir: "/Applications/Ghostty.app/Contents/Resources/terminfo"
        )
        XCTAssertTrue(directCfg.contains("background = #1a1b26"))
        XCTAssertTrue(directCfg.contains("foreground = #c0caf5"))
        XCTAssertTrue(directCfg.contains("window-padding-x = 0"))
        XCTAssertTrue(directCfg.contains("window-padding-y = 0"))
        XCTAssertTrue(directCfg.contains("confirm-close-surface = false"))
        XCTAssertTrue(directCfg.contains("wait-after-command = false"))
        XCTAssertTrue(directCfg.contains("term = xterm-ghostty"))
        XCTAssertTrue(directCfg.contains("env = TERM_PROGRAM=ghostty"))
        XCTAssertTrue(directCfg.contains("keybind = ctrl+tab=text:\\x1b[9;5u"))
        XCTAssertTrue(directCfg.contains("keybind = ctrl+shift+tab=text:\\x1b[9;6u"))
        XCTAssertTrue(directCfg.contains("env = TERMINFO=/Applications/Ghostty.app/Contents/Resources/terminfo"))
        XCTAssertTrue(directCfg.contains("command = direct:/Users/kazuph/.local/bin/ikesu --session mac-proto"))

        let quotedCmd = GhosttyConfigOverlayBuilder.commandLine(
            executable: "/Applications/My App/ikesu",
            args: ["--title", "it's ok"]
        )
        XCTAssertEqual(quotedCmd, "'/Applications/My App/ikesu' '--title' 'it'\\''s ok'")
    }

    func testControlTabPolicyMatching() {
        XCTAssertEqual(
            GhosttyControlTabPolicy.action(
                keyCode: GhosttyControlTabPolicy.tabKeyCode,
                hasControl: true,
                hasShift: false,
                hasCommand: false,
                hasOption: false
            ),
            .nextTab
        )
        XCTAssertEqual(
            GhosttyControlTabPolicy.action(
                keyCode: GhosttyControlTabPolicy.tabKeyCode,
                hasControl: true,
                hasShift: true,
                hasCommand: false,
                hasOption: false
            ),
            .previousTab
        )
        XCTAssertEqual(GhosttyControlTabAction.nextTab.kittyEscapeSequence, "\u{1b}[9;5u")
        XCTAssertEqual(GhosttyControlTabAction.previousTab.kittyEscapeSequence, "\u{1b}[9;6u")

        // Reject plain Tab, Cmd+Tab, Ctrl+Option+Tab, and non-Tab keycodes.
        XCTAssertNil(GhosttyControlTabPolicy.action(keyCode: 0x30, hasControl: false, hasShift: false, hasCommand: false, hasOption: false))
        XCTAssertNil(GhosttyControlTabPolicy.action(keyCode: 0x30, hasControl: false, hasShift: false, hasCommand: true, hasOption: false))
        XCTAssertNil(GhosttyControlTabPolicy.action(keyCode: 0x30, hasControl: true, hasShift: false, hasCommand: false, hasOption: true))
        XCTAssertNil(GhosttyControlTabPolicy.action(keyCode: 0x24, hasControl: true, hasShift: false, hasCommand: false, hasOption: false))
    }

    @MainActor
    func testIkesuWindowAndGhosttyTerminalViewRouteControlTabOnlyWhenTerminalFocused() {
        let terminalView = GhosttyTerminalView(theme: IkesuThemeLoader.palette(named: "tokyo-night"))
        terminalView.frame = NSRect(x: 0, y: 0, width: 400, height: 400)
        let outsideView = NSView(frame: NSRect(x: 400, y: 0, width: 400, height: 400))

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        container.addSubview(terminalView)
        container.addSubview(outsideView)

        let window = IkesuWindow(
            contentRect: NSRect(x: -2000, y: -2000, width: 800, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = container

        var actions: [GhosttyControlTabAction] = []
        terminalView.onControlTabAction = { action in
            actions.append(action)
        }

        let ctrlTab = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.control],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\t",
            charactersIgnoringModifiers: "\t",
            isARepeat: false,
            keyCode: GhosttyControlTabPolicy.tabKeyCode
        )!
        let ctrlShiftTab = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.control, .shift],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{19}",
            charactersIgnoringModifiers: "\t",
            isARepeat: false,
            keyCode: GhosttyControlTabPolicy.tabKeyCode
        )!

        // Outside view focused: neither window.sendEvent nor performKeyEquivalent intercepts.
        XCTAssertTrue(window.makeFirstResponder(outsideView))
        window.sendEvent(ctrlTab)
        XCTAssertFalse(terminalView.performKeyEquivalent(with: ctrlTab))
        XCTAssertTrue(actions.isEmpty)

        // Terminal view focused: both window.sendEvent and performKeyEquivalent dispatch Control+Tab actions.
        XCTAssertTrue(window.makeFirstResponder(terminalView))
        window.sendEvent(ctrlTab)
        window.sendEvent(ctrlShiftTab)
        XCTAssertTrue(terminalView.performKeyEquivalent(with: ctrlTab))
        XCTAssertEqual(actions, [.nextTab, .previousTab, .nextTab])
    }

    func testGhosttyScrollModsEncoderBitLayout() {
        XCTAssertEqual(GhosttyScrollModsEncoder.encode(precision: false, momentum: 0), 0b0000_0000)
        XCTAssertEqual(GhosttyScrollModsEncoder.encode(precision: true, momentum: 0), 0b0000_0001)
        XCTAssertEqual(GhosttyScrollModsEncoder.encode(precision: false, momentum: 3), 0b0000_0110)
        XCTAssertEqual(GhosttyScrollModsEncoder.encode(precision: true, momentum: 6), 0b0000_1101)
    }

    func testGhosttyMouseCoordinateTopLeftConversion() {
        let topLeft = GhosttyMouseCoordinate.topLeftPoint(
            localPoint: CGPoint(x: 125.5, y: 400.0),
            boundsHeight: 600.0
        )
        XCTAssertEqual(topLeft.x, 125.5, accuracy: 0.001)
        XCTAssertEqual(topLeft.y, 200.0, accuracy: 0.001)

        // Dragging or releasing outside the terminal bounds clamps to the edge so libghostty
        // still delivers mouse release events when the pointer exits into the side browser.
        let clampedRight = GhosttyMouseCoordinate.clampedTopLeftPoint(
            localPoint: CGPoint(x: 920.0, y: -40.0),
            boundsSize: CGSize(width: 800.0, height: 600.0)
        )
        XCTAssertEqual(clampedRight.x, 799.0, accuracy: 0.001)
        XCTAssertEqual(clampedRight.y, 599.0, accuracy: 0.001)

        let clampedLeftTop = GhosttyMouseCoordinate.clampedTopLeftPoint(
            localPoint: CGPoint(x: -25.0, y: 650.0),
            boundsSize: CGSize(width: 800.0, height: 600.0)
        )
        XCTAssertEqual(clampedLeftTop.x, 0.0, accuracy: 0.001)
        XCTAssertEqual(clampedLeftTop.y, 0.0, accuracy: 0.001)
    }

    func testLaunchOptionsParsesEngine() {
        let defaultOpts = LaunchOptions.parse(arguments: ["IkesuClient", "--session", "mac-proto"])
        XCTAssertEqual(defaultOpts.engine, "ghostty")

        let swiftTermOpts = LaunchOptions.parse(arguments: ["IkesuClient", "--engine", "SwiftTerm"])
        XCTAssertEqual(swiftTermOpts.engine, "swiftterm")
    }

    func testIkesuBridgeSocketRPCDecodesWorkspacesAndPanesFast() throws {
        let sockPath = "/tmp/ik-\(UUID().uuidString.prefix(8)).sock"
        unlink(sockPath)
        defer { unlink(sockPath) }

        let serverFD = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(serverFD, 0)
        defer { close(serverFD) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(sockPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in pathBytes.enumerated() {
                rawBuf[i] = b
            }
        }
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(serverFD, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bindRes, 0)
        XCTAssertEqual(listen(serverFD, 4), 0)

        let serverDone = expectation(description: "socket server served request")
        DispatchQueue.global(qos: .userInitiated).async {
            let clientFD = accept(serverFD, nil, nil)
            if clientFD >= 0 {
                var reqBuf = [UInt8](repeating: 0, count: 1024)
                _ = recv(clientFD, &reqBuf, reqBuf.count, 0)
                let reply = "{\"id\":\"mac-client:workspace.list\",\"result\":{\"type\":\"workspace_list\",\"workspaces\":[{\"workspace_id\":\"s102\",\"label\":\"ikesu\",\"focused\":true,\"active_tab_id\":\"s102:t530\"}]}}\n"
                let replyBytes = Array(reply.utf8)
                _ = replyBytes.withUnsafeBytes { buf in
                    send(clientFD, buf.baseAddress!, replyBytes.count, 0)
                }
                close(clientFD)
            }
            serverDone.fulfill()
        }

        let data = IkesuBridge.querySocketRPC(method: "workspace.list", socketPath: sockPath)
        XCTAssertNotNil(data)
        let env = try JSONDecoder().decode(WorkspaceListEnvelope.self, from: XCTUnwrap(data))
        XCTAssertEqual(env.result.workspaces.first?.workspaceID, "s102")
        XCTAssertEqual(env.result.workspaces.first?.activeTabID, "s102:t530")
        wait(for: [serverDone], timeout: 2.0)
    }

    func testGhosttySurfaceEnvOverridesAndOverlayIncludeDesktopAppFlag() {
        let base = ["PATH": "/usr/bin", "HOME": "/Users/test"]
        let childEnv = ["PATH=/usr/bin", "HOME=/Users/test", "IKESU_DESKTOP_APP=1"]
        let overrides = GhosttySurfaceEnvVars.extractOverrides(from: childEnv, base: base)
        XCTAssertEqual(overrides, ["IKESU_DESKTOP_APP": "1"])

        let overlay = GhosttyConfigOverlayBuilder.build(
            theme: IkesuThemeLoader.palette(named: "tokyo-night"),
            executable: "/Users/test/.local/bin/ikesu",
            args: ["--session", "default"],
            extraEnv: overrides
        )
        XCTAssertTrue(overlay.contains("env = IKESU_DESKTOP_APP=1"))
    }

    func testDesktopNotificationPayloadParsesPaneAndMachineMetadataCleanly() {
        let local = DesktopNotificationPayload.parse(
            title: "[ikesu:pane=p5] 6 monocorp-jp-テスト",
            body: "完了しました"
        )
        XCTAssertEqual(local.title, "6 monocorp-jp-テスト")
        XCTAssertEqual(local.body, "完了しました")
        XCTAssertEqual(local.paneID, "p5")
        XCTAssertNil(local.machineID)

        let remote = DesktopNotificationPayload.parse(
            title: "[ikesu:pane=p12,machine=mini] 2 herdr",
            body: "done"
        )
        XCTAssertEqual(remote.title, "2 herdr")
        XCTAssertEqual(remote.paneID, "p12")
        XCTAssertEqual(remote.machineID, "mini")

        let plain = DesktopNotificationPayload.parse(
            title: "通常のタイトル",
            body: "本文"
        )
        XCTAssertEqual(plain.title, "通常のタイトル")
        XCTAssertNil(plain.paneID)
        XCTAssertNil(plain.machineID)
    }
}
