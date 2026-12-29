import SwiftUI
import IkesuFeatures

extension View {
    /// 「<名前> を外しますか？」の確認（題・文・「外す」「やめる」）。設定の PC の節と、PC の画面の一覧で、同じ物を出す。
    /// 中身はモデルの removal（askRemove で作り、confirmRemove・cancelRemove で消す）。閉じた知らせは cancelRemove に通す。
    func removalAlert(_ settings: SettingsModel) -> some View {
        alert(settings.removal?.title ?? "", isPresented: .presented({ settings.removal != nil }, closed: { settings.cancelRemove() })) {
            Button("外す", role: .destructive) { settings.confirmRemove() }
            Button("やめる", role: .cancel) { settings.cancelRemove() }
        } message: {
            Text(settings.removal?.message ?? "")
        }
    }
}
