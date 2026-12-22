import SwiftUI
import WebKit

@main
struct RandomAlarmApp: App {
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            WebScreen()
                .ignoresSafeArea()
                .background(Color.black)
                .preferredColorScheme(.dark)
        }
        .onChange(of: phase) { _, now in
            // refresh the 2-week alarm window and pick new random songs whenever the app comes back
            if now == .active { Task { await AlarmBridge.shared.apply() } }
        }
    }
}

/// The same web app as the site, inside the app. It sends alarms and songs to AlarmBridge.
struct WebScreen: UIViewRepresentable {
    static let home = URL(string: "https://baeyule.github.io/random-alarm/")!

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.websiteDataStore = .default()
        cfg.userContentController.add(context.coordinator, name: "native")
        cfg.applicationNameForUserAgent = "RandomAlarmiOS/2.0"
        let web = WKWebView(frame: .zero, configuration: cfg)
        web.isOpaque = false
        web.backgroundColor = .black
        web.scrollView.backgroundColor = .black
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        AlarmBridge.shared.web = web
        web.load(URLRequest(url: Self.home))
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
        func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
            Task { @MainActor in
                switch type {
                case "sync":
                    if let data = body["data"] as? String { AlarmBridge.shared.receive(data) }
                case "test":
                    await AlarmBridge.shared.scheduleTest()
                case "settings":
                    if let url = URL(string: UIApplication.openSettingsURLString) { await UIApplication.shared.open(url) }
                default: break
                }
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor in AlarmBridge.shared.report() }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url else { return decisionHandler(.allow) }
            let host = url.host ?? ""
            if url.scheme == "https", host != "baeyule.github.io", !host.hasSuffix("supabase.co"), action.targetFrame?.isMainFrame ?? true {
                UIApplication.shared.open(url)
                return decisionHandler(.cancel)
            }
            decisionHandler(.allow)
        }

        // the web app's confirm()/alert() are not used, but keep them working
        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
            completionHandler()
        }
    }
}
