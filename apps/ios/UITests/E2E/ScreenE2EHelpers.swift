import XCTest

/// 相手（PC・中継）の様子を見る命令の失敗
struct ObservationFailure: Error { let command: [String] }

/// 画面のシナリオ（S6・S7・S8・S9・S10・S12）が共有する道具。部品を探す element・decisionRow は E2EHelpers.swift の物を使う。
extension E2ECase {
    /// 入力欄の案内が「切れている間」の文
    static let disconnectedHint = "再接続中（送信できません）"

    /// PC の HOME のファイルを読む。nil は「ファイルが無い」だけ（終わりの値 44）。
    /// ほかの失敗（相手と話せない・読めない）は、「送られていない」と取り違えないように、その場で試験を落とす
    func pcText(_ pc: String, _ path: String, file: StaticString = #filePath, line: UInt = #line) -> String? {
        do {
            let r = try bridge.run(["read", pc, path])
            if r.rc == 0 { return r.out }
            if r.rc != 44 { XCTFail("PC \(pc) の \(path) を読めない（終了 \(r.rc)）: \(r.err)", file: file, line: line) }
        } catch {
            XCTFail("PC \(pc) の \(path) を読む命令が終わらない: \(error)", file: file, line: line)
        }
        return nil
    }

    /// 相手の見張りの命令を流し、出力を返す。失敗したら試験を止める（前後とも失敗して「変わっていない」になるのを防ぐ）
    func observe(_ args: String..., file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let r = try bridge.run(args)
        guard r.rc == 0 else {
            XCTFail("相手の様子を見られない（\(args.joined(separator: " "))、終了 \(r.rc)）: \(r.err)", file: file, line: line)
            throw ObservationFailure(command: args)
        }
        return r.out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 数を返す命令（screen-opens・relay-requests・http-requests）の値。数でなければ試験を止める
    func observeCount(_ args: String..., file: StaticString = #filePath, line: UInt = #line) throws -> Int {
        let r = try bridge.run(args)
        guard r.rc == 0, let n = Int(r.out.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            XCTFail("相手の数を読めない（\(args.joined(separator: " "))、終了 \(r.rc)）: [\(r.out)] \(r.err)", file: file, line: line)
            throw ObservationFailure(command: args)
        }
        return n
    }

    /// 向きが決まるまで待つ（縦は幅 < 高さ、横は幅 > 高さ。画面の入れ物 root.content の大きさで見る）
    func waitForOrientation(_ app: XCUIApplication, landscape: Bool) -> Bool {
        let root = element(app, "root.content")
        return waitUntil(within: 20) {
            root.exists && (landscape ? root.frame.width > root.frame.height : root.frame.width < root.frame.height)
        }
    }

    /// 差し込み口の認証の記録の行数（HookSigner が署名を求められるたびに1行足す）
    func biometryCount() -> Int {
        let file = Fixtures(bridge: bridge, directory: e2eDirectory).hooksDirectory.appendingPathComponent("biometry.log")
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").count
    }

    /// 入力欄の値を空にする。caret を文の末尾へ送る（右の端を押す）から、画面のキーボードの削除で1字ずつ消す。空になるまで（空の欄の削除は何もしない）
    func clearInput(_ app: XCUIApplication) {
        let input = element(app, "screen.input")
        input.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
        let delete = app.keyboards.keys["delete"]
        for _ in 0..<40 {
            let value = (input.value as? String) ?? ""
            if value.isEmpty || value == sendablePlaceholder { return }
            if delete.exists { delete.tap() } else { input.typeText(XCUIKeyboardKey.delete.rawValue) }
        }
    }

    /// パネルを閉じる（詳細 → 一覧 → 閉じる）。閉じたことは、端末の ベル が押せて、戻る が無いことで見る
    func closeDecisionPanel(_ app: XCUIApplication) {
        element(app, "decisions.back").tap()  // 詳細 → 一覧
        XCTAssertTrue(element(app, "decisions.count").waitForExistence(timeout: 10), "一覧の件数（decisions.count）が出ない")
        element(app, "decisions.back").tap()  // 一覧 → 閉じる
        let bell = element(app, "screen.bell")
        XCTAssertTrue(waitUntil(within: 10) { bell.isHittable && !element(app, "decisions.back").exists }, "パネルが閉じない")
    }
}
