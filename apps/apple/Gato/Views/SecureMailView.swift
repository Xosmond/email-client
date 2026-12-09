import GatoKit
import SwiftUI
import WebKit

/// The secure reader web view.
///
/// - JavaScript off for page content (`allowsContentJavaScript = false`).
/// - Ephemeral data store: no cookies, cache or storage survive or are shared.
/// - No link previews; every navigation is cancelled. Taps on links are reported to SwiftUI,
///   which shows the real URL (with warnings) before opening it outside the app.
/// - `cid:` URLs are served by `CIDSchemeHandler`, only from parts of the same message.
/// - The document already carries the CSP meta built by `ReaderDocument`.
struct SecureMailView {
    let messageID: Int64
    let document: String
    let store: MailStore
    @Binding var contentHeight: CGFloat
    var onLink: (URL) -> Void
    /// Called when the page finished loading (Perf: time until the message is visible).
    var onFinish: (() -> Void)? = nil

    @MainActor
    func makeWebView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(CIDSchemeHandler(messageID: messageID, store: store), forURLScheme: "cid")
        config.preferences.isFraudulentWebsiteWarningEnabled = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        #if os(iOS)
        config.dataDetectorTypes = []
        config.allowsInlineMediaPlayback = false
        config.allowsPictureInPictureMediaPlayback = false
        #endif
        let webView = ReaderWebView(frame: .zero, configuration: config)
        webView.allowsLinkPreview = false
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        #if os(iOS)
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.isOpaque = false
        webView.backgroundColor = .white
        #else
        webView.setValue(false, forKey: "drawsBackground")
        #endif
        context.coordinator.load(document, in: webView)
        return webView
    }

    @MainActor
    func update(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.loadedDocument != document {
            context.coordinator.load(document, in: webView)
        }
    }

    @MainActor func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var parent: SecureMailView
        var loadedDocument: String?
        private var allowNextNavigation = false

        init(parent: SecureMailView) { self.parent = parent }

        func load(_ document: String, in webView: WKWebView) {
            loadedDocument = document
            allowNextNavigation = true
            // No base URL: relative references resolve to nothing.
            webView.loadHTMLString(document, baseURL: nil)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            // The only navigation ever allowed is our own loadHTMLString (about:blank).
            if allowNextNavigation, navigationAction.navigationType == .other,
               navigationAction.request.url?.absoluteString == "about:blank" {
                allowNextNavigation = false
                return .allow
            }
            if navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url {
                parent.onLink(url)
            }
            return .cancel
        }

        /// target=_blank / window.open: never create a window, just report the link.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = navigationAction.request.url { parent.onLink(url) }
            return nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            measure(webView)
            parent.onFinish?()
        }

        /// Height of the content, read from an isolated content world (page JS stays disabled).
        private func measure(_ webView: WKWebView) {
            Task { @MainActor in
                let value = try? await webView.callAsyncJavaScript(
                    "return Math.max(document.documentElement.scrollHeight, document.body ? document.body.scrollHeight : 0);",
                    contentWorld: .defaultClient)
                if let h = (value as? NSNumber)?.doubleValue, h > 0 {
                    parent.contentHeight = CGFloat(h)
                }
            }
        }
    }
}

#if os(iOS)
extension SecureMailView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { makeWebView(context: context) }
    func updateUIView(_ uiView: WKWebView, context: Context) { update(uiView, context: context) }
}

final class ReaderWebView: WKWebView {}
#else
extension SecureMailView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { makeWebView(context: context) }
    func updateNSView(_ nsView: WKWebView, context: Context) { update(nsView, context: context) }
}

/// The reader sizes the web view to its content inside a SwiftUI ScrollView; forward the
/// scroll wheel so the outer view scrolls.
final class ReaderWebView: WKWebView {
    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }
}
#endif

/// Serves `cid:` URLs from the inline parts of one message, and nothing else.
@MainActor
final class CIDSchemeHandler: NSObject, WKURLSchemeHandler {
    let messageID: Int64
    let store: MailStore

    init(messageID: Int64, store: MailStore) {
        self.messageID = messageID
        self.store = store
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url, url.scheme?.lowercased() == "cid" else {
            urlSchemeTask.didFailWithError(URLError(.unsupportedURL))
            return
        }
        let raw = String(url.absoluteString.dropFirst("cid:".count))
        let contentID = raw.removingPercentEncoding ?? raw
        guard let part = try? store.inlinePart(messageID: messageID, contentID: contentID),
              let data = part.data, part.mimeType.hasPrefix("image/") else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        urlSchemeTask.didReceive(URLResponse(url: url, mimeType: part.mimeType, expectedContentLength: data.count,
                                             textEncodingName: nil))
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}
}
