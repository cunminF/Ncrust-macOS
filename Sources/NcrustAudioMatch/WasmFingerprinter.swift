import Foundation
import WebKit
import NcrustCrypto

public enum WasmFingerprintError: Error, Equatable {
    case assetDirectoryNotFound
    case invalidSampleCount(Int)
    case timeout
    case javascriptFailed(String)
    case emptyFingerprint
    case pageLoadFailed(String)
    case webContentProcessTerminated
    case shutDown
}

private final class ResumeOnceBox<T> {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var storedResult: Result<T, Error>?
    private var onFinish: (() -> Void)?

    func setContinuation(_ cont: CheckedContinuation<T, Error>) {
        lock.lock()
        if let result = storedResult {
            lock.unlock()
            cont.resume(with: result)
            return
        }
        continuation = cont
        lock.unlock()
    }

    func setOnFinish(_ fn: @escaping () -> Void) {
        lock.lock()
        if storedResult != nil {
            lock.unlock()
            fn()
            return
        }
        onFinish = fn
        lock.unlock()
    }

    func resume(with result: Result<T, Error>) {
        lock.lock()
        guard storedResult == nil else {
            lock.unlock()
            return
        }
        storedResult = result
        let cont = continuation
        continuation = nil
        let finish = onFinish
        onFinish = nil
        lock.unlock()

        finish?()
        cont?.resume(with: result)
    }
}

private func withAsyncTimeout<T>(
    seconds: TimeInterval,
    timeoutError: Error,
    operation: @escaping () async throws -> T
) async throws -> T {
    let box = ResumeOnceBox<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            box.setContinuation(cont)
            let work = Task {
                do {
                    let value = try await operation()
                    box.resume(with: .success(value))
                } catch {
                    box.resume(with: .failure(error))
                }
            }
            let timer = Task {
                do {
                    try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                    box.resume(with: .failure(timeoutError))
                    work.cancel()
                } catch {}
            }
            box.setOnFinish {
                work.cancel()
                timer.cancel()
            }
        }
    } onCancel: {
        box.resume(with: .failure(CancellationError()))
    }
}

private final class FingerprintBridge: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    var onResult: ((String) -> Void)?
    var onError: ((String) -> Void)?
    var onPageFinished: (() -> Void)?
    var onPageFailed: ((Error) -> Void)?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        let text: String
        if let s = message.body as? String {
            text = s
        } else if let n = message.body as? NSNumber {
            text = n.stringValue
        } else {
            return
        }
        switch message.name {
        case "ncrustFpResult": onResult?(text)
        case "ncrustFpError": onError?(text)
        default: break
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onPageFinished?()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        onPageFailed?(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        if ns.domain == "WebKitErrorDomain" && ns.code == 102 { return }
        onPageFailed?(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        onPageFailed?(WasmFingerprintError.webContentProcessTerminated)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        let scheme = navigationAction.request.url?.scheme?.lowercased()
        if scheme == "file" || scheme == "about" {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }
}

@MainActor
private enum OfflineRuleListCache {
    private static var cachedTask: Task<WKContentRuleList?, Never>?

    static func ruleList() async -> WKContentRuleList? {
        if let cachedTask { return await cachedTask.value }
        let task = Task<WKContentRuleList?, Never> {
            let rulesJSON = """
            [
              {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
              {"trigger":{"url-filter":"^file://"},"action":{"type":"ignore-previous-rules"}}
            ]
            """
            guard let store = WKContentRuleListStore.default() else { return nil }
            return await withCheckedContinuation { continuation in
                store.compileContentRuleList(
                    forIdentifier: "ncrust.audio.match.offline.v1",
                    encodedContentRuleList: rulesJSON
                ) { list, _ in
                    continuation.resume(returning: list)
                }
            }
        }
        cachedTask = task
        let list = await task.value
        if list == nil { cachedTask = nil }
        return list
    }
}

@MainActor
public final class WasmFingerprinter {
    private let explicitAssetDirectory: URL?
    private var webView: WKWebView?
    private var bridge: FingerprintBridge?
    private var pageReady = false
    private var pageLoadTask: Task<Void, Error>?
    private var pageLoadContinuation: CheckedContinuation<Void, Error>?
    private var activeToken: UUID?
    private var activeContinuation: CheckedContinuation<String, Error>?
    private var generationChain: Task<Void, Never> = Task {}

    public init() {
        self.explicitAssetDirectory = nil
    }

    public init(assetDirectory: URL) {
        self.explicitAssetDirectory = assetDirectory
    }

    deinit {
        let wv = webView
        Task { @MainActor in
            wv?.stopLoading()
            wv?.navigationDelegate = nil
            wv?.configuration.userContentController.removeScriptMessageHandler(forName: "ncrustFpResult")
            wv?.configuration.userContentController.removeScriptMessageHandler(forName: "ncrustFpError")
        }
    }

    public static func defaultAssetDirectory(bundle: Bundle = Bundle.main) -> URL? {
        var searchBases: [URL] = []
        func addBase(_ url: URL?) {
            guard let url else { return }
            if !searchBases.contains(where: { $0.path == url.path }) {
                searchBases.append(url)
            }
        }

        addBase(bundle.resourceURL)
        addBase(bundle.bundleURL)
        addBase(Bundle.main.resourceURL)
        addBase(Bundle.main.bundleURL)
        addBase(Bundle.main.bundleURL.deletingLastPathComponent())
        addBase(Bundle.main.executableURL?.deletingLastPathComponent())
        addBase(Bundle.main.executableURL?.deletingLastPathComponent().deletingLastPathComponent())
        addBase(Bundle.main.executableURL?.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources"))

        if let bundlePath = bundle.path(forResource: "NcrustMacOS_NcrustApp", ofType: "bundle") {
            addBase(URL(fileURLWithPath: bundlePath, isDirectory: true))
        }
        if let mainBundlePath = Bundle.main.path(forResource: "NcrustMacOS_NcrustApp", ofType: "bundle") {
            addBase(URL(fileURLWithPath: mainBundlePath, isDirectory: true))
        }

        let fixedRelatives = [
            "audio_match",
            "Resources/audio_match",
            "NcrustMacOS_NcrustApp.bundle/Contents/Resources/audio_match",
            "NcrustMacOS_NcrustApp.bundle/audio_match",
            "NcrustMacOS_NcrustApp.bundle/Resources/audio_match",
            "Contents/Resources/audio_match",
            "Contents/Resources/NcrustMacOS_NcrustApp.bundle/Contents/Resources/audio_match",
            "Contents/Resources/NcrustMacOS_NcrustApp.bundle/audio_match"
        ]

        for base in searchBases {
            for rel in fixedRelatives {
                let candidate = base.appendingPathComponent(rel, isDirectory: true)
                if containsRequiredAssets(candidate) { return candidate }
            }
        }

        for base in searchBases.prefix(6) {
            if let found = shallowFindAssetDir(base, maxDepth: 4) {
                return found
            }
        }

        let sourceTreeCandidate = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("NcrustApp/Resources/audio_match", isDirectory: true)
        if containsRequiredAssets(sourceTreeCandidate) {
            return sourceTreeCandidate
        }
        return nil
    }

    private static func containsRequiredAssets(_ dir: URL) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { return false }
        for name in ["index.html", "afp.js", "afp.wasm.js"] {
            let p = dir.appendingPathComponent(name).path
            var fileIsDir: ObjCBool = false
            guard fm.fileExists(atPath: p, isDirectory: &fileIsDir), !fileIsDir.boolValue else { return false }
        }
        return true
    }

    private static func shallowFindAssetDir(_ root: URL, maxDepth: Int) -> URL? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else { return nil }
        guard maxDepth >= 0 else { return nil }
        if root.lastPathComponent == "audio_match", containsRequiredAssets(root) {
            return root
        }
        if let bundleContents = Bundle(path: root.path)?.resourceURL {
            let audioDir = bundleContents.appendingPathComponent("audio_match")
            if containsRequiredAssets(audioDir) { return audioDir }
        }
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        for entry in entries where maxDepth > 0 {
            guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            if entry.lastPathComponent.hasSuffix(".app") || entry.lastPathComponent.hasSuffix(".framework") || entry.lastPathComponent.hasSuffix(".xctest") {
                continue
            }
            if let found = shallowFindAssetDir(entry, maxDepth: maxDepth - 1) {
                return found
            }
        }
        return nil
    }

    public func generate(samples: [Float]) async throws -> String {
        guard samples.count == 24000 || samples.count == 48000 else {
            throw WasmFingerprintError.invalidSampleCount(samples.count)
        }

        let previous = generationChain
        let work = Task<String, Error> { @MainActor in
            _ = await previous.value
            try Task.checkCancellation()
            return try await self.performGenerate(samples: samples)
        }
        generationChain = Task { @MainActor in
            _ = await work.result
        }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    public func shutdown() {
        generationChain = Task {}
        pageReady = false

        if let cont = pageLoadContinuation {
            pageLoadContinuation = nil
            cont.resume(throwing: WasmFingerprintError.shutDown)
        }
        pageLoadTask?.cancel()
        pageLoadTask = nil

        if let cont = activeContinuation {
            activeContinuation = nil
            activeToken = nil
            cont.resume(throwing: WasmFingerprintError.shutDown)
        }

        if let webView {
            webView.stopLoading()
            webView.navigationDelegate = nil
            let ucc = webView.configuration.userContentController
            ucc.removeScriptMessageHandler(forName: "ncrustFpResult")
            ucc.removeScriptMessageHandler(forName: "ncrustFpError")
            webView.removeFromSuperview()
        }
        webView = nil
        bridge = nil
    }

    private func resolveAssetDirectory() throws -> URL {
        if let explicitAssetDirectory, Self.containsRequiredAssets(explicitAssetDirectory) {
            return explicitAssetDirectory
        }
        if let found = Self.defaultAssetDirectory() {
            return found
        }
        throw WasmFingerprintError.assetDirectoryNotFound
    }

    private func performGenerate(samples: [Float]) async throws -> String {
        try Task.checkCancellation()
        let assetDir = try resolveAssetDirectory()
        let encoded = await Task.detached(priority: .userInitiated) {
            AudioMatchProtocol.packSamplesBase64(samples)
        }.value
        try Task.checkCancellation()

        let webView = try await ensureWebViewLoaded(assetDir: assetDir)
        try Task.checkCancellation()

        let token = UUID()
        activeToken = token

        let quoted = OrderedJSON.quote(encoded)
        let js = """
        window.NcrustFingerprint = {
          onResult: function(v) { window.webkit.messageHandlers.ncrustFpResult.postMessage(String(v)); },
          onError: function(e) { window.webkit.messageHandlers.ncrustFpError.postMessage(String(e)); }
        };
        window.ncrustGenerateFingerprint(\(quoted), \(samples.count));
        """

        do {
            return try await withAsyncTimeout(seconds: 30, timeoutError: WasmFingerprintError.timeout) { [self, webView, js, token] in
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
                    self.activeContinuation = cont
                    webView.evaluateJavaScript(js) { _, error in
                        if let error {
                            Task { @MainActor [weak self] in
                                self?.finishActive(token: token, result: .failure(WasmFingerprintError.javascriptFailed(error.localizedDescription)))
                            }
                        }
                    }
                }
            }
        } catch {
            finishActive(token: token, result: .failure(error))
            throw error
        }
    }

    private func finishActive(token: UUID, result: Result<String, Error>) {
        guard activeToken == token, let cont = activeContinuation else { return }
        activeContinuation = nil
        activeToken = nil
        cont.resume(with: result)
    }

    private func ensureWebViewLoaded(assetDir: URL) async throws -> WKWebView {
        let webView: WKWebView
        if let existing = self.webView, bridge != nil {
            webView = existing
        } else {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            config.defaultWebpagePreferences.allowsContentJavaScript = true
            let bridge = FingerprintBridge()
            bridge.onResult = { [weak self] text in
                Task { @MainActor [weak self] in
                    guard let self, let token = self.activeToken else { return }
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty {
                        self.finishActive(token: token, result: .failure(WasmFingerprintError.emptyFingerprint))
                    } else {
                        self.finishActive(token: token, result: .success(text))
                    }
                }
            }
            bridge.onError = { [weak self] message in
                Task { @MainActor [weak self] in
                    guard let self, let token = self.activeToken else { return }
                    self.finishActive(token: token, result: .failure(WasmFingerprintError.javascriptFailed(message)))
                }
            }
            bridge.onPageFinished = { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handlePageFinished()
                }
            }
            bridge.onPageFailed = { [weak self] error in
                Task { @MainActor [weak self] in
                    self?.handlePageFailed(error)
                }
            }

            config.userContentController.add(bridge, contentWorld: .page, name: "ncrustFpResult")
            config.userContentController.add(bridge, contentWorld: .page, name: "ncrustFpError")

            let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
            wv.navigationDelegate = bridge
            self.webView = wv
            self.bridge = bridge
            self.pageReady = false
            webView = wv
        }

        if pageReady { return webView }

        if pageLoadTask == nil {
            let task = Task { @MainActor [weak self] in
                guard let self else { throw WasmFingerprintError.shutDown }
                if let ruleList = await OfflineRuleListCache.ruleList(), !self.pageReady {
                    webView.configuration.userContentController.add(ruleList)
                }
                try Task.checkCancellation()
                let indexURL = assetDir.appendingPathComponent("index.html")
                webView.loadFileURL(indexURL, allowingReadAccessTo: assetDir)
                try await withAsyncTimeout(seconds: 20, timeoutError: WasmFingerprintError.timeout) {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                        self.pageLoadContinuation = cont
                    }
                }
            }
            pageLoadTask = task
        }

        do {
            try await pageLoadTask!.value
            pageLoadTask = nil
            return webView
        } catch {
            pageLoadTask = nil
            if let cont = pageLoadContinuation {
                pageLoadContinuation = nil
                cont.resume(throwing: error)
            }
            throw error
        }
    }

    private func handlePageFinished() {
        pageReady = true
        if let cont = pageLoadContinuation {
            pageLoadContinuation = nil
            cont.resume()
        }
    }

    private func handlePageFailed(_ error: Error) {
        pageReady = false
        if let cont = pageLoadContinuation {
            pageLoadContinuation = nil
            cont.resume(throwing: error)
        }
        if let token = activeToken {
            finishActive(token: token, result: .failure(error))
        }
    }
}
