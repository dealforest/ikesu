import SwiftUI
import UIKit
import IkesuFeatures

/// 覆いの中身の文（アイコンと「ikesu」。message は、収録中・状態の確認中の文）
@MainActor @Observable final class CoverText {
    var message: String?
}

private struct CoverView: View {
    let text: CoverText
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.fill")
                .font(.system(size: 48))
                .accessibilityHidden(true)
            Text("ikesu")
                .font(.title2.bold())
            if let message = text.message {
                Text(message)
                    .font(.callout)
                    .multilineTextAlignment(.center)
            }
        }
        .foregroundStyle(.white)
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .ignoresSafeArea()
    }
}

/// 覆いの窓（設計 7.1）。覆いは、別の UIWindow（windowLevel を alert の1つ上）。キーの窓にしない（makeKey を呼ばない）。
/// 場面ごとに attach で作り直す（前の場面の窓は捨て、今の「出す・隠す」を引き継ぐ）。
@MainActor final class PrivacyCoverWindow: PrivacyCovering {
    private(set) var window: UIWindow?
    private var shown = false
    private(set) var message: String?
    private let text = CoverText()

    /// 覆いの窓を作る（隠したまま）。前の場面の窓があれば捨てる。今の「出す・隠す」は引き継ぐ
    func attach(to scene: UIWindowScene) {
        window?.isHidden = true
        window = nil   // 前の場面の窓は、参照を捨てる（隠してあるので、画面には出ない）
        let w = UIWindow(windowScene: scene)
        w.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.alert.rawValue + 1)
        w.rootViewController = UIHostingController(rootView: CoverView(text: text))
        w.isHidden = !shown
        window = w
    }

    /// 今、覆いを出しているか（窓が隠れているかではなく、この型が持つ値）
    var isShown: Bool { shown }

    /// 覆いを出す。動きは付けない。message が nil なら「ikesu」だけ
    func show(message: String?) {
        shown = true
        self.message = message
        text.message = message
        window?.isHidden = false
    }

    func hide() {
        shown = false
        window?.isHidden = true
    }
}
