import Darwin

/// このプロセスが今までに使った CPU の時間（全部のスレッドの合計。待ちを含まない）。2回読んだ差が、間の処理の重さになる。
/// 壁時計で比べると、処理が軽くても、Mac がほかの仕事で混んでいる時に上限を超える。
func cpuNow() -> Duration { .nanoseconds(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) }
