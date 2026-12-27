import XCTest
import IkesuCore

// 認識の結果の区間から、見せる文字と、最後に渡す文字を作る試験（Mac で流す）。
final class VoiceTranscriptTests: XCTestCase {

    func testStartsEmpty() {
        let t = VoiceTranscript()
        XCTAssertEqual(t.confirmed, "")
        XCTAssertEqual(t.shown, "")
    }

    /// まだ変わる区間は、最後に届いた1つだけを見せる（確定の文字は変えない）
    func testVolatileShowsOnlyTheLatest() {
        var t = VoiceTranscript()
        XCTAssertTrue(t.apply(VoicePiece(text: "一", start: 0, end: 1, isFinal: false)))
        XCTAssertTrue(t.apply(VoicePiece(text: "二", start: 0, end: 1, isFinal: false)))
        XCTAssertTrue(t.apply(VoicePiece(text: "壱", start: 0, end: 1, isFinal: false)))
        XCTAssertEqual(t.shown, "壱")
        XCTAssertEqual(t.confirmed, "")
    }

    /// 確定した区間は、確定の文字に足され、まだ変わる文字は消える
    func testFinalizedAppendsAndClearsVolatile() {
        var t = VoiceTranscript()
        _ = t.apply(VoicePiece(text: "途中", start: 0, end: 1, isFinal: false))
        XCTAssertTrue(t.apply(VoicePiece(text: "今日は", start: 0, end: 1, isFinal: true)))
        XCTAssertEqual(t.confirmed, "今日は")
        XCTAssertEqual(t.shown, "今日は")
    }

    /// 確定した区間は、届いた順（時刻の順）につながる
    func testSeveralFinalizedSegmentsJoinInOrder() {
        var t = VoiceTranscript()
        XCTAssertTrue(t.apply(VoicePiece(text: "晴れ", start: 0, end: 1, isFinal: true)))
        XCTAssertTrue(t.apply(VoicePiece(text: "です", start: 1, end: 2, isFinal: true)))
        XCTAssertEqual(t.confirmed, "晴れです")
        XCTAssertEqual(t.shown, "晴れです")
    }

    /// 確定の後ろに、まだ変わる区間があれば、確定の後ろに見せる
    func testVolatileAfterFinalizedIsShownAfterConfirmed() {
        var t = VoiceTranscript()
        _ = t.apply(VoicePiece(text: "晴れ", start: 0, end: 1, isFinal: true))
        _ = t.apply(VoicePiece(text: "です", start: 1, end: 2, isFinal: false))
        XCTAssertEqual(t.confirmed, "晴れ")
        XCTAssertEqual(t.shown, "晴れです")
    }

    /// 確定の順が戻ったら（1〜2秒の後に 0〜1秒）、失敗にして、確定の文字は変えない
    func testFinalizedOutOfOrderIsRejected() {
        var t = VoiceTranscript()
        XCTAssertTrue(t.apply(VoicePiece(text: "二", start: 1, end: 2, isFinal: true)))
        XCTAssertFalse(t.apply(VoicePiece(text: "一", start: 0, end: 1, isFinal: true)))
        XCTAssertEqual(t.confirmed, "二")
    }

    /// 確定の区間が重なったら（0〜1秒の後に 0〜2秒）、失敗にする
    func testOverlappingFinalizedIsRejected() {
        var t = VoiceTranscript()
        XCTAssertTrue(t.apply(VoicePiece(text: "一", start: 0, end: 1, isFinal: true)))
        XCTAssertFalse(t.apply(VoicePiece(text: "一二", start: 0, end: 2, isFinal: true)))
        XCTAssertEqual(t.confirmed, "一")
    }

    /// 同じ確定の区間を二度届けたら、二度目は失敗にする（二重に足さない）
    func testSameFinalizedSegmentTwiceIsRejected() {
        var t = VoiceTranscript()
        let piece = VoicePiece(text: "一", start: 0, end: 1, isFinal: true)
        XCTAssertTrue(t.apply(piece))
        XCTAssertFalse(t.apply(piece))
        XCTAssertEqual(t.confirmed, "一")
    }

    /// 時刻が無い確定は、比べずに、届いた順に足す
    func testFinalizedWithoutTimesAppendsInArrivalOrder() {
        var t = VoiceTranscript()
        XCTAssertTrue(t.apply(VoicePiece(text: "あ", start: nil, end: nil, isFinal: true)))
        XCTAssertTrue(t.apply(VoicePiece(text: "い", start: nil, end: nil, isFinal: true)))
        XCTAssertEqual(t.confirmed, "あい")
    }

    /// 空の確定は、確定の文字を変えない（空白も足さない）
    func testEmptyFinalizedKeepsConfirmed() {
        var t = VoiceTranscript()
        _ = t.apply(VoicePiece(text: "晴れ", start: 0, end: 1, isFinal: true))
        XCTAssertTrue(t.apply(VoicePiece(text: "", start: 1, end: 2, isFinal: true)))
        XCTAssertEqual(t.confirmed, "晴れ")
        XCTAssertEqual(t.shown, "晴れ")
    }
}
