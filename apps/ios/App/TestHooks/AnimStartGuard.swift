#if IKESU_TEST_HOOKS && targetEnvironment(simulator)
import Foundation
import ObjectiveC
import QuartzCore
import Synchronization

/// 試験用の差し込み口（設計 9.4）。UIKit が、同じ動きの「始まり」を2回数える事がある。
/// 数が合わないと XCTest は終わりを待ち続け、操作のたびに60秒待つ。2回目の始まりだけを元の処理へ渡さない。
/// 製品の見た目と動きは変えない。捨てた時だけ、試験の差し込み口の記録（hooks/anim-dedupe.log）に1行残す。
enum AnimStartGuard {
    private typealias One = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
    private typealias Stop = @convention(c) (AnyObject, Selector, AnyObject?, Bool) -> Void
    private typealias Two = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?) -> Void

    private static let dedupe = Mutex(AnimStartDedupe())

    static func install() {
        guard let cls = NSClassFromString("UIViewAnimationState") else { return }
        func record(_ s: String) {
            guard let dir = TestHooks.directory else { return }
            let fd = open(dir.appendingPathComponent("anim-dedupe.log").path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
            guard fd >= 0 else { return }
            defer { close(fd) }
            let line = s + "\n"
            _ = line.withCString { write(fd, $0, strlen($0)) }
        }
        func id(_ o: AnyObject) -> String { String(UInt(bitPattern: ObjectIdentifier(o).hashValue), radix: 16) }

        // 動きを付けた層を札で覚える（層が違えば、同じ鍵・同じ開始時刻でも別の動き）
        let add = #selector(CALayer.add(_:forKey:))
        if let m = class_getInstanceMethod(CALayer.self, add) {
            let old = unsafeBitCast(method_getImplementation(m), to: Two.self)
            let b: @convention(block) (AnyObject, AnyObject?, AnyObject?) -> Void = { me, a, k in
                if let c = a as? CAAnimation, let l = me as? CALayer {
                    c.setValue(id(l), forKey: "ikLayer")
                }
                old(me, add, a, k)
            }
            method_setImplementation(m, imp_implementationWithBlock(b))
        }

        // 持ち主・層・鍵・開始時刻を、1つの文字列にする。札が無い動きは、見分けられないので捨てない（nil）
        func key(_ me: AnyObject, _ a: AnyObject?) -> String? {
            guard let c = a as? CAAnimation, let layer = c.value(forKey: "ikLayer") as? String,
                  let prop = c as? CAPropertyAnimation else { return nil }
            return "\(id(me))|\(layer)|\(prop.keyPath ?? "")|\(c.beginTime)"
        }

        let start = NSSelectorFromString("animationDidStart:")
        if let m = class_getInstanceMethod(cls, start) {
            let old = unsafeBitCast(method_getImplementation(m), to: One.self)
            let b: @convention(block) (AnyObject, AnyObject?) -> Void = { me, a in
                if let k = key(me, a) {
                    let decision = dedupe.withLock { $0.started(k) }
                    if decision == .drop {
                        let n = dedupe.withLock { $0.dropped }
                        record("\(Date()) DROP 鍵=\((a as? CAPropertyAnimation)?.keyPath ?? "?") 累計=\(n)")
                        return
                    }
                }
                old(me, start, a)
            }
            method_setImplementation(m, imp_implementationWithBlock(b))
        }

        let stop = NSSelectorFromString("animationDidStop:finished:")
        if let m = class_getInstanceMethod(cls, stop) {
            let old = unsafeBitCast(method_getImplementation(m), to: Stop.self)
            let b: @convention(block) (AnyObject, AnyObject?, Bool) -> Void = { me, a, f in
                if let k = key(me, a) { dedupe.withLock { $0.stopped(k) } }
                old(me, stop, a, f)
            }
            method_setImplementation(m, imp_implementationWithBlock(b))
        }
    }
}
#endif
