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

    /// 端末の上・下に重ねる知らせと取得中の地。地と同じ角の、細い区切りの線を足す（下の文字の上でも縁が見える）
    func noticeSurface() -> some View {
        noteSurface()
            .overlay(RoundedRectangle(cornerRadius: GlassShape.note, style: .continuous).strokeBorder(Color(uiColor: .separator), lineWidth: 1))
    }
}

extension Color {
    /// 緑（AccentColor）の地の上の文字。明るい表示は白、暗い表示は黒（OnAccent の色。明るい表示の緑 #006B36 には白が約6.6:1、暗い表示の緑 #33FF66 には黒が約15.6:1）
    static let onAccent = Color("OnAccent")
    /// エラー・危険の文字と、文字に並ぶ印の赤。明るい表示は #C4001A（白の上で約 6.2:1）、暗い表示は赤の #FF4245（黒の上で約 6.1:1）。OS の赤（明るい表示で約 3.6:1）は文字に届かないので使わない
    static let danger = Color("Danger")
}
