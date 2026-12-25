import CoreGraphics
import Foundation
import ImageIO
import IkesuCore
import UniformTypeIdentifiers
import XCTest

/// 開閉の状態を自分で持つ InputStream の土台（InputStream(data:) を継ぐと、状態は CF 側に任されて使えない）。
private class ScriptedStream: InputStream {
    private var state: Stream.Status = .notOpen

    init() {
        super.init(data: Data())
    }

    override var streamStatus: Stream.Status { state }
    override var streamError: Error? { nil }
    override func open() { state = .open }
    override func close() { state = .closed }
}

/// 中身を先頭から返し、読んだ量を数える。limit より先を読まないことを見る。
private final class CountingStream: ScriptedStream {
    private let bytes: Data
    private var offset = 0
    private(set) var returned = 0

    init(_ bytes: Data) {
        self.bytes = bytes
        super.init()
    }

    override func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength len: Int) -> Int {
        let count = min(len, bytes.count - offset)
        guard count > 0 else { return 0 }
        for index in 0..<count { buffer[index] = bytes[offset + index] }
        offset += count
        returned += count
        return count
    }
}

/// 100 バイトを返した後に -1（失敗）を返す。
private final class FailingStream: ScriptedStream {
    private var served = 0

    override func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength len: Int) -> Int {
        if served >= 100 { return -1 }
        let count = min(len, 100 - served)
        for index in 0..<count { buffer[index] = 7 }
        served += count
        return count
    }
}

final class AttachmentTests: XCTestCase {
    // MARK: readAtMost

    func testReadAtMostReadsShortAndOversizedWithoutReadingPastLimit() throws {
        let bytes = Data((0..<10_000).map { UInt8($0 % 256) })
        XCTAssertEqual(try Attachment.readAtMost(InputStream(data: bytes), limit: 10_001), bytes)

        let counting = CountingStream(bytes)
        let head = try Attachment.readAtMost(counting, limit: 9_000)
        XCTAssertEqual(head, bytes.prefix(9_000))
        XCTAssertEqual(counting.returned, 9_000, "limit より先を読んではいけない")
    }

    func testReadAtMostThrowsWhenReadFailsAfterSomeBytes() {
        XCTAssertThrowsError(try Attachment.readAtMost(FailingStream(), limit: 1_000)) { error in
            XCTAssertEqual(error as? Attachment.ReadFailure, .failed)
        }
    }

    func testReadAtMostThrowsWhenFolderIsGiven() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ikesu-attachment-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let stream = try XCTUnwrap(InputStream(url: folder))
        XCTAssertThrowsError(try Attachment.readAtMost(stream, limit: 1_000)) { error in
            XCTAssertEqual(error as? Attachment.ReadFailure, .failed)
        }
    }

    func testReadAtMostReturnsEmptyForEmptyInput() throws {
        XCTAssertEqual(try Attachment.readAtMost(InputStream(data: Data()), limit: 1_000), Data())
    }

    // MARK: isAcceptedImage

    func testIsAcceptedImageAcceptsTheFourBridgeFormats() throws {
        XCTAssertTrue(Attachment.isAcceptedImage(try makeImage(.png).prefix(12)))
        XCTAssertTrue(Attachment.isAcceptedImage(try makeImage(.jpeg).prefix(12)))
        XCTAssertTrue(Attachment.isAcceptedImage(try makeImage(.gif).prefix(12)))
        XCTAssertTrue(Attachment.isAcceptedImage(try webp()))
        XCTAssertTrue(Attachment.isAcceptedImage(Data("GIF87a".utf8)))
    }

    func testIsAcceptedImageRejectsHEICTIFFOtherRiffAndShortInput() throws {
        XCTAssertFalse(Attachment.isAcceptedImage(try heicOpaque()))
        XCTAssertFalse(Attachment.isAcceptedImage(Data([0x49, 0x49, 0x2A, 0x00, 0, 0, 0, 0, 0, 0, 0, 0])))
        XCTAssertFalse(Attachment.isAcceptedImage(Data("RIFF\u{0}\u{0}\u{0}\u{0}WAVE".utf8)))
        XCTAssertFalse(Attachment.isAcceptedImage(Data()))
        XCTAssertFalse(Attachment.isAcceptedImage(Data([0xFF, 0xD8, 0xFF])))
    }

    // MARK: prepare

    func testPrepareKeepsAcceptedFormatsAsTheySent() async throws {
        for data in [try makeImage(.png), try makeImage(.jpeg), try makeImage(.gif), try webp()] {
            let out = try await runPrepare(data).get()
            XCTAssertEqual(out, data)
        }
    }

    func testPrepareKeepsOrientationWhenHEICBecomesJPEG() async throws {
        let heic = try heicOpaque()
        XCTAssertEqual(try orientation(of: heic), 6)
        let out = try await runPrepare(heic).get()
        XCTAssertEqual(Array(out.prefix(3)), [0xFF, 0xD8, 0xFF])
        XCTAssertNotNil(CGImageSourceCreateImageAtIndex(try XCTUnwrap(CGImageSourceCreateWithData(out as CFData, nil)), 0, nil))
        XCTAssertEqual(try orientation(of: out), 6)
    }

    func testPrepareKeepsAlphaAsPNGWhenHEICHasTransparency() async throws {
        let heic = try heicAlpha()
        XCTAssertEqual(try orientation(of: heic), 6)
        let out = try await runPrepare(heic).get()
        XCTAssertEqual(Array(out.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        XCTAssertEqual(try orientation(of: out), 6)
    }

    func testPrepareFailsWhenPictureHasNoImage() async {
        let failure = await runPrepare(AttachmentFixtures.emptyJPEG).failure
        XCTAssertEqual(failure, .unreadable)
    }

    func testPrepareFailsForNonImagesAndEmptyInput() async {
        let failure = await runPrepare(Data("hello".utf8)).failure
        XCTAssertEqual(failure, .unreadable)
        let empty = await runPrepare(Data()).failure
        XCTAssertEqual(empty, .unreadable)
    }

    func testPrepareFailsForTruncatedHEIC() async throws {
        let heic = try heicOpaque()
        let truncated = await runPrepare(heic.prefix(heic.count / 2)).failure
        XCTAssertEqual(truncated, .unreadable)
    }

    func testPrepareFailsBeforeConvertingWhenInputIsOneByteTooLarge() async throws {
        // 先頭だけ HEIC で、絵としては開けない中身。変換へ進む実装なら .unreadable になる
        let head = try heicOpaque().prefix(12)
        let limit = 100
        let input = head + Data(repeating: 0, count: limit + 1 - head.count)
        let tooBig = await runPrepare(input, limit: limit).failure
        XCTAssertEqual(tooBig, .tooLarge)
        let fits = await runPrepare(input.prefix(limit), limit: limit).failure
        XCTAssertEqual(fits, .unreadable)
    }

    func testPrepareFailsWhenConvertedJPEGIsTooLarge() async throws {
        let heic = try heicOpaque()
        let failure = await runPrepare(heic, limit: heic.count).failure
        XCTAssertEqual(failure, .tooLarge)
    }

    func testPrepareFailsWhenLoadReturnsNil() async {
        let failure = await Attachment.prepare(limit: Attachment.maxBytes) { nil }.failure
        XCTAssertEqual(failure, .unreadable)
    }

    func testPrepareLoadsOnMainActor() async throws {
        let png = try makeImage(.png)
        let result = await Attachment.prepare(limit: Attachment.maxBytes) { @MainActor () async -> Data? in
            MainActor.assertIsolated()
            return png
        }
        XCTAssertEqual(try result.get(), png)
    }

    // MARK: check and message

    func testCheckAllowsUpToFourPicturesAndTwentyMegabytes() {
        XCTAssertNil(Attachment.check(count: 0, bytes: 1))
        XCTAssertNil(Attachment.check(count: 3, bytes: 1))
        XCTAssertNil(Attachment.check(count: 3, bytes: Attachment.maxBytes))
        XCTAssertEqual(Attachment.check(count: 4, bytes: 1), .tooMany)
        XCTAssertEqual(Attachment.check(count: 3, bytes: Attachment.maxBytes + 1), .tooLarge)
        XCTAssertEqual(Attachment.check(count: 4, bytes: Attachment.maxBytes + 1), .tooMany)
    }

    func testMessageTexts() {
        XCTAssertEqual(Attachment.message(.tooLarge), "画像は1枚20MBまでです")
        XCTAssertEqual(Attachment.message(.tooMany), "画像は4枚までです")
    }

    // MARK: helpers

    private func runPrepare(_ data: Data?, limit: Int = Attachment.maxBytes) async -> Result<Data, Attachment.PrepareFailure> {
        await Attachment.prepare(limit: limit) { data }
    }

    private func heicOpaque() throws -> Data {
        try XCTUnwrap(AttachmentFixtures.decode(AttachmentFixtures.heicOpaqueBase64))
    }

    private func heicAlpha() throws -> Data {
        try XCTUnwrap(AttachmentFixtures.decode(AttachmentFixtures.heicAlphaBase64))
    }

    private func webp() throws -> Data {
        try XCTUnwrap(AttachmentFixtures.decode(AttachmentFixtures.webpBase64))
    }

    private func orientation(of data: Data) throws -> Int {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        return try XCTUnwrap((props[kCGImagePropertyOrientation] as? NSNumber)?.intValue)
    }

    /// 1×1 の赤い絵を、ImageIO で指定の形式に書き出す（PNG・JPEG・GIF。HEIC と WebP は書き出さない）。
    private func makeImage(_ type: UTType) throws -> Data {
        let space = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        let image = try XCTUnwrap(context.makeImage())
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }
}

private extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
