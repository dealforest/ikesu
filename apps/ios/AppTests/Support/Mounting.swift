import SwiftUI
import UIKit

/// AppTests が SwiftUI の画面を窓に載せて見るための道具。自分で UIHostingController を作らない（決まり）。
enum MountError: Error {
    case noWindowScene
}

/// アプリの場面。端末を起こした直後は、場面がつながる前に試験が始まることがあるので、つながるまで最大10秒待つ（状態を見て待つ）
@MainActor func testWindowScene() throws -> UIWindowScene {
    let deadline = ContinuousClock.now + .seconds(10)
    while true {
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first { return scene }
        if ContinuousClock.now >= deadline { throw MountError.noWindowScene }
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
    }
}

/// `.environment(\.scenePhase, .active)` を付けて、今の場面の新しい窓に載せる（付けないと、最初の1回で裏へ回る片付けが走る。測って確かめた）。
/// `category` は、窓の文字の大きさ（窓の trait）。実機の設定と同じ道で、シートにも届く（`.environment` は、シートには届かない。測って確かめた）。
/// 返った窓の rootViewController が、載せた画面。
@MainActor func mountForTest<V: View>(_ view: V, category: UIContentSizeCategory? = nil) throws -> UIWindow {
    let scene = try testWindowScene()
    let window = UIWindow(windowScene: scene)
    if let category { window.traitOverrides.preferredContentSizeCategory = category }
    window.rootViewController = UIHostingController(rootView: view.environment(\.scenePhase, .active))
    window.isHidden = false
    return window
}

/// `in` の窓の subviews の中だけを、深さ優先で探す（場面のほかの窓は探さない。アプリ自身の窓にも同じ目印が出ているため）
@MainActor private func findMark(_ id: String, in window: UIWindow) -> UIView? {
    var stack: [UIView] = window.subviews
    while let view = stack.popLast() {
        if view.accessibilityIdentifier == id { return view }
        stack.append(contentsOf: view.subviews)
    }
    return nil
}

/// その id の目印を、窓の中から全部探す（数と場所を見るため）。同じ探し方（subviews をたどる）で、1つ目で止めない
@MainActor func findMarks(_ id: String, in window: UIWindow) -> [UIView] {
    var found: [UIView] = []
    var stack: [UIView] = window.subviews
    while let view = stack.popLast() {
        if view.accessibilityIdentifier == id { found.append(view) }
        stack.append(contentsOf: view.subviews)
    }
    return found
}

/// 目印が窓に見えているか。List は、消えた行の部品を隠して使い回すので、行が消えた事はこちらで見る（隠れた物は、無い物と数える）
@MainActor func shownMark(_ id: String, in window: UIWindow) -> Bool {
    findMarks(id, in: window).contains { view in
        var cur: UIView? = view
        while let c = cur, c !== window {
            if c.isHidden || c.alpha < 0.01 { return false }
            cur = c.superview
        }
        return true
    }
}

/// 窓の中の、型の部品を深さ優先で1つ探す（実際に付いている部品の枠で比べるため）
@MainActor func firstSubview<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
    if let found = view as? T { return found }
    for sub in view.subviews {
        if let found = firstSubview(type, in: sub) { return found }
    }
    return nil
}

/// 部品の枠を、窓の座標で返す
@MainActor func frameIn(_ view: UIView, _ window: UIWindow) -> CGRect {
    view.convert(view.bounds, to: window)
}

/// 状態を見て待つ共通の処理。確かめる物が出た（替わった）時に、その値を返す。
/// 待つ時間は「1秒たった」かつ「50回見た」の両方になるまで。空いている時は1秒で、混んでいる時だけ、最長10秒まで伸びる（描画の番が来る前に諦めない）
@MainActor private func pollUntil<T>(_ check: () -> T?) async -> T? {
    let start = ContinuousClock.now
    var looks = 0
    while true {
        if let found = check() { return found }
        looks += 1
        let elapsed = ContinuousClock.now - start
        if elapsed >= .seconds(10) { return nil }
        if elapsed >= .seconds(1) && looks >= 50 { return nil }
        try? await Task.sleep(for: .milliseconds(20))
    }
}

/// 目印が出るまで待つ（待ち方は pollUntil）。出たら、見つけた UIView を返す。出なければ nil
@MainActor func testMarkAppears(_ id: String, in window: UIWindow) async -> UIView? {
    await pollUntil { findMark(id, in: window) }
}

/// 目印が、指定の時間のあいだ一度も出ない事を見る（出ない事は、時間いっぱい見てから決める）。途中で出たら、すぐ false
@MainActor func testMarkStaysAbsent(_ id: String, for duration: Duration = .seconds(1), in window: UIWindow) async -> Bool {
    let start = ContinuousClock.now
    while ContinuousClock.now - start < duration {
        if findMark(id, in: window) != nil { return false }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return findMark(id, in: window) == nil
}

/// 目印の文（表示の文）が、指定の文に替わるまで待つ（待ち方は pollUntil）。替わったら true
@MainActor func testTextAppears(_ id: String, equal text: String, in window: UIWindow) async -> Bool {
    await pollUntil { shownText(id, in: window) == text ? true : nil } ?? false
}

/// 目印の表示の文（TestMark の text）。無ければ nil
@MainActor func shownText(_ id: String, in window: UIWindow) -> String? {
    var stack: [UIView] = window.subviews
    while let view = stack.popLast() {
        if view.accessibilityIdentifier == id { return view.accessibilityLabel }
        stack.append(contentsOf: view.subviews)
    }
    return nil
}

/// 目印が消えるまで待つ（待ち方は pollUntil）。消えたら true
@MainActor func testMarkDisappears(_ id: String, in window: UIWindow) async -> Bool {
    await pollUntil { findMark(id, in: window) == nil ? true : nil } ?? false
}

/// 押せる大きさの下限（44）と比べる時の値。枠は、窓の座標の引き算で出すので、44 ちょうどの部品が 43.99999999999997 になる事がある。その端数だけを許す
let leastTouch: CGFloat = 44 - 0.01
