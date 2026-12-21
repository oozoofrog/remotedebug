import Foundation
import RDModels
import Testing

@testable import PhoneClientKit

@Suite("공식 Tailscale 직접 전송 경로")
struct OfficialTailscaleRouteTests {
    @Test func validatesTailscaleHostStrictly() {
        #expect(PairedHost.validTailscaleHost("Mac.Example.ts.net:53443") == "mac.example.ts.net:53443")
        for invalid in [nil, "", "mac.example.ts.net", "mac.example.com:53443", "100.64.0.1:53443",
                        "mac.example.ts.net:0", "mac.example.ts.net:99999", "mac.example.ts.net:53443/x",
                        "user@mac.example.ts.net:53443", "mac.example.ts.net:53443?a=1"] {
            #expect(PairedHost.validTailscaleHost(invalid) == nil, "\(String(describing: invalid))")
        }
    }

    @Test func hostAPIUsesSystemHTTPSWithDeviceAuthorization() async throws {
        let transport = FakeTransport()
        transport.on("GET", "/v1/builds", .json(#"{"builds":[]}"#))
        let api = try #require(HostAPI(
            tailscaleHost: "mac.example.ts.net:53443",
            authorization: "RD-Device d_1.secret",
            transport: transport,
            client: ClientInfo(osVersion: "26.0", appVersion: "0.2.0")
        ))
        #expect(api.isOfficialTailscale)
        #expect(!api.isDirect)
        #expect(api.host == "mac.example.ts.net:53443")

        _ = try await api.builds()
        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "https://mac.example.ts.net:53443/v1/builds")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "RD-Device d_1.secret")
    }

    @Test func trustedInstallURLAcceptsMatchingExplicitPort() {
        let token = String(repeating: "a", count: 43)
        let manifest = URL(string: "https://mac.example.ts.net:53443/i/\(token)/manifest.plist")!
        let install = URL(string: "itms-services://?action=download-manifest&url=https%3A%2F%2Fmac.example.ts.net%3A53443%2Fi%2F\(token)%2Fmanifest.plist")!
        #expect(ClientModel.isTrustedInstallURL(install, manifestURL: manifest, host: "mac.example.ts.net:53443", policy: .tailnetOnly))
        #expect(!ClientModel.isTrustedInstallURL(install, manifestURL: manifest, host: "mac.example.ts.net:8443", policy: .tailnetOnly))
        #expect(!ClientModel.isTrustedInstallURL(install, manifestURL: manifest, host: "mac.example.ts.net", policy: .tailnetOnly))
    }

    @Test @MainActor func learnsOfficialTailscaleHostUsesItAndFallsBackToSwiftail() async throws {
        let h = DirectHarness(tunnel: .connected, enrolled: DirectHarness.credential)
        h.network.isOnLocalNetwork = false
        h.tunnel.holder = .other

        let officialInfo = Examples.info.replacingOccurrences(
            of: "\"appVersion\"",
            with: "\"tailscaleHost\": \"mac.example.ts.net:53443\", \"appVersion\""
        )
        h.serveTailnet()
        h.tailnet.set("GET", "/v1/info", .json(officialInfo))
        h.tailnet.set("GET", "/v1/builds", .json(Examples.builds))

        // 1) 첫 새로고침에서 /v1/info의 tailscaleHost를 배워 저장한다.
        await h.model.restore()
        #expect(h.model.host?.tailscaleHost == "mac.example.ts.net:53443")

        // 2) 다음 요청은 공식 Tailscale 호스트(:53443)와 기기 토큰으로 간다.
        let beforeSecond = h.tailnet.requests.count
        await h.model.refresh()
        let secondRequests = Array(h.tailnet.requests.dropFirst(beforeSecond))
        let officialReq = try #require(secondRequests.first { $0.url?.path == "/v1/info" })
        #expect(officialReq.url?.host == "mac.example.ts.net")
        #expect(officialReq.url?.port == 53443)
        #expect(officialReq.value(forHTTPHeaderField: "Authorization") == DirectHarness.authorization)

        // 3) 공식 Tailscale 호스트가 거절·실패하면 자동으로 내장 Swiftail(hostFQDN)로 전환한다.
        let beforeThird = h.tailnet.requests.count
        h.tailnet.set("GET", "/v1/info", .error("not_paired", status: 403), .json(officialInfo))
        await h.model.refresh()
        let thirdRequests = Array(h.tailnet.requests.dropFirst(beforeThird))
        #expect(thirdRequests.contains { $0.url?.host == "mac.example.ts.net" && $0.url?.port == 53443 })
        #expect(thirdRequests.contains { $0.url?.host == hostFQDN && $0.url?.path == "/v1/builds" })
        #expect(h.model.refreshError == nil)
    }
}
