import XCTest
@testable import IkesuFeatures

/// 外付けキーを PC へ送るかの値の試験。見る場面（L1〜L15）ごとに「値 → 期待」を書く。
/// 通し方は、画面と同じ: OverlayHost.resolve → KeyGate.stops → KeyGate.sends。期待値は表から手で写した物（式を写さない）。
final class KeyGateTests: XCTestCase {
    /// 画面の値。省いたものは false（操作できる・端末を選んでいる、だけ true）
    private struct Shown {
        var settings = false
        var picker = false
        var decisions = false
        var compact = false
        var sheet = false          // PC の画面の短いシート（4つ）・📎 の選択
        var viewer = false
        var pickPending = false    // 選ぶ依頼を預かってから、選ぶ画面を出すまで
        var popup = false          // PC の帯の長押しで出す、小さな一覧
        var operable = true
        var chosen = true
    }

    /// 値を入れて、PC へ送るか
    private func sends(_ s: Shown) -> Bool {
        let host = OverlayHost.resolve(showSettings: s.settings, pickerShown: s.picker, showDecisions: s.decisions,
                                       compactWidth: s.compact, screenSheet: s.sheet)
        let stops = KeyGate.stops(overlayHost: host, viewerHasContent: s.viewer, pickPending: s.pickPending, popupShown: s.popup)
        return KeyGate.sends(screenOperable: s.operable, stops: stops, terminalChosen: s.chosen)
    }

    /// L1: 何も出ていない・端末を選んでいる → 送る
    func testL1NothingShownAndTerminalChosenSends() {
        XCTAssertTrue(sends(Shown()))
    }

    /// L16: PC の小さな一覧が出ている → 止める（外付けキーの文字を、裏の PC へ送らない）。閉じれば送る
    func testL16PopupStopsAndClosingSendsAgain() {
        XCTAssertFalse(sends(Shown(popup: true)))
        XCTAssertTrue(sends(Shown()))
    }

    /// L2: 設定が出ている → 止める（ほかの値が何でも）
    func testL2SettingsStops() {
        XCTAssertFalse(sends(Shown(settings: true)))
        XCTAssertFalse(sends(Shown(settings: true, decisions: true, compact: true, sheet: true, viewer: true)))
    }

    /// L3: 狭い幅のパネルが出ている → 止める。広い幅なら並んでいるので、送る（L12）
    func testL3NarrowPanelStops() {
        XCTAssertFalse(sends(Shown(decisions: true, compact: true)))
        XCTAssertTrue(sends(Shown(decisions: true, compact: false)))
    }

    /// L4: PC の画面の短いシート（ikesu のメニュー・ダイアログ、長押し、ペインの文字、PC 名の一覧）→ 止める
    func testL4ShortSheetStops() {
        XCTAssertFalse(sends(Shown(sheet: true)))
    }

    /// L5: 📎 の選択が出ている → 止める（値は L4 と同じ screenSheet。区別は窓の試験で見る）
    func testL5AttachSheetStops() {
        XCTAssertFalse(sends(Shown(sheet: true)))
    }

    /// L6: 📎 を閉じてから、選ぶ画面が出るまで（pickPending だけ）→ 止める。
    func testL6PickPendingStops() {
        XCTAssertFalse(sends(Shown(pickPending: true)), "選ぶ依頼を預かっている間は、送らない")
    }

    /// L7: 写真・書類を選ぶ画面が出ている → 止める。狭い幅のパネルの添付（.waiting）も止める
    func testL7PickerStops() {
        XCTAssertFalse(sends(Shown(picker: true)))
        XCTAssertFalse(sends(Shown(picker: true, decisions: true, compact: true)), "パネルの中の添付を選んでいる間も止める")
    }

    /// L8: ビューア（ルートの上・設定の上・パネルの上）→ 止める
    func testL8ViewerStops() {
        XCTAssertFalse(sends(Shown(viewer: true)))
        XCTAssertFalse(sends(Shown(settings: true, viewer: true)))
        XCTAssertFalse(sends(Shown(decisions: true, compact: true, viewer: true)))
    }

    /// L9: 交代（長押し → ikesu のメニュー、メニュー → ダイアログ、パネル → 設定）。
    /// 交代の前・後の値は止める。途中の値（シートが無い瞬間）は、式の上では送るので、窓の試験で実際に届くかを見る
    func testL9TransitionValues() {
        XCTAssertFalse(sends(Shown(sheet: true)), "長押しのメニューが出ている")
        XCTAssertFalse(sends(Shown(sheet: true)), "ikesu のメニューが出ている")
        XCTAssertFalse(sends(Shown(decisions: true, compact: true)), "狭い幅のパネルが出ている")
        XCTAssertFalse(sends(Shown(settings: true)), "交代の後: 設定")
        // 途中の値（シートが無い瞬間）。式の上では送る。窓の試験で、実際に届くかを確かめる
        XCTAssertTrue(sends(Shown()), "候補: 交代の途中（シートが無い瞬間）は式の上では送る")
    }

    /// L10 は閉じる途中の値（閉じ始めに false になる）。値の試験では見られないので、窓の試験と E2E で確かめる（ここには置かない）

    /// L11 は押し続けの停止（画面のキーの処理と、外付けのリピート）。値の試験では見られないので、窓の試験で確かめる

    /// L12: 広い幅でパネルが並ぶ・端末を選んでいる → 送る
    func testL12WidePanelBesideTerminalSends() {
        XCTAssertTrue(sends(Shown(decisions: true, compact: false)))
    }

    /// L13: 端末を選んでいない（コメントの欄などを編集中・編集をやめた直後）→ 送らない
    func testL13NotChosenDoesNotSend() {
        XCTAssertFalse(sends(Shown(decisions: true, compact: false, chosen: false)))
        XCTAssertFalse(sends(Shown(chosen: false)))
    }

    /// L14: 幅が変わる（狭い ⇄ 広い。パネル・詳細を出したまま）→ 狭いは止める、広いは端末を選んでいれば送る
    func testL14WidthChangeFlipsWithTheWidth() {
        XCTAssertFalse(sends(Shown(decisions: true, compact: true)))
        XCTAssertTrue(sends(Shown(decisions: true, compact: false)))
    }

    /// 画面が操作できない間は、端末を選んでいても送らない（送り先が無い・鍵がかかっている）
    func testNotOperableDoesNotSend() {
        XCTAssertFalse(sends(Shown(operable: false)))
    }

    /// 読み上げの文（U13 の b）: 送る時は「外付けキーの送り先は PC 名」、送らない時は同じ「端末への直接入力はオフ」。3つの値の8通りで見る
    func testSpokenLabelNamesTheTargetWithoutTheArrow() {
        for operable in [false, true] {
            for stops in [false, true] {
                for chosen in [false, true] {
                    let sends = KeyGate.sends(screenOperable: operable, stops: stops, terminalChosen: chosen)
                    let spoken = KeyGate.spokenLabel(sends: sends, machineName: "自宅Mac")
                    if sends {
                        XCTAssertEqual(spoken, "外付けキーの送り先は 自宅Mac", "operable=\(operable) stops=\(stops) chosen=\(chosen)")
                    } else {
                        XCTAssertEqual(spoken, "端末への直接入力はオフ", "operable=\(operable) stops=\(stops) chosen=\(chosen)")
                    }
                    XCTAssertFalse(spoken.contains("→"), "読み上げに矢印を入れない")
                }
            }
        }
    }

    /// 出す文（U13 の b）: 送る時は PC 名、送らない時は「端末への直接入力はオフ」。3つの値の8通りで見る
    func testLabelIsTheMachineNameExactlyWhenKeysSendAndOffOtherwise() {
        for operable in [false, true] {
            for stops in [false, true] {
                for chosen in [false, true] {
                    let sends = KeyGate.sends(screenOperable: operable, stops: stops, terminalChosen: chosen)
                    let label = KeyGate.label(sends: sends, machineName: "自宅Mac")
                    if sends {
                        XCTAssertEqual(label, "外付けキー → 自宅Mac", "operable=\(operable) stops=\(stops) chosen=\(chosen)")
                    } else {
                        XCTAssertEqual(label, "端末への直接入力はオフ", "operable=\(operable) stops=\(stops) chosen=\(chosen)")
                    }
                }
            }
        }
    }

    /// 送るのは、操作できて・止める間でなくて・端末を選んでいる時だけ（8通りのうち1通りだけ true）
    func testOnlyTheOperableUnstoppedChosenCombinationSends() {
        var sending: [String] = []
        for operable in [false, true] {
            for stops in [false, true] {
                for chosen in [false, true] where KeyGate.sends(screenOperable: operable, stops: stops, terminalChosen: chosen) {
                    sending.append("\(operable)/\(stops)/\(chosen)")
                }
            }
        }
        XCTAssertEqual(sending, ["true/false/true"])
    }
}
