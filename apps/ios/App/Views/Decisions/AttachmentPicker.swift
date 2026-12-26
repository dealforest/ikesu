import SwiftUI
import IkesuCore
import IkesuFeatures

/// 回答に付ける画像の欄（写真を選ぶ・カメラで撮る・枚数・文）。選ぶ画面・撮る画面の状態は、この欄の @State で持つ。
/// 詳細が替わると、DecisionsPanel が詳細の画面ごと作り直すので、ここの状態も作り直される。
struct AttachmentSection: View {
    let app: AppModel
    let detail: DecisionDetailModel
    @State private var picker = PickerSheetState<DecisionDetailModel>()

    var body: some View {
        let images = detail.draft.images
        VStack(alignment: .leading, spacing: 8) {
            Text("画像")
                .font(.headline)
            ForEach(images.indices, id: \.self) { index in
                HStack {
                    Text("画像 \(index + 1)")
                        .font(.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("外す") { detail.removeAttachment(at: index) }
                        .disabled(!detail.canEdit)
                }
            }
            HStack {
                Button("写真を選ぶ") { detail.onPickPhoto?() }
                    .buttonStyle(.bordered)
                    .disabled(!detail.canAddImage)
                Button("カメラで撮る") {
                    guard detail.canAddImage else { return }
                    if CameraAccess.isDenied {
                        detail.cameraDenied()
                    } else {
                        picker.present(.attachmentCamera, context: detail)
                    }
                }
                .buttonStyle(.bordered)
                .disabled(!CameraAccess.isAvailable || !detail.canAddImage)
            }
            if detail.attachmentLoading {
                Text("読み込み中")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let error = detail.attachmentError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .onAppear {
            let state = picker
            let model = detail
            model.onPickPhoto = { [weak model] in
                guard let model, model.canAddImage else { return }
                state.present(.attachmentPhotos(limit: Attachment.maxCount - model.draft.images.count), context: model)
            }
        }
        .modifier(PickerSheetHost(app: app, state: picker, onPicked: { target, items in
            for item in items {
                Task { await target.addAttachment(load: item.load) }
            }
        }))
    }
}
