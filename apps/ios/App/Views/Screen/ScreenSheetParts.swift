import SwiftUI
import IkesuFeatures

/// 送っている間の文（入力欄の上に重ねる）。文は files.progress の3状態から作る（判断は FileSendModel）
struct FileProgressLine: View {
    let progress: FileSendModel.Progress

    static func text(for progress: FileSendModel.Progress) -> String {
        switch progress {
        case .loading(let name): return "「\(name)」を読み込んでいます…"
        case .waitingOpen(let name): return "画面が開いたら「\(name)」を送ります…"
        case .sending(let name): return "「\(name)」を送っています…"
        }
    }

    var body: some View {
        Text(Self.text(for: progress))
            .font(.footnote)
            .lineLimit(2)
            .truncationMode(.middle)
            .padding(8)
            .frame(maxWidth: 420)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .padding(8)
            .accessibilityIdentifier("screen.fileProgress")
            .background(TestMark(id: "mark.screen.fileProgress"))
    }
}

/// 保存に成功した帯（PC の名前とパス）。端末の上の帯の並びに、エラーの帯の下に出す。文は2行まで、長い所は中を省く
struct SavedBannerLine: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.footnote)
            .lineLimit(2)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .accessibilityIdentifier("screen.saved")
            .background(TestMark(id: "mark.screen.saved"))
    }
}
