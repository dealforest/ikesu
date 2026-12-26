import XCTest
@testable import Ikesu
import IkesuFeatures

/// 重ねて出すもの（ビューア）を、どの場所から出すかの決まり（OverlayPresenter.presentsViewer）の試験。
/// 出す場所は、いつもちょうど1つ（OverlayHost の現在の値）。ほかの場所は、出さない。
@MainActor final class OverlayPlacementTests: XCTestCase {
    private let hosts: [OverlayHost] = [.root, .panel, .settings, .waiting]

    /// 今の場所と同じ置き場所だけが、中身があれば出す（3つ・4つの置き場所の全部の組み合わせ）
    func testOnlyTheCurrentHostPresentsAViewer() {
        for current in hosts {
            for host in hosts {
                for hasContent in [true, false] {
                    let shown = OverlayPresenter.presentsViewer(host: host, current: current, hasContent: hasContent)
                    let expected = host == current && hasContent
                    XCTAssertEqual(shown, expected, "host=\(host) current=\(current) hasContent=\(hasContent)")
                }
            }
        }
    }

    /// 中身が無いビューアは、どの場所からも出さない（開けなかった理由だけでも、中身があるとして扱う = viewer.hasContent の側で決まる）
    func testNothingToShowPresentsNothing() {
        for host in hosts {
            XCTAssertFalse(OverlayPresenter.presentsViewer(host: host, current: host, hasContent: false))
        }
    }

    /// 置き場所が替わると、前の場所は出さなくなる（入れ替わった時に、前の場所が閉じ処理を起こさない）
    func testPreviousHostStopsPresentingWhenPlacementMoves() {
        XCTAssertTrue(OverlayPresenter.presentsViewer(host: .panel, current: .panel, hasContent: true))
        XCTAssertFalse(OverlayPresenter.presentsViewer(host: .root, current: .panel, hasContent: true))
        XCTAssertTrue(OverlayPresenter.presentsViewer(host: .settings, current: .settings, hasContent: true))
        XCTAssertFalse(OverlayPresenter.presentsViewer(host: .panel, current: .settings, hasContent: true))
    }
}
