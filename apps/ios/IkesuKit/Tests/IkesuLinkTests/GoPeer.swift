import Foundation

/// Go の相手（bridge の Noise の応答側。apps/android/app/src/test/testdata/peer.go）を1つ起こす。
/// 実行ファイルは `check.sh` がビルドし、環境変数 `IKESU_GO_PEER` で渡す（試験の中ではビルドしない）。
/// 標準出力の1行目は「アドレス 16進の bridge の公開鍵（32バイト）」。閉じる時は標準入力を閉じる（peer.go の終わり）。
final class GoPeer {
    enum StartError: Error, Equatable { case missingExecutable(String), badHandshakeLine(String) }

    /// 環境変数の実行ファイル（無ければ nil）
    static var executablePath: String? { ProcessInfo.processInfo.environment["IKESU_GO_PEER"] }

    let address: String          // 例: 127.0.0.1:53211
    let bridgePublicKey: Data    // 32 バイト
    private let process: Process
    private let input: Pipe

    init(executable: String) throws {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw StartError.missingExecutable(executable)
        }
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        self.process = process
        self.input = input
        let line = try GoPeer.readLine(from: output.fileHandleForReading)
        let parts = line.split(separator: " ")
        guard parts.count == 2, let key = GoPeer.hexData(String(parts[1])), key.count == 32 else {
            throw StartError.badHandshakeLine(line)
        }
        address = String(parts[0])
        bridgePublicKey = key
    }

    /// 標準入力を閉じて、相手の終わりを待つ（tearDown で呼ぶ）
    func stop() {
        try? input.fileHandleForWriting.close()
        process.waitUntilExit()
    }

    /// 改行までの1行を読む（相手の起動の知らせ）
    private static func readLine(from handle: FileHandle) throws -> String {
        var bytes = Data()
        while true {
            let chunk = handle.readData(ofLength: 1)
            if chunk.isEmpty { break }
            if chunk[chunk.startIndex] == 0x0a { break }
            bytes.append(chunk)
        }
        guard let line = String(data: bytes, encoding: .utf8) else { throw StartError.badHandshakeLine("") }
        return line.trimmingCharacters(in: .whitespaces)
    }

    static func hexData(_ hex: String) -> Data? {
        guard hex.count % 2 == 0 else { return nil }
        var out = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }
}
