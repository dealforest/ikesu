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

    /// full の間は、縦長の狭い幅でも全部の高さ。戻すと半分から始まる形に戻り、中身の値は残る（「PC を追加」へ進んで戻る時の形）
    @Observable final class Depth { var full = true }
    private struct DepthHost: View {
        let depth: Depth
        let seen: Seen
        var body: some View {
            Color.red.ignoresSafeArea()
                .sheet(isPresented: .constant(true)) {
                    Probe(seen: seen)
                        .modifier(ShortSheetHeight(compactWidth: true, shortHeight: false, full: depth.full))
                }
        }
    }

    func testFullKeepsTheWholeHeightAndTheState() async throws {
        let depth = Depth()
        let seen = Seen()
        let window = try mountForTest(DepthHost(depth: depth, seen: seen))
        defer { window.isHidden = true }
        try await waitFor { seen.values.contains(5) }
        let detents = { window.rootViewController?.presentedViewController?.sheetPresentationController?.detents.count ?? 0 }
        try await waitFor { detents() == 1 }
        depth.full = false
        try await waitFor { detents() == 2 }
        await settle()
        XCTAssertEqual(seen.values, [1, 5], "高さが替わって、中身の値が作り直された")
    }
}
