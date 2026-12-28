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
                ViewThatFits(in: .horizontal) {
                    HStack { attachmentName(index); removeButton(index) }
                    VStack(alignment: .leading) { attachmentName(index); removeButton(index) }
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack { pickButtons }
                VStack(alignment: .leading) { pickButtons }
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

    @ViewBuilder
    private func attachmentName(_ index: Int) -> some View {
        Text("画像 \(index + 1)")
            .font(.body)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func removeButton(_ index: Int) -> some View {
        Button("外す") { detail.removeAttachment(at: index) }
            .buttonStyle(.bordered)
            .frame(minHeight: 44)
            .disabled(!detail.canEdit)
            .background(TestMark(id: "mark.attach.remove.\(index)"))
    }

    /// 「写真を選ぶ」「カメラで撮る」（横並びと縦並びで、同じ中身を使う）
    @ViewBuilder
    private var pickButtons: some View {
        Button("写真を選ぶ") { detail.onPickPhoto?() }
            .buttonStyle(.bordered)
            .frame(minHeight: 44)
            .disabled(!detail.canAddImage)
            .background(TestMark(id: "mark.attach.photo"))
        Button("カメラで撮る") {
            guard detail.canAddImage else { return }
            if CameraAccess.isDenied {
                detail.cameraDenied()
            } else {
                picker.present(.attachmentCamera, context: detail)
            }
        }
        .buttonStyle(.bordered)
        .frame(minHeight: 44)
        .disabled(!CameraAccess.isAvailable || !detail.canAddImage)
        .background(TestMark(id: "mark.attach.camera"))
    }
}
