import SwiftUI
import UIKit
import AVFoundation
import UniformTypeIdentifiers
import IkesuFeatures

/// カメラを使えるか（「カメラで撮る」を押せるか・押した時に撮る画面を出してよいか）
enum CameraAccess {
    /// カメラの写真が撮れるか。シミュレータでは false
    @MainActor static var isAvailable: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }
    /// 許可されていない（拒否・制限）なら true。true なら撮る画面を出さない。未決定は撮る画面を出す（iOS が許可を聞く）
    static var isDenied: Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        return status == .denied || status == .restricted
    }
}

/// 撮る画面（UIImagePickerController、sourceType は .camera、写真だけ）。1回出すごとに新しく作り、閉じるのは PickerSheetState。
/// 「写真を使用」→ PickedItem を1つ。「キャンセル」→ 空の配列。撮った写真は写真ライブラリに保存しない。
struct CameraSheet: UIViewControllerRepresentable {
    let onFinish: @MainActor ([PickedItem]) -> Void

    func makeCoordinator() -> CameraCoordinator {
        CameraCoordinator(onFinish: onFinish)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier]
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ vc: UIImagePickerController, context: Context) {}   // 何もしない
}

/// 撮った写真を JPEG にする、ただ1つの関数。MainActor の外で走る（4800万画素の変換を画面のスレッドで行わない）。作れなければ nil
enum CameraJPEG {
    @concurrent static func encode(_ image: UIImage) async -> Data? {
        image.jpegData(compressionQuality: 0.9)
    }
}

@MainActor final class CameraCoordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    private var onFinish: (@MainActor ([PickedItem]) -> Void)?

    init(onFinish: @escaping @MainActor ([PickedItem]) -> Void) {
        self.onFinish = onFinish
    }

    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        let finish = onFinish
        onFinish = nil
        guard let finish else { return }
        guard let image = info[.originalImage] as? UIImage else {
            finish([])
            return
        }
        finish([PickedItem(name: nil, fileExtension: "jpg", load: { await CameraJPEG.encode(image) })])
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        let finish = onFinish
        onFinish = nil
        finish?([])
    }
}
