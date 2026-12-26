import XCTest
import IkesuCore
import IkesuFeatures
import IkesuProtocol

/// ファイルを送る（選ぶ・読む・送る・保存の知らせ・片付け）
@MainActor final class FileSendModelTests: XCTestCase {
    /// モデルは AppModel を弱く持つ。試験の中で、AppModel を生かしておく（試験の間ずっと）
    private var kept: AppModel?
    private var release: CheckedContinuation<Data?, Never>?
    private func operable() async throws -> (AppModel, World, FakeLink, FileSendModel) {
        let (app, w, link) = try await openedScreen()
        kept = app
        return (app, w, link, FileSendModel(app: app))
    }

    private func fileSent(_ link: FakeLink) -> [JSONValue] {
        link.sent.filter { $0["type"]?.stringValue == "screen_file" }
    }

    func testBeginReturnsTargetWhenOperable() async throws {
        let (_, _, _, m) = try await operable()
        XCTAssertNotNil(m.begin())
    }

    func testBeginNilWhenNotOperableAndShowsToast() async throws {
        let (app, _) = startedApp()
        let m = FileSendModel(app: app)
        XCTAssertNil(m.begin())
        XCTAssertNotNil(app.ui.toast, "送れない理由を知らせる")
    }

    /// 待たせていた依頼を出す前の確認。送り先が今も有効なら true（知らせは出さない）
    func testConfirmTrueWhileTargetIsCurrent() async throws {
        let (app, _, _, m) = try await operable()
        let target = try XCTUnwrap(m.begin())
        XCTAssertTrue(m.confirm(target))
        XCTAssertNil(app.ui.toast, "有効な送り先では、知らせを出さない")
    }

    /// 選んでいる間に画面が閉じた（送り先が無効になった）: false。begin() と同じ理由の文を出す
    func testConfirmFalseAfterScreenClosedAndShowsToast() async throws {
        let (app, _, link, m) = try await operable()
        let target = try XCTUnwrap(m.begin())
        link.emit(.message(jmsg("screen_closed", ["screen": .int(5)])))
        try await waitFor { app.screen.screenId == nil }
        XCTAssertFalse(app.screen.isCurrent(target), "（前提）送り先は、もう有効でない")
        XCTAssertFalse(m.confirm(target))
        XCTAssertNotNil(app.ui.toast, "送れない理由を知らせる")
    }

    func testPickedSendsFileWithGivenName() async throws {
        let (_, _, link, m) = try await operable()
        let target = try XCTUnwrap(m.begin())
        await m.picked(target: target, name: "a.txt", fileExtension: "txt") { Data([1, 2, 3]) }
        XCTAssertEqual(fileSent(link).count, 1)
        XCTAssertEqual(fileSent(link).first?["name"]?.stringValue, "a.txt")
    }

    func testPickedWithoutNameUsesPhotoNameWithExtension() async throws {
        let (_, _, link, m) = try await operable()
        let target = try XCTUnwrap(m.begin())
        await m.picked(target: target, name: nil, fileExtension: "jpg") { Data([1]) }
        let name = fileSent(link).first?["name"]?.stringValue ?? ""
        XCTAssertTrue(name.hasPrefix("photo-") && name.hasSuffix(".jpg"), "名前が無ければ photo-…jpg: \(name)")
    }

    func testPickedWithoutExtensionUsesBin() async throws {
        let (_, _, link, m) = try await operable()
        let target = try XCTUnwrap(m.begin())
        await m.picked(target: target, name: nil, fileExtension: "") { Data([1]) }
        XCTAssertTrue((fileSent(link).first?["name"]?.stringValue ?? "").hasSuffix(".bin"), "拡張子が無ければ bin")
    }

    func testReadFailureShowsFileBanner() async throws {
        let (app, _, _, m) = try await operable()
        let target = try XCTUnwrap(m.begin())
        await m.picked(target: target, name: "a.txt", fileExtension: "txt") { nil }
        XCTAssertNotNil(app.ui.banner, "読めなかった時は、ファイルの帯を出す")
    }

    func testTooLargeFileShowsToastAndSendsNothing() async throws {
        let (app, _, link, m) = try await operable()
        let target = try XCTUnwrap(m.begin())
        await m.picked(target: target, name: "big", fileExtension: "bin") { Data(count: Attachment.maxBytes + 1) }
        XCTAssertEqual(app.ui.toast, "20 MB までのファイルを選んでください")
        XCTAssertTrue(fileSent(link).isEmpty)
    }

    func testPickedClearsPreviousFileBanner() async throws {
        let (app, _, _, m) = try await operable()
        let target = try XCTUnwrap(m.begin())
        await m.picked(target: target, name: "a", fileExtension: "txt") { nil }
        XCTAssertNotNil(app.ui.banner, "読めなかった帯を出す")
        await m.picked(target: target, name: "b", fileExtension: "txt") { Data([1]) }
        XCTAssertNil(app.ui.banner, "次のファイルを選んだら、前の帯は消す")
    }

    /// A で読み込み中のまま B へ移り、B で送っているファイルがあれば、その表示を出す（A の読み込みは出さない）
    func testLoadingOnOtherPCShowsSendingOnCurrentPC() async throws {
        let (app, w, linkA, m) = try await operable()
        let ta = try XCTUnwrap(m.begin())
        let loading = Task { @MainActor in
            await m.picked(target: ta, name: "a.txt", fileExtension: "txt") { await withCheckedContinuation { c in self.release = c } }
        }
        try await waitFor { m.progress == .loading(name: "a.txt") }
        // B を用意し、画面を開く
        let linkB = try await addOperable(app, w, machineOf("b"))
        app.selectMachine(id: "b")
        try await waitFor { linkB.sent.contains { $0["type"]?.stringValue == "screen_open" } }
        linkB.emit(.message(jmsg("screen_opened", ["screen": .int(6)])))
        try await waitFor { app.screen.screenId == 6 }
        XCTAssertTrue(app.screen.sendFile(name: "b.txt", data: Data([1]), target: try XCTUnwrap(app.screen.currentTarget())))
        XCTAssertEqual(m.progress, .sending(name: "b.txt"), "A の読み込みは出さず、B で送っている物を出す")
        // A の読み込みが、中身を持って終わる: B へは送らず、送れなかったと知らせる
        let (sentA, sentB) = (fileSent(linkA).count, fileSent(linkB).count)
        XCTAssertNil(app.ui.banner)
        release?.resume(returning: Data([9, 9]))
        await loading.value
        await settle()
        XCTAssertEqual(fileSent(linkB).count, sentB, "A を見ていた時に選んだファイルを、B へ送らない")
        XCTAssertEqual(fileSent(linkA).count, sentA, "見ていない A へも送らない")
        XCTAssertEqual(app.ui.banner?.text, ScreenSendBlock.fileFailureText)
        XCTAssertEqual(m.progress, .sending(name: "b.txt"), "B で送っている物の表示は変わらない")
    }

    func testProgressIsNilWhenNothingInFlight() async throws {
        let (_, _, _, m) = try await operable()
        XCTAssertNil(m.progress)
    }

    func testSavedBannerShowsPCAndPathThenClearsAfterThreeSeconds() async throws {
        let (_, w, link, m) = try await operable()
        link.emit(.message(jmsg("screen_file_saved", ["screen": .int(5), "path": .string("/tmp/x.png")])))
        try await waitFor { m.savedBanner != nil }
        XCTAssertEqual(m.savedBanner, "PC a に保存しました\n/tmp/x.png")
        try await waitFor { w.clock.waiting >= 1 }
        w.clock.advance(by: .seconds(3))
        try await waitFor { m.savedBanner == nil }
    }

    func testSavedBannerNotClearedBeforeThreeSeconds() async throws {
        let (_, w, link, m) = try await operable()
        link.emit(.message(jmsg("screen_file_saved", ["screen": .int(5), "path": .string("p")])))
        try await waitFor { m.savedBanner != nil }
        try await waitFor { w.clock.waiting >= 1 }
        w.clock.advance(by: .milliseconds(2999))
        await settle()
        XCTAssertNotNil(m.savedBanner, "3 秒より前は消さない")
    }

    func testSweepAllClearsSavedBanner() async throws {
        let (_, _, link, m) = try await operable()
        link.emit(.message(jmsg("screen_file_saved", ["screen": .int(5), "path": .string("p")])))
        try await waitFor { m.savedBanner != nil }
        m.sweep(.all)
        XCTAssertNil(m.savedBanner)
    }

    func testSweepTransportLostKeepsSavedBanner() async throws {
        let (_, _, link, m) = try await operable()
        link.emit(.message(jmsg("screen_file_saved", ["screen": .int(5), "path": .string("p")])))
        try await waitFor { m.savedBanner != nil }
        m.sweep(.transportLost(source: "a"))
        XCTAssertNotNil(m.savedBanner, "通信が切れただけでは、帯は時計が消す")
    }

    func testExactlyMaxBytesIsSent() async throws {
        let (_, _, link, m) = try await operable()
        let target = try XCTUnwrap(m.begin())
        await m.picked(target: target, name: "big.bin", fileExtension: "bin") { Data(count: Attachment.maxBytes) }
        XCTAssertEqual(fileSent(link).count, 1, "20 MB ちょうどは送れる")
    }

    func testEmptyNameUsesPhotoName() async throws {
        let (_, _, link, m) = try await operable()
        let target = try XCTUnwrap(m.begin())
        await m.picked(target: target, name: "", fileExtension: "png") { Data([1]) }
        let name = fileSent(link).first?["name"]?.stringValue ?? ""
        XCTAssertTrue(name.hasPrefix("photo-") && name.hasSuffix(".png"), "空の名前は既定の名前: \(name)")
    }

    func testMachineSweepClearsSavedBannerOfThatPC() async throws {
        let (_, _, link, m) = try await operable()
        link.emit(.message(jmsg("screen_file_saved", ["screen": .int(5), "path": .string("p")])))
        try await waitFor { m.savedBanner != nil }
        m.sweep(.machine(source: "a", reason: .revoked))
        XCTAssertNil(m.savedBanner, "保存した PC を片付けたら、帯も消す")
    }

    func testMachineSweepOfOtherPCKeepsSavedBanner() async throws {
        let (_, _, link, m) = try await operable()
        link.emit(.message(jmsg("screen_file_saved", ["screen": .int(5), "path": .string("p")])))
        try await waitFor { m.savedBanner != nil }
        m.sweep(.machine(source: "other", reason: .revoked))
        XCTAssertNotNil(m.savedBanner, "ほかの PC の片付けでは残す")
    }

    func testOldReadEndDoesNotHideNewerLoading() async throws {
        let (_, _, _, m) = try await operable()
        let target = try XCTUnwrap(m.begin())
        var releases: [CheckedContinuation<Data?, Never>] = []
        let first = Task { @MainActor in
            await m.picked(target: target, name: "first.txt", fileExtension: "txt") {
                await withCheckedContinuation { c in releases.append(c) }
            }
        }
        try await waitFor { m.progress == .loading(name: "first.txt") }
        let second = Task { @MainActor in
            await m.picked(target: target, name: "second.txt", fileExtension: "txt") {
                await withCheckedContinuation { c in releases.append(c) }
            }
        }
        try await waitFor { m.progress == .loading(name: "second.txt") }
        releases[0].resume(returning: nil)
        await first.value
        XCTAssertEqual(m.progress, .loading(name: "second.txt"), "古い読み込みの終わりは、新しい表示を消さない")
        releases[1].resume(returning: nil)
        await second.value
    }
}
