import XCTest

/// 見張り（run.sh --watch）への命令の受け渡し（設計 9.3）。
/// UI テストのプロセスは Mac のコマンドを直接は起こせないので、T/cmd（FIFO）に「<id> TAB <命令> TAB 引数…」を1行書き、
/// 見張りが書く T/out/<id>.done（と .out・.err・.rc）ができるまで、期限つきで完了の印を見る。
/// 決まった時間だけ待つ sleep はしない（完了の印を見て、期限を過ぎたら失敗にする）。
struct HostBridge: Sendable {
    struct Result: Equatable, Sendable {
        let out: String
        let err: String
        let rc: Int
    }

    enum Failure: Error, Equatable {
        /// 見張りが FIFO を読んでいない（書けない）
        case notListening
        /// 期限までに完了の印が出なかった
        case timedOut
        /// 完了の印は出たが、結果のファイルが読めない
        case badResult
    }

    let directory: URL
    let deadline: TimeInterval

    init(directory: URL, deadline: TimeInterval = 60) {
        self.directory = directory
        self.deadline = deadline
    }

    /// 命令を1つ送り、完了するまで待って結果を返す。引数にタブ・改行は使えない。
    /// 命令が失敗しても（知らない命令など）、結果（rc と err）を返す。送れない・期限切れは投げる。
    func run(_ args: [String]) throws -> Result {
        let id = "t" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let line = ([id] + args).joined(separator: "\t") + "\n"
        let cmd = directory.appendingPathComponent("cmd").path
        // O_NONBLOCK: 読み手（見張り）がいなければ、待たずに ENXIO で失敗する（止まらない）
        let fd = open(cmd, O_WRONLY | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.notListening }
        defer { close(fd) }
        let bytes = Array(line.utf8)
        let written = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard written == bytes.count else { throw Failure.notListening }

        let out = directory.appendingPathComponent("out", isDirectory: true)
        let done = out.appendingPathComponent("\(id).done").path
        let limit = Date().addingTimeInterval(deadline)
        // 完了の印を見て待つ（状態を見る。期限で打ち切る）
        while !FileManager.default.fileExists(atPath: done) {
            if Date() >= limit { throw Failure.timedOut }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard let rcText = try? String(contentsOf: out.appendingPathComponent("\(id).rc"), encoding: .utf8),
              let rc = Int(rcText.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw Failure.badResult
        }
        // 出力のファイルは、空でも必ずある（run.sh が先に作る）。読めないのを「空」と取り違えない
        guard let stdout = try? String(contentsOf: out.appendingPathComponent("\(id).out"), encoding: .utf8),
              let stderr = try? String(contentsOf: out.appendingPathComponent("\(id).err"), encoding: .utf8) else {
            throw Failure.badResult
        }
        return Result(out: stdout, err: stderr, rc: rc)
    }
}
