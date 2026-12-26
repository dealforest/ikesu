import SwiftUI
import IkesuFeatures

/// TerminalHostView を SwiftUI の画面に載せる入れ物
struct TerminalContainer: UIViewRepresentable {
    let app: AppModel
    /// 端末を作って app.attachTerminal(view) を呼んだ直後に、1回だけ呼ぶ
    let configure: @MainActor (TerminalHostView) -> Void

    func makeUIView(context: Context) -> TerminalHostView {
        let view = TerminalHostView()
        app.attachTerminal(view)
        configure(view)
        return view
    }

    func updateUIView(_ view: TerminalHostView, context: Context) {}

    static func dismantleUIView(_ view: TerminalHostView, coordinator: ()) {
        view.detachWiring()
    }
}
