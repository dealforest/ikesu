import UIKit

/// 画面の部品を、読み上げ（VoiceOver）と同じ道で押すための道具。
///
/// SwiftUI は、読み上げか自動操作の設定が入っている端末でだけ、押せる部品の木を作る。XCUITest を1度でも流した端末には設定が残るので動き、
/// 作ったばかりの端末（check.sh の e1 は毎回作る）では、部品が1つも出ない。端末の状態に左右されないように、押す前に、自動操作の設定をここで入れる。
/// 設定の口は公開されていない（libAccessibility の関数を名前で引く）。試験だけで使い、アプリには入れない。
enum AccessibilityTree {
    /// 部品の木を出す。口が見つからなければ false（呼んだ試験は、その場で落とす）
    @MainActor static func enable() -> Bool {
        typealias SetFlag = @convention(c) (Int32) -> Void
        typealias GetFlag = @convention(c) () -> Int32
        guard let library = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW),
              let setSymbol = dlsym(library, "_AXSSetAutomationEnabled"),
              let getSymbol = dlsym(library, "_AXSAutomationEnabled") else { return false }
        if unsafeBitCast(getSymbol, to: GetFlag.self)() == 0 {
            unsafeBitCast(setSymbol, to: SetFlag.self)(1)
        }
        return unsafeBitCast(getSymbol, to: GetFlag.self)() != 0
    }
}

/// 部品の識別子。SwiftUI の部品（AccessibilityNode）は識別子を答えるが、UIAccessibilityIdentification には当てはまらない（測って確かめた）ので、答えられるかを見て読む
@MainActor private func identifier(of object: NSObject) -> String? {
    let getter = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
    guard object.responds(to: getter) else { return nil }
    return object.perform(getter)?.takeUnretainedValue() as? String
}

/// 窓の中の、その識別子の押せる部品。画面の部品（UIView）と、SwiftUI の部品（読み上げの木の中だけにある）の両方をたどる。
/// 同じ部品に何度も着くので、一度見た物は飛ばす（飛ばさないと、道の数だけ増えて終わらない）
@MainActor private func accessibilityElement(_ id: String, under root: NSObject) -> NSObject? {
    var stack: [NSObject] = [root]
    var seen = Set<ObjectIdentifier>()
    var kept: [NSObject] = []   // たどる間は放さない。放すと、同じ番地に来た別の部品を「見た物」と取り違える
    while let object = stack.popLast() {
        guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
        kept.append(object)
        // 目印（TestMark）は読み上げの部品ではないので、同じ名前でも選ばない
        if object.isAccessibilityElement, identifier(of: object) == id { return object }
        stack.append(contentsOf: (object as? UIView)?.subviews ?? [])
        stack.append(contentsOf: object.accessibilityElements?.compactMap { $0 as? NSObject } ?? [])
    }
    return nil
}

/// 今、読み上げの木に出ている部品（待たない）。無ければ nil
@MainActor func testElementNow(_ id: String, in window: UIWindow) -> NSObject? {
    AccessibilityTree.enable() ? accessibilityElement(id, under: window) : nil
}

/// 押せる部品が出るまで待って返す（最長 `seconds` 秒）。出なければ nil
@MainActor func testElementAppears(_ id: String, in window: UIWindow, seconds: Double = 5) async -> NSObject? {
    guard AccessibilityTree.enable() else { return nil }
    let deadline = ContinuousClock.now + .seconds(seconds)
    while true {
        if let found = accessibilityElement(id, under: window) { return found }
        if ContinuousClock.now >= deadline { return nil }
        try? await Task.sleep(for: .milliseconds(20))
    }
}

/// 読み上げと同じ道で押す。部品が出ない・押せない（無効）時は false
@MainActor func testPress(_ id: String, in window: UIWindow) async -> Bool {
    guard let element = await testElementAppears(id, in: window), !element.accessibilityTraits.contains(.notEnabled) else { return false }
    return element.accessibilityActivate()
}
