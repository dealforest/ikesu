import SwiftUI

// T18 の最小のアプリ。空の画面を出すだけ（段9の T19a が、本物の組み立てに替える）。
@main
struct IkesuApp: App {
    var body: some Scene {
        WindowGroup {
            // 試験が「画面が出た」ことを見る目印。文字は見ない（UI テストは識別子だけを見る）。
            Color.black
                .ignoresSafeArea()
                .accessibilityIdentifier("root.content")
        }
    }
}
