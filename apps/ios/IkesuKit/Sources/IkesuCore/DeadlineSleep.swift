/// 呼んだ時刻から duration 後の期限を、その場で決め、その時刻まで眠る閉包を返す。
/// **待ちを張る所は、Task を作る前にこれを呼ぶ**（Task の中で sleep(for:) を呼ぶと、Task が走り出すまでの遅れが、期限に足される）。
/// 取り消されたら、閉包は CancellationError を投げる
public func deadlineSleep(_ clock: any Clock<Duration>, after duration: Duration) -> @Sendable () async throws -> Void {
    openedDeadlineSleep(clock, after: duration)   // any Clock<Duration> のままでは now の型が開けないので、総称の関数で開く
}

/// 呼んだ時刻からの経過を返す閉包（「前の知らせから1秒以内か」のように、その場で比べる物に使う。時計の Task が走る順に左右されない）
public func elapsedTime(_ clock: any Clock<Duration>) -> @Sendable () -> Duration { openedElapsedTime(clock) }

private func openedElapsedTime<C: Clock>(_ clock: C) -> @Sendable () -> Duration where C.Duration == Duration {
    let start = clock.now
    return { start.duration(to: clock.now) }
}

private func openedDeadlineSleep<C: Clock>(_ clock: C, after duration: Duration) -> @Sendable () async throws -> Void where C.Duration == Duration {
    let deadline = clock.now.advanced(by: duration)
    return { try await clock.sleep(until: deadline, tolerance: nil) }
}
