import XCTest
@testable import IkesuFeatures

final class OverlayHostTests: XCTestCase {
    /// 設計 6.1「重ねて出すものの置き場所」の表を、上から手で写した期待値。
    /// 並びは（設定, 選ぶ画面, パネル表示, 幅が狭い, PC の画面のシート）。期待値は表の上から当てはめた結果を、行ごとに書いた物（関数の式を写していない）。
    /// 上から順: 1 設定のシート → 設定 / 2 選ぶ画面 → 待つ / 3 パネル表示かつ幅が狭い → パネル / 4 PC の画面のシート → 待つ / 5 それ以外 → 親
    private let rows: [(settings: Bool, picker: Bool, decisions: Bool, compact: Bool, sheet: Bool, expected: OverlayHost)] = [
        // 1. 設定のシートが出ている（ほかの値は何でも、設定）
        (true, false, false, false, false, .settings),
        (true, false, false, false, true, .settings),
        (true, false, false, true, false, .settings),
        (true, false, false, true, true, .settings),
        (true, false, true, false, false, .settings),
        (true, false, true, false, true, .settings),
        (true, false, true, true, false, .settings),
        (true, false, true, true, true, .settings),
        (true, true, false, false, false, .settings),
        (true, true, false, false, true, .settings),
        (true, true, false, true, false, .settings),
        (true, true, false, true, true, .settings),
        (true, true, true, false, false, .settings),
        (true, true, true, false, true, .settings),
        (true, true, true, true, false, .settings),
        (true, true, true, true, true, .settings),
        // 2. 設定は出ていない・選ぶ画面が出ている → 待つ（狭い幅のパネルより先）
        (false, true, false, false, false, .waiting),
        (false, true, false, false, true, .waiting),
        (false, true, false, true, false, .waiting),
        (false, true, false, true, true, .waiting),
        (false, true, true, false, false, .waiting),
        (false, true, true, false, true, .waiting),
        (false, true, true, true, false, .waiting),   // パネルの中の添付を選んでいる間も「待つ」（パネルより先）
        (false, true, true, true, true, .waiting),
        // 3〜5。設定・選ぶ画面が出ていない
        (false, false, false, false, false, .root),   // 5. どれでもない → 親
        (false, false, false, false, true, .waiting), // 4. PC の画面のシート → 待つ
        (false, false, false, true, false, .root),    // 幅が狭くても、パネルが出ていなければ親
        (false, false, false, true, true, .waiting),
        (false, false, true, false, false, .root),    // パネルが出ていても、幅が広ければ親（並ぶ）
        (false, false, true, false, true, .waiting),
        (false, false, true, true, false, .panel),    // 3. パネル表示かつ幅が狭い → パネル
        (false, false, true, true, true, .panel),     // パネルは、PC の画面のシートより先
    ]

    func testResolveMatchesDesignTableForAll32Combinations() {
        XCTAssertEqual(rows.count, 32)
        // 全部の組み合わせが1回ずつ書かれている（抜けが無い）
        let keys = Set(rows.map { [$0.settings, $0.picker, $0.decisions, $0.compact, $0.sheet] .map { $0 ? "1" : "0" }.joined() })
        XCTAssertEqual(keys.count, 32)
        for row in rows {
            let got = OverlayHost.resolve(showSettings: row.settings, pickerShown: row.picker, showDecisions: row.decisions,
                                          compactWidth: row.compact, screenSheet: row.sheet)
            XCTAssertEqual(got, row.expected, "設定=\(row.settings) 選ぶ=\(row.picker) パネル=\(row.decisions) 狭い=\(row.compact) 画面のシート=\(row.sheet)")
        }
    }

    func testOverlayHostPanelNeedsBothPanelAndNarrowWidth() {
        // 上限（ちょうど・1つ違い）: パネルが出ていて広いと親、狭いとパネル
        XCTAssertEqual(OverlayHost.resolve(showSettings: false, pickerShown: false, showDecisions: true, compactWidth: false, screenSheet: false), .root)
        XCTAssertEqual(OverlayHost.resolve(showSettings: false, pickerShown: false, showDecisions: true, compactWidth: true, screenSheet: false), .panel)
    }

    func testUIStateStartsWithNothingShown() {
        let s = UIState()
        XCTAssertFalse(s.showDecisions)
        XCTAssertFalse(s.showSettings)
        XCTAssertFalse(s.showMachines)
        XCTAssertFalse(s.compactWidth)
        XCTAssertFalse(s.screenSheet)
        XCTAssertFalse(s.pickerShown)
        XCTAssertFalse(s.commentFocused)
        XCTAssertNil(s.toast)
        XCTAssertNil(s.banner)
        XCTAssertNil(s.keyError)
    }

    func testBannerKeepsItsParts() {
        let b = UIState.Banner(text: "PC 側: boom", source: "a", kind: .screenOpen)
        XCTAssertEqual(b.text, "PC 側: boom")
        XCTAssertEqual(b.source, "a")
        XCTAssertEqual(b.kind, .screenOpen)
    }
}
