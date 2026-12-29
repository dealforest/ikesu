#if IKESU_TEST_HOOKS && targetEnvironment(simulator)
import Foundation

/// 試験用の判断（配布には入らない。AnimLog からだけ使う）。
/// UIKit が、同じ動きの「始まり」を2回数える事がある（同じ持ち主・同じ層・同じ鍵・同じ開始時刻で、終わりを受け取る前に2回目が来る）。
/// XCTest はその数を待ち続け、操作のたびに60秒待つ。2回目だけを元の処理へ渡さない。
/// 終わりが来たら覚えを消す。別の層・別の鍵・別の開始時刻は、別の動きとして渡す。
struct AnimStartDedupe {
    enum Decision: Equatable {
        case pass
        case drop
    }

    private var running: Set<String> = []
    /// 捨てた回数（試験の記録に残す）
    private(set) var dropped = 0

    mutating func started(_ key: String) -> Decision {
        if running.contains(key) {
            dropped += 1
            return .drop
        }
        running.insert(key)
        return .pass
    }

    mutating func stopped(_ key: String) {
        running.remove(key)
    }
}
#endif
