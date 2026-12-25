import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum Attachment {
    public static let maxCount = 4
    public static let maxBytes = 20 * 1024 * 1024
    /// KT/AttachmentTest.kt の readAtMost と同じ。先頭から limit バイトまでを読み、それより先は読まない。
    /// **読み取りの失敗（read が -1 を返した・読み終えた時に streamError がある）は、途中まで読んだ中身を捨てて投げる**（0 = 終わり、とは別に扱う。Kotlin は例外になるが、InputStream は -1 を返すだけ。フォルダを指すストリームは、open() が成功して read が -1 になる）。開いていないストリームは、この中で開く
    public static func readAtMost(_ stream: InputStream, limit: Int) throws -> Data {
        let opened = stream.streamStatus == .notOpen
        if opened { stream.open() }
        defer { if opened { stream.close() } }
        if stream.streamStatus == .error { throw ReadFailure.failed }
        var out = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while out.count < limit {
            let want = min(buffer.count, limit - out.count)
            let count = stream.read(&buffer, maxLength: want)
            if count < 0 { throw ReadFailure.failed }
            if count == 0 { break }
            out.append(contentsOf: buffer[0..<count])
        }
        if stream.streamError != nil { throw ReadFailure.failed }
        return out
    }
    public enum ReadFailure: Error, Equatable, Sendable { case failed }
    /// 中身の先頭が、bridge が回答の添付として受ける4形式（PNG・JPEG・GIF・WebP。internal/bridge/core/attachments.go:53-74 と同じ見分け方）のどれかなら true。HEIC・TIFF・空・短すぎる、は false。
    /// **先頭を見るだけ**（画像として取り出せるかは見ない。それは prepare が見る）。使うのは prepare だけ。PC の画面へ送る写真・ファイルには使わない
    public static func isAcceptedImage(_ head: Data) -> Bool {
        let bytes = [UInt8](head.prefix(12))
        guard bytes.count >= 6 else { return false }   // 短すぎる（一番短い署名は GIF の6バイト）
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return true }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return true }
        if bytes.starts(with: Array("GIF87a".utf8)) || bytes.starts(with: Array("GIF89a".utf8)) { return true }
        if bytes.count == 12, bytes.starts(with: Array("RIFF".utf8)), Array(bytes[8..<12]) == Array("WEBP".utf8) {
            return true
        }
        return false
    }
    public enum PrepareFailure: Error, Equatable, Sendable { case unreadable, tooLarge }   // unreadable = 読めなかった・画像でない・変えられない（「画像を開けません」）。tooLarge = limit を超えた（Attachment.message(.tooLarge)）
    /// **回答の添付を、選んだ中身から、下書きに足せる形にするまでの全部**（読む → 大きさ → 形式 → 変えた後の大きさ）。**MainActor の外で走る**（大きな写真の変換で画面を止めない。**これを守るのは、@concurrent の宣言**: 試験では確かめられないので、@concurrent を外さない・@MainActor を付けない・(2) から後を MainActor へ移さない）。
    /// 呼ぶのは DecisionDetailModel.addAttachment だけで、**待つのは、この1回だけ**（変換だけを別に待つ道を作らない）。順:
    /// (1) load を呼ぶ（MainActor へ戻って呼ぶ）。**nil（選んだ・撮ったのに、中身を読めなかった）→ .failure(.unreadable)**（選ばずに閉じた・撮らずに閉じた時は、画面の側が addAttachment を呼ばないので、ここへは来ない）。
    /// (2) **大きさ**: limit を超えていれば .failure(.tooLarge)（上限で切られた中身を、変換に通さない）。
    /// (3) **画像として取り出せるか**: CGImageSourceCreateWithData と **CGImageSourceCreateImageAtIndex（0 番）の両方**が成功しなければ .failure(.unreadable)（先頭だけ JPEG で、絵の無い 20 バイトの中身を断る。画像源が作れても、絵が取れないことがある）。
    /// (4) **形式**: isAcceptedImage が true なら、**元のバイト列のまま**。false なら、ImageIO で**元の画像源から**書き出す（CGImageDestinationAddImageFromSource。描き直さない = 向きの情報を保つ）。
    ///     **元に透過があれば PNG、無ければ JPEG**（JPEG にすると、透けた所が黒くなる）。書き出した中身も、(3) と同じに取り出せることを確かめる（だめなら .failure(.unreadable)）。
    /// (5) **変えた後の大きさ**を、もう一度 limit と比べる（超えていれば .failure(.tooLarge)）。(6) .success(中身)。
    /// limit は、ふつう Attachment.maxBytes（試験は小さい値を渡して、変える前は上限以内・変えた後は超える、を作る）
    @concurrent public static func prepare(limit: Int, load: @MainActor () async -> Data?) async -> Result<Data, PrepareFailure> {
        guard let raw = await load() else { return .failure(.unreadable) }
        if raw.count > limit { return .failure(.tooLarge) }
        guard let source = CGImageSourceCreateWithData(raw as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return .failure(.unreadable)
        }
        let out: Data
        if isAcceptedImage(raw) {
            out = raw
        } else {
            guard let converted = encode(source, png: hasAlpha(image)),
                  let check = CGImageSourceCreateWithData(converted as CFData, nil),
                  CGImageSourceCreateImageAtIndex(check, 0, nil) != nil else {
                return .failure(.unreadable)
            }
            out = converted
        }
        if out.count > limit { return .failure(.tooLarge) }
        return .success(out)
    }
    public enum Rejection: Equatable, Sendable { case tooMany, tooLarge }
    /// 回答に足してよいか。count は今の枚数、bytes は足す1枚の大きさ。4枚あれば tooMany、maxBytes を1バイトでも超えれば tooLarge
    public static func check(count: Int, bytes: Int) -> Rejection? {
        if count >= maxCount { return .tooMany }
        if bytes > maxBytes { return .tooLarge }
        return nil
    }
    public static func message(_ rejection: Rejection) -> String {   // tooLarge は「画像は1枚20MBまでです」（K/MainActivity.kt:920）。tooMany は「画像は4枚までです」（iOS だけの文。設計 6.7）
        switch rejection {
        case .tooLarge: return "画像は1枚20MBまでです"
        case .tooMany: return "画像は4枚までです"
        }
    }

    private static func hasAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: return true
        }
    }

    /// 元の画像源から書き出す（描き直さない。向きの情報などの metadata は元のまま）。
    private static func encode(_ source: CGImageSource, png: Bool) -> Data? {
        let type = png ? UTType.png : UTType.jpeg
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImageFromSource(dest, source, 0, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}
