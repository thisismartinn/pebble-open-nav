import Foundation
#if canImport(WebKit)
import WebKit

/// Off-screen `WKWebView` fallback used only when a Google Maps link has no coordinates in its
/// redirect URL and Apple Maps / OSM could not find an exact pin.
///
/// Optimized for minimal mobile data, battery, and GPU load:
/// - Runs in Low Power Mode as well, while still respecting Low Data Mode (`allowsConstrainedNetworkAccess = false`).
/// - Uses a pre-compiled native `WKContentRuleList` to block images, stylesheets, fonts, media, map tiles,
///   telemetry, and non-essential Google UI/account chrome scripts.
/// - Uses a tiny `64×64` non-persistent off-screen webview that tears down the millisecond a coordinate appears.
/// - Hooks `history.replaceState` / `pushState` / `hashchange` AND `/maps/` XHR/`fetch` responses via
///   `WKUserScript` so exact `!3d!4d` pins report back before Google finishes rendering the page.
@MainActor
final class WebMapResolver: NSObject, WKNavigationDelegate {
    private static let mobileUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    private static let messageName = "pebbleCoord"
    private static let ruleListIdentifier = "pebbleopennav-map-resolver-rules-v3"

    /// Native WebKit content-blocker rules: drop visual assets, tiles, photos, telemetry, and Google chrome scripts.
    /// Each pattern is its own rule because WebKit's `url-filter` engine does not support regex alternation (`|`).
    private static let contentRulesJSON = """
    [
      { "trigger": { "url-filter": ".*", "resource-type": ["image", "style-sheet", "font", "media"] }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "/maps/vt" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "streetviewpixels" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "googleusercontent\\\\.com" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "ggpht\\\\.com" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "gstatic\\\\.com/images" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "khms[0-9]*\\\\.googleapis\\\\.com" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "mts[0-9]*\\\\.googleapis\\\\.com" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "/maps/preview/photo" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "/maps/preview/review" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "/maps/preview/reveal" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "/maps/rpc/photo" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "/maps/rpc/listugcposts" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "log204" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "gen_204" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "^https?://ogs\\\\.google\\\\.com/" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "^https?://apis\\\\.google\\\\.com/" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "^https?://accounts\\\\.google\\\\.com/" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "^https?://myaccount\\\\.google\\\\.com/" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "^https?://play\\\\.google\\\\.com/" }, "action": { "type": "block" } },
      { "trigger": { "url-filter": "^https?://www\\\\.gstatic\\\\.com/og/" }, "action": { "type": "block" } }
    ]
    """

    /// Push-based hook injected at document start: reports SPA URL updates and exact `!3d!4d` pins
    /// seen inside Google Maps XHR/`fetch` responses immediately (skipping `(0, 0)` and dummy US center).
    private static let urlHookScript = """
    (function() {
      function send(u) {
        try {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.pebbleCoord) {
            window.webkit.messageHandlers.pebbleCoord.postMessage(String(u || location.href || ""));
          }
        } catch (e) {}
      }
      var pinRe = /!3d(-?\\d+\\.\\d+)!4d(-?\\d+\\.\\d+)/g;
      function isPlaceEndpoint(u) {
        if (!u) return false;
        if (u.indexOf("log204") !== -1 || u.indexOf("gen_204") !== -1 || u.indexOf("/maps/vt") !== -1) return false;
        return u.indexOf("/maps/") !== -1 || u.indexOf("/search") !== -1;
      }
      function scanBody(text) {
        try {
          if (!text || text.length > 524288) return;
          pinRe.lastIndex = 0;
          var m, last = null;
          while ((m = pinRe.exec(text)) !== null) {
            var lat = parseFloat(m[1]), lon = parseFloat(m[2]);
            if (!isFinite(lat) || !isFinite(lon)) continue;
            if (Math.abs(lat) < 0.001 && Math.abs(lon) < 0.001) continue;
            if (Math.abs(lat - 37.0625) < 0.01 && Math.abs(lon - -95.677068) < 0.01) continue;
            last = "!3d" + m[1] + "!4d" + m[2];
          }
          if (last) send(last);
        } catch (e) {}
      }
      var origReplace = history.replaceState;
      history.replaceState = function() {
        var r = origReplace.apply(this, arguments);
        send(location.href);
        return r;
      };
      var origPush = history.pushState;
      history.pushState = function() {
        var r = origPush.apply(this, arguments);
        send(location.href);
        return r;
      };
      window.addEventListener("hashchange", function() { send(location.href); });
      window.addEventListener("popstate", function() { send(location.href); });
      try {
        var origOpen = XMLHttpRequest.prototype.open;
        var origSend = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.open = function(method, url) {
          this._pebbleUrl = typeof url === "string" ? url : "";
          return origOpen.apply(this, arguments);
        };
        XMLHttpRequest.prototype.send = function() {
          if (isPlaceEndpoint(this._pebbleUrl)) {
            this.addEventListener("load", function() {
              try {
                if (typeof this.responseText === "string") scanBody(this.responseText);
              } catch (e) {}
            });
          }
          return origSend.apply(this, arguments);
        };
      } catch (e) {}
      try {
        if (window.fetch) {
          var origFetch = window.fetch;
          window.fetch = function(input) {
            var url = typeof input === "string" ? input : (input && input.url ? input.url : "");
            var p = origFetch.apply(this, arguments);
            if (isPlaceEndpoint(url)) {
              p.then(function(res) {
                try { res.clone().text().then(scanBody).catch(function(){}); } catch (e) {}
              }).catch(function(){});
            }
            return p;
          };
        }
      } catch (e) {}
    })();
    """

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

    private static var cachedRuleList: WKContentRuleList?
    private static var prewarmed = false

    private var webView: WKWebView?
    private var urlObservation: NSKeyValueObservation?
    private var pollTask: Task<Void, Never>?
    private var continuation: CheckedContinuation<Coordinate?, Never>?
    private var expectedCenter: Coordinate?
    private var maxDistanceMeters: Double = 150_000
    private var finished = false

    /// Pre-compiles the WebKit content-blocker rule list in the background at app launch so
    /// the first fallback link does not pay rule compilation latency.
    static func prewarm() {
        guard !prewarmed else { return }
        prewarmed = true
        Task { @MainActor in
            _ = await loadRuleList()
        }
    }

    static func resolveCoordinate(
        for url: URL,
        near expectedCenter: Coordinate? = nil,
        maxDistanceMeters: Double = 150_000,
        timeoutSeconds: Double = 5.0
    ) async -> Coordinate? {
        let ruleList = await loadRuleList()
        let resolver = WebMapResolver()
        return await withTaskCancellationHandler {
            await resolver.run(
                url: url,
                ruleList: ruleList,
                expectedCenter: expectedCenter,
                maxDistanceMeters: maxDistanceMeters,
                timeoutSeconds: timeoutSeconds
            )
        } onCancel: {
            Task { @MainActor in
                resolver.finish(nil)
            }
        }
    }

    private static func loadRuleList() async -> WKContentRuleList? {
        if let cached = cachedRuleList { return cached }
        guard let store = WKContentRuleListStore.default() else { return nil }
        let list: WKContentRuleList? = await withCheckedContinuation { cont in
            store.compileContentRuleList(
                forIdentifier: ruleListIdentifier,
                encodedContentRuleList: contentRulesJSON
            ) { list, _ in
                cont.resume(returning: list)
            }
        }
        if let list { cachedRuleList = list }
        return list
    }

    private func run(
        url: URL,
        ruleList: WKContentRuleList?,
        expectedCenter: Coordinate?,
        maxDistanceMeters: Double,
        timeoutSeconds: Double
    ) async -> Coordinate? {
        await withCheckedContinuation { cont in
            self.continuation = cont
            self.expectedCenter = expectedCenter
            self.maxDistanceMeters = maxDistanceMeters

            let controller = WKUserContentController()
            if let ruleList {
                controller.add(ruleList)
            }
            controller.addUserScript(WKUserScript(
                source: Self.urlHookScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            ))
            controller.add(WeakScriptMessageHandler(owner: self), name: Self.messageName)

            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            config.userContentController = controller
            config.defaultWebpagePreferences.allowsContentJavaScript = true

            // Tiny non-zero viewport keeps GPU/backing-store memory negligible while JS still initializes.
            let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 64, height: 64), configuration: config)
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
            request.allowsConstrainedNetworkAccess = false
            view.load(request)

            // Infrequent fallback probe for DOM-only meta/canonical tags if history/XHR hooks don't fire.
            let deadline = Date().addingTimeInterval(timeoutSeconds)
            self.pollTask = Task { @MainActor [weak self] in
                while let self, !self.finished, Date() < deadline {
                    if Task.isCancelled {
                        self.finish(nil)
                        return
                    }
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    guard !self.finished, !Task.isCancelled else { break }
                    if let current = self.webView?.url?.absoluteString {
                        self.inspect(current)
                        if self.finished { return }
                    }
                    if let webView = self.webView,
                       let snippet = try? await webView.evaluateJavaScript(Self.probeScript) as? String {
                        self.inspect(snippet)
                        if self.finished { return }
                    }
                }
                self?.finish(nil)
            }
        }
    }

    fileprivate func inspect(_ text: String) {
        guard !finished else { return }
        guard let coord = MapLinkParser.extractZoomedCoordinate(fromWebText: text) else { return }
        if let expectedCenter, coord.distance(to: expectedCenter) > maxDistanceMeters {
            return
        }
        finish(coord)
    }

    private func finish(_ coordinate: Coordinate?) {
        guard !finished else { return }
        finished = true
        pollTask?.cancel()
        pollTask = nil
        urlObservation?.invalidate()
        urlObservation = nil
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: Self.messageName)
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
        // Ignore cancellations caused by stopping early, blocking app schemes, or Low Data Mode.
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
        finish(nil)
    }
}

/// Breaks the strong retain cycle between `WKUserContentController` and `WebMapResolver`.
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var owner: WebMapResolver?

    init(owner: WebMapResolver) {
        self.owner = owner
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let text = message.body as? String else { return }
        Task { @MainActor [weak owner] in
            owner?.inspect(text)
        }
    }
}
#else
@MainActor
enum WebMapResolver {
    static func prewarm() {}
    static func resolveCoordinate(
        for url: URL,
        near expectedCenter: Coordinate? = nil,
        maxDistanceMeters: Double = 150_000,
        timeoutSeconds: Double = 5.0
    ) async -> Coordinate? {
        nil
    }
}
#endif
