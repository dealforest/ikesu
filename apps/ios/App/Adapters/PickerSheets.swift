import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import IkesuCore
import IkesuFeatures

/// 選んだ・撮った1つ。name は元の名前（取れなければ nil）、fileExtension は種類から（無ければ "bin"）。
/// load は、ファイルとして受けて PickedFile.read で読む。撮った写真の load は、JPEG にした中身を返すだけ。読めなければ nil。
struct PickedItem {
    let name: String?
    let fileExtension: String
    let load: @MainActor () async -> Data?
}

/// 何を選ぶ画面か。添付の写真は画像だけ・limit 枚まで（.compatible）。添付のカメラは撮る画面。PC の画面へ送る物は、画像と動画・1つ・.current。
enum PickKind: Equatable { case attachmentPhotos(limit: Int), attachmentCamera, sendPhoto, sendDocument }

/// 選ぶ画面を1回出すこと。id は出すたびに新しい。context は、始めた時の送り先・詳細のモデル
struct PickRequest<Context>: Identifiable {
    let id: UUID
    let kind: PickKind
    let context: Context
}

/// 選ぶ画面・撮る画面を「出す・閉じる」の、ただ1つの部品。
/// 持つのは、選ぶ画面を出す画面の @State だけ。
@MainActor @Observable final class PickerSheetState<Context> {
    private(set) var current: PickRequest<Context>?

    init() {}

    func present(_ kind: PickKind, context: Context) {
        current = PickRequest(id: UUID(), kind: kind, context: context)
    }

    /// 完了・取り消し。items が空でなければ、その回の context で deliver を呼ぶ。current は、その回の id と同じ時だけ nil にする
    func finished(_ request: PickRequest<Context>, items: [PickedItem], deliver: (Context, [PickedItem]) -> Void) {
        if !items.isEmpty { deliver(request.context, items) }
        if current?.id == request.id { current = nil }
    }

    func closeAll() {
        current = nil
    }

    /// 出し方に渡す Binding を作る、ただ1つの関数。作った時の回を捕まえ、set の nil は、その回の取り消しとして扱う
    func binding(fullScreen: Bool, deliver: @escaping @MainActor (Context, [PickedItem]) -> Void) -> Binding<PickRequest<Context>?> {
        let shown = current
        return Binding<PickRequest<Context>?>(
            get: { [self] in
                guard let request = self.current else { return nil }
                let isCamera = request.kind == .attachmentCamera
                return isCamera == fullScreen ? request : nil
            },
            set: { [self] newValue in
                if newValue == nil, let shown {
                    self.finished(shown, items: [], deliver: deliver)
                }
            })
    }
}

/// state.current を出す。写真・書類は .sheet(item:)、撮る画面だけは .fullScreenCover(item:)。
/// 「選ぶ画面が出ている」をモデルに知らせるのは、ここ1か所。自分が true を入れた後でだけ false に戻す。
/// 場面が背景へ回った時は、選ぶ画面を閉じる。
struct PickerSheetHost<Context>: ViewModifier {
    let app: AppModel
    let state: PickerSheetState<Context>
    let onPicked: @MainActor (Context, [PickedItem]) -> Void
    @Environment(\.scenePhase) private var phase
    @State private var reportedShown = false

    func body(content: Content) -> some View {
        content
            .sheet(item: state.binding(fullScreen: false, deliver: onPicked)) { request in
                sheetBody(request)
            }
            .fullScreenCover(item: state.binding(fullScreen: true, deliver: onPicked)) { request in
                sheetBody(request)
            }
            .onChange(of: state.current?.id) { _, newID in
                if newID != nil {
                    reportedShown = true
                    app.setPickerShown(true)
                } else if reportedShown {
                    reportedShown = false
                    app.setPickerShown(false)
                }
            }
            .onChange(of: phase) { _, newPhase in
                if newPhase == .background { state.closeAll() }
            }
            .onDisappear {
                if reportedShown {
                    reportedShown = false
                    app.setPickerShown(false)
                }
            }
    }

    @ViewBuilder
    private func sheetBody(_ request: PickRequest<Context>) -> some View {
        switch request.kind {
        case .attachmentPhotos, .sendPhoto:
            PhotoPickerSheet(kind: request.kind) { items in
                state.finished(request, items: items, deliver: onPicked)
            }
            .ignoresSafeArea()
        case .sendDocument:
            DocumentPickerSheet { items in
                state.finished(request, items: items, deliver: onPicked)
            }
            .ignoresSafeArea()
        case .attachmentCamera:
            CameraSheet { items in
                state.finished(request, items: items, deliver: onPicked)
            }
            .ignoresSafeArea()
        }
    }
}

/// 選んだファイルを読む、ただ1つの関数。上限 + 1 バイトより先は読まない。フォルダ・読めない時は nil。
/// removeAfter が true なら、読んだ後（読めなかった時も）そのファイルを消す。
enum PickedFile {
    static func read(_ url: URL, removeAfter: Bool) -> Data? {
        defer { if removeAfter { try? FileManager.default.removeItem(at: url) } }
        if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { return nil }
        guard let stream = InputStream(url: url) else { return nil }
        stream.open()
        defer { stream.close() }
        return try? Attachment.readAtMost(stream, limit: Attachment.maxBytes + 1)
    }
}

/// 写真・動画を選ぶ画面。結果を受ける閉包は coordinator が持ち、1回だけ呼ぶ。空の配列 = 選ばずに閉じた。
struct PhotoPickerSheet: UIViewControllerRepresentable {
    let kind: PickKind
    let onFinish: @MainActor ([PickedItem]) -> Void

    func makeCoordinator() -> PhotoPickerCoordinator {
        PhotoPickerCoordinator(onFinish: onFinish)
    }

    /// 選ぶ画面の設定。判断待ちの添付だけ、撮影場所と説明文を除いて受け取る（PC の画面へ送る物は、元のまま送る用途なので除かない）
    static func configuration(for kind: PickKind) -> PHPickerConfiguration {
        var config = PHPickerConfiguration()
        switch kind {
        case .attachmentPhotos(let limit):
            config.filter = .images
            config.selectionLimit = limit
            config.preferredAssetRepresentationMode = .compatible
            config.metadataOptions = [.removeLocation, .removeCaptions]
        default:
            config.filter = .any(of: [.images, .videos])
            config.selectionLimit = 1
            config.preferredAssetRepresentationMode = .current
        }
        return config
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        let picker = PHPickerViewController(configuration: Self.configuration(for: kind))
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ vc: PHPickerViewController, context: Context) {}
}

@MainActor final class PhotoPickerCoordinator: NSObject, PHPickerViewControllerDelegate {
    private var onFinish: (@MainActor ([PickedItem]) -> Void)?

    init(onFinish: @escaping @MainActor ([PickedItem]) -> Void) {
        self.onFinish = onFinish
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        deliver(results.compactMap { result in
            let provider = result.itemProvider
            guard let type = provider.registeredContentTypes.first(where: { $0.conforms(to: .image) || $0.conforms(to: .movie) })
            else { return nil }
            return PickedItem(name: Self.fileName(suggested: provider.suggestedName, type: type),
                              fileExtension: type.preferredFilenameExtension ?? "bin",
                              load: { await Self.loadFile(provider, typeIdentifier: type.identifier) })
        })
    }

    /// 選び終わった物を、1回だけ渡す（PHPickerResult は作れないので、試験はここから渡す）
    func deliver(_ items: [PickedItem]) {
        let finish = onFinish
        onFinish = nil
        finish?(items)
    }

    /// 写真の元の名前（「IMG_0111」のように、拡張子が付かずに届く）に、渡される中身の種類の拡張子を付ける。
    /// PC はこの名前のまま保存する。拡張子が、もう中身の種類と合っていれば変えない。名前が無ければ nil。
    static func fileName(suggested: String?, type: UTType) -> String? {
        guard let suggested, !suggested.isEmpty else { return nil }
        let current = (suggested as NSString).pathExtension
        if !current.isEmpty, let named = UTType(filenameExtension: current), named.conforms(to: type) { return suggested }
        guard let ext = type.preferredFilenameExtension else { return suggested }
        return "\(suggested).\(ext)"
    }

    /// ファイルが有効な間（完了の中）に読む。全部を Data にする API は使わない
    private static func loadFile(_ provider: NSItemProvider, typeIdentifier: String) async -> Data? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            _ = provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, _ in
                continuation.resume(returning: url.flatMap { PickedFile.read($0, removeAfter: false) })
            }
        }
    }
}

/// ファイルを選ぶ画面。種類は [.data]。写しを受け取り、読んだ後に写しを消す。
struct DocumentPickerSheet: UIViewControllerRepresentable {
    let onFinish: @MainActor ([PickedItem]) -> Void

    func makeCoordinator() -> DocumentPickerCoordinator {
        DocumentPickerCoordinator(onFinish: onFinish)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}
}

@MainActor final class DocumentPickerCoordinator: NSObject, UIDocumentPickerDelegate {
    private var onFinish: (@MainActor ([PickedItem]) -> Void)?

    init(onFinish: @escaping @MainActor ([PickedItem]) -> Void) {
        self.onFinish = onFinish
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let finish = onFinish
        onFinish = nil
        guard let finish else { return }
        let items = urls.map { url in
            PickedItem(name: url.lastPathComponent,
                       fileExtension: url.pathExtension.isEmpty ? "bin" : url.pathExtension,
                       load: { PickedFile.read(url, removeAfter: true) })
        }
        finish(items)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        let finish = onFinish
        onFinish = nil
        finish?([])
    }
}
