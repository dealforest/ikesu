import SwiftUI
import IkesuFeatures

/// 📎 の選択（写真・ファイル・やめる）の中身。題と閉じるのある一覧（短いシート）。出すのは ScreenView+Sheets の attachSheet
extension ScreenView {
    var attachContent: some View {
        NavigationStack {
            List {
                Button {
                    pick(.sendPhoto)
                    waits.attachShown = false
                } label: {
                    Text("写真（カメラロール）")
                }
                .accessibilityIdentifier("screen.attach.photo")
                .background(TestMark(id: "mark.attach.row.photo"))
                Button {
                    pick(.sendDocument)
                    waits.attachShown = false
                } label: {
                    Text("ファイル（ファイラー）")
                }
                .accessibilityIdentifier("screen.attach.file")
                .background(TestMark(id: "mark.attach.row.file"))
            }
            .contentMargins(.top, 8, for: .scrollContent)
            .navigationTitle("写真・ファイルを送る")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { waits.attachShown = false }
                        .accessibilityLabel("やめる")
                        .accessibilityIdentifier("screen.attach.cancel")
                }
            }
        }
        .modifier(ShortSheetHeight(compactWidth: app.ui.compactWidth, shortHeight: shortHeight))
    }
}
