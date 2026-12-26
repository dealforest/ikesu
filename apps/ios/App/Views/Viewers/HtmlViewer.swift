import SwiftUI
import WebKit
import Network
import IkesuFeatures
import IkesuLink

/// HTML を見る（設計 7.2）。引数は、出すもの（ViewerModel.Item。ファイルの場所と取得元を持つ）とモデルだけ（規則・守りに関わる引数を持たない）
struct HtmlViewer: UIViewRepresentable {
    let item: ViewerModel.Item
    let viewer: ViewerModel
    /// 規則のコンパイルを待つ Task を持つ（閉じたら取り消す）。移動の守りを行う delegate も持つ（WKWebView が弱く持つため）
    @MainActor final class Coordinator {
        var compile: Task<Void, Never>?
        var navigation: HtmlNavigationDelegate?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> WKWebView {
        let (view, navigation) = Self.makeWebView(file: item.url, origin: item.origin, viewer: viewer)
        context.coordinator.navigation = navigation
        let item = item
        let viewer = viewer
        // 規則が入るまで読み込まない。結果は ruleResult が、今の取得元と照合して受ける
        context.coordinator.compile = Task { @MainActor in
            let rules = await ContentBlockRules.compile(LocalContentPolicy.blockRulesJSON)
            HtmlViewer.ruleResult(rules, cancelled: Task.isCancelled, item: item, viewer: viewer, webView: view)
        }
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        // 何もしない。読み込みは規則の結果（ruleResult）が1回だけ始める
    }
    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        // 待っているコンパイルを取り消してから、設計 7.2 の閉じる順（止める → 外す → 参照を捨てる）
        coordinator.compile?.cancel()
        coordinator.compile = nil
        view.stopLoading()
        view.removeFromSuperview()
        view.navigationDelegate = nil
        view.uiDelegate = nil
        coordinator.navigation = nil
    }
    /// 規則の結果を受けて、読み込むかどうかを決める、ただ1つの所。取り消されていたら何もしない。rules が nil なら viewer.htmlRulesFailed(for: item.origin)（load は呼ばない）。
    /// nil でなければ、viewer.shouldLoadHTML(for: item.origin) が true のときだけ、規則を入れて LocalContentPolicy.entryURL を読み込む
    @MainActor static func ruleResult(_ rules: WKContentRuleList?, cancelled: Bool, item: ViewerModel.Item, viewer: ViewerModel, webView: WKWebView) {
        if cancelled { return }
        guard let rules else {
            viewer.htmlRulesFailed(for: item.origin)
            return
        }
        guard viewer.shouldLoadHTML(for: item.origin) else { return }
        load(rules, into: webView)
    }
    /// 規則を入れてから、配る URL を読み込む（読み込みは、ここの1か所だけ）。返った WKNavigation を、移動の守りに覚えさせる（その読み込みの失敗だけを、ビューアの失敗として受けるため）
    @MainActor static func load(_ rules: WKContentRuleList, into webView: WKWebView) {
        webView.configuration.userContentController.add(rules)
        let navigation = webView.load(URLRequest(url: LocalContentPolicy.entryURL))
        (webView.navigationDelegate as? HtmlNavigationDelegate)?.expectEntry(navigation)
    }
    /// どこにもつながらない中継（この端末の、待ち受けの作れない番号 0）。ビューアの通信を、全部ここへ向ける。
    /// リンクを押すと、WebKit は移動の判定より先に相手へつなぎ始める。CSP も規則もこれを止めない（実測。HtmlViewerSocketTests）
    private static let nowhere: ProxyConfiguration = {
        var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: .ipv4(.loopback), port: 0))
        proxy.allowFailover = false   // 中継につながらない時に、直接つながない
        return proxy
    }()
    /// 守りつきの WKWebView を作る（保存領域は捨てる置き場・配る先・移動の守り）。読み込みは始めない
    @MainActor static func makeWebView(file: URL, origin: MediaOrigin, viewer: ViewerModel) -> (WKWebView, HtmlNavigationDelegate) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.websiteDataStore.proxyConfigurations = [nowhere]
        config.userContentController.addUserScript(WKUserScript(source: LocalContentPolicy.startScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        config.setURLSchemeHandler(LocalSchemeHandler(file: file), forURLScheme: "ikesu-local")
        let view = WKWebView(frame: .zero, configuration: config)
        view.allowsLinkPreview = false
        let navigation = HtmlNavigationDelegate(viewer: viewer, origin: origin)
        view.navigationDelegate = navigation
        view.uiDelegate = navigation
        return (view, navigation)
    }
}

/// HTML の移動と応答の守り（設計 7.2）。最初の読み込みと、同じページの中の移動だけ許し、ほかは断ってビューアの中に知らせる
@MainActor final class HtmlNavigationDelegate: NSObject, WKNavigationDelegate, WKUIDelegate {
    private let viewer: ViewerModel
    /// 最初の移動の判定をしたか（最初の読み込みは、配る URL のメインフレームだけ許す）
    private var started = false
    /// 取得元。失敗を受けるときに、どの取得元の HTML の失敗かを、モデルへ渡す
    private let origin: MediaOrigin
    /// 配る URL を読み込んだ WKNavigation（HtmlViewer.load が渡す）。この読み込みの失敗だけを、ビューアの失敗として受ける
    private var entry: WKNavigation?
    func expectEntry(_ navigation: WKNavigation?) {
        entry = navigation
    }
    init(viewer: ViewerModel, origin: MediaOrigin) {
        self.viewer = viewer
        self.origin = origin
        super.init()
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let initial = !started
        started = true
        let isMain = navigationAction.targetFrame?.isMainFrame ?? false
        let allowed = navigationAction.request.url.map {
            LocalContentPolicy.allowsNavigation(to: $0, isInitialLoad: initial, isMainFrame: isMain)
        } ?? false
        if allowed {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
            viewer.linkBlocked()
        }
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        let allowed = navigationResponse.response.url.map {
            LocalContentPolicy.allowsResponse(url: $0, isMainFrame: navigationResponse.isForMainFrame, mimeType: navigationResponse.response.mimeType)
        } ?? false
        decisionHandler(allowed ? .allow : .cancel)
    }
    /// 配る URL の読み込みの失敗（読み込みの WKNavigation が返したものだけ）。読めなかった理由を、ビューアに出して閉じる。リンクを断った時の別の移動の失敗は、ここでは扱わない
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        entryFailed(navigation)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        entryFailed(navigation)
    }
    /// 中身のプロセスが落ちた。読み込みの失敗と同じく、文を出して閉じる
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        viewer.htmlRulesFailed(for: origin)
    }
    private func entryFailed(_ navigation: WKNavigation?) {
        guard let navigation, navigation === entry else { return }
        entry = nil
        viewer.htmlRulesFailed(for: origin)
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        viewer.linkBlocked()
        return nil
    }
}
