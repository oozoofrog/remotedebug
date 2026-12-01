import Foundation
import Testing
@testable import RDModels

@Suite struct ReviewWebIsolationTests {
    @Test func blocksLoopbackPrivateLinkLocalAndTailscaleHosts() {
        let blocked = [
            "localhost",
            "sub.localhost",
            "localhost.",
            "127.0.0.1",
            "127.1",
            "2130706433",
            "0x7f000001",
            "0.0.0.0",
            "10.0.0.5",
            "172.16.0.1",
            "172.31.255.254",
            "192.168.1.10",
            "169.254.169.254",
            "100.64.0.1",
            "100.127.255.254",
            "::1",
            "[::1]",
            "::ffff:127.0.0.1",
            "fe80::1",
            "fd7a:115c:a1e0::1",
            "mac.local",
            "mac.tailnet-abc.ts.net",
            "mac.tailnet-abc.ts.net."
        ]
        for host in blocked {
            #expect(ReviewWebIsolation.isBlockedHost(host), "차단되어야 함: \(host)")
        }

        let allowed = [
            "cdn.jsdelivr.net",
            "fonts.googleapis.com",
            "172.32.0.1",
            "100.63.0.1",
            "100.128.0.1",
            "example.com"
        ]
        for host in allowed {
            #expect(!ReviewWebIsolation.isBlockedHost(host), "허용되어야 함: \(host)")
        }

        #expect(ReviewWebIsolation.isBlockedHost("custom-mac.internal", extraBlockedHosts: ["custom-mac.internal"]))
        #expect(ReviewWebIsolation.isAllowedExternalNavigation(URL(string: "https://cdn.jsdelivr.net/npm/lib.js")!))
        #expect(!ReviewWebIsolation.isAllowedExternalNavigation(URL(string: "http://cdn.jsdelivr.net/npm/lib.js")!))
        #expect(!ReviewWebIsolation.isAllowedExternalNavigation(URL(string: "https://127.0.0.1/v1/reviews")!))
        #expect(!ReviewWebIsolation.isAllowedExternalNavigation(URL(string: "https://mac.ts.net/v1/reviews")!))
    }

    @Test func contentRuleListProducesValidJSONWithDynamicHost() throws {
        let json = ReviewWebIsolation.contentRuleListJSON(extraBlockedHosts: ["my-mac.example"])
        let array = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]]
        let items = try #require(array)
        #expect(items.count >= 15)
        let filters = items.compactMap { ($0["trigger"] as? [String: Any])?["url-filter"] as? String }
        #expect(filters.contains("^http://"))
        #expect(filters.contains { $0.contains("my-mac\\.example") })
        #expect(items.allSatisfy { ($0["trigger"] as? [String: Any])?["if-domain"] == nil })
        #expect(filters.allSatisfy { !$0.contains("{") && !$0.contains("|") })
    }
}
