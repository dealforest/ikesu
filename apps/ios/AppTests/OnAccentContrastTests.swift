import XCTest
import SwiftUI
import UIKit
@testable import Ikesu

/// 緑（AccentColor）の地の上の文字（Color.onAccent）が、4つの見え方（明・暗・コントラスト高めの明・暗）で読めること（対比 4.5 以上）
final class OnAccentContrastTests: XCTestCase {
    private func luminance(_ c: UIColor) -> Double {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        XCTAssertTrue(c.getRed(&r, green: &g, blue: &b, alpha: &a), "色の成分が読めない")
        func lin(_ v: CGFloat) -> Double {
            let x = Double(v)
            return x <= 0.03928 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }

    func testOnAccentReadsOnTheAccentInFourAppearances() throws {
        let appearances: [(String, UITraitCollection)] = [
            ("明", UITraitCollection(userInterfaceStyle: .light)),
            ("暗", UITraitCollection(userInterfaceStyle: .dark)),
            ("明・コントラスト高め", UITraitCollection(traitsFrom: [UITraitCollection(userInterfaceStyle: .light), UITraitCollection(accessibilityContrast: .high)])),
            ("暗・コントラスト高め", UITraitCollection(traitsFrom: [UITraitCollection(userInterfaceStyle: .dark), UITraitCollection(accessibilityContrast: .high)])),
        ]
        var failures: [String] = []
        for (name, trait) in appearances {
            let accent = try XCTUnwrap(UIColor(named: "AccentColor", in: Bundle.main, compatibleWith: trait), "AccentColor が読めない").resolvedColor(with: trait)
            let text = UIColor(Color.onAccent).resolvedColor(with: trait)
            let l1 = luminance(accent), l2 = luminance(text)
            let ratio = (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
            if ratio < 4.5 { failures.append("\(name): 対比 \(String(format: "%.2f", ratio))") }
        }
        XCTAssertTrue(failures.isEmpty, "緑の上の文字が読めない: " + failures.joined(separator: ", "))
    }
}
