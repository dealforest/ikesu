import XCTest
import SwiftUI
import UIKit
@testable import Ikesu

/// エラー・危険の赤（Color.danger）の文字が、見え方ごとの地の上で 4.5 以上で読めること。
/// 見え方は、明・暗・一段上の面（シートの中の行の地）・コントラストを上げた明と暗。地は、画面の地・グループの地・一段上の地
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

    private func ratio(_ a: UIColor, _ b: UIColor) -> Double {
        let l1 = luminance(a), l2 = luminance(b)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    func testDangerReadsOnTheBackgroundsInEveryAppearance() throws {
        let light = UITraitCollection(userInterfaceStyle: .light)
        let dark = UITraitCollection(userInterfaceStyle: .dark)
        let darkElevated = UITraitCollection(traitsFrom: [dark, UITraitCollection(userInterfaceLevel: .elevated)])
        let lightHigh = UITraitCollection(traitsFrom: [light, UITraitCollection(accessibilityContrast: .high)])
        let darkHigh = UITraitCollection(traitsFrom: [dark, UITraitCollection(accessibilityContrast: .high)])
        let appearances: [(String, UITraitCollection)] = [
            ("明", light), ("暗", dark), ("暗・一段上の面", darkElevated),
            ("明・コントラスト高め", lightHigh), ("暗・コントラスト高め", darkHigh),
        ]
        let grounds: [(String, UIColor)] = [
            ("画面の地", .systemBackground),
            ("グループの地", .systemGroupedBackground),
            ("グループの中の行", .secondarySystemGroupedBackground),
        ]
        var failures: [String] = []
        for (appearance, trait) in appearances {
            let text = UIColor(Color.danger).resolvedColor(with: trait)
            for (groundName, ground) in grounds {
                let value = ratio(text, ground.resolvedColor(with: trait))
                if value < 4.5 { failures.append("\(appearance)・\(groundName): 対比 \(String(format: "%.2f", value))") }
            }
        }
        XCTAssertTrue(failures.isEmpty, "赤の文字が読めない: " + failures.joined(separator: ", "))
    }
}
