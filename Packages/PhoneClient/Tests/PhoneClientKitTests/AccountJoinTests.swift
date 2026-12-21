import Foundation
import RDModels
import Testing

@testable import PhoneClientKit

// docs/protocol-addenda.md W: 같은 Tailscale 계정의 Mac에 페어링 없이 연결한다.

private let joinPath = "/v1/pair/account"
private let joined = """
{"state":"approved","deviceId":"d_1a2b3c4d","host":{"hostId":"h_4be0c7a1","hostName":"작업용 Mac","fqdn":"rd-mac-ab12cd34.example-tailnet.ts.net"}}
"""
private let candidate = AccountHost(fqdn: hostFQDN, nodeName: "rd-mac-ab12cd34")

@MainActor
@Suite("같은 계정의 Mac에 페어링 없이 연결")
struct AccountJoinClientTests {
    @Test func oneRequestConnectsAndLoadsBuilds() async throws {
        let h = Harness()
        h.transport.on("POST", joinPath, .json(joined))
        h.serveHostInfoAndBuilds()
        h.model.setAccountHosts([candidate])
        #expect(h.model.accountHosts == [candidate])

        await h.model.connect(accountHost: candidate)

        #expect(h.model.phase == .paired)
        #expect(h.model.lastError == nil)
        #expect(h.model.accountJoiningHost == nil)
        #expect(h.model.host?.fqdn == hostFQDN && h.model.host?.hostId == "h_4be0c7a1")
        #expect(h.store.load()?.fqdn == hostFQDN)
        #expect(h.model.builds.count == 1)
        // 요청은 그 Mac의 tailnet 이름으로만 가고, 기기 이름·플랫폼·버전만 싣는다(비밀 없음).
        let request = try #require(h.transport.requests.first { $0.url?.path == joinPath })
        #expect(request.url?.host == hostFQDN && request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        let body = try #require(request.jsonBody)
        #expect(Set(body.keys) == ["deviceName", "platform", "clientVersion"])
        #expect(body["deviceName"] as? String == "내 iPhone")
        // 짝 맺기(QR) 절차는 쓰지 않는다.
        #expect(h.transport.count("POST", "/v1/pair/request") == 0)
    }

    @Test(arguments: ["account_join_off", "account_join_blocked", "account_mismatch"])
    func refusalKeepsUnpairedAndExplains(code: String) async {
        let h = Harness()
        h.transport.on("POST", joinPath, .error(code, status: 403))
        await h.model.connect(accountHost: candidate)

        #expect(h.model.phase == .unpaired)
        #expect(h.model.host == nil && h.store.load() == nil)
        let expected = HostAPIError(status: 403, code: code, message: "").userMessage
        #expect(h.model.lastError == expected)
        #expect(expected.contains("페어링"))
        #expect(h.transport.count("GET", "/v1/builds") == 0)
    }

    @Test func olderMacWithoutTheRouteAsksToUpdate() async {
        let h = Harness()
        await h.model.connect(accountHost: candidate)
        #expect(h.model.phase == .unpaired)
        #expect(h.model.lastError == HostAPIError(status: 404, code: "not_found", message: "").userMessage)
    }

    @Test func answerFromAnotherAddressIsRejected() async {
        let h = Harness()
        h.transport.on("POST", joinPath, .json(joined.replacingOccurrences(of: "rd-mac-ab12cd34", with: "rd-mac-ffffffff")))
        await h.model.connect(accountHost: candidate)
        #expect(h.model.phase == .unpaired && h.model.host == nil)
        #expect(h.model.lastError == ClientModel.accountHostMismatchMessage)
    }

    @Test func needsAConnectedVPN() async {
        let h = Harness(tunnel: .off)
        h.transport.on("POST", joinPath, .json(joined))
        await h.model.connect(accountHost: candidate)
        #expect(h.model.phase == .unpaired)
        #expect(h.model.lastError == ClientModel.tunnelOffMessage)
        #expect(h.transport.count("POST", joinPath) == 0)
    }

    @Test func hostsOutsideThePolicyAreDropped() async {
        let h = Harness()
        let outside = AccountHost(fqdn: "rd-mac-ab12cd34.example.com", nodeName: "rd-mac-ab12cd34")
        h.model.setAccountHosts([outside, candidate])
        #expect(h.model.accountHosts == [candidate])
        await h.model.connect(accountHost: outside)
        #expect(h.model.lastError == PairingOfferIssue.hostNotAllowed.userMessage)
        #expect(h.transport.requests.isEmpty)
    }

    @Test func cancellingDuringTheRequestDropsTheAnswer() async {
        let h = Harness()
        h.transport.on("POST", joinPath, .json(joined))
        h.serveHostInfoAndBuilds()
        h.transport.hold("POST", joinPath)
        let task = Task { await h.model.connect(accountHost: candidate) }
        await h.waitUntil { h.transport.waiting("POST", joinPath) == 1 }
        #expect(h.model.phase == .requestingPairing && h.model.accountJoiningHost == hostFQDN)

        h.model.cancelPairing()
        #expect(h.model.phase == .unpaired)
        h.transport.release("POST", joinPath)
        await task.value

        #expect(h.model.phase == .unpaired && h.model.host == nil)
        #expect(h.store.load() == nil)
        #expect(h.model.accountJoiningHost == nil)
    }

    @Test func singleSameAccountMacAutoConnectsAndRespectsForgetHost() async {
        let h = Harness()
        h.transport.on("POST", joinPath, .json(joined))
        h.serveHostInfoAndBuilds()
        h.model.setAccountHosts([candidate])
        await h.waitUntil { h.model.phase == .paired && h.model.builds.count == 1 }

        #expect(h.model.host?.fqdn == hostFQDN)
        #expect(h.transport.count("POST", joinPath) == 1)

        // 사용자가 Mac을 잊으면 같은 세션에서 자동으로 다시 붙지 않는다.
        await h.model.forgetHost()
        #expect(h.model.phase == .unpaired && h.model.host == nil)
        h.model.setAccountHosts([candidate])
        try? await Task.sleep(for: .milliseconds(30))
        #expect(h.model.phase == .unpaired && h.model.host == nil)
        #expect(h.transport.count("POST", joinPath) == 1)
    }
}
