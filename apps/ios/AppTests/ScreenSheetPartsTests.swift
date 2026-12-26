import XCTest
import SwiftUI
import PhotosUI
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink

/// PC の画面の、シートの出し方の判断・待ち・送っている間と保存の帯の文（ScreenSheetParts.swift）
@MainActor final class ScreenSheetPartsTests: XCTestCase {
    private let target = SendTarget(source: "a", generation: 1, screenId: 1, openToken: 1)

    // MARK: 短いシートの出し方（全部の組み合わせ）

    /// 前に何も無い時だけ、出し物（ShortSheet の5通り）をそのまま返す。1つでも前にあれば、どれも出さない
    func testShortSheetGateCombinations() {
        let sheets: [ShortSheet?] = [nil, .native, .longPress, .paneText, .machines]
        for bits in 0..<16 {
            let settings = bits & 1 != 0, narrow = bits & 2 != 0, attach = bits & 4 != 0, picker = bits & 8 != 0
            let anyBefore = settings || narrow || attach || picker
            for sheet in sheets {
                let got = ScreenSheetGate.visible(sheet, settings: settings, narrowPanel: narrow, attach: attach, picker: picker)
                if anyBefore {
                    XCTAssertNil(got, "前にある（settings \(settings), narrow \(narrow), attach \(attach), picker \(picker)）時は出さない")
                } else {
                    XCTAssertEqual(got, sheet, "前に何も無ければ、そのまま出す")
                }
            }
        }
    }

    // MARK: 待ち（選ぶ画面を出す順）

    func testPickWaitsWhileAnyEarlierSheetIsOnScreen() {
        let w = PickWaitState()
        XCTAssertFalse(w.mustWait(modelShown: false), "（前提）何も無ければ待たない")
        w.sheetOnScreen = true
        XCTAssertTrue(w.mustWait(modelShown: false), "シートが画面に残っている間は、待つ（モデルの値が消えていても）")
        w.sheetOnScreen = false
        XCTAssertTrue(w.mustWait(modelShown: true), "モデルの値が出ていれば、待つ")
        w.attachShown = true
        XCTAssertTrue(w.mustWait(modelShown: false), "📎 の選択が出ている間は、待つ")
    }

    /// 閉じ終わるまで依頼を取り出さない。閉じたら、送り先を確かめて取り出す
    func testTakeReadyOnlyAfterEverythingClosed() {
        let w = PickWaitState()
        w.hold(PendingPick(kind: .sendPhoto, target: target))
        w.sheetOnScreen = true
        XCTAssertNil(w.takeReady(modelShown: false, frontTaken: false, confirm: { _ in true }), "まだ画面に残っている間は、取り出さない")
        XCTAssertNotNil(w.pending, "取り出さない依頼は残す")
        w.sheetOnScreen = false
        let ready = w.takeReady(modelShown: false, frontTaken: false, confirm: { $0 == self.target })
        XCTAssertEqual(ready, PendingPick(kind: .sendPhoto, target: target), "閉じ終わったら、固定した送り先で取り出す")
        XCTAssertNil(w.pending, "取り出したら残さない")
    }

    /// 送り先が無効なら、選ぶ画面は出さない（取り出さず、依頼も残さない）
    func testTakeReadyDropsInvalidTarget() {
        let w = PickWaitState()
        w.hold(PendingPick(kind: .sendDocument, target: target))
        var asked: SendTarget?
        let ready = w.takeReady(modelShown: false, frontTaken: false, confirm: { asked = $0; return false })
        XCTAssertNil(ready, "送り先が無効なら、選ぶ画面を出さない")
        XCTAssertEqual(asked, target, "確認は、固定した送り先に対して行う")
        XCTAssertNil(w.pending, "無効な依頼は捨てる")
    }

    /// 待っている間に設定・狭い幅のパネルが前に来たら、依頼を捨てる。送り先も確かめない（知らせを出さない）
    func testTakeReadyDropsThePickWhenAnotherScreenTookTheFront() {
        let w = PickWaitState()
        w.hold(PendingPick(kind: .sendPhoto, target: target))
        var asked = false
        XCTAssertNil(w.takeReady(modelShown: false, frontTaken: true, confirm: { _ in asked = true; return true }))
        XCTAssertNil(w.pending, "後から急に選ぶ画面が出ないように、残さない")
        XCTAssertFalse(asked)
    }

    /// 裏へ回ったら、待たせている依頼と 📎 の選択を捨てる
    func testBackgroundDropsHeldPickAndAttach() {
        let w = PickWaitState()
        w.hold(PendingPick(kind: .sendPhoto, target: target))
        w.attachShown = true
        w.phaseChanged(to: .background)
        XCTAssertNil(w.pending)
        XCTAssertFalse(w.attachShown)
        XCTAssertNil(w.takeReady(modelShown: false, frontTaken: false, confirm: { _ in true }), "裏から戻っても、古い依頼は出ない")
    }

    /// 前面に戻る・動くだけの場面の変化では、待たせている依頼は残す（裏へ回った時だけ捨てる）
    func testPhaseChangeOtherThanBackgroundKeepsHeldPick() {
        let w = PickWaitState()
        w.hold(PendingPick(kind: .sendDocument, target: target))
        w.attachShown = true
        w.phaseChanged(to: .inactive)
        w.phaseChanged(to: .active)
        XCTAssertNotNil(w.pending, "裏へ回っていない変化では、依頼を捨てない")
        XCTAssertTrue(w.attachShown)
    }

    // MARK: 送っている間の文

    func testFileProgressTextsMatchDesign() {
        XCTAssertEqual(FileProgressLine.text(for: .loading(name: "a.jpg")), "「a.jpg」を読み込んでいます…")
        XCTAssertEqual(FileProgressLine.text(for: .waitingOpen(name: "a.jpg")), "画面が開いたら「a.jpg」を送ります…")
        XCTAssertEqual(FileProgressLine.text(for: .sending(name: "a.jpg")), "「a.jpg」を送っています…")
    }
}
