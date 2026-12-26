import SwiftUI
import UIKit
import IkesuFeatures

/// 窓の場面（UIWindowScene）が決まった時と、収録の状態（UITraitSceneCaptureState）が変わった時を知らせる、見えないビュー。RootView が1つだけ置く。
/// onScene は、窓に載った時に1回だけ（場面と、その時点の収録の状態）。onCaptureChange は、その後に値が変わるたび。
/// （SDK: UITrait.h:123 の UITraitSceneCaptureState、UITraitCollection.h:244 の registerForTraitChanges。iOS 17 以上）
struct SceneProbe: UIViewRepresentable {
    let onScene: @MainActor (UIWindowScene, CaptureState) -> Void
    let onCaptureChange: @MainActor (CaptureState) -> Void

    final class ProbeView: UIView {
        var onScene: (@MainActor (UIWindowScene, CaptureState) -> Void)?
        var onCaptureChange: (@MainActor (CaptureState) -> Void)?
        private var reportedScene: UIWindowScene?
        private var registration: (any UITraitChangeRegistration)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            registration = registerForTraitChanges([UITraitSceneCaptureState.self]) { (view: ProbeView, _: UITraitCollection) in
                view.onCaptureChange?(SceneProbe.captureState(view.traitCollection[UITraitSceneCaptureState.self]))
            }
        }

        required init?(coder: NSCoder) { fatalError("コードだけで作る") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let scene = window?.windowScene, scene !== reportedScene else { return }
            reportedScene = scene
            onScene?(scene, SceneProbe.captureState(traitCollection[UITraitSceneCaptureState.self]))
        }
    }

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.onScene = onScene
        view.onCaptureChange = onCaptureChange
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.onScene = onScene
        view.onCaptureChange = onCaptureChange
    }

    /// OS の値を3つに変える、ただ1つの所: .inactive → .inactive、.active → .active、.unspecified と知らない値 → .unknown（Bool にしない。「収録中でない」と「分からない」を混ぜない）
    static func captureState(_ raw: UISceneCaptureState) -> CaptureState {
        switch raw {
        case .inactive: return .inactive
        case .active: return .active
        default: return .unknown
        }
    }
}
