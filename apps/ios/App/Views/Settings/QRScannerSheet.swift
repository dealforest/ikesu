import SwiftUI
import UIKit
/// カメラの画面を持つ読み取り。DataScannerAdapter だけが実装する（境界 QRScanning は UIKit を知らないので、画面を載せる口は App の側に置く）
@MainActor protocol QRPreviewProviding: AnyObject { var previewController: UIViewController? { get } }
/// PairingModel.step が .scanning の間、設定の中から出すシートの中身。**その回の画面そのもの（controller）を受け取る**（回が替われば引数が変わるので、前の回の画面を出し続けない）。nil（差し込み口・「使えない」実装）なら「やめる」だけ。読み取りを始める・止めるのを決めるのは PairingModel（deps.qr.start・stop）で、ここからは呼ばない。**カメラの読み取りを実際に始めるのは、載せた画面（その回の QRReadController）自身**。
/// **このシートは、払って閉じられない**（出す側が interactiveDismissDisabled(true)。閉じ方は「やめる」= pairing.cancel() と、step が .scanning を出た時だけ。onDismiss は使わない）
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
