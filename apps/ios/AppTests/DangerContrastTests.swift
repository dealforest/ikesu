import XCTest
import SwiftUI
import UIKit
@testable import Ikesu

/// エラー・危険の赤（Color.danger）の文字が、明・暗それぞれの地（画面の地・シートの地）の上で 4.5 以上で読めること
final class DangerContrastTests: XCTestCase {
    private func luminance(_ c: UIColor) -> Double {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        XCTAssertTrue(c.getRed(&r, green: &g, blue: &b, alpha: &a), "色の成分が読めない")
        func lin(_ v: CGFloat) -> Double {
            let x = Double(v)
            return x <= 0.03928 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }

    func testDangerReadsOnTheBackgroundsInBothAppearances() throws {
        let light = UITraitCollection(userInterfaceStyle: .light)
        let dark = UITraitCollection(userInterfaceStyle: .dark)
        let combos: [(String, UITraitCollection, UIColor)] = [
            ("明・画面の地", light, .systemBackground),
            ("明・シートの地", light, .systemGroupedBackground),
            ("暗・画面の地", dark, .systemBackground),
            ("暗・シートの地", dark, .secondarySystemGroupedBackground),
        ]
        var failures: [String] = []
        for (name, trait, background) in combos {
            let text = UIColor(Color.danger).resolvedColor(with: trait)
            let ground = background.resolvedColor(with: trait)
            let l1 = luminance(text), l2 = luminance(ground)
            let ratio = (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
            if ratio < 4.5 { failures.append("\(name): 対比 \(String(format: "%.2f", ratio))") }
        }
        XCTAssertTrue(failures.isEmpty, "赤の文字が読めない: " + failures.joined(separator: ", "))
    }
}
