import SwiftUI
import ImageIO
import IkesuCore
import IkesuFeatures

/// 回答に付ける画像の欄（写真を選ぶ・カメラで撮る・枚数・文）。選ぶ画面・撮る画面の状態は、この欄の @State で持つ。
/// 詳細が替わると、DecisionsPanel が詳細の画面ごと作り直すので、ここの状態も作り直される。
struct AttachmentSection: View {
    let app: AppModel
    let detail: DecisionDetailModel
    @State private var picker = PickerSheetState<DecisionDetailModel>()
    /// 縮小画像（メモリの上だけ。ファイルに書かない）。id が消えたら、無い分は捨てる
    @State private var thumbnails: [UUID: UIImage] = [:]

    var body: some View {
        let items = detail.attachments
        VStack(alignment: .leading, spacing: 8) {
            Text("画像 \(items.count) / \(Attachment.maxCount)枚")
                .font(.headline)
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                ViewThatFits(in: .horizontal) {
                    HStack { thumbnail(item, index); attachmentName(index, item); removeButton(item, index) }
                    VStack(alignment: .leading) {
                        HStack { thumbnail(item, index); attachmentName(index, item) }
                        removeButton(item, index)
                    }
                }
                .task(id: item.id) { await makeThumbnail(item) }
            }
            .onChange(of: items.map(\.id)) { _, now in   // 並びの id だけを比べる（写真の中身は比べない。コメントを打つたびに比べ直さない）
                let live = Set(now)
                thumbnails = thumbnails.filter { live.contains($0.key) }
            }
            if detail.removed != nil {
                HStack {
                    Text("画像を外しました")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button {
                        detail.restoreAttachment()
                    } label: {
                        Text("元に戻す").borderedTouchLabel()
                    }
                    .buttonStyle(.bordered)
                    .disabled(!detail.canAddImage)
                    .background(TestMark(id: "mark.attach.restore"))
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
    private func attachmentName(_ index: Int, _ item: AttachmentItem) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("画像 \(index + 1)")
                .font(.body)
            Text(ByteCountFormatter.string(fromByteCount: Int64(item.data.count), countStyle: .file))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 44pt 角の縮小画像（作るまでは、同じ大きさの空いた枠）
    @ViewBuilder
    private func thumbnail(_ item: AttachmentItem, _ index: Int) -> some View {
        Group {
            if let image = thumbnails[item.id] {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Rectangle().fill(.quaternary)
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .background(TestMark(id: "mark.attach.thumb.\(index)", text: thumbnails[item.id] == nil ? "empty" : "shown:\(item.id)"))
    }

    /// 縮小を作って入れる。入れるのは、今の詳細で、今も同じ id の同じ中身の時だけ（替えた後の遅れた結果は捨てる）
    @MainActor
    private func makeThumbnail(_ item: AttachmentItem) async {
        guard thumbnails[item.id] == nil, let image = AttachmentThumbnail.make(item.data) else { return }
        guard detail.isCurrent, detail.attachments.contains(where: { $0.id == item.id && $0.data == item.data }) else { return }
        thumbnails[item.id] = image
    }

    @ViewBuilder
    private func removeButton(_ item: AttachmentItem, _ index: Int) -> some View {
        Button {
            detail.removeAttachment(id: item.id)
        } label: {
            Text("外す").borderedTouchLabel()
        }
        .buttonStyle(.bordered)
        .disabled(!detail.canEdit)
        .background(TestMark(id: "mark.attach.remove.\(index)"))
    }

    /// 「写真を選ぶ」「カメラで撮る」（横並びと縦並びで、同じ中身を使う）
    @ViewBuilder
    private var pickButtons: some View {
        Button {
            detail.onPickPhoto?()
        } label: {
            Text("写真を選ぶ").borderedTouchLabel()
        }
        .buttonStyle(.bordered)
        .disabled(!detail.canAddImage)
        .background(TestMark(id: "mark.attach.photo"))
        Button {
            guard detail.canAddImage else { return }
            if CameraAccess.isDenied {
                detail.cameraDenied()
            } else {
                picker.present(.attachmentCamera, context: detail)
            }
        } label: {
            Text("カメラで撮る").borderedTouchLabel()
        }
        .buttonStyle(.bordered)
        .disabled(!CameraAccess.isAvailable || !detail.canAddImage)
        .background(TestMark(id: "mark.attach.camera"))
    }
}

/// 縮小画像の作り方（ImageIO。長い辺 88px。読めなければ nil）。ファイルには書かない
enum AttachmentThumbnail {
    @MainActor
    static func make(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 88,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
