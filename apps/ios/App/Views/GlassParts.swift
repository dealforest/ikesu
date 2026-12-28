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

extension Color {
    /// 緑（AccentColor）の地の上の文字。緑は明るさが明暗で変わらないので、黒（対比約15.6:1）を両方で使う（白は明るい表示で約1.3:1で読めない）
    static let onAccent = Color.black
}
