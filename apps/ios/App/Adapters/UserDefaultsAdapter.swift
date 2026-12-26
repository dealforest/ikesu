import Foundation
import IkesuFeatures

/// 端末の設定（UserDefaults.standard を呼ぶだけ）。キーが無ければ nil（0 を返さない）
struct UserDefaultsAdapter: PreferencesStoring {
    func double(_ key: String) -> Double? {
        guard UserDefaults.standard.object(forKey: key) != nil else { return nil }
        return UserDefaults.standard.double(forKey: key)
    }
    func set(_ value: Double, _ key: String) {
        UserDefaults.standard.set(value, forKey: key)
    }
}
