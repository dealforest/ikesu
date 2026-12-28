import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuLink
import IkesuProtocol
import IkesuFeatures

/// 回答のバー（P10）の試験。固定・本文の末尾のどちらでも「回答する」が1つ。処理中は目立たせず、押すと理由が出る。
/// 高さは AnswerBar.pinHeight から作る（数字を直に書かない）。見る物は目印と、モデルの値と、知らせ。
@MainActor final class DecisionAnswerBarTests: XCTestCase {
    /// 判断待ちの1件を入れて、詳細を開いた状態のモデルを返す
    private func openedDetail() async throws -> (AppModel, World, FakeLink, DecisionDetailModel, VoiceModel) {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("A"))
        let item: JSONValue = .object([
            "id": .string("d0"), "title": .string("題 d0"), "notify": .bool(true),
            "options": .array([.object(["id": .string("o1"), "label": .string("L1")]),
                               .object(["id": .string("o2"), "label": .string("L2")])]),
            "allow_text": .bool(true), "multi_select": .bool(false), "media_items": .array([]),
            "location": .string("場所 d0"), "kind": .string("agent_prompt"),
            "locked": .bool(false), "offline_readonly": .bool(false),
        ])
        link.emit(.message(jmsg("snapshot", ["decisions": .array([item])])))
        try await waitFor { app.store.items.count == 1 }
        let panel = DecisionsPanelModel(app: app)
        panel.open(id: app.store.items[0].id)
        let detail = try XCTUnwrap(panel.detail)
        return (app, w, link, detail, VoiceModel(app: app))
    }

    /// 詳細の本文だけを、指定の高さ（見える高さ）と文字の大きさで窓に載せる
    private func mountBody(_ app: AppModel, _ detail: DecisionDetailModel, _ voice: VoiceModel,
                           height: Double, size: DynamicTypeSize = .large) throws -> UIWindow {
        // 安全域を外して載せる。見える高さ（高さから安全域を引いた物）が、枠の高さと同じになる
        try mountForTest(DecisionDetailView(app: app, detail: detail, voice: voice)
            .frame(width: 375, height: height)
            .ignoresSafeArea()
            .environment(\.dynamicTypeSize, size))
    }

    /// 識別子の部品の数（目印は、ボタンの背景に1つずつ付く）
    private func countOf(_ id: String, in window: UIWindow) -> Int {
        findMarks(id, in: window).count
    }

    // MARK: 固定と末尾: 「回答する」は1つ

    /// 枠の高さを変えて、回答のバーが固定に変わる枠の高さを二分探索で見つける（固定の判定は、見える高さ（枠から安全域などを引いた物）で決まる）。
    /// 固定 = 「回答する」の下端が枠の中にある（固定の時はバーが枠の下端に載る）。末尾の時は、本文の下にあって枠の外へ出る
    private func pinSwitchHeight(_ app: AppModel, _ detail: DecisionDetailModel, _ voice: VoiceModel) async throws -> Double {
        func pinned(_ h: Double) async throws -> Bool {
            let w = try mountBody(app, detail, voice, height: h)
            defer { w.isHidden = true }
            _ = await testMarkAppears("mark.decisions.answer", in: w)
            let frame = try XCTUnwrap(frameNow("mark.decisions.answer", in: w))
            return frame.maxY <= h
        }
        var low = 0.0, high = 3000.0   // low は末尾、high は固定、と決めて挟む
        let lowPinned = try await pinned(low)
        let highPinned = try await pinned(high)
        XCTAssertFalse(lowPinned, "対照: 枠が低い時は末尾")
        XCTAssertTrue(highPinned, "対照: 枠が高い時は固定")
        while high - low > 1 {
            let mid = (low + high) / 2
            if try await pinned(mid) { high = mid } else { low = mid }
        }
        return high
    }

    /// 固定と末尾の切り替えの前後（1pt）で、「回答する」と「あとで」は1つずつ。固定の時は枠の下端に載る
    func testOneAnswerAndOneLaterAroundThePinSwitch() async throws {
        let (app, _, _, detail, voice) = try await openedDetail()
        let switchAt = try await pinSwitchHeight(app, detail, voice)
        for (label, h, pinnedNow) in [("末尾", switchAt - 1, false), ("固定", switchAt, true)] {
            let w = try mountBody(app, detail, voice, height: h)
            defer { w.isHidden = true }
            _ = await testMarkAppears("mark.decisions.answer", in: w)
            XCTAssertEqual(countOf("mark.decisions.answer", in: w), 1, "\(label): 回答するは1つ")
            XCTAssertEqual(countOf("mark.decisions.later", in: w), 1, "\(label): あとでは1つ")
            if pinnedNow {
                let answer = try XCTUnwrap(frameNow("mark.decisions.answer", in: w))
                XCTAssertGreaterThan(answer.maxY, h - 120, "固定の回答するは、枠の下端に載る（maxY \(answer.maxY)、枠 \(h)）")
            }
        }
    }

    // MARK: 処理中: 目立たせない。押すと理由が出る

    /// 目立つ状態は「押せて、処理中でない」時だけ。表で3つの状態を確かめる
    func testEmphasisOnlyWhenAnswerableAndNotBusy() {
        XCTAssertTrue(DecisionDetailView.answerIsEmphasized(canAnswer: true, busy: false), "押せて処理中でない: 目立つ")
        XCTAssertFalse(DecisionDetailView.answerIsEmphasized(canAnswer: true, busy: true), "処理中（押せる）: 目立たせない")
        XCTAssertFalse(DecisionDetailView.answerIsEmphasized(canAnswer: false, busy: false), "押せない（送信中など）: 目立たせない")
        XCTAssertFalse(DecisionDetailView.answerIsEmphasized(canAnswer: false, busy: true), "押せないし処理中: 目立たせない")
    }

    /// 写真の読み込み中は、「回答する」は押せるままで、押すと「読み込み終わってから」の知らせが出る（黙って止まらない）
    func testBusyAnswerIsPressableAndShowsTheReason() async throws {
        let (app, _, _, detail, voice) = try await openedDetail()
        let window = try mountBody(app, detail, voice, height: AnswerBar.pinHeight)
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.decisions.answer", in: window)
        // 読み込みを、わざと終わらせない（待つ間の状態を作る）
        var finish: (() -> Void)?
        let loading = Task { @MainActor in
            await detail.addAttachment(load: { await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in finish = { c.resume(returning: nil) } } })
        }
        defer { finish?(); loading.cancel() }
        _ = await settle { detail.attachmentLoading }
        XCTAssertTrue(detail.attachmentLoading, "対照: 読み込み中")
        XCTAssertTrue(detail.canAnswer, "読み込み中も、押せる（押せなくはしない）")
        // 目印と重なる UIControl（押せる部品）を探して、押す操作を送る
        let mark = try XCTUnwrap(findMarks("mark.decisions.answer", in: window).first)
        let markFrame = mark.convert(mark.bounds, to: window)
        // 「回答する」の目印と同じ場所にある、押せる部品（ラベルで見つからない時も、場所で見つける）
        let markScreen = mark.accessibilityFrame
        let elements = allAccessibilityElements(in: window).filter { $0.accessibilityFrame.intersects(markScreen) && $0.accessibilityTraits.contains(.button) }
        XCTAssertFalse(elements.isEmpty, "「回答する」の押せる部品がある（目印 \(markFrame)、画面 \(markScreen)）")
        var pressed = false
        for element in elements where !pressed { pressed = element.accessibilityActivate() }
        XCTAssertTrue(pressed, "押せた")
        let toast = await settle { app.ui.toast == "写真を読み込み終わってから送ってください" }
        XCTAssertTrue(toast, "押すと理由の知らせが出る（今の文）")
    }

    // MARK: 大きさ: 44pt 以上（標準と最大の文字）

    /// 押せる大きさ: 「回答する」と「あとで」の枠を含めた高さが、下限（leastTouch）以上・46 以下。上の端と下の端は、そろう（1pt 以内）。
    /// 固定（glass）と末尾（bordered）、標準の文字と最大の文字、の4つの形で測る
    func testBothButtonsTouchSizeAndAlignedInEveryShape() async throws {
        let (app, _, _, detail, voice) = try await openedDetail()
        let switchAt = try await pinSwitchHeight(app, detail, voice)
        for size in [DynamicTypeSize.large, .accessibility5] {
            for (label, h) in [("末尾", switchAt - 1), ("固定", switchAt)] {
                let w = try mountBody(app, detail, voice, height: h, size: size)
                defer { w.isHidden = true }
                _ = await testMarkAppears("mark.decisions.answer", in: w)
                _ = await testMarkAppears("mark.decisions.later", in: w)
                let answer = try XCTUnwrap(frameNow("mark.decisions.answer", in: w))
                let later = try XCTUnwrap(frameNow("mark.decisions.later", in: w))
                let shape = "\(size) \(label)"
                XCTAssertGreaterThanOrEqual(answer.height, leastTouch, "\(shape): 回答するの高さ")
                XCTAssertGreaterThanOrEqual(later.height, leastTouch, "\(shape): あとでの高さ")
                // 文字の部分（題）の高さは、枠の余白を足すと下限になる（TouchTarget の下限 30 = 44 − 枠 14）。外側の frame では、ここは変わらない
                let answerLabel = try XCTUnwrap(frameNow("mark.decisions.answer.label", in: w))
                let laterLabel = try XCTUnwrap(frameNow("mark.decisions.later.label", in: w))
                XCTAssertGreaterThanOrEqual(answerLabel.height, 44 - 14, "\(shape): 回答するの題の高さ（枠の余白を除いた下限）")
                XCTAssertGreaterThanOrEqual(laterLabel.height, 44 - 14, "\(shape): あとでの題の高さ（枠の余白を除いた下限）")
                if size == .large {
                    // 標準の文字: 横に並ぶ。大きさは 46 以下、上の端と下の端は 1pt 以内でそろう
                    XCTAssertLessThanOrEqual(answer.height, 46, "\(shape): 回答するは大きすぎない")
                    XCTAssertLessThanOrEqual(later.height, 46, "\(shape): あとでは大きすぎない")
                    XCTAssertLessThanOrEqual(abs(answer.minY - later.minY), 1, "\(shape): 上の端がそろう")
                    XCTAssertLessThanOrEqual(abs(answer.maxY - later.maxY), 1, "\(shape): 下の端がそろう")
                } else {
                    // 最大の文字: 縦に並ぶ（あとでの上の端が、回答するの下の端より下）。大きさは文字に従う
                    XCTAssertGreaterThanOrEqual(later.minY, answer.maxY - 1, "\(shape): 縦に並ぶ")
                }
            }
        }
    }

    /// 窓の中の、すべてのアクセシビリティの部品（木をたどる。SwiftUI のボタンはここに出る）
    private func allAccessibilityElements(in window: UIView) -> [NSObject] {
        var found: [NSObject] = []
        var stack: [NSObject] = [window]
        var seen = Set<ObjectIdentifier>()
        while let object = stack.popLast() {
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            found.append(object)
            stack.append(contentsOf: (object as? UIView)?.subviews ?? [])
            stack.append(contentsOf: object.accessibilityElements?.compactMap { $0 as? NSObject } ?? [])
        }
        return found
    }

    private func frameNow(_ id: String, in window: UIWindow) -> CGRect? {
        guard let mark = findMarks(id, in: window).first else { return nil }
        return mark.convert(mark.bounds, to: window)
    }
}


extension DecisionAnswerBarTests {
    /// 写真（P10 の比べ用）。環境変数 IKESU_SHOT_DIR が有る時だけ書く（無ければ飛ばす）。暗い表示で、iPhone・iPad を別の場所へ。
    /// 写真の代わりの小さい PNG（読み込みを成功させる）
    fileprivate static func tinyPNG() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { ctx in
            UIColor.red.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
    }

    func testP10AnswerBarShots() async throws {
        guard let root = ProcessInfo.processInfo.environment["IKESU_SHOT_DIR"] else {
            throw XCTSkip("IKESU_SHOT_DIR が無い（写真は、流す時だけ書く）")
        }
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let dir = URL(fileURLWithPath: root).appendingPathComponent(device)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let (app, _, _, detail, voice) = try await openedDetail()
        let switchAt = try await pinSwitchHeight(app, detail, voice)
        func snap(_ window: UIWindow, _ name: String) {
            window.overrideUserInterfaceStyle = .dark
            window.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            try? image.pngData()?.write(to: dir.appendingPathComponent("\(name).png"))
        }
        // 固定・before（まだ選んでいない）
        let before = try mountBody(app, detail, voice, height: switchAt)
        _ = await testMarkAppears("mark.decisions.answer", in: before)
        snap(before, "pinned-before")
        before.isHidden = true
        // 固定・after（選んだ）
        detail.toggle(option: "o1")
        let after = try mountBody(app, detail, voice, height: switchAt)
        _ = await testMarkAppears("mark.decisions.summary", in: after)
        snap(after, "pinned-after")
        // 固定・処理中（写真の読み込みを終わらせない）
        var finish: (() -> Void)?
        let loading = Task { @MainActor in
            await detail.addAttachment(load: { await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in finish = { c.resume(returning: DecisionAnswerBarTests.tinyPNG()) } } })
        }
        _ = await settle { detail.attachmentLoading }
        snap(after, "pinned-processing")
        finish?()
        _ = await settle { !detail.attachmentLoading }   // 読み込みが終わってから送る（途中では送らない）
        after.isHidden = true
        // 固定・押せない（送信中）
        detail.answer(voiceBusy: false)
        let sending = try mountBody(app, detail, voice, height: switchAt)
        _ = await testMarkAppears("mark.decisions.answer", in: sending)
        _ = await settle { !detail.canAnswer }
        snap(sending, "pinned-sending")
        sending.isHidden = true
        // 末尾（固定しない）と、最大の文字（固定しない・大きい文字）
        let unpinned = try mountBody(app, detail, voice, height: switchAt - 1)
        _ = await testMarkAppears("mark.decisions.answer", in: unpinned)
        snap(unpinned, "unpinned-sending")
        unpinned.isHidden = true
    }
}
