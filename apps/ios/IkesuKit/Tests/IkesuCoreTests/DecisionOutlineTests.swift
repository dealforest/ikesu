import IkesuCore
import XCTest

/// 長い質問の目次（U11）。数え方と飛ぶ先、出す条件（3種類以上・8部品以上・鍵でない）
final class DecisionOutlineTests: XCTestCase {
    private func unit(_ n: Int, flagged: Bool = false) -> DecisionPart {
        .unit(CommandUnit(number: n, label: "実行", line: "git push", variables: [], flagged: flagged, notes: [], allowNote: ""))
    }
    private func entries(_ parts: [DecisionPart], media: Int = 0, options: Int = 0, text: Bool = false, locked: Bool = false) -> [DecisionOutline.Entry] {
        DecisionOutline.entries(parts: parts, mediaCount: media, optionCount: options, allowText: text, locked: locked)
    }
    /// 部品8つの土台（場所・見出し・本文・期限・資料）。目次の種類は、足す物で決まる
    private var base: [DecisionPart] { [.location("場所"), .heading("見出し"), .body("本文"), .deadline("期限"), .media] }

    // 出す条件
    func testLockedShowsNoOutline() {
        let parts = base + [unit(1, flagged: true), .warning("w"), .permission(label: "コマンド", text: "x")]
        XCTAssertEqual(entries(parts, media: 1, options: 1, text: true, locked: true), [])
    }

    func testTwoKindsWithEightPartsShowsNothing() {
        let parts = base + [.warning("w"), .body("b"), .body("c")]   // 8部品。注意・選択肢の2種類
        XCTAssertEqual(entries(parts, options: 1), [])
    }

    func testThreeKindsWithSevenPartsShowsNothing() {
        // 本当に3種類（注意・コマンド・資料）。部品が7つなので、出さない
        let parts = [DecisionPart.location("場所"), .heading("見出し"), .body("本文"), .deadline("期限"), .media, unit(1), .warning("w")]
        XCTAssertEqual(parts.count, 7)
        XCTAssertEqual(entries(parts, media: 1), [])
    }

    func testThreeKindsWithEightPartsShowsTheOutline() {
        // 本当に3種類（注意・コマンド・資料）。部品が8つなので、出す
        let parts = base + [unit(1), .warning("w"), .body("b")]   // 8部品
        XCTAssertEqual(entries(parts, media: 1).map(\.kind), [.warning, .command, .media])
    }

    func testFiveKindsWithEightPartsShowsTheOutline() {
        let parts = base + [unit(1), .warning("w"), .body("b")]   // 8部品
        XCTAssertEqual(entries(parts, media: 1, options: 1, text: true).map(\.kind), [.warning, .command, .media, .options, .comment], "注意・コマンド・資料・選択肢・コメントの5つ")
    }

    func testWarningOnlyManyWithOtherTwoKindsShowsNothing() {
        let parts = base + (0..<20).map { .warning("w\($0)") } + [.body("b")]
        XCTAssertEqual(entries(parts, options: 1), [], "警告だけが多くても、種類は2つなので出さない")
    }

    // 数と飛ぶ先
    func testWarningCountsFlaggedUnitsPermissionWarningAndWarningsTogether() {
        // 危険なコマンド2 + 権限の警告1 + 接続の警告1 → 注意 4。飛ぶ先は並びで最初の当たる部品
        let parts = base + [unit(1, flagged: true), unit(2, flagged: true), .permission(label: "警告", text: "t"), .warning("w"), .body("b")]
        let e = entries(parts, media: 2)
        XCTAssertEqual(e.first, DecisionOutline.Entry(kind: .warning, count: 4, target: .part(5)), "最初に当たるのは、危険なコマンド（index 5）")
    }

    func testCommandsCountUnitsAndStandaloneCommandPermission() {
        let parts = base + [.permission(label: "コマンド", text: "git push"), .body("b"), .body("c")]
        let e = entries(parts, media: 1, options: 1, text: true)
        XCTAssertEqual(e.first(where: { $0.kind == .command })?.count, 1)
        XCTAssertEqual(e.first(where: { $0.kind == .command })?.target, .part(5), "unitsHeading が無ければ最初の当たる部品")
    }

    func testCommandTargetIsUnitsHeadingWhenPresent() {
        let parts = base + [.unitsHeading("コマンド一覧"), unit(1), unit(2), .body("b")]
        let e = entries(parts, media: 1, options: 1, text: true)
        XCTAssertEqual(e.first(where: { $0.kind == .command })?.target, .part(5))
        XCTAssertEqual(e.first(where: { $0.kind == .command })?.count, 2)
    }

    func testMediaEntryIsHiddenWhenThereIsNoMediaEvenIfTheMediaPartExists() {
        // 資料の部品（.media）は、資料が0件でもある。3種類（コマンド・選択肢・コメント）・8部品の質問で見る
        let parts = base + [unit(1), .body("b"), .body("c")]
        let e = entries(parts, media: 0, options: 1, text: true)
        XCTAssertEqual(e.map(\.kind), [.command, .options, .comment], "資料0 → 資料は出さない")
    }

    func testMediaEntryPointsAtTheMediaPart() {
        let parts = base + [unit(1), .body("b"), .body("c")]
        let e = entries(parts, media: 3, options: 1, text: true)
        XCTAssertEqual(e.first(where: { $0.kind == .media }), DecisionOutline.Entry(kind: .media, count: 3, target: .part(4)))
    }

    func testOptionsAndCommentPointAtTheirAnchors() {
        let parts = base + [unit(1), .body("b"), .body("c")]
        let e = entries(parts, media: 1, options: 2, text: true)
        XCTAssertEqual(e.first(where: { $0.kind == .options })?.target, .options)
        XCTAssertEqual(e.first(where: { $0.kind == .comment })?.target, .comment)
        XCTAssertNil(e.first(where: { $0.kind == .options })?.count, "選択肢は数を出さない")
    }

    func testNoCommentWithoutAllowText() {
        let parts = base + [unit(1), .body("b"), .body("c")]
        let e = entries(parts, media: 1, options: 1, text: false)
        XCTAssertNil(e.first(where: { $0.kind == .comment }))
    }
}
