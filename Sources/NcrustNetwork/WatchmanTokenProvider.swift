import Foundation
import WebKit

/// 易盾 Watchman SDK（Web 版 `tool.min.js`）在本地离线 WKWebView 中运行，产出原生级 checkToken。
/// 来源对齐 api-enhanced `register_checktoken_v2.js`（productNumber / businessId / script URL），
/// 用真 WebKit 内核而非 jsdom；实例与 WKWebView 进程内复用，但每次 `getToken` 现取新 token 不缓存。
@MainActor
final class WatchmanTokenProvider {
    private static var shared: WatchmanTokenProvider?

    private static let productNumber = "YD00000558929251"
    private static let businessId = "bd5d2f973ef74cd2a61325a412ae54d9"
    private static let scriptURL = "https://acstatic-dun.126.net/tool.min.js"
    private static let bridgeName = "ncrustWatchmanBridge"

    private var webView: WKWebView?
    private var bridge: WatchmanBridge?
    private var loadToken = UUID()
    private var isReady = false
    private var isBootstrapping = false
    private var continuations: [String: CheckedContinuation<String?, Never>] = [:]

    static func freshToken() async -> String? {
        if let existing = shared {
            return await existing.fetchFreshToken()
        }
        let provider = WatchmanTokenProvider()
        shared = provider
        return await provider.fetchFreshToken()
    }

    func fetchFreshToken() async -> String? {
        guard await ensureReady() else { return nil }
        return await requestTokenOnce()
    }

    private func makeWebViewIfNeeded() -> WKWebView {
        if let webView { return webView }
        let bridge = WatchmanBridge { [weak self] body in
            Task { @MainActor [weak self] in
                self?.handleBridgeMessage(body)
            }
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(bridge, name: Self.bridgeName)
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800), configuration: config)
        view.setValue(false, forKey: "drawsBackground")
        self.bridge = bridge
        self.webView = view
        return view
    }

    private func ensureReady() async -> Bool {
        if isReady, let wv = webView, !isBootstrapping {
            // 轻量确认 JS 侧实例还在
            if let ok = try? await wv.evaluateJavaScript("!!window.__ncrustWM") as? Bool, ok {
                return true
            }
            isReady = false
        }
        if isBootstrapping {
            for _ in 0..<120 {
                try? await Task.sleep(nanoseconds: 200_000_000)
                if isReady { return true }
                if !isBootstrapping { break }
            }
            return isReady
        }

        isBootstrapping = true
        defer { isBootstrapping = false }
        loadToken = UUID()
        isReady = false

        let view = makeWebViewIfNeeded()
        let html = """
        <!doctype html><html><head><meta charset="utf-8"></head><body>
        <script src="\(Self.scriptURL)"></script>
        </body></html>
        """
        view.loadHTMLString(html, baseURL: URL(string: "https://music.163.com/"))

        // 等待 tool.min.js 加载出 window.initWatchman（最多 10s）
        var hasLoader = false
        for _ in 0..<50 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            let res = try? await view.evaluateJavaScript("typeof window.initWatchman") as? String
            if res == "function" {
                hasLoader = true
                break
            }
        }
        guard hasLoader else { return false }

        let initJS = """
        (function() {
          window.__ncrustWM = null;
          try {
            window.initWatchman({
              auto: true,
              productNumber: '\(Self.productNumber)',
              onload: function(inst) {
                window.__ncrustWM = inst;
              },
              onerror: function(err) {
                window.__ncrustWMInitError = String(err);
              }
            });
          } catch (e) {
            window.__ncrustWMInitError = String(e);
          }
          return true;
        })();
        """
        _ = try? await view.evaluateJavaScript(initJS)

        for _ in 0..<75 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if let ok = try? await view.evaluateJavaScript("!!window.__ncrustWM") as? Bool, ok {
                isReady = true
                return true
            }
        }
        return false
    }

    private func requestTokenOnce() async -> String? {
        guard let view = webView else { return nil }
        let id = UUID().uuidString
        return await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            continuations[id] = cont

            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self, !Task.isCancelled else { return }
                if let c = self.continuations.removeValue(forKey: id) {
                    c.resume(returning: nil)
                }
            }

            let js = """
            (function(id) {
              try {
                if (!window.__ncrustWM) {
                  window.webkit.messageHandlers.\(Self.bridgeName).postMessage(JSON.stringify({id: id, error: 'no_instance'}));
                  return;
                }
                window.__ncrustWM.getToken('\(Self.businessId)', function(tk) {
                  window.webkit.messageHandlers.\(Self.bridgeName).postMessage(JSON.stringify({id: id, token: (typeof tk === 'string' ? tk : '')}));
                });
              } catch (e) {
                window.webkit.messageHandlers.\(Self.bridgeName).postMessage(JSON.stringify({id: id, error: String(e)}));
              }
            })("\(id)");
            """
            view.evaluateJavaScript(js) { [weak self] _, err in
                guard err != nil else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let c = self.continuations.removeValue(forKey: id) {
                        c.resume(returning: nil)
                    }
                }
            }
        }
    }

    private func handleBridgeMessage(_ body: String) {
        guard let data = body.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = obj["id"] as? String else { return }
        guard let cont = continuations.removeValue(forKey: id) else { return }
        let token = obj["token"] as? String
        cont.resume(returning: (token?.isEmpty == false) ? token : nil)
    }
}

private final class WatchmanBridge: NSObject, WKScriptMessageHandler {
    private let onReceive: (String) -> Void

    init(onReceive: @escaping (String) -> Void) {
        self.onReceive = onReceive
        super.init()
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        onReceive(String(describing: message.body))
    }
}
