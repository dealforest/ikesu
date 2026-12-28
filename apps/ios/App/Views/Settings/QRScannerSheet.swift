import SwiftUI
import UIKit
/// カメラの画面を持つ読み取り。DataScannerAdapter だけが実装する（境界 QRScanning は UIKit を知らないので、画面を載せる口は App の側に置く）
@MainActor protocol QRPreviewProviding: AnyObject { var previewController: UIViewController? { get } }
/// 読み取りの面（段階が「読み取り」の間、設定の根の中身として出す）。画面は、その回の controller をそのまま受け取る（回が替われば引数が変わり、前の回の画面を出し続けない）。nil（差し込み口・「使えない」実装）なら、何も出さない
/// 払って閉じられない（段階の根の interactiveDismissDisabled が効く）。閉じ方は帯の左の「やめる」= pairing.cancel() と、step が .scanning を出た時だけ
struct QRScannerSheet: UIViewControllerRepresentable {
    let controller: UIViewController?
    func makeUIViewController(context: Context) -> UIViewController {
        let host = UIViewController()
        guard let screen = controller else { return host }
        host.addChild(screen)
        screen.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.addSubview(screen.view)
        NSLayoutConstraint.activate([
            screen.view.topAnchor.constraint(equalTo: host.view.topAnchor),
            screen.view.bottomAnchor.constraint(equalTo: host.view.bottomAnchor),
            screen.view.leadingAnchor.constraint(equalTo: host.view.leadingAnchor),
            screen.view.trailingAnchor.constraint(equalTo: host.view.trailingAnchor),
        ])
        screen.didMove(toParent: host)
        return host
    }
    func updateUIViewController(_ vc: UIViewController, context: Context) {}   // 何もしない
}
