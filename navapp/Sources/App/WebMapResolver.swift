import Foundation
#if canImport(WebKit)
import WebKit

/// Off-screen `WKWebView` fallback used only when a Google Maps link has no coordinates in its
/// redirect URL and Apple Maps / OSM could not find an exact pin. Lets Google Maps Lite run its
/// own JS briefly until the URL or DOM exposes a zoomed-in coordinate (`!3d!4d`, `@lat,lon,13+z`,
/// or `staticmap`), then tears down immediately with no cookies or cache saved.
@MainActor
final class WebMapResolver: NSObject, WKNavigationDelegate {
    private static let mobileUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    private static let probeScript = """
    (function() {
      var out = [location.href || ""];
      var canon = document.querySelector('link[rel="canonical"]');
      if (canon && canon.href) out.push(canon.href);
      var og = document.querySelector('meta[property="og:image"]');
      if (og && og.content) out.push(og.content);
      return out.join("\\n");
    })()
    """

    private var webView: WKWebView?
    private var urlObservation: NSKeyValueObservation?
    private var pollTask: Task<Void, Never>?
    private var continuation: CheckedContinuation<Coordinate?, Never>?
    private var finished = false

    static func resolveCoordinate(for url: URL, timeoutSeconds: Double = 6.0) async -> Coordinate? {
        let resolver = WebMapResolver()
        return await withTaskCancellationHandler {
            await resolver.run(url: url, timeoutSeconds: timeoutSeconds)
        } onCancel: {
            Task { @MainActor in
                resolver.finish(nil)
            }
        }
    }

    private func run(url: URL, timeoutSeconds: Double) async -> Coordinate? {
        await withCheckedContinuation { cont in
            self.continuation = cont

            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            config.defaultWebpagePreferences.allowsContentJavaScript = true

            let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
            view.customUserAgent = Self.mobileUserAgent
            view.navigationDelegate = self
            self.webView = view

            self.urlObservation = view.observe(\.url, options: [.new]) { [weak self] view, _ in
                let current = view.url?.absoluteString
                Task { @MainActor [weak self] in
                    guard let self, let current else { return }
                    self.inspect(current)
                }
            }

            var request = URLRequest(url: url)
            request.timeoutInterval = timeoutSeconds
            view.load(request)

            let deadline = Date().addingTimeInterval(timeoutSeconds)
            self.pollTask = Task { @MainActor [weak self] in
                while let self, !self.finished, Date() < deadline {
                    if Task.isCancelled {
                        self.finish(nil)
                        return
                    }
                    if let current = self.webView?.url?.absoluteString {
                        self.inspect(current)
                        if self.finished { return }
                    }
                    if let webView = self.webView,
                       let snippet = try? await webView.evaluateJavaScript(Self.probeScript) as? String {
                        self.inspect(snippet)
                        if self.finished { return }
                    }
                    try? await Task.sleep(nanoseconds: 350_000_000)
                }
                self?.finish(nil)
            }
        }
    }

    private func inspect(_ text: String) {
        guard !finished else { return }
        if let coord = MapLinkParser.extractZoomedCoordinate(fromWebText: text) {
            finish(coord)
        }
    }

    private func finish(_ coordinate: Coordinate?) {
        guard !finished else { return }
        finished = true
        pollTask?.cancel()
        pollTask = nil
        urlObservation?.invalidate()
        urlObservation = nil
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView = nil
        let cont = continuation
        continuation = nil
        cont?.resume(returning: coordinate)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let target = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let scheme = target.scheme?.lowercased() ?? ""
        if scheme != "http" && scheme != "https" && scheme != "about" {
            // Never launch external apps (comgooglemaps://, maps://, intent://, etc.).
            decisionHandler(.cancel)
            return
        }
        inspect(target.absoluteString)
        decisionHandler(finished ? .cancel : .allow)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if let current = webView.url?.absoluteString {
            inspect(current)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let current = webView.url?.absoluteString {
            inspect(current)
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        // Ignore cancellations caused by us stopping early or blocking app-launch schemes.
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
        finish(nil)
    }
}
#else
@MainActor
enum WebMapResolver {
    static func resolveCoordinate(for url: URL, timeoutSeconds: Double = 6.0) async -> Coordinate? {
        nil
    }
}
#endif
