import AppKit
import Foundation
@testable import MacHostUI
import Network
import RDModels
import Synchronization
import Testing
import WebKit

@MainActor
@Suite("웹 번들 WKWebView 격리 실증")
struct ReviewMacWebIsolationTests {
    @Test func bundleSchemeHandlerRejectsTraversalAndSymlinkEscape() throws {
        let tmp = try UITempDir("scheme-sec")
        let site = tmp.url.appendingPathComponent("site", isDirectory: true)
        try FileManager.default.createDirectory(at: site, withIntermediateDirectories: true)
        try Data("ok".utf8).write(to: site.appendingPathComponent("index.html"))
        let secret = tmp.url.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: secret)
        try FileManager.default.createSymbolicLink(atPath: site.appendingPathComponent("escape.txt").path, withDestinationPath: secret.path)

        #expect(ReviewBundleSchemeHandler.resolveFile(for: URL(string: "rd-bundle://bundle/")!, inside: site)?.lastPathComponent == "index.html")
        #expect(ReviewBundleSchemeHandler.resolveFile(for: URL(string: "rd-bundle://bundle/../secret.txt")!, inside: site) == nil)
        #expect(ReviewBundleSchemeHandler.resolveFile(for: URL(string: "rd-bundle://bundle/escape.txt")!, inside: site) == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func wkWebViewAllowsLocalBundleFetchAndBlocksLoopbackCanary() async throws {
        let tmp = try UITempDir("wk-isolation")
        let site = tmp.url.appendingPathComponent("site", isDirectory: true)
        try FileManager.default.createDirectory(at: site, withIntermediateDirectories: true)

        let hits = Mutex(0)
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        listener.newConnectionHandler = { conn in
            hits.withLock { $0 += 1 }
            conn.start(queue: .global())
            conn.receive(minimumIncompleteLength: 1, maximumLength: 1024) { _, _, _, _ in
                let reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK"
                conn.send(content: Data(reply.utf8), completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    cont.resume()
                case .failed(let err):
                    cont.resume(throwing: err)
                default:
                    break
                }
            }
            listener.start(queue: .global())
        }
        defer { listener.cancel() }
        let port = try #require(listener.port?.rawValue)

        try Data(#"{"status":"local-ok"}"#.utf8).write(to: site.appendingPathComponent("data.json"))
        let html = """
        <!doctype html><html><body><script>
        (async function() {
            let localResult = "fail";
            let loopbackResult = "leaked";
            let localhostResult = "leaked";
            try {
                const res = await fetch("./data.json");
                const json = await res.json();
                localResult = json.status;
            } catch (e) {
                localResult = "err:" + String(e);
            }
            try {
                await fetch("http://127.0.0.1:\(port)/canary");
                loopbackResult = "leaked";
            } catch (e) {
                loopbackResult = "blocked";
            }
            try {
                await fetch("http://localhost:\(port)/canary");
                localhostResult = "leaked";
            } catch (e) {
                localhostResult = "blocked";
            }
            window.__rdResult = JSON.stringify([localResult, loopbackResult, localhostResult]);
        })();
        </script></body></html>
        """
        try Data(html.utf8).write(to: site.appendingPathComponent("index.html"))

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let handler = ReviewBundleSchemeHandler(rootDirectory: site)
        config.setURLSchemeHandler(handler, forURLScheme: ReviewWebIsolation.bundleScheme)

        let ruleJSON = ReviewWebIsolation.contentRuleListJSON(extraBlockedHosts: ["mac.tail.ts.net"])
        let ruleList = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<WKContentRuleList, any Error>) in
            WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "rd.test.isolation.\(UUID().uuidString)", encodedContentRuleList: ruleJSON) { list, error in
                if let list { cont.resume(returning: list) }
                else { cont.resume(throwing: error ?? NSError(domain: "Rule", code: 1)) }
            }
        }
        config.userContentController.add(ruleList)

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: config)
        let entryURL = URL(string: "rd-bundle://bundle/index.html")!
        webView.load(URLRequest(url: entryURL))

        var output: [String]?
        for _ in 0..<150 {
            if let raw = try? await webView.evaluateJavaScript("window.__rdResult") as? String,
               let decoded = try? JSONDecoder().decode([String].self, from: Data(raw.utf8)) {
                output = decoded
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        let results = try #require(output, "WKWebView 스크립트 결과를 받지 못했습니다")
        #expect(results == ["local-ok", "blocked", "blocked"])
        #expect(hits.withLock { $0 } == 0, "로컬 루프백 카나리 서버에 요청이 도달하면 안 됩니다")
    }
}
