import UIKit

/// 設定の Form を、目印が出るまで少しずつ下へ動かす。List は見える所の行しか作らないため、目印を探す前に、その行の近くまで動かす。
/// 探す箱は、一番奥に出ている画面（設定のシートが出ていれば、その中）。動かす先が無くなっても出なければ nil（出ない事の確かめにも使う）。
/// 待つのは決まった時間ではなく、目印が出たかを見る（出ていれば、すぐ返る）。
@MainActor func scrollToMark(_ id: String, in window: UIWindow) async -> UIView? {
    if let mark = findMarks(id, in: window).first { return mark }
    // 一番奥に出ている画面の中で、一番内容の高い UIScrollView（設定の Form）
    func form() -> UIScrollView? {
        var top: UIViewController? = window.rootViewController
        while let next = top?.presentedViewController { top = next }
        var found: [UIScrollView] = []
        var stack: [UIView] = [top?.view ?? window]
        while let view = stack.popLast() {
            if let scroll = view as? UIScrollView { found.append(scroll) }
            stack.append(contentsOf: view.subviews)
        }
        return found.max(by: { $0.contentSize.height < $1.contentSize.height })
    }
    // Form が組まれて高さが決まるまで待つ（最大 4 秒。決まったらすぐ進む）
    let deadline = ContinuousClock.now + .seconds(4)
    while true {
        if let f = form(), f.contentSize.height > 0, f.bounds.height > 0 { break }
        if ContinuousClock.now > deadline { return nil }
        try? await Task.sleep(for: .milliseconds(40))
    }
    for _ in 0..<120 {
        guard let f = form() else { return nil }
        let top = -f.adjustedContentInset.top
        let bottom = max(top, f.contentSize.height - f.bounds.height + f.adjustedContentInset.bottom)
        let current = f.contentOffset.y
        if current >= bottom - 0.5 {   // 一番下まで来た: 最後だけ、出るのを状態で待つ
            return await waitForMark(id, in: window)
        }
        f.setContentOffset(CGPoint(x: f.contentOffset.x, y: min(bottom, current + f.bounds.height * 0.5)), animated: false)
        f.layoutIfNeeded()
        await Task.yield()   // 途中は、次の描画へ譲るだけ（List は行を作り直す）
        if let mark = findMarks(id, in: window).first { return mark }
    }
    return findMarks(id, in: window).first
}

/// 目印が出るのを、状態を見ながら待つ（出たらすぐ返る。短い上限だけ決めて、それを超えたら nil）
@MainActor private func waitForMark(_ id: String, in window: UIWindow) async -> UIView? {
    for _ in 0..<25 {
        if let mark = findMarks(id, in: window).first { return mark }
        try? await Task.sleep(for: .milliseconds(40))
    }
    return nil
}
