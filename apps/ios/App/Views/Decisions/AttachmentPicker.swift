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
    @State private var thumbnails: [UUID: CGImage] = [:]
    /// 縮小を作れなかった写真（壊れた画像など）。その場所には汎用の記号を出す
    @State private var failedThumbnails: Set<UUID> = []
    @Environment(\.thumbnailMaker) private var thumbnailMaker
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let items = detail.attachments
        VStack(alignment: .leading, spacing: 8) {
            Text("画像 \(items.count) / \(Attachment.maxCount)枚")
                .font(.headline)
            ForEach(attachmentRows(items)) { row in
                Group {
                    switch row {
                    case .image(let index, let item):
                        attachmentRowLayout {
                            HStack(spacing: 12) { thumbnail(item, index); attachmentName(index, item) }
                            removeButton(item, index)
                        }
                        .task(id: item.id) { await loadThumbnail(item) }
                    case .restore:
                        attachmentRowLayout {
                            HStack(spacing: 12) { restoreThumbnail; restoreName }
                            restoreButton
                        }
                    case .gone:
                        // その前に外した物: 場所だけ残す（同じ高さ・読み上げに出さない・押せない）
                        attachmentRowLayout {
                            HStack(spacing: 12) { restoreThumbnail; goneName }
                            hiddenRestoreButton
                        }
                        .accessibilityHidden(true)
                    }
                }
                // 大きい文字では、写真の行どうしの間を広げる（行の中の間 8 と区別して、どの「外す」の物かを見分けやすくする）
                .padding(.bottom, dynamicTypeSize.isAccessibilitySize ? 16 : 0)
            }
            .onChange(of: items.map(\.id)) { _, now in   // 並びの id だけを比べる（写真の中身は比べない。コメントを打つたびに比べ直さない）
                let live = Set(now)
                thumbnails = thumbnails.filter { live.contains($0.key) }
                failedThumbnails = failedThumbnails.filter { live.contains($0) }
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
                    .foregroundStyle(Color.danger)
            }
        }
        .onAppear {
            let state = picker
            let model = detail
            model.onPickPhoto = { [weak model] in
                guard let model, model.canAddImage else { return }
                model.clearGone()   // 選ぶ画面が前に出る（動いても押し間違えない）。外した物の場所は、ここで片付ける
                state.present(.attachmentPhotos(limit: Attachment.maxCount - model.draft.images.count), context: model)
            }
        }
        .background(TestMark(id: "mark.attach.thumbs", text: "\(thumbnails.count)"))
        .modifier(PickerSheetHost(app: app, state: picker, onPicked: { target, items in
            for item in items {
                Task { await target.addAttachment(load: item.load) }
            }
        }))
    }

    /// 並びの1行（場所は、並びの1か所（AttachmentSlot）ごと。外した・戻しても、場所は動かない）
    private enum AttachmentRow: Identifiable {
        case image(Int, AttachmentItem)
        case restore(UUID)
        case gone(UUID)
        var id: String {
            switch self {
            case .image(_, let item): return item.id.uuidString
            case .restore(let id): return "restore-\(id)"
            case .gone(let id): return "gone-\(id)"
            }
        }
    }

    private func attachmentRows(_ items: [AttachmentItem]) -> [AttachmentRow] {
        detail.attachmentSlots.compactMap { slot in
            switch slot {
            case .image(let id):
                guard let index = items.firstIndex(where: { $0.id == id }) else { return nil }
                return .image(index, items[index])
            case .restore(let id): return .restore(id)
            case .gone(let id): return .gone(id)
            }
        }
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

    /// 44pt 角の縮小画像（作るまでは、同じ大きさの空いた枠）。読み上げには出さない（名前と大きさの文で足りる）
    @ViewBuilder
    private func thumbnail(_ item: AttachmentItem, _ index: Int) -> some View {
        Group {
            if let image = thumbnails[item.id] {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            } else if failedThumbnails.contains(item.id) {
                Image(systemName: "photo")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .background(.quaternary)
            } else {
                Rectangle().fill(.quaternary)
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityHidden(true)
        .background(TestMark(id: "mark.attach.thumb.\(index)", text: thumbnails[item.id].map { "shown:\(item.id):\(ObjectIdentifier($0))" } ?? (failedThumbnails.contains(item.id) ? "failed" : "empty")))
    }

    /// 縮小を作って入れる。作るのは外（非同期）。入れるのは、今の詳細で、取り消されず、鍵が掛かっておらず、今も同じ id の画像がある時だけ。
    /// 同じ id の画像は中身が替わらない（替えると id も替わる）ので、中身は比べない。詳細を閉じると画面ごと消えるので、閉じた後の結果は画面からは見えない（試験は足さない）
    @MainActor
    private func loadThumbnail(_ item: AttachmentItem) async {
        guard thumbnails[item.id] == nil, !failedThumbnails.contains(item.id) else { return }
        let made = await thumbnailMaker.make(item.data)   // 作るのは外（main の外）。載せるかは、確かめてから main で決める
        guard Self.acceptsThumbnail(item.id, data: item.data, detail: detail, cancelled: Task.isCancelled) else { return }
        if let made {
            thumbnails[item.id] = made
        } else {
            failedThumbnails.insert(item.id)
        }
    }

    /// 作り終えた縮小を載せてよいか（読み終えた時点で確かめる）。判定は IkesuFeatures の ThumbnailRule。ここは今の値を読んで渡すだけ
    static func acceptsThumbnail(_ id: UUID, data: Data, detail: DecisionDetailModel, cancelled: Bool) -> Bool {
        let photo = detail.attachments.first(where: { $0.id == id })
        return ThumbnailRule.accepts(cancelled: cancelled, isCurrent: detail.isCurrent, locked: detail.locked,
                                     photoStillThere: photo != nil, sameData: photo?.data == data)
    }

    /// 写真の行と「元に戻す」の行の並び（同じ部品）。子は2つ（縮小と名前の組・ボタン）。アクセシビリティの大きさの時だけ、ボタンを下に置き、ほかは横に並べる。
    /// 縮小と名前は、どの大きさでも横のまま（全部縦に積むと、1枚が高くなりすぎるため）
    private func attachmentRowLayout(@ViewBuilder _ parts: () -> some View) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 12))
        return layout { parts() }
    }

    private var restoreThumbnail: some View {
        Rectangle().fill(.quaternary)
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .accessibilityHidden(true)
    }

    /// 場所だけ残した、前に外した物の文（「元に戻す」の行と同じ形。読み上げには、行ごと出さない）
    private var goneName: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("画像を外しました")
                .font(.body)
                .foregroundStyle(.secondary)
            if dynamicTypeSize.isAccessibilitySize {
                Text(" ").font(.footnote)
            } else {
                Text("直前に外した画像").font(.footnote).hidden()   // 高さを「元に戻す」の行と同じにする（見えない）
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 場所だけ残した行の、同じ大きさの見えないボタン（押せない・読み上げに出ない）
    private var hiddenRestoreButton: some View {
        Button {
        } label: {
            Text("元に戻す").borderedTouchLabel()
        }
        .buttonStyle(.bordered)
        .hidden()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var restoreName: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("画像を外しました")
                .font(.body)
            if dynamicTypeSize.isAccessibilitySize {
                // 大きい文字では2行目の文は出さない。写真の行の2行目と同じ高さだけ、読み上げに出さない空きで取る（後ろの行を上へ動かさない）
                Text(" ")
                    .font(.footnote)
                    .accessibilityHidden(true)
            } else {
                Text("直前に外した画像")   // 普通の文字では、写真の行と高さをそろえる2行目
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var restoreButton: some View {
        Button {
            detail.restoreAttachment()
        } label: {
            Text("元に戻す").borderedTouchLabel()
        }
        .buttonStyle(.bordered)
        .disabled(!detail.canAddImage)
        .background(TestMark(id: "mark.attach.restore"))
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
        .accessibilityLabel("画像 \(index + 1) を外す")   // 4つ並ぶと、どれを外すか分かるように
        .background(TestMark(id: "mark.attach.remove.\(index)", text: item.id.uuidString))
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
            detail.clearGone()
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

/// 縮小画像を作る道。環境の値で渡す（試験は、終わる時と作る中身を決める物に替える）
protocol ThumbnailMaking: Sendable {
    func make(_ data: Data) async -> CGImage?
}

extension EnvironmentValues {
    @Entry var thumbnailMaker: any ThumbnailMaking = ImageIOThumbnailMaker()
}

/// 縮小画像の作り方（ImageIO。長い辺 88px。読めなければ nil）。ファイルには書かない。主の流れの外で作る
struct ImageIOThumbnailMaker: ThumbnailMaking {
    @concurrent
    func make(_ data: Data) async -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 88,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
