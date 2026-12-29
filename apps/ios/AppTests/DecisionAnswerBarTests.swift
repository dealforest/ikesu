import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuLink
import IkesuProtocol
import IkesuFeatures

/// 回答のバー（P10）の試験。固定と本文の末尾のどちらでも「回答する」は1つ。目立つかは、目印の値で見る。
/// 枠の高さは AnswerBar.pinHeight から作る（数字を直に書かない）。枠 = 見えている高さ（DetailHost は安全域を外す）。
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

    /// 固定と末尾の境目の両側。枠の高さ pinHeight − 1 は末尾、pinHeight は固定（AnswerBar.pinned の「以上」）
    private var shapes: [(name: String, height: CGFloat, pinned: Bool)] {
        let pin = CGFloat(AnswerBar.pinHeight)
        return [("末尾", pin - 1, false), ("固定", pin, true)]
    }

    /// 詳細の本文を、枠（見えている高さ）と文字の大きさで窓に載せる
    private func mountBody(_ app: AppModel, _ detail: DecisionDetailModel, _ voice: VoiceModel,
                           height: CGFloat, size: DynamicTypeSize = .large, width: CGFloat = 375) throws -> UIWindow {
        try mountForTest(DetailHost(box: HeightBox(height: height), width: width,
            content: DecisionDetailView(app: app, detail: detail, voice: voice))
            .environment(\.dynamicTypeSize, size))
    }

    /// 固定かどうか。固定のバーの中にだけ、選んだ内容の1行（summary）がある
    private func isPinned(_ window: UIWindow) -> Bool {
        findMarks("mark.decisions.summary", in: window).count == 1
    }

    /// 「回答する」が目立つか。目印の値（1 = 目立つ、0 = 目立たない）
    private func strongValue(_ window: UIWindow) -> String? {
        findMarks("mark.decisions.answer.strong", in: window).first?.accessibilityLabel
    }

    /// 識別子の部品の数（目印は、ボタンの背景に1つずつ付く）
    private func countOf(_ id: String, in window: UIWindow) -> Int {
        findMarks(id, in: window).count
    }

    private func frameNow(_ id: String, in window: UIWindow) -> CGRect? {
        guard let mark = findMarks(id, in: window).first else { return nil }
        return mark.convert(mark.bounds, to: window)
    }

    /// 処理中（読み込み・録音）の共通の確かめ: 目立たない・押せる・押すと理由の知らせが出る・送っていない
    private func assertBusyIsPlainPressableAndExplained(_ window: UIWindow, _ shape: String, app: AppModel, link: FakeLink, detail: DecisionDetailModel, reason: String) async {
        let plain = await settle { strongValue(window) == "0" }   // 画面が描き直されるまで、目印の値を待つ
        XCTAssertTrue(plain, "\(shape): 処理中は目立たせない")
        let pressed = await testPress("decisions.answer", in: window)
        XCTAssertTrue(pressed, "\(shape): 処理中でも押せる（押せなくはしない）")
        let explained = await settle { app.ui.toast == reason }
        XCTAssertTrue(explained, "\(shape): 押すと理由が出る（今の文: \(reason)）")
        XCTAssertEqual(link.sent.filter { $0.string("type") == "answer" }.count, 0, "\(shape): 処理中は送らない")
        XCTAssertEqual(detail.status, .idle, "\(shape): 詳細の状態も、送った後にはならない（守りの確かめ）")
    }

    // MARK: 固定と末尾: 「回答する」「あとで」は1つずつ

    /// 固定と末尾の切り替えの前後（1pt）で、「回答する」と「あとで」は1つずつ。固定の時だけ、選んだ内容の行が出て、「回答する」は枠の下端に載る
    func testOneAnswerAndOneLaterAroundThePinSwitch() async throws {
        let (app, _, _, detail, voice) = try await openedDetail()
        for shape in shapes {
            let window = try mountBody(app, detail, voice, height: shape.height)
            defer { window.isHidden = true }
            _ = await testMarkAppears("mark.decisions.answer", in: window)
            XCTAssertEqual(countOf("mark.decisions.answer", in: window), 1, "\(shape.name): 回答するは1つ")
            XCTAssertEqual(countOf("mark.decisions.later", in: window), 1, "\(shape.name): あとでは1つ")
            XCTAssertEqual(countOf("mark.decisions.remind", in: window), 1, "\(shape.name): 10分後は1つ")
            XCTAssertEqual(isPinned(window), shape.pinned, "\(shape.name): 固定かどうかは、枠の高さ（AnswerBar.pinHeight）で決まる")
            if shape.pinned {
                let answer = try XCTUnwrap(frameNow("mark.decisions.answer", in: window))
                let area = try XCTUnwrap(frameNow("test.area", in: window))   // 枠（窓の座標）
                XCTAssertGreaterThan(answer.maxY, area.maxY - 120, "固定の回答するは、枠の下端に載る（回答するの下端 \(answer.maxY)、枠の下端 \(area.maxY)）")
            }
        }
    }

    // MARK: 目立つか: 押せて処理中でない時だけ。値で見る

    /// 押せて処理中でない（待つ物が無い）時は、固定・末尾とも目立つ
    func testIdleAnswerIsEmphasizedInBothShapes() async throws {
        let (app, _, _, detail, voice) = try await openedDetail()
        for shape in shapes {
            let window = try mountBody(app, detail, voice, height: shape.height)
            defer { window.isHidden = true }
            _ = await testMarkAppears("mark.decisions.answer.strong", in: window)
            XCTAssertEqual(strongValue(window), "1", "\(shape.name): 押せて処理中でない時は目立つ")
        }
    }

    /// 写真の読み込み中: 目立たない・押せる・理由の知らせ・送信0（固定と末尾とも）
    func testPhotoLoadingIsPlainPressableExplainedAndNotSent() async throws {
        for shape in shapes {
            let (app, _, link, detail, voice) = try await openedDetail()
            let window = try mountBody(app, detail, voice, height: shape.height)
            defer { window.isHidden = true }
            _ = await testMarkAppears("mark.decisions.answer.strong", in: window)
            // 読み込みを、わざと終わらせない（待つ間の状態を作る）
            var finish: (() -> Void)?
            let loading = Task { @MainActor in
                await detail.addAttachment(load: { await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in finish = { c.resume(returning: nil) } } })
            }
            defer { finish?(); loading.cancel() }
            detail.toggle(option: "o1")   // 選んである（守りが無ければ、押した時に送れる状態）
            _ = await settle { detail.attachmentLoading }
            XCTAssertTrue(detail.attachmentLoading, "前提: 読み込み中")
            XCTAssertTrue(detail.canAnswer, "前提: 読み込み中も押せる")
            await assertBusyIsPlainPressableAndExplained(window, shape.name, app: app, link: link, detail: detail, reason: "写真を読み込み終わってから送ってください")
        }
    }

    /// コメントの録音中: 目立たない・押せる・理由の知らせ・送信0（固定と末尾とも）
    func testCommentRecordingIsPlainPressableExplainedAndNotSent() async throws {
        for shape in shapes {
            let (app, _, link, detail, voice) = try await openedDetail()
            let window = try mountBody(app, detail, voice, height: shape.height)
            defer { window.isHidden = true }
            _ = await testMarkAppears("mark.decisions.answer.strong", in: window)
            voice.startForComment(detail)
            defer { voice.cancel() }
            let recording = await settle { voice.state == .recording }
            XCTAssertTrue(recording, "前提: 録音が始まった")
            detail.toggle(option: "o1")   // 選んである（守りが無ければ、押した時に送れる状態）
            XCTAssertTrue(detail.canAnswer, "前提: 録音中も、選んであれば送れる状態")
            await assertBusyIsPlainPressableAndExplained(window, shape.name, app: app, link: link, detail: detail, reason: "話した内容を文字にし終わってから送ってください")
        }
    }

    /// 送信中（押せない）: 目立たない（固定と末尾とも）。送った後は、押せないので目立たせない
    func testSendingIsNotEmphasizedInBothShapes() async throws {
        for shape in shapes {
            let (app, _, _, detail, voice) = try await openedDetail()
            let window = try mountBody(app, detail, voice, height: shape.height)
            defer { window.isHidden = true }
            _ = await testMarkAppears("mark.decisions.answer.strong", in: window)
            XCTAssertEqual(strongValue(window), "1", "前提: 押せる時は目立つ")
            detail.toggle(option: "o1")
            detail.answer(voiceBusy: false)
            let sending = await settle { !detail.canAnswer }
            XCTAssertTrue(sending, "前提: 送信中（押せない）")
            let plain = await settle { strongValue(window) == "0" }   // 画面が描き直されるまで、目印の値を待つ
            XCTAssertTrue(plain, "\(shape.name): 送信中は目立たせない")
        }
    }

    // MARK: 同じ部品のまま変わる（作り直さない）

    /// 写真の読み込み中 → 終わる、の前後で、「回答する」の文字の部品（目印の View）は同じ物のまま。変わるのは目印の値だけ（作り直すと、押した分や読み上げの焦点が消える）
    func testLabelStaysTheSameViewAcrossLoadingInBothShapes() async throws {
        for shape in shapes {
            let (app, _, _, detail, voice) = try await openedDetail()
            let window = try mountBody(app, detail, voice, height: shape.height)
            defer { window.isHidden = true }
            let appeared = await testMarkAppears("mark.decisions.answer.label", in: window)
            let before = try XCTUnwrap(appeared)
            XCTAssertEqual(strongValue(window), "1", "\(shape.name): 前提: 目立つ")
            var finish: (() -> Void)?
            let loading = Task { @MainActor in
                await detail.addAttachment(load: { await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in finish = { c.resume(returning: nil) } } })
            }
            defer { finish?(); loading.cancel() }
            _ = await settle { detail.attachmentLoading }
            XCTAssertTrue(detail.attachmentLoading, "前提: 読み込み中")
            let plain = await settle { strongValue(window) == "0" }   // 目印の値が替わるまで待つ（比べるのは、その後）
            XCTAssertTrue(plain, "\(shape.name): 読み込み中は目立たせない")
            let during = try XCTUnwrap(findMarks("mark.decisions.answer.label", in: window).first)
            XCTAssertTrue(during === before, "\(shape.name): 読み込み中も、同じ文字の部品のまま")
            finish?()
            finish = nil   // 二度目の再開を防ぐ（defer の片付けと重ねない）
            _ = await settle { !detail.attachmentLoading }
            let emphasized = await settle { strongValue(window) == "1" }   // 目立つ値を待ってから比べる
            XCTAssertTrue(emphasized, "\(shape.name): 終わったら目立つ")
            let after = try XCTUnwrap(findMarks("mark.decisions.answer.label", in: window).first)
            XCTAssertTrue(after === before, "\(shape.name): 読み込みが終わっても、同じ文字の部品のまま")
        }
    }

    // MARK: 10分後（番号 7）。3つのボタンの置き方（V3）

    /// 「10分後」の予約を、本物の道（remindTapped → 準備 → 足す）で入れる。FakeReminders が答える
    private func setReminder(_ app: AppModel, _ w: World, _ detail: DecisionDetailModel) async throws {
        detail.remindTapped()
        let prepared = await settle { w.reminders.calls.contains("prepare") }
        XCTAssertTrue(prepared, "（前提）予約の準備を呼んだ")
        w.reminders.replyPrepare(0, .allowed(summaryOn: false))
        let added = await settle { w.reminders.calls.contains("add") }
        XCTAssertTrue(added, "（前提）予約を足した")
        w.reminders.replyAdd(0, true)
        let set = await settle { app.reminders.isSet(for: detail.decisionId) }
        XCTAssertTrue(set, "（前提）予約がある（時刻が出る）")
    }

    /// 目印の上にある UIScrollView を、末尾まで送る（本文の末尾のボタンを、窓の中へ出す）
    private func scrollToEnd(_ id: String, in window: UIWindow) async {
        guard let mark = await testMarkAppears(id, in: window) else { return }
        var view: UIView? = mark.superview
        while let v = view, !(v is UIScrollView) { view = v.superview }
        guard let scroll = view as? UIScrollView else { return }
        scroll.layoutIfNeeded()
        let bottom = max(0, scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height)
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: bottom), animated: false)
        scroll.layoutIfNeeded()
    }

    /// 3つのボタン（回答する・あとで・10分後）の枠（窓の座標）と、縦の位置の種類の数
    private func threeButtons(_ window: UIWindow) -> (frames: [CGRect], rows: Int)? {
        let ids = ["mark.decisions.answer", "mark.decisions.later", "mark.decisions.remind"]
        let frames = ids.compactMap { id in findMarks(id, in: window).first.map { $0.convert($0.bounds, to: window) } }
        guard frames.count == 3 else { return nil }
        var tops: [CGFloat] = []
        for f in frames where !tops.contains(where: { abs($0 - f.minY) < 2 }) { tops.append(f.minY) }
        return (frames, tops.count)
    }

    /// V3: 高さ（固定と末尾の境目の両側）× 幅（375・380）× 文字（.xxxLarge と .accessibility5）× 予約（無し・時刻がある）× 長い回答の文。
    /// 3つとも画面の中に入り、重ならない。縦の位置は、通常の文字で2種類まで（1行か、「回答する」の下に2つ）。最大の文字だけ、縦に3つ積んでもよい。
    func testV3ThreeButtonsFitAndDoNotOverlap() async throws {
        let sizes: [DynamicTypeSize] = [.xxxLarge, .accessibility5]
        for reserved in [false, true] {
            for size in sizes {
                for width in [CGFloat(375), CGFloat(380)] {
                    for shape in shapes {
                        let (app, w, _, detail, voice) = try await openedDetail()
                        detail.draft = Draft(options: ["o1", "o2"], text: String(repeating: "長い回答の文です。", count: 12), images: [])
                        if reserved { try await setReminder(app, w, detail) }
                        let window = try mountBody(app, detail, voice, height: shape.height, size: size, width: width)
                        defer { window.isHidden = true }
                        let label = "\(shape.name)・幅\(Int(width))・\(size)・予約\(reserved ? "あり" : "なし")"
                        let settled = await settle { self.threeButtons(window) != nil }
                        XCTAssertTrue(settled, "\(label): 3つのボタンが出ている")
                        // 固定しない時は、ボタンは本文の末尾にある。末尾まで送って、窓の中へ出す（人が見る形）
                        let pinnedNow = shape.pinned && size != .accessibility5   // 文字が大きいと固定しない（AnswerBar.pinned）
                        if !pinnedNow {
                            await scrollToEnd("mark.decisions.remind", in: window)
                            _ = await settle { self.threeButtons(window).map { $0.frames.allSatisfy { window.bounds.insetBy(dx: -0.5, dy: -0.5).contains($0) } } ?? false }
                        }
                        guard let result = threeButtons(window) else { continue }
                        let (frames, rows) = result
                        let area = window.bounds
                        for (i, f) in frames.enumerated() {
                            XCTAssertTrue(area.insetBy(dx: -0.5, dy: -0.5).contains(f), "\(label): ボタン\(i)が画面の中に入る（\(f) / 窓 \(area)）")
                        }
                        for i in 0..<frames.count {
                            for j in (i + 1)..<frames.count {
                                XCTAssertFalse(frames[i].intersects(frames[j]), "\(label): ボタン\(i)とボタン\(j)が重ならない（\(frames[i]) と \(frames[j])）")
                            }
                        }
                        XCTAssertLessThanOrEqual(rows, size == .xxxLarge ? 2 : 3, "\(label): 縦の位置は、通常の文字で2種類まで（最大の文字だけ3段）")
                        XCTAssertEqual(isPinned(window), pinnedNow, "\(label): 固定かどうかは、今の判定のまま（大きい文字は固定しない）")
                    }
                }
            }
        }
    }

    // MARK: U3: 回答の状態の1行（固定のバーと末尾の両方に、同じ部品）

    /// 送信中: 状態の1行（「PC の返事を待っています」）が、固定と末尾の両方に1つずつ出る。ボタンの題は「送信中」
    func testStatusLineWhileSendingInBothShapes() async throws {
        for shape in shapes {
            let (app, _, link, detail, voice) = try await openedDetail()
            let window = try mountBody(app, detail, voice, height: shape.height)
            defer { window.isHidden = true }
            _ = await testMarkAppears("mark.decisions.answer.strong", in: window)
            XCTAssertEqual(isPinned(window), shape.pinned, "\(shape.name): 形（前提。送る前に見る。選んだ内容の1行は送信中には出ない）")
            detail.toggle(option: "o1")
            detail.answer(voiceBusy: false)
            try await waitFor { link.sent.contains { $0.string("type") == "answer" } }
            let line = await testMarkAppears("mark.decisions.answerState", in: window)
            XCTAssertEqual(line?.accessibilityLabel, "PC の返事を待っています", "\(shape.name): 送信中の文")
            XCTAssertEqual(countOf("mark.decisions.answerState", in: window), 1, "\(shape.name): 状態の1行は1つ")
            XCTAssertEqual(detail.answerLabel, "送信中", "\(shape.name): ボタンの題は送信中")
        }
    }

    /// 失敗（下書きが残る）: 失敗の文・選んだ内容の1行・状態の1行（「書いた内容は残っています」）を、固定と末尾で見る（4通り）
    func testStatusLineAfterFailureWithDraftInBothShapes() async throws {
        for shape in shapes {
            let (app, _, link, detail, voice) = try await openedDetail()
            let window = try mountBody(app, detail, voice, height: shape.height)
            defer { window.isHidden = true }
            _ = await testMarkAppears("mark.decisions.answer.strong", in: window)
            detail.toggle(option: "o1")
            detail.answer(voiceBusy: false)
            try await waitFor { link.sent.contains { $0.string("type") == "answer" } }
            let sequence = try XCTUnwrap(link.sent.last { $0.string("type") == "answer" }?.string("sequence"))
            link.emit(.message(jmsg("answer_result", ["sequence": .string(sequence), "status": .string("failed"), "message": .string("PC が拒否しました")])))
            let failureMark = await testMarkAppears("mark.decisions.failure", in: window)
            XCTAssertNotNil(failureMark, "失敗の知らせが出ている")
            let line = await testMarkAppears("mark.decisions.answerState", in: window)
            XCTAssertEqual(line?.accessibilityLabel, "書いた内容は残っています", "\(shape.name): 下書きが残る時の文")
            let summary = await testMarkAppears("mark.decisions.summary", in: window)
            XCTAssertEqual(summary != nil, shape.pinned, "\(shape.name): 選んだ内容の1行は、固定の時だけ（前提の形）")
        }
    }

    /// 固定のバー全体の高さ: 送った後のバーが、選んだ内容がある時のバーより高くならない（バー全体の枠を比べる）
    func testBarIsNoTallerAfterSendingThanWithSelectionWhenPinned() async throws {
        let (app, _, link, detail, voice) = try await openedDetail()
        let window = try mountBody(app, detail, voice, height: CGFloat(AnswerBar.pinHeight))
        defer { window.isHidden = true }
        detail.toggle(option: "o1")
        let summaryMark = await testMarkAppears("mark.decisions.summary", in: window)
        _ = try XCTUnwrap(summaryMark)
        let before = try XCTUnwrap(frameNow("mark.decisions.answerBar", in: window))
        detail.answer(voiceBusy: false)
        try await waitFor { link.sent.contains { $0.string("type") == "answer" } }
        let answerStateMark = await testMarkAppears("mark.decisions.answerState", in: window)
        _ = try XCTUnwrap(answerStateMark)
        let after = try XCTUnwrap(frameNow("mark.decisions.answerBar", in: window))
        XCTAssertLessThanOrEqual(after.height, before.height + 0.5, "送った後のバーが、選んだ時より高くならない（選んだ時 \(before.height)、送った後 \(after.height)）")
    }

    /// 最大の文字: 状態の1行が折れても、2つのボタンは枠の中に入り、重ならない（末尾の形）
    func testStatusLineAtLargestTextKeepsButtonsInFrame() async throws {
        let (app, _, link, detail, voice) = try await openedDetail()
        let window = try mountBody(app, detail, voice, height: 900, size: .accessibility5)
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.decisions.answer.strong", in: window)
        detail.toggle(option: "o1")
        detail.answer(voiceBusy: false)
        try await waitFor { link.sent.contains { $0.string("type") == "answer" } }
        let answerStateMark = await testMarkAppears("mark.decisions.answerState", in: window)
        _ = try XCTUnwrap(answerStateMark, "状態の1行が出ている（末尾の形）")
        let line = try XCTUnwrap(frameNow("mark.decisions.answerState", in: window))
        let area = try XCTUnwrap(frameNow("test.area", in: window))
        let answer = try XCTUnwrap(frameNow("mark.decisions.answer", in: window))
        let later = try XCTUnwrap(frameNow("mark.decisions.later", in: window))
        XCTAssertLessThanOrEqual(line.maxY, min(answer.minY, later.minY) + 0.5, "状態の1行は、2つのボタンの上の端より上にある")
        // 末尾は本文の中（スクロールの中）にあるので、縦は比べない。横に切れず、重ならない事を見る
        XCTAssertGreaterThanOrEqual(answer.minX, area.minX - 0.5, "回答するが左で切れない")
        XCTAssertLessThanOrEqual(answer.maxX, area.maxX + 0.5, "回答するが右で切れない")
        XCTAssertGreaterThanOrEqual(later.minX, area.minX - 0.5, "あとでが左で切れない")
        XCTAssertLessThanOrEqual(later.maxX, area.maxX + 0.5, "あとでが右で切れない")
        XCTAssertFalse(answer.intersects(later), "2つのボタンは重ならない")
    }

    // MARK: 大きさ: 44pt 以上（標準と最大の文字）

    /// 押せる大きさ: 「回答する」と「あとで」の枠を含めた高さが、下限（leastTouch）以上・46 以下。上の端と下の端は、そろう（1pt 以内）。
    /// 標準の文字は、固定と末尾の両方。最大の文字は、固定しない（AnswerBar.pinned が false）ので、末尾だけ
    func testBothButtonsTouchSizeAndAlignedInEveryShape() async throws {
        let (app, _, _, detail, voice) = try await openedDetail()
        for size in [DynamicTypeSize.large, .accessibility5] {
            for shape in shapes {
                let expectPinned = shape.pinned && size != .accessibility5   // 最大の文字では固定しない
                let name = "\(size) \(expectPinned ? "固定" : "末尾")"
                let window = try mountBody(app, detail, voice, height: shape.height, size: size)
                defer { window.isHidden = true }
                _ = await testMarkAppears("mark.decisions.answer", in: window)
                _ = await testMarkAppears("mark.decisions.later", in: window)
                XCTAssertEqual(isPinned(window), expectPinned, "\(name): 固定かどうか")
                let answer = try XCTUnwrap(frameNow("mark.decisions.answer", in: window))
                let later = try XCTUnwrap(frameNow("mark.decisions.later", in: window))
                XCTAssertGreaterThanOrEqual(answer.height, leastTouch, "\(name): 回答するの高さ")
                XCTAssertGreaterThanOrEqual(later.height, leastTouch, "\(name): あとでの高さ")
                // 文字の部分の高さは、枠の余白を足すと下限になる（TouchTarget の下限 30 = 44 − 枠 14）。外側の frame では、ここは変わらない
                let answerLabel = try XCTUnwrap(frameNow("mark.decisions.answer.label", in: window))
                let laterLabel = try XCTUnwrap(frameNow("mark.decisions.later.label", in: window))
                XCTAssertGreaterThanOrEqual(answerLabel.height, 44 - 14, "\(name): 回答するの題の高さ（枠の余白を除いた下限）")
                XCTAssertGreaterThanOrEqual(laterLabel.height, 44 - 14, "\(name): あとでの題の高さ（枠の余白を除いた下限）")
                if size == .large {
                    // 標準の文字: 横に並ぶ。大きさは 46 以下、上の端と下の端は 1pt 以内でそろう
                    XCTAssertLessThanOrEqual(answer.height, 46, "\(name): 回答するは大きすぎない")
                    XCTAssertLessThanOrEqual(later.height, 46, "\(name): あとでは大きすぎない")
                    XCTAssertLessThanOrEqual(abs(answer.minY - later.minY), 1, "\(name): 上の端がそろう")
                    XCTAssertLessThanOrEqual(abs(answer.maxY - later.maxY), 1, "\(name): 下の端がそろう")
                } else {
                    // 最大の文字: 縦に並ぶ（あとでの上の端が、回答するの下の端より下）。大きさは文字に従う
                    XCTAssertGreaterThanOrEqual(later.minY, answer.maxY - 1, "\(name): 縦に並ぶ")
                }
            }
        }
    }
}
