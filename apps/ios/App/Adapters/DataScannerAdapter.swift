import AVFoundation
import VisionKit
import Vision
import IkesuFeatures
import UIKit
/// **読み取り1回ぶんの、カメラの画面の入れ物**（DataScannerAdapter.start が、1回ごとに新しく作る。1つを持ち回らない）。自分の DataScannerViewController を子に持ち、**自分の viewDidAppear で、自分の startScanning() を呼ぶ**（halt() が先に来ていたら呼ばない。2回目の viewDidAppear でも呼ばない）。投げたら自分の onFailure。dataScanner(_:becameUnavailableWithError:) でも onFailure。
/// halt(): stopScanning し、**この後は onText・onFailure を呼ばない**（前の回の入れ物が後から出てきても・後から文字を読んでも、次の回には届かない）
@MainActor final class QRReadController: UIViewController {
    private let onText: @MainActor (String) -> Void
    private let onFailure: @MainActor () -> Void
    /// 「始める」。既定は startScanning()。試験は、カメラの無い端末で回数だけを見るために替える
    private let scan: @MainActor (DataScannerViewController) throws -> Void
    /// 読み取り機（この画面の子）。試験が、デリゲートの接続と子の付き方を見る
    let scanner: DataScannerViewController
    private var halted = false
    private var started = false

    init(onText: @escaping @MainActor (String) -> Void, onFailure: @escaping @MainActor () -> Void) {
        self.onText = onText
        self.onFailure = onFailure
        self.scan = { try $0.startScanning() }
        self.scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])])
        super.init(nibName: nil, bundle: nil)
    }

    /// 試験用の入口（「始める」を差し替える）。本物の画面は上の init を使う
    init(onText: @escaping @MainActor (String) -> Void, onFailure: @escaping @MainActor () -> Void,
         scan: @escaping @MainActor (DataScannerViewController) throws -> Void) {
        self.onText = onText
        self.onFailure = onFailure
        self.scan = scan
        self.scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])])
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { return nil }   // storyboard は使わない

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(scanner)
        scanner.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scanner.view)
        NSLayoutConstraint.activate([
            scanner.view.topAnchor.constraint(equalTo: view.topAnchor),
            scanner.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scanner.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scanner.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        scanner.didMove(toParent: self)
        scanner.delegate = self
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !halted, !started else { return }
        started = true
        do {
            try scan(scanner)
        } catch {
            fail()
        }
    }

    /// この回を止める。stopScanning をして、この後は知らせを届けない
    func halt() {
        guard !halted else { return }
        halted = true
        if started { scanner.stopScanning() }
    }

    /// 読めた文字を届ける（止めた後は届けない）
    func received(_ text: String) {
        guard !halted else { return }
        onText(text)
    }

    /// 始められなかった・使えなくなった（止めた後は届けない）
    func unavailable() { fail() }

    private func fail() {
        guard !halted else { return }
        onFailure()
    }
}

extension QRReadController: DataScannerViewControllerDelegate {
    func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
        for item in addedItems {
            if case .barcode(let code) = item, let text = code.payloadStringValue { received(text) }
        }
    }

    func dataScanner(_ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
        unavailable()
    }
}

@MainActor final class DataScannerAdapter: QRScanning, QRPreviewProviding {
    /// 「始める」（既定は startScanning()）。試験の入口は init(scan:)
    private let scan: @MainActor (DataScannerViewController) throws -> Void
    /// 今の回の画面
    private var current: QRReadController?

    init(scan: @escaping @MainActor (DataScannerViewController) throws -> Void = { try $0.startScanning() }) {
        self.scan = scan
    }

    var previewController: UIViewController? { current }   // 今の回の QRReadController。読み取っていない間（start の前・stop の後）は nil

    /// カメラが使えるか。使える端末でなければ unsupported。許可がまだなら、ここで求める。許可されなければ denied
    func prepare() async -> QRReadiness {
        guard DataScannerViewController.isSupported else { return .unsupported }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .video) else { return .denied }
        default:
            return .denied
        }
        return DataScannerViewController.isAvailable ? .ready : .unsupported
    }

    /// 前の回が残っていれば止めてから、新しい画面を作って持つ。始めるのは、画面が出た時（ここでは呼ばない）
    func start(onText: @escaping @MainActor (String) -> Void, onFailure: @escaping @MainActor () -> Void) {
        current?.halt()
        current = QRReadController(onText: onText, onFailure: onFailure, scan: scan)
    }

    /// 今の回を止めて放す。2回呼んでも同じ
    func stop() {
        current?.halt()
        current = nil
    }
}
