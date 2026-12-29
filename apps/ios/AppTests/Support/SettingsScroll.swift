import UIKit

/// 設定の Form（窓の中で一番長い UIScrollView）を、目印が出るまで少しずつ下へ動かす。List は見える所の行しか作らないため、
/// 目印を探す前に、その行の近くまで動かす。最後まで動かしても出なければ nil（出ない事の確かめにも使う）
@MainActor func scrollToMark(_ id: String, in window: UIWindow) async -> UIView? {
    func forms() -> [UIScrollView] {
        var found: [UIScrollView] = []
        var stack: [UIView] = [window]
        while let view = stack.popLast() {
            if let scroll = view as? UIScrollView { found.append(scroll) }
            stack.append(contentsOf: view.subviews)
        }
        return found
    }
    // 窓が組まれて、Form（スクロールの箱）が出来て高さが決まるまで待つ。出来る前に動かすと、一番下だと誤って判断する
    var form: UIScrollView?
    for _ in 0..<100 {
        form = forms().max(by: { $0.contentSize.height < $1.contentSize.height })
        if let form, form.contentSize.height > form.bounds.height { break }
        try? await Task.sleep(for: .milliseconds(40))
    }
    guard let form else { return nil }
    for _ in 0..<120 {
        try? await Task.sleep(for: .milliseconds(80))   // 行を作る時間（List は、動かした後の次の周回で行を作る）
        if let mark = findMarks(id, in: window).first { return mark }
        let top = -form.adjustedContentInset.top
        let bottom = max(top, form.contentSize.height - form.bounds.height + form.adjustedContentInset.bottom)
        let current = form.contentOffset.y
        if current >= bottom - 0.5 { return nil }
        form.setContentOffset(CGPoint(x: form.contentOffset.x, y: min(bottom, current + form.bounds.height * 0.5)), animated: false)
        form.layoutIfNeeded()
    }
    return findMarks(id, in: window).first
}
