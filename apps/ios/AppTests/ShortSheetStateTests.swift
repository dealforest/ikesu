import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuFeatures

/// 短いシートの高さが替わっても、中身の値（@State）は残る。枝を分けると中身が作り直され、値が消える（送った位置や選んだ文字が消える）
@MainActor final class ShortSheetStateTests: XCTestCase {
    @Observable final class Flip { var short = false }
    final class Seen { var values: [Int] = [] }

    /// 中で @State を持つ。作り直されると、初めの値（1）に戻る
    private struct Probe: View {
        let seen: Seen
        @State private var n = 1
        var body: some View {
            Text("probe")
                .onChange(of: n, initial: true) { _, v in seen.values.append(v) }
                .onAppear { n = 5 }
        }
    }

    private struct Host: View {
        let flip: Flip
        let seen: Seen
        var body: some View {
            Color.red.ignoresSafeArea()
                .sheet(isPresented: .constant(true)) {
                    Probe(seen: seen)
                        .modifier(ShortSheetHeight(compactWidth: true, shortHeight: flip.short))
                }
        }
    }

    func testHeightChangeKeepsSheetState() async throws {
        let flip = Flip()
        let seen = Seen()
        let window = try mountForTest(Host(flip: flip, seen: seen))
        defer { window.isHidden = true }
        try await waitFor { seen.values.contains(5) }
        // 待つ条件は、シートの決まりの数（iPad の固定の枠でも見える）。iPhone では、高さの条件も両方見る
        let detents = { window.rootViewController?.presentedViewController?.sheetPresentationController?.detents.count ?? 0 }
        let sheet = { window.rootViewController?.presentedViewController?.view.bounds.height ?? 0 }
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        try await waitFor { detents() == 2 && (!phone || (sheet() > 0 && sheet() < window.bounds.height * 0.75)) }   // 最初は半分の高さ
        flip.short = true   // 端末の高さが替わった（回した・文字を大きくした）のと同じ変化
        try await waitFor { detents() == 1 && (!phone || sheet() > window.bounds.height * 0.9) }   // 全部の高さに替わった事を確かめる
        await settle()
        XCTAssertEqual(seen.values, [1, 5], "高さが替わって、中身の値が作り直された（作り直されると、もう一度 1 が入る）")
    }

    /// 半分の高さの明るい設定では、中身の後ろに不透明な地が敷かれる（OS の半透明の地を透かさない）。暗い設定・全部の高さでは敷かない
    private struct BackdropHost: View {
        let scheme: ColorScheme
        let short: Bool
        var body: some View {
            Color.red.ignoresSafeArea()
                .sheet(isPresented: .constant(true)) {
                    Text("probe")
                        .modifier(ShortSheetHeight(compactWidth: true, shortHeight: short))
                        .environment(\.colorScheme, scheme)
                }
        }
    }

    func testHalfLightSheetGetsAnOpaqueBackdrop() async throws {
        let mark = "mark.shortSheet.opaqueBackground"
        let halfLight = try mountForTest(BackdropHost(scheme: .light, short: false))
        defer { halfLight.isHidden = true }
        let shown = await testMarkAppears(mark, in: halfLight)
        XCTAssertNotNil(shown, "半分の高さ・明るい設定では、不透明な地を敷く（敷くのをやめると落ちる）")
    }

    func testDarkOrFullHeightSheetDoesNotGetTheBackdrop() async throws {
        let mark = "mark.shortSheet.opaqueBackground"
        let dark = try mountForTest(BackdropHost(scheme: .dark, short: false))
        defer { dark.isHidden = true }
        // 敷かないことは、出るのを待ってから1度だけ見る（出ない物は待っても出ない）
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertNil(findMarks(mark, in: dark).first, "暗い設定では、今のままの見た目（敷かない）")
        let full = try mountForTest(BackdropHost(scheme: .light, short: true))
        defer { full.isHidden = true }
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertNil(findMarks(mark, in: full).first, "全部の高さのシートでは、敷かない")
    }

    /// 同じシートのまま、明るい → 暗い → 明るいと替える。地は付く → 消える → 付く。中身の @State は作り直されない（値は 1 に戻らない）
    @Observable final class Tone { var dark = false }
    private struct ToneHost: View {
        let tone: Tone
        let seen: Seen
        var body: some View {
            Color.red.ignoresSafeArea()
                .sheet(isPresented: .constant(true)) {
                    Probe(seen: seen)
                        .modifier(ShortSheetHeight(compactWidth: true, shortHeight: false))
                        .environment(\.colorScheme, tone.dark ? .dark : .light)
                }
        }
    }

    func testSameSheetSwitchingLightDarkLightKeepsStateAndBackdrop() async throws {
        let tone = Tone()
        let seen = Seen()
        let window = try mountForTest(ToneHost(tone: tone, seen: seen))
        defer { window.isHidden = true }
        try await waitFor { seen.values.contains(5) }
        let mark = "mark.shortSheet.opaqueBackground"
        let firstLight = await testMarkAppears(mark, in: window)
        XCTAssertNotNil(firstLight, "明るい: 地が付く")
        tone.dark = true
        try await Task.sleep(for: .milliseconds(1500))   // 出ない物は待っても出ない（消えるのを1度だけ見る）
        XCTAssertNil(findMarks(mark, in: window).first, "暗い: 地が消える")
        tone.dark = false
        let backAgain = await testMarkAppears(mark, in: window)
        XCTAssertNotNil(backAgain, "また明るい: 地が付く")
        await settle()
        XCTAssertEqual(seen.values, [1, 5], "明暗が替わっても、中身の値は作り直されない")
    }
}
