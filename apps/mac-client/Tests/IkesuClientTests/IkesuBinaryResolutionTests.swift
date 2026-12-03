import Foundation
import XCTest
@testable import IkesuClientUI

final class IkesuBinaryResolutionTests: XCTestCase {
    private func makeExecutable(at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Data("#!/bin/sh\nexit 0\n".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    func testExternalInstallTakesPrecedenceOverBundledBinary() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ikesu-bin-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let external = root.appendingPathComponent("external/ikesu")
        let bundleDir = root.appendingPathComponent("Ikesu.app/Contents/MacOS")
        let bundled = bundleDir.appendingPathComponent("ikesu")
        try makeExecutable(at: external)
        try makeExecutable(at: bundled)

        let resolved = IkesuBridge.resolveIkesuBin(
            explicit: nil,
            searchCandidates: [external.path],
            bundleExecutableDir: bundleDir
        )
        XCTAssertEqual(resolved, external.path)
    }

    func testFallsBackToBundledBinaryWhenNoExternalInstallExists() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ikesu-bin-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let missingExternal = root.appendingPathComponent("missing/ikesu")
        let bundleDir = root.appendingPathComponent("Ikesu.app/Contents/MacOS")
        let bundled = bundleDir.appendingPathComponent("ikesu")
        try makeExecutable(at: bundled)

        let resolved = IkesuBridge.resolveIkesuBin(
            explicit: nil,
            searchCandidates: [missingExternal.path],
            bundleExecutableDir: bundleDir
        )
        XCTAssertEqual(resolved, bundled.path)
    }

    func testSanitizedChildEnvironmentAppendsBundledDirToPathWithoutShadowingExternal() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ikesu-bin-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let bundleDir = root.appendingPathComponent("Ikesu.app/Contents/MacOS")
        let bundled = bundleDir.appendingPathComponent("ikesu")
        try makeExecutable(at: bundled)

        let env = IkesuBridge.sanitizedChildEnvironmentDict(
            base: ["PATH": "/opt/homebrew/bin:/usr/bin"],
            bundleExecutableDir: bundleDir
        )
        XCTAssertEqual(env["PATH"], "/opt/homebrew/bin:/usr/bin:\(bundleDir.path)")
    }
}
