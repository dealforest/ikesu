/// 呼んだ時刻から duration 後の期限を、その場で決め、その時刻まで眠る閉包を返す。
/// **待ちを張る所は、Task を作る前にこれを呼ぶ**（Task の中で sleep(for:) を呼ぶと、Task が走り出すまでの遅れが、期限に足される）。
/// 取り消されたら、閉包は CancellationError を投げる
public func deadlineSleep(_ clock: any Clock<Duration>, after duration: Duration) -> @Sendable () async throws -> Void {
    openedDeadlineSleep(clock, after: duration)   // any Clock<Duration> のままでは now の型が開けないので、総称の関数で開く
}

private func openedDeadlineSleep<C: Clock>(_ clock: C, after duration: Duration) -> @Sendable () async throws -> Void where C.Duration == Duration {
    let deadline = clock.now.advanced(by: duration)
    return { try await clock.sleep(until: deadline, tolerance: nil) }
}
