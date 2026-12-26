import UIKit
import IkesuFeatures

/// 裏へ回るときの猶予（UIApplication.beginBackgroundTask を呼ぶだけ。判断を入れない）
@MainActor struct UIApplicationBackgroundTask: BackgroundTasking {
    func begin(_ name: String, expiration: @escaping @MainActor () -> Void) -> Int {
        UIApplication.shared.beginBackgroundTask(withName: name) {
            expiration()   // その場で呼ぶ。戻った後はいつ止められてもおかしくないので、Task に回すと片付けが走らないことがある
        }.rawValue
    }
    func end(_ id: Int) {
        UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: id))
    }
}

/// 外のブラウザで開く（UIApplication.open を呼ぶだけ）
@MainActor struct UIApplicationURLOpener: URLOpening {
    func open(_ url: URL) {
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }
}
