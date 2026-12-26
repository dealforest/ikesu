import WebKit
import IkesuFeatures

enum ContentBlockRules {
    /// 規則をコンパイルする。例外でも、結果が nil でも、nil を返す（呼ぶ側 = HtmlViewer.ruleResult が ViewerModel.htmlRulesFailed(for:) を呼ぶ）。規則の文は LocalContentPolicy.blockRulesJSON だけに置く
    @MainActor static func compile(_ json: String) async -> WKContentRuleList? {
        do {
            return try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "ikesu-html-block", encodedContentRuleList: json)
        } catch {
            return nil
        }
    }
}
