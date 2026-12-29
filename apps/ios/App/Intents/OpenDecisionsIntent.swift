import AppIntents

/// 「判断待ちを開く」の近道。引数も戻り値も持たず、一覧を開く事だけをする（質問・PC・件数・id は、どこにも渡さない）。
/// 外から開く口は、通知と同じ（OutsideEntry → requestDecisionsFromOutside）。鍵がかかっている時は、開いた後に、いつもの認証で隠れる。
/// AppIntents を使うのは、このファイルだけ（配布の検査 7a が見る）。
struct OpenDecisionsIntent: AppIntent {
    static let title: LocalizedStringResource = "判断待ちを開く"
    static let description: IntentDescription? = IntentDescription("ikesu の判断待ちの一覧を開きます")
    static var supportedModes: IntentModes { .foreground(.immediate) }
    static var allowedExecutionTargets: IntentExecutionTargets { .main }
    /// 近道を押すと、iOS が端末の解除（顔・指紋・パスコード）を求めてから開く。ikesu の鍵は、開いた後の中身だけを隠す（ikesu の認証は、ここでは始めない）
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

    @MainActor func perform() async throws -> some IntentResult {
        OutsideEntry.openDecisions?()
        return .result()
    }
}

/// 近道の割り当て（ショートカット・Siri・アクションボタン）の候補。言い方は2つ。
struct IkesuShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: OpenDecisionsIntent(),
                    phrases: ["\(.applicationName) の判断待ちを開く", "\(.applicationName) で判断待ちを開いて"],
                    shortTitle: "判断待ちを開く", systemImageName: "bell")
    }
}
