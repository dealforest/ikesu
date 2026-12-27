import SwiftUI

/// 角の丸み（2章の共通の決まり）。ガラスの帯・一時の知らせ・小さな鍵
enum GlassShape {
    static let tray: CGFloat = 20
    static let note: CGFloat = 12
    static let key: CGFloat = 6
}

extension View {
    /// 一時の知らせ・エラー・進み・途中の文字の地（不透明。K3）
    func noteSurface() -> some View {
        background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: GlassShape.note))
    }
}
