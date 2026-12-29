import XCTest
import UIKit
@testable import Ikesu
import IkesuFeatures

@MainActor final class SystemAppearanceTests: XCTestCase {
    /// 窓の上書き（preferredColorScheme が使う）を変えても、場面の見え方は変わらない。シートの配色は、この値に従う
    func testWindowOverrideDoesNotChangeTheSceneStyle() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.isHidden = false
        defer { window.isHidden = true }
        let before = SystemAppearance.of(scene)
        window.overrideUserInterfaceStyle = .dark
        XCTAssertEqual(SystemAppearance.of(scene), before, "暗い窓の上書きで、場面の見え方は変わらない")
        window.overrideUserInterfaceStyle = .light
        XCTAssertEqual(SystemAppearance.of(scene), before, "明るい窓の上書きで、場面の見え方は変わらない")
    }
}
