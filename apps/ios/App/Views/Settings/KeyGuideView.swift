import SwiftUI
import IkesuCore

/// 「キーの使い方」の段。表は KeyGuide（値）。1行は、押す所（太字）と起きること（普通の字）。
/// 最大の文字の大きさでは、縦に積む（横に並べると、起きることが画面の外へ出る）。行の読み上げは1つにまとめる。
struct KeyGuideView: View {
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let layout = size.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        List {
            ForEach(Array(KeyGuide.rows.enumerated()), id: \.offset) { index, row in
                layout {
                    Text(row.keys).bold()
                    Text(row.action)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                .background(TestMark(id: "mark.settings.keyGuide.\(index)", text: "\(row.keys)｜\(row.action)"))
            }
        }
        .navigationTitle("キーの使い方")
        .navigationBarTitleDisplayMode(.inline)
    }
}
