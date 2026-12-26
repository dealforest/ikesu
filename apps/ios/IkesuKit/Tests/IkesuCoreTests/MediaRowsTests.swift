import XCTest
import IkesuProtocol
import IkesuCore

/// MediaRows（K/MainActivity.kt:546-584 と同じ順。media_items は全部、本文のパスは名前が重ならないものだけ）の試験
final class MediaRowsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func item(media: [JSONValue]? = nil, body: JSONValue? = nil, title: JSONValue? = nil) -> JSONValue {
        var o: [String: JSONValue] = [:]
        if let media { o["media_items"] = .array(media) }
        if let body { o["body"] = body }
        if let title { o["title"] = title }
        return .object(o)
    }

    private func mediaItem(_ key: String, name: String? = nil, kind: JSONValue? = nil, size: JSONValue? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["key": .string(key)]
        if let name { o["name"] = .string(name) }
        if let kind { o["kind"] = kind }
        if let size { o["size"] = size }
        return .object(o)
    }

    private func rows(_ it: JSONValue, cached: (MediaLocator) -> Date? = { _ in nil }) -> [MediaRow] {
        MediaRows.rows(item: it, remoteId: "r1", cached: cached, now: now)
    }

    /// 同じファイル名でも、キーが違えば別の行（media_items は全部出す）
    func testSameNameDifferentKeysAreTwoRows() {
        let r = rows(item(media: [mediaItem("m0", name: "out.png"), mediaItem("m1", name: "out.png")]))
        XCTAssertEqual(r.map(\.name), ["out.png", "out.png"])
        XCTAssertEqual(r.map(\.locator), [.decision(remoteId: "r1", key: "m0"), .decision(remoteId: "r1", key: "m1")])
    }

    /// 並び順は、media_items の順。10件（偶然そろわない数）で、途中に本文のパスが混ざっても、items の順は崩れない
    func testTenItemsKeepOrderAndBodyPathsComeAfter() {
        let media = (0..<10).map { mediaItem("k\($0)", name: "f\($0).png") }
        let r = rows(item(media: media, body: .string("/x/z.png")))
        XCTAssertEqual(r.count, 11)
        XCTAssertEqual(r.prefix(10).map(\.name), (0..<10).map { "f\($0).png" })
        XCTAssertEqual(r.last?.locator, .path("/x/z.png"))
    }

    /// 本文のパスは、media_items に出た名前と同じなら行を増やさない。違う名前のものは足す
    func testBodyPathSkippedOnlyWhenNameAlreadyShown() {
        let r = rows(item(media: [mediaItem("m0", name: "out.png")], body: .string("/a/out.png と /b/other.png")))
        XCTAssertEqual(r.map(\.name), ["out.png", "other.png"])
        XCTAssertEqual(r.map(\.locator), [.decision(remoteId: "r1", key: "m0"), .path("/b/other.png")])
    }

    /// 本文の中で同じ名前のパスが2つあれば、1つだけ（最初のもの）
    func testSameNameInBodyShowsOnce() {
        let r = rows(item(body: .string("/x/a.png\n/y/a.png")))
        XCTAssertEqual(r.count, 1)
        XCTAssertEqual(r.first?.locator, .path("/x/a.png"))
    }

    /// キーの無い項目は行にならず、その名前も「出した」数えに入らない（K と同じ）
    func testItemWithEmptyKeyIsSkippedAndDoesNotReserveName() {
        let r = rows(item(media: [mediaItem("", name: "a.png"), mediaItem("m1")], body: .string("/p/a.png")))
        XCTAssertEqual(r.map(\.name), ["m1", "a.png"])
        XCTAssertEqual(r.last?.locator, .path("/p/a.png"))
    }

    /// media_items に、オブジェクトでない値・キーが文字列でない値が混ざっても、その分だけ飛ばす（落ちない）
    func testNonObjectItemsAreSkipped() {
        let r = rows(item(media: [.string("x"), .int(3), .null, .object(["key": .int(5)]), mediaItem("ok", name: "ok.png")]))
        XCTAssertEqual(r.map(\.name), ["ok.png"])
    }

    /// 名前が無いときは、キーを名前にする。名前が文字列でないときも、キーを名前にする
    func testNameFallsBackToKey() {
        let r = rows(item(media: [mediaItem("m0"), .object(["key": .string("m2"), "name": .int(9)])]))
        XCTAssertEqual(r.map(\.name), ["m0", "m2"])
    }

    /// 種類: image・video・html は、そのまま。知らない値・文字列でない値は other（画像の絵）。種類の無いものは image
    func testKindMapping() {
        let kinds: [JSONValue?] = [.string("image"), .string("video"), .string("html"), .string("zip"), .int(1), nil]
        let expect: [MediaKind] = [.image, .video, .html, .other, .image, .image]
        let r = rows(item(media: kinds.enumerated().map { mediaItem("k\($0.offset)", kind: $0.element) }))
        XCTAssertEqual(r.map(\.kind), expect)
    }

    /// 本文のパスの種類は、拡張子で決まる（video・html・image）
    func testBodyPathKinds() {
        let r = rows(item(body: .string("/a/v.mp4 /a/p.html /a/i.jpg")))
        XCTAssertEqual(r.map(\.kind), [.video, .html, .image])
        XCTAssertNil(r[0].size, "パスから足した行は size を持たない")
    }

    /// 大きさ: PC が正の整数で入れたときだけ入る。型違い・null・負・0・小数・大きすぎる数（1e30）は nil
    func testSizeOnlyForPositiveIntegers() {
        let sizes: [JSONValue?] = [.int(1_258_291), .int(0), .int(-1), .string("12"), .null, nil, .double(1e30), .double(2.5), .double(3.0), .int(Int64.max)]
        let r = rows(item(media: sizes.enumerated().map { mediaItem("k\($0.offset)", size: $0.element) }))
        XCTAssertEqual(r.map(\.size), [1_258_291, nil, nil, nil, nil, nil, nil, nil, 3, Int64.max])
    }

    /// 残り時間: 置き場にあるものだけ。同じ PC の2件（どちらも m0）でも、判断待ちの id で引くので、取った方の行にだけ入る
    func testRemainingOnlyForCachedSameKeyOtherDecision() {
        let it = item(media: [mediaItem("m0", name: "a.png")])
        let r = MediaRows.rows(item: it, remoteId: "r1", cached: { locator in
            locator == .decision(remoteId: "r1", key: "m0") ? self.now.addingTimeInterval(2 * 3600) : nil
        }, now: now)
        XCTAssertEqual(r.first?.remaining, "あと2時間で自動削除")
        let other = MediaRows.rows(item: it, remoteId: "r2", cached: { locator in
            locator == .decision(remoteId: "r1", key: "m0") ? self.now.addingTimeInterval(2 * 3600) : nil
        }, now: now)
        XCTAssertNil(other.first?.remaining, "判断待ちの id が違えば、同じ key でも置き場は別")
    }

    /// 本文のパスにも、置き場の残り時間が入る
    func testRemainingForCachedPath() {
        let r = MediaRows.rows(item: item(body: .string("/a/x.png")), remoteId: "r1", cached: { locator in
            locator == .path("/a/x.png") ? self.now.addingTimeInterval(30 * 60) : nil
        }, now: now)
        XCTAssertEqual(r.first?.remaining, "あと30分で自動削除")
    }

    /// 1つもなければ空（media_items も本文も無い）
    func testEmptyItemGivesNoRows() {
        XCTAssertEqual(rows(item()), [])
        XCTAssertEqual(rows(.object([:])), [])
    }

    /// 本文の補足（title の後の部分）からもパスを見つける（K の rest と同じ入力を使う）
    func testPathFoundInRestAfterTitle() {
        let r = rows(item(body: .string("見出し\n/p/c.png"), title: .string("見出し")))
        XCTAssertEqual(r.map(\.locator), [.path("/p/c.png")])
    }

    /// 大きすぎる文字列・想定外の型が本文に来ても落ちない（本文が文字列でなければ空として扱う）
    func testNonStringBodyIsTreatedAsEmpty() {
        XCTAssertEqual(rows(item(body: .int(5))), [])
        XCTAssertEqual(rows(item(body: .null)), [])
    }
}
