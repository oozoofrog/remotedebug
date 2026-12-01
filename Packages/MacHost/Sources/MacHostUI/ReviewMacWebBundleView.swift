import AppKit
import CryptoKit
import Foundation
import RDModels
import SwiftUI
import WebKit

/// 정적 웹 번들(`rd-bundle://bundle/...`)을 로컬 디스크에서 안전하게 서빙하는 `WKURLSchemeHandler`.
/// `urlSchemeTask`는 `@MainActor`에만 두고, 파일 읽기만 백그라운드로 보낸다. `webView(_:stop:)`으로 중단된 요청에는 콜백을 부르지 않는다.
@MainActor
final class ReviewBundleSchemeHandler: NSObject, WKURLSchemeHandler {
    private var rootDirectory: URL
    private var activeTasks: [ObjectIdentifier: any WKURLSchemeTask] = [:]

    init(rootDirectory: URL) {
        self.rootDirectory = rootDirectory.standardizedFileURL.resolvingSymlinksInPath()
        super.init()
    }

    func updateRoot(_ newRoot: URL) {
        activeTasks.removeAll()
        rootDirectory = newRoot.standardizedFileURL.resolvingSymlinksInPath()
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask)
        activeTasks[taskID] = urlSchemeTask
        let requestURL = urlSchemeTask.request.url
        let root = rootDirectory

        Task { @MainActor [weak self] in
            let payload = await Task.detached(priority: .userInitiated) {
                Self.loadResponse(for: requestURL, root: root)
            }.value
            guard let self, let task = self.activeTasks.removeValue(forKey: taskID) else { return }
            task.didReceive(payload.response)
            if !payload.data.isEmpty {
                task.didReceive(payload.data)
            }
            task.didFinish()
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        activeTasks.removeValue(forKey: ObjectIdentifier(urlSchemeTask))
    }

    private nonisolated static func loadResponse(for requestURL: URL?, root: URL) -> (response: HTTPURLResponse, data: Data) {
        let fallbackURL = requestURL ?? URL(string: "rd-bundle://bundle/")!
        guard let url = requestURL,
              url.scheme?.lowercased() == ReviewWebIsolation.bundleScheme,
              url.host?.lowercased() == ReviewWebIsolation.bundleHost else {
            return (statusResponse(404, url: fallbackURL), Data())
        }
        guard let targetFile = resolveFile(for: url, inside: root) else {
            return (statusResponse(403, url: url), Data())
        }
        guard let data = try? Data(contentsOf: targetFile, options: .mappedIfSafe) else {
            return (statusResponse(404, url: url), Data())
        }
        let mime = ReviewWebIsolation.mimeType(forPathExtension: targetFile.pathExtension.lowercased())
        let headers: [String: String] = [
            "Content-Type": mime,
            "Content-Length": String(data.count),
            "Content-Security-Policy": ReviewWebIsolation.cspHeader,
            "X-Content-Type-Options": "nosniff",
            "Cache-Control": "no-store",
        ]
        return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!, data)
    }

    private nonisolated static func statusResponse(_ status: Int, url: URL) -> HTTPURLResponse {
        HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Cache-Control": "no-store", "Content-Security-Policy": ReviewWebIsolation.cspHeader]
        )!
    }

    nonisolated static func resolveFile(for url: URL, inside root: URL) -> URL? {
        var rel = url.path
        while rel.hasPrefix("/") { rel.removeFirst() }
        if rel.isEmpty { rel = "index.html" }
        let parts = rel.split(separator: "/").map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        var candidate = parts.reduce(root) { $0.appendingPathComponent($1) }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
            candidate = candidate.appendingPathComponent("index.html")
        }
        let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path
        guard resolved.path == rootPath || resolved.path.hasPrefix(rootPath + "/") else { return nil }
        var finalIsDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &finalIsDir), !finalIsDir.boolValue else {
            return nil
        }
        return resolved
    }
}

/// 사설망·로컬·Tailscale 접속이 차단되고 비영구 저장소를 쓰는 격리 웹 번들 미리보기(Mac).
struct ReviewMacWebBundleView: NSViewRepresentable {
    let rootURL: URL
    let entryURL: URL
    var extraBlockedHosts: [String] = []
    var onOpenExternal: (URL) -> Void = { NSWorkspace.shared.open($0) }

    func makeCoordinator() -> Coordinator {
        Coordinator(rootURL: rootURL, extraBlockedHosts: extraBlockedHosts, onOpenExternal: onOpenExternal)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.setURLSchemeHandler(context.coordinator.schemeHandler, forURLScheme: ReviewWebIsolation.bundleScheme)

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        context.coordinator.prepareAndLoad(on: webView, entryURL: entryURL, rootURL: rootURL, extraBlockedHosts: extraBlockedHosts)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.onOpenExternal = onOpenExternal
        context.coordinator.reloadIfNeeded(on: webView, entryURL: entryURL, rootURL: rootURL, extraBlockedHosts: extraBlockedHosts)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        private var currentRootURL: URL
        private var currentEntryURL: URL?
        private var extraBlockedHosts: [String]
        private var compiledRuleKey: String?
        private(set) var schemeHandler: ReviewBundleSchemeHandler
        var onOpenExternal: (URL) -> Void

        init(rootURL: URL, extraBlockedHosts: [String], onOpenExternal: @escaping (URL) -> Void) {
            self.currentRootURL = rootURL
            self.extraBlockedHosts = extraBlockedHosts
            self.schemeHandler = ReviewBundleSchemeHandler(rootDirectory: rootURL)
            self.onOpenExternal = onOpenExternal
            super.init()
        }

        func prepareAndLoad(on webView: WKWebView, entryURL: URL, rootURL: URL, extraBlockedHosts: [String]) {
            currentRootURL = rootURL
            currentEntryURL = entryURL
            self.extraBlockedHosts = extraBlockedHosts
            let json = ReviewWebIsolation.contentRuleListJSON(extraBlockedHosts: extraBlockedHosts)
            let digest = SHA256.hash(data: Data(json.utf8)).map { String(format: "%02x", $0) }.joined()
            let listID = "rd.bundle.isolation." + digest.prefix(16)
            compiledRuleKey = listID

            WKContentRuleListStore.default().compileContentRuleList(forIdentifier: listID, encodedContentRuleList: json) { [weak self, weak webView] ruleList, _ in
                Task { @MainActor in
                    guard let self, let webView, self.compiledRuleKey == listID else { return }
                    webView.configuration.userContentController.removeAllContentRuleLists()
                    if let ruleList {
                        webView.configuration.userContentController.add(ruleList)
                    }
                    self.loadEntry(entryURL, on: webView, rootURL: rootURL)
                }
            }
        }

        func reloadIfNeeded(on webView: WKWebView, entryURL: URL, rootURL: URL, extraBlockedHosts: [String]) {
            if rootURL != currentRootURL || self.extraBlockedHosts != extraBlockedHosts {
                schemeHandler.updateRoot(rootURL)
                let config = webView.configuration
                config.userContentController.removeAllContentRuleLists()
                prepareAndLoad(on: webView, entryURL: entryURL, rootURL: rootURL, extraBlockedHosts: extraBlockedHosts)
            } else if currentEntryURL != entryURL {
                currentEntryURL = entryURL
                loadEntry(entryURL, on: webView, rootURL: rootURL)
            }
        }

        private func loadEntry(_ entryURL: URL, on webView: WKWebView, rootURL: URL) {
            let rootPath = rootURL.standardizedFileURL.resolvingSymlinksInPath().path
            let entryPath = entryURL.standardizedFileURL.resolvingSymlinksInPath().path
            let rel: String
            if entryPath.hasPrefix(rootPath + "/") {
                rel = String(entryPath.dropFirst(rootPath.count + 1))
            } else {
                rel = entryURL.lastPathComponent
            }
            var comps = URLComponents()
            comps.scheme = ReviewWebIsolation.bundleScheme
            comps.host = ReviewWebIsolation.bundleHost
            comps.path = "/" + rel
            if let bundleURL = comps.url {
                webView.load(URLRequest(url: bundleURL))
            }
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            if url.scheme?.lowercased() == ReviewWebIsolation.bundleScheme {
                let allowed = url.host?.lowercased() == ReviewWebIsolation.bundleHost
                decisionHandler(allowed ? .allow : .cancel)
                return
            }
            if ReviewWebIsolation.isAllowedExternalNavigation(url, extraBlockedHosts: extraBlockedHosts) {
                if navigationAction.navigationType == .linkActivated {
                    onOpenExternal(url)
                    decisionHandler(.cancel)
                } else {
                    decisionHandler(.cancel)
                }
                return
            }
            decisionHandler(.cancel)
        }
    }
}
