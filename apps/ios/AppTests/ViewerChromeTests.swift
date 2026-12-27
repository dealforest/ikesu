import XCTest
import SwiftUI
import UIKit
import IkesuFeatures
@testable import Ikesu

/// ビューアの帯と地（P3）。閉じる・残り時間・共有の位置、黒い地の置き場所、知らせと「音を出す」の重なり。取得は ViewerRig の偽物で流し込む。
@MainActor final class ViewerChromeTests: XCTestCase {
    /// 画像を1つ取り終えて、今出している状態にする
    private func openedImage(_ rig: ViewerRig) async throws -> ViewerModel.Item {
        let state = try await fetch(rig, kind: "image", mime: "image/png", name: "a.png", bytes: pngBytes)
        await rig.viewer.mediaStateChanged(state)
        guard case .image(let item)? = rig.viewer.presented else { throw FakeFailure() }
        return item
    }

    /// HTML を1つ取り終えて、今出している状態にする
    private func openedHTML(_ rig: ViewerRig) async throws -> ViewerModel.Item {
        let state = try await fetch(rig, kind: "html", mime: "text/html", name: "h.html", bytes: htmlBytes, asked: .html, locator: .path("/h"))
        await rig.viewer.mediaStateChanged(state)
        guard case .html(let item)? = rig.viewer.presented else { throw FakeFailure() }
        return item
    }

    /// 窓を、画面の表示どおりに画像にして、左の端の1点の色（0〜255）を読む。窓の端は、どの場合も地だけが見える
    private func edgeColor(in window: UIWindow) throws -> (r: Int, g: Int, b: Int) {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let cg = try XCTUnwrap(image.cgImage)
        let w = cg.width, h = cg.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        data.withUnsafeMutableBytes { buf in
            let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            ctx?.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        let x = min(2, w - 1), y = h / 2
        let i = (y * w + x) * 4
        return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]))
    }

    /// 条件が成り立つまで、最大3秒待つ（状態を見て待つ。決まった時間だけの sleep ではない）
    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while true {
            if condition() { return true }
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// 黒い地は、画像・動画の後ろだけ。HTML は、システムの地（明るい表示では白）
    func testBlackGroundIsOnlyBehindMedia() async throws {
        let rig = try await makeRig()
        let window = try mountForTest(ViewerHost(viewer: rig.viewer))
        window.overrideUserInterfaceStyle = .light
        defer { window.isHidden = true }
        _ = try await openedImage(rig)
        let black = await eventually { (try? self.edgeColor(in: window)).map { $0.r < 16 && $0.g < 16 && $0.b < 16 } == true }
        XCTAssertTrue(black, "画像の後ろが、黒い地になっていない")
        rig.viewer.close()
        _ = try await openedHTML(rig)
        let white = await eventually { (try? self.edgeColor(in: window)).map { $0.r > 240 && $0.g > 240 && $0.b > 240 } == true }
        XCTAssertTrue(white, "HTML の後ろが、システムの地（白）になっていない")
    }
}
