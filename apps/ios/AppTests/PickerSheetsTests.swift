import XCTest
import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers
@testable import Ikesu
import IkesuCore
import IkesuProtocol
import IkesuFeatures

/// 選ぶ画面の状態（PickerSheetState）・出し入れの部品（PickerSheetHost）・選んだファイルを読む（PickedFile.read）の試験。
@MainActor final class PickerSheetsTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = try makeTempFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func request(_ state: PickerSheetState<String>, _ kind: PickKind, _ context: String) -> PickRequest<String> {
        state.present(kind, context: context)
        return state.current!
    }

    private func item() -> PickedItem {
        PickedItem(name: nil, fileExtension: "jpg", load: { nil })
    }

    // MARK: 状態（PickerSheetState）

    /// 完了で、中身があれば deliver が呼ばれ、current の id が同じなら nil になる
    func testFinishedDeliversAndClearsCurrent() {
        let state = PickerSheetState<String>()
        let first = request(state, .sendPhoto, "A")
        var delivered: [String] = []
        state.finished(first, items: [item()]) { context, items in delivered.append("\(context):\(items.count)") }
        XCTAssertEqual(delivered, ["A:1"])
        XCTAssertNil(state.current)
    }

    /// 取り消し（空の配列）では deliver を呼ばず、current を nil にする
    func testCancelWithEmptyItemsDoesNotDeliver() {
        let state = PickerSheetState<String>()
        let first = request(state, .sendPhoto, "A")
        var calls = 0
        state.finished(first, items: []) { _, _ in calls += 1 }
        XCTAssertEqual(calls, 0)
        XCTAssertNil(state.current)
    }

    /// 遅れて届いた前の回の完了は、後から出した選ぶ画面を閉じない（中身は届ける）
    func testStaleFinishKeepsNewerRequest() {
        let state = PickerSheetState<String>()
        let a = request(state, .sendPhoto, "A")
        state.closeAll()
        let b = request(state, .sendPhoto, "B")
        var delivered: [String] = []
        state.finished(a, items: [item()]) { context, _ in delivered.append(context) }
        XCTAssertEqual(delivered, ["A"])
        XCTAssertEqual(state.current?.id, b.id)
        state.finished(b, items: []) { _, _ in }
        XCTAssertNil(state.current)
    }

    /// present を2回続けると、後の回は別の id になる
    func testPresentTwiceGivesDifferentIds() {
        let state = PickerSheetState<String>()
        let first = request(state, .sendDocument, "A")
        let second = request(state, .sendDocument, "A")
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(state.current?.id, second.id)
    }

    func testCloseAllClearsCurrent() {
        let state = PickerSheetState<String>()
        _ = request(state, .sendDocument, "A")
        state.closeAll()
        XCTAssertNil(state.current)
    }

    /// 出し方の Binding: カメラは全画面（fullScreen が true）だけ、ほかは sheet（false）だけに出る
    func testBindingSplitsByKind() {
        let state = PickerSheetState<String>()
        _ = request(state, .attachmentCamera, "A")
        let fullScreen = state.binding(fullScreen: true) { _, _ in }
        let sheet = state.binding(fullScreen: false) { _, _ in }
        XCTAssertNotNil(fullScreen.wrappedValue)
        XCTAssertNil(sheet.wrappedValue)
        state.closeAll()
        _ = request(state, .sendPhoto, "B")
        XCTAssertNil(fullScreen.wrappedValue)
        XCTAssertNotNil(sheet.wrappedValue)
    }

    /// 前の回の Binding に nil が入っても（画面の側から閉じた知らせが遅れて届いても）、次の回は閉じない
    func testStaleBindingNilDoesNotCloseNewerRequest() {
        let state = PickerSheetState<String>()
        _ = request(state, .sendPhoto, "A")
        let staleBinding = state.binding(fullScreen: false) { _, _ in }
        state.closeAll()
        let b = request(state, .sendPhoto, "B")
        staleBinding.wrappedValue = nil
        XCTAssertEqual(state.current?.id, b.id)
    }

    /// Binding に nil 以外が入っても（出すのは自分のコードだけ）、何も変わらない
    func testBindingNonNilSetIsIgnored() {
        let state = PickerSheetState<String>()
        let current = request(state, .sendPhoto, "A")
        let binding = state.binding(fullScreen: false) { _, _ in XCTFail("呼ばない") }
        binding.wrappedValue = current
        XCTAssertEqual(state.current?.id, current.id)
    }

    /// 今の回の Binding に nil が入ると、その回を閉じ、deliver は呼ばない（取り消し）
    func testOwnBindingNilCancelsItsRequest() {
        let state = PickerSheetState<String>()
        _ = request(state, .sendPhoto, "A")
        let binding = state.binding(fullScreen: false) { _, _ in XCTFail("取り消しでは呼ばない") }
        binding.wrappedValue = nil
        XCTAssertNil(state.current)
    }

    // MARK: 選ぶ画面の設定（PhotoPickerSheet.configuration）

    /// 判断待ちの添付は、撮影場所と説明文を除いて受け取る。枚数と形式の決まりは変わらない
    func testAttachmentPickerRemovesLocationAndCaptions() {
        let config = PhotoPickerSheet.configuration(for: .attachmentPhotos(limit: 3))
        XCTAssertEqual(config.metadataOptions, [.removeLocation, .removeCaptions])
        XCTAssertEqual(config.selectionLimit, 3)
        XCTAssertEqual(config.preferredAssetRepresentationMode, .compatible)
    }

    /// PC の画面へ送る写真と動画は、元のまま送る（何も除かない）
    func testSendPhotoPickerKeepsMetadata() {
        let config = PhotoPickerSheet.configuration(for: .sendPhoto)
        XCTAssertEqual(config.metadataOptions, [])
        XCTAssertEqual(config.selectionLimit, 1)
        XCTAssertEqual(config.preferredAssetRepresentationMode, .current)
    }

    // MARK: 選んだファイルを読む（PickedFile.read）

    private func writeFile(_ name: String, bytes: Int) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(repeating: 0x41, count: bytes).write(to: url)
        return url
    }

    /// 写真の名前は拡張子なしで届く。中身の種類の拡張子を付ける（PC はこの名前のまま保存する）
    func testPhotoNameGetsTheExtensionOfItsContent() {
        let name = PhotoPickerCoordinator.fileName
        XCTAssertEqual(name("IMG_0111", .jpeg), "IMG_0111.jpeg")
        XCTAssertEqual(name("IMG_0112", .heic), "IMG_0112.heic")
        XCTAssertEqual(name("IMG_0113", .png), "IMG_0113.png")
        XCTAssertEqual(name("IMG_0114", .quickTimeMovie), "IMG_0114.mov")
        XCTAssertEqual(name("2026.12.27 朝", .jpeg), "2026.12.27 朝.jpeg", "名前の中の点は拡張子ではない")
        XCTAssertEqual(name("IMG_0115.HEIC", .jpeg), "IMG_0115.HEIC.jpeg", "中身と違う拡張子のままにしない")
    }

    /// 拡張子がもう中身の種類と合っていれば変えない。名前が無ければ nil（日時の名前を作る側に任せる）
    func testPhotoNameKeepsAMatchingExtensionAndMissingName() {
        let name = PhotoPickerCoordinator.fileName
        XCTAssertEqual(name("IMG_0111.JPG", .jpeg), "IMG_0111.JPG")
        XCTAssertEqual(name("clip.mov", .quickTimeMovie), "clip.mov")
        XCTAssertNil(name(nil, .jpeg))
        XCTAssertNil(name("", .jpeg))
    }

    /// 上限より大きいファイルは、上限 + 1 バイトまでで止める
    func testReadStopsAtLimitPlusOne() throws {
        let url = try writeFile("big.bin", bytes: Attachment.maxBytes + 100)
        XCTAssertEqual(PickedFile.read(url, removeAfter: false)?.count, Attachment.maxBytes + 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "removeAfter: false は残す")
    }

    /// 小さいファイルはそのまま。removeAfter: true は読んだ後に消す
    func testSmallFileReadAndRemoved() throws {
        let url = try writeFile("small.bin", bytes: 12)
        XCTAssertEqual(PickedFile.read(url, removeAfter: true)?.count, 12)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    /// 無いパスと、フォルダは nil（空の Data ではない）
    func testMissingPathAndFolderReturnNil() {
        XCTAssertNil(PickedFile.read(folder.appendingPathComponent("none.bin"), removeAfter: false))
        XCTAssertNil(PickedFile.read(folder, removeAfter: false))
    }

    // MARK: 出した画面（PickerSheetHost を窓に載せる）

    /// 窓に載った選ぶ画面（presentedViewController）が、出終わるまで待つ（状態を見て待つ。上限3秒）
    private func waitPresented(_ window: UIWindow) async -> Bool {
        await settle {
            guard let presented = window.rootViewController?.presentedViewController else { return false }
            return !presented.isBeingPresented && presented.viewIfLoaded?.window != nil
        }
    }

    private func presentedIsNil(_ window: UIWindow) -> Bool {
        window.rootViewController?.presentedViewController == nil
    }

    /// 背景へ回すと、選ぶ画面は閉じる（状態も、載せた画面も）
    func testBackgroundClosesPresentedSheet() async throws {
        let (app, _) = startedApp()
        let state = PickerSheetState<String>()
        let box = PickerHostBox()
        let window = try mountForTest(PickerHostView(app: app, state: state, box: box))
        defer { window.isHidden = true }
        let laidOut = await testMarkAppears("mark.test.pickerhost", in: window)
        XCTAssertNotNil(laidOut, "窓の中身が描かれてから、選ぶ画面を出す")
        state.present(.sendDocument, context: "A")
        let presented = await waitPresented(window)
        XCTAssertTrue(presented)
        box.phase = .background
        let stateCleared = await settle { state.current == nil }
        XCTAssertTrue(stateCleared)
        let sheetGone = await settle { self.presentedIsNil(window) }
        XCTAssertTrue(sheetGone, "載せた画面の presentedViewController も nil になる")
    }

    /// 画面の側から閉じる（下へ払う・dismiss）と、その回の取り消しになり、current が nil になる
    func testScreenSideDismissClearsCurrent() async throws {
        let (app, _) = startedApp()
        let state = PickerSheetState<String>()
        let box = PickerHostBox()
        let window = try mountForTest(PickerHostView(app: app, state: state, box: box))
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.test.pickerhost", in: window)
        state.present(.sendDocument, context: "A")
        let presented = await waitPresented(window)
        XCTAssertTrue(presented)
        let sheet = window.rootViewController?.presentedViewController
        sheet?.dismiss(animated: false)
        let cleared = await settle { state.current == nil }
        XCTAssertTrue(cleared)
    }

    /// 出した画面が消えると選ぶ画面も閉じ、戻しても開かない（状態を画面の @State に置いた場合）。
    /// 対照: 状態を外から渡した場合は、戻すとまた開く
    func testInnerStateDoesNotReopenAfterHostReturns() async throws {
        let (app, _) = startedApp()
        let stage = StageBox()
        let window = try mountForTest(InnerStageView(app: app, stage: stage))
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.test.inner", in: window)
        stage.present?()
        let presented = await waitPresented(window)
        XCTAssertTrue(presented)
        stage.shown = false
        let closed = await settle { self.presentedIsNil(window) }
        XCTAssertTrue(closed)
        stage.shown = true
        _ = await testMarkAppears("mark.test.inner", in: window)
        let reopened = await staysClosed(window)
        XCTAssertTrue(reopened, "@State の状態は作り直されるので、戻しても開かない")
    }

    func testExternalStateReopensAfterHostReturns() async throws {
        let (app, _) = startedApp()
        let stage = StageBox()
        let window = try mountForTest(ExternalStageView(app: app, stage: stage))
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.test.external", in: window)
        stage.external.present(.sendDocument, context: "A")
        let presented = await waitPresented(window)
        XCTAssertTrue(presented)
        stage.shown = false
        let closed = await settle { self.presentedIsNil(window) }
        XCTAssertTrue(closed)
        stage.shown = true
        let reopened = await waitPresented(window)
        XCTAssertTrue(reopened, "対照: 状態が外に残っていれば、戻した時にまた開く")
    }

    /// 2つ目の部品が消えても、自分が true を入れていない限り pickerShown は false にしない。
    /// 最初の部品が閉じた時に false になる（消えるのは、2つ目の目印が消えるまで待つ）
    func testHostOnlyClearsShownItSet() async throws {
        let (app, _) = startedApp()
        let first = PickerSheetState<String>()
        let second = PickerSheetState<String>()
        let box = TwoHostBox()
        let window = try mountForTest(TwoHostsView(app: app, first: first, second: second, box: box))
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.test.two", in: window)
        _ = await testMarkAppears("mark.test.two.second", in: window)
        first.present(.sendDocument, context: "A")
        let shown = await settle { app.ui.pickerShown }
        XCTAssertTrue(shown)
        box.secondShown = false
        let gone = await testMarkDisappears("mark.test.two.second", in: window)
        XCTAssertTrue(gone)
        let stillShown = await staysFalse { !app.ui.pickerShown }
        XCTAssertTrue(stillShown, "持っていない2つ目が消えても、true のまま")
        first.closeAll()
        let cleared = await settle { !app.ui.pickerShown }
        XCTAssertTrue(cleared)
    }

    /// 2つ目の部品が、自分の出した覚えの無い選ぶ画面の閉じ（current が非 nil から nil へ）を受けても、
    /// 自分が true を入れていないので、pickerShown は false にしない（1つ目が出している間）
    func testSecondHostDoesNotClearShownItDidNotSet() async throws {
        let (app, _) = startedApp()
        let first = PickerSheetState<String>()
        let second = PickerSheetState<String>()
        let box = TwoHostBox()
        box.secondShown = false
        let window = try mountForTest(TwoHostsView(app: app, first: first, second: second, box: box))
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.test.two", in: window)
        first.present(.sendDocument, context: "A")
        let shown = await settle { app.ui.pickerShown }
        XCTAssertTrue(shown)
        second.present(.sendDocument, context: "B")
        box.secondShown = true
        _ = await testMarkAppears("mark.test.two.second", in: window)
        second.closeAll()
        let secondCleared = await settle { second.current == nil }
        XCTAssertTrue(secondCleared)
        let stillShown = await staysFalse { !app.ui.pickerShown }
        XCTAssertTrue(stillShown, "2つ目は true を入れていないので、閉じても false にしない")
        first.closeAll()
        let cleared = await settle { !app.ui.pickerShown }
        XCTAssertTrue(cleared)
    }

    /// 一定の時間の中で、条件が一度も成り立たないこと（負の観察。上限1秒）
    private func staysClosed(_ window: UIWindow) async -> Bool {
        await staysFalse { !self.presentedIsNil(window) }
    }
}

/// 選ぶ画面の部品を1つ載せた画面（試験の用）
@MainActor @Observable private final class PickerHostBox {
    var phase: ScenePhase = .active
}

private struct PickerHostView: View {
    let app: AppModel
    let state: PickerSheetState<String>
    let box: PickerHostBox

    var body: some View {
        Color.clear
            .modifier(PickerSheetHost(app: app, state: state, onPicked: { _, _ in }))
            .background(TestMark(id: "mark.test.pickerhost"))
            .environment(\.scenePhase, box.phase)
    }
}

/// 試験の場面を、試験の側から出し入れする箱
@MainActor @Observable private final class StageBox {
    var shown = true
    var present: (() -> Void)?
    let external = PickerSheetState<String>()
}

/// 状態を画面の @State に置く版。出し入れで作り直される
private struct InnerStageView: View {
    let app: AppModel
    let stage: StageBox

    var body: some View {
        ZStack {
            if stage.shown { InnerPicker(app: app, stage: stage) }
        }
    }
}

private struct InnerPicker: View {
    let app: AppModel
    let stage: StageBox
    @State private var picker = PickerSheetState<String>()

    var body: some View {
        Color.clear
            .modifier(PickerSheetHost(app: app, state: picker, onPicked: { _, _ in }))
            .background(TestMark(id: "mark.test.inner"))
            .onAppear { stage.present = { picker.present(.sendDocument, context: "A") } }
    }
}

/// 状態を外から渡す版
private struct ExternalStageView: View {
    let app: AppModel
    let stage: StageBox

    var body: some View {
        ZStack {
            if stage.shown {
                Color.clear
                    .modifier(PickerSheetHost(app: app, state: stage.external, onPicked: { _, _ in }))
                    .background(TestMark(id: "mark.test.external"))
            }
        }
    }
}

@MainActor @Observable private final class TwoHostBox {
    var secondShown = true
}

/// 2つの選ぶ画面の部品。2つ目は、箱の値で消せる
private struct TwoHostsView: View {
    let app: AppModel
    let first: PickerSheetState<String>
    let second: PickerSheetState<String>
    let box: TwoHostBox

    var body: some View {
        ZStack {
            Color.clear
                .modifier(PickerSheetHost(app: app, state: first, onPicked: { _, _ in }))
                .background(TestMark(id: "mark.test.two"))
            if box.secondShown {
                Color.clear
                    .modifier(PickerSheetHost(app: app, state: second, onPicked: { _, _ in }))
                    .background(TestMark(id: "mark.test.two.second"))
            }
        }
    }
}

/// 画面の変化（SwiftUI の onChange や、出終わり）が届くまで、最大3秒待つ（状態を見て待つ）
@MainActor func settle(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(3)
    while true {
        if condition() { return true }
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(20))
    }
}

/// 負の観察: 条件が1秒のあいだ一度も成り立たないことを確かめる。成り立てば false
@MainActor func staysFalse(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(1)
    while ContinuousClock.now < deadline {
        if condition() { return false }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return !condition()
}
