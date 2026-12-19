import Foundation
import RDModels
import Testing

@testable import PhoneClientKit

@MainActor
@Suite struct DelegatedPairingClientTests {
    private let listPath = "/v1/pair-requests"
    private let offerPath = "/v1/pair-offers"
    private func keylessLink(base: String = PairingLinkBase.customScheme) -> String {
        let secret = String(repeating: "A", count: 43)
        return "\(base)#v=1&h=mac.example.ts.net&p=4747&s=\(secret)&e=\(Int(t0.timeIntervalSince1970))"
    }

    private func pairingRequest(_ id: String, expiresIn: TimeInterval = 3_600) -> PendingPairingRequest {
        PendingPairingRequest(requestId: id, deviceName: "iPad", nodeName: "ipad", loginName: "tester",
                              expiresAt: Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) + expiresIn),
                              confirmationCode: "123456")
    }

    private func listReply(_ requests: [PendingPairingRequest], canApprove: Bool = true) throws -> Reply {
        let response = PairRequestsResponse(requests: requests, canApprove: canApprove)
        return .json(String(decoding: try RDJSON.encoder().encode(response), as: UTF8.self))
    }

    private func decisionReply(_ id: String, _ decision: String) -> Reply {
        .json(#"{"ok":true,"requestId":"\#(id)","decision":"\#(decision)"}"#)
    }

    private func offerReply(_ response: DelegatedPairingOfferResponse) throws -> Reply {
        .json(String(decoding: try RDJSON.encoder().encode(response), as: UTF8.self))
    }

    @Test func listSendsAuthenticatedDirectGET() async throws {
        let transport = FakeTransport()
        let api = try directAPI(transport: transport)
        let item = pairingRequest("req_active")
        transport.on("GET", listPath, try listReply([item]))

        let response = try await api.pairRequests()

        #expect(response == PairRequestsResponse(requests: [item], canApprove: true))
        let request = try #require(transport.requests.first)
        expectDirectHeaders(request, path: listPath, method: "GET")
        #expect(request.httpBody == nil)
    }

    @Test(arguments: [(true, "approve"), (false, "deny")])
    func decisionSendsAuthenticatedDirectPOST(_ approve: Bool, _ decision: String) async throws {
        let transport = FakeTransport()
        let api = try directAPI(transport: transport)
        let path = "\(listPath)/req_active/decide"
        transport.on("POST", path, decisionReply("req_active", decision))

        let response = try await api.decidePairRequest(id: "req_active", approve: approve)

        #expect(response == PairDecisionResponse(ok: true, requestId: "req_active", decision: decision))
        let request = try #require(transport.requests.first)
        expectDirectHeaders(request, path: path, method: "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.jsonBody as? [String: String] == ["decision": decision])
    }

    @Test func offerSendsAuthenticatedDirectPOSTWithEmptyJSONObject() async throws {
        let transport = FakeTransport()
        let api = try directAPI(transport: transport)
        let offer = DelegatedPairingOfferResponse(link: keylessLink(), expiresAt: t0, issuedByDeviceId: "d_inviter")
        transport.on("POST", offerPath, try offerReply(offer))

        let response = try await api.openPairOffer()

        #expect(response == offer)
        let request = try #require(transport.requests.first)
        expectDirectHeaders(request, path: offerPath, method: "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.httpBody == Data("{}".utf8))
    }

    @Test(arguments: [PairingLinkBase.customScheme, "https://invite.example.com/pair"])
    func modelReturnsKeylessOffer(_ base: String) async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        #expect(h.model.loadSavedHost())
        let offer = DelegatedPairingOfferResponse(link: keylessLink(base: base), expiresAt: t0)
        h.transport.on("POST", offerPath, try offerReply(offer))

        let response = try await h.model.openDelegatedPairOffer()

        #expect(response == offer)
        #expect(h.transport.count("POST", offerPath) == 1)
    }

    @Test func modelRejectsOfferWhenHostReportsFailure() async throws {
        try await expectRejectedOffer(DelegatedPairingOfferResponse(ok: false, link: keylessLink(), expiresAt: t0))
    }

    @Test(arguments: [
        "not-a-url#secret-offer",
        "http://invite.example.com/pair#secret-offer",
        "https:///pair#secret-offer",
        "https://name@invite.example.com/pair#secret-offer",
        "https://invite.example.com/pair",
        "https://invite.example.com/pair#",
        "remotedebug://pair",
        "remotedebug://pair#",
        "remotedebug://settings#secret-offer",
        "remotedebug://pair/other#secret-offer",
        "remotedebug://pair#v=1&s=secret-offer%zz",
    ])
    func modelRejectsMalformedPairingOffer(_ link: String) async throws {
        try await expectRejectedOffer(DelegatedPairingOfferResponse(link: link, expiresAt: t0))
    }

    @Test(arguments: [
        (false, "remotedebug://pair#v=1&s=secret-offer"),
        (true, "remotedebug://pair?k=secret-offer#v=1"),
        (true, "remotedebug://pair#v=1&k=secret-offer"),
        (true, "remotedebug://pair?%4B=secret-offer#v=1"),
        (true, "remotedebug://pair#v=1&%6b=secret-offer"),
        (true, "remotedebug://pair#v=1;K=secret-offer"),
        (true, "remotedebug://pair#v=1&s=secret-offer&K"),
    ])
    func modelRejectsNonKeylessOfferWithoutEchoingLink(_ keyless: Bool, _ link: String) async throws {
        let offer = DelegatedPairingOfferResponse(link: link, expiresAt: t0, keyless: keyless)
        try await expectRejectedOffer(offer)
    }

    @Test(arguments: ["forbidden", "not_paired"])
    func forbiddenOfferClearsStateAndInvalidatesInFlightList(_ code: String) async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        #expect(h.model.loadSavedHost())
        let item = pairingRequest("req_active")
        h.transport.on("GET", listPath, try listReply([item]))
        h.transport.on("POST", offerPath, .error(code, status: 403))
        await h.model.refreshPairRequests()
        #expect(h.model.pendingPairRequests == [item])
        #expect(h.model.canApprovePairing)
        h.transport.hold("GET", listPath)
        let refresh = Task { await h.model.refreshPairRequests() }
        await h.waitUntil { h.transport.waiting("GET", listPath) == 1 }
        #expect(h.transport.waiting("GET", listPath) == 1)

        await expectOfferApprovalDisabled(h.model)
        #expect(h.model.pendingPairRequests.isEmpty)
        #expect(!h.model.canApprovePairing)

        h.transport.release("GET", listPath)
        await refresh.value
        #expect(h.model.pendingPairRequests.isEmpty)
        #expect(!h.model.canApprovePairing)
        #expect(!h.model.isLoadingPairRequests)
    }

    @Test func directNotPairedOfferClearsStateWithoutRetryingOverVPN() async throws {
        let h = DirectHarness(tunnel: .connected)
        #expect(h.model.loadSavedHost())
        let transport = h.serveMac()
        let item = pairingRequest("req_active")
        transport.on("GET", listPath, try listReply([item]))
        transport.on("POST", offerPath, .error("not_paired", status: 403))
        await h.model.refreshPairRequests()
        #expect(h.model.pendingPairRequests == [item])
        #expect(h.model.canApprovePairing)

        await expectOfferApprovalDisabled(h.model)

        #expect(h.model.pendingPairRequests.isEmpty)
        #expect(!h.model.canApprovePairing)
        #expect(transport.count("POST", offerPath) == 1)
        #expect(h.tailnet.count("POST", offerPath) == 0)
    }

    /// 페어링한 기기는 모두 대리 승인을 할 수 있다(addenda V.2). Mac에 묻기 전에도 켜져 있고, 페어링한 Mac이 없으면 꺼져 있다.
    /// 빌드 87 이하의 Mac이 기기별 스위치가 꺼졌다고 답하면(`canApprove: false`) 그 Mac에서만 끈다.
    @Test func approvalIsOnForAPairedHostUntilAnOlderMacRefuses() async throws {
        let unpaired = Harness()
        #expect(!unpaired.model.canApprovePairing)

        let h = Harness(storedHost: Harness.pairedHost)
        #expect(h.model.loadSavedHost())
        #expect(h.model.canApprovePairing)
        let item = pairingRequest("req_active")
        h.transport.on("GET", listPath, try listReply([], canApprove: false), try listReply([item]))
        await h.model.refreshPairRequests()
        #expect(!h.model.canApprovePairing && h.model.pendingPairRequests.isEmpty)
        // Mac 앱을 올린 뒤에는 다시 켜진다.
        await h.model.refreshPairRequests()
        #expect(h.model.canApprovePairing && h.model.pendingPairRequests == [item])
    }

    @Test func refreshShowsOnlyActiveRequests() async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        #expect(h.model.loadSavedHost())
        let active = pairingRequest("req_active")
        let expired = pairingRequest("req_expired", expiresIn: -3_600)
        h.transport.on("GET", listPath, try listReply([active, expired]))

        await h.model.refreshPairRequests()

        #expect(h.model.pendingPairRequests == [active])
        #expect(h.model.canApprovePairing)
    }

    @Test func fullRefreshClearsDelegationSilentlyOnOlderMac() async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds()
        let active = pairingRequest("req_active")
        h.transport.on("GET", listPath, try listReply([active]), .error("not_found", status: 404))

        await h.model.restore()
        #expect(h.model.pendingPairRequests == [active])
        #expect(h.model.canApprovePairing)

        await h.model.refresh()
        #expect(h.transport.count("GET", listPath) == 2)
        #expect(h.model.pendingPairRequests.isEmpty)
        #expect(!h.model.canApprovePairing)
        #expect(h.model.refreshError == nil)
        #expect(h.model.lastError == nil)
        #expect(h.model.builds.count == 1)
    }

    @Test(arguments: [(true, "approve"), (false, "deny")])
    func decidingRemovesOnlyTheDecidedItem(_ approve: Bool, _ decision: String) async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        #expect(h.model.loadSavedHost())
        let decided = pairingRequest("req_decided")
        let other = pairingRequest("req_other")
        h.transport.on("GET", listPath, try listReply([decided, other]))
        let path = "\(listPath)/\(decided.requestId)/decide"
        h.transport.on("POST", path, decisionReply(decided.requestId, decision))
        await h.model.refreshPairRequests()

        #expect(await h.model.decidePairRequest(decided, approve: approve) == nil)

        #expect(h.model.pendingPairRequests == [other])
        #expect(h.model.canApprovePairing)
        #expect(h.model.decidingPairRequestID == nil)
        #expect(h.transport.requests.last?.jsonBody as? [String: String] == ["decision": decision])
    }

    @Test func decisionOutcomeConfirmsServerDecision() async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        #expect(h.model.loadSavedHost())
        let item = pairingRequest("req_active")
        h.transport.on("GET", listPath, try listReply([item]))
        h.transport.on("POST", "\(listPath)/\(item.requestId)/decide", decisionReply(item.requestId, "approve"))
        await h.model.refreshPairRequests()

        #expect(await h.model.decidePairRequestOutcome(item, approve: true) == .decided)
        #expect(h.model.pendingPairRequests.isEmpty)
    }

    @Test func decisionOutcomeIgnoresConcurrentDecisionAndLateSuccessAfterForgettingHost() async {
        let h = Harness(storedHost: Harness.pairedHost)
        #expect(h.model.loadSavedHost())
        let item = pairingRequest("req_active")
        let path = "\(listPath)/\(item.requestId)/decide"
        h.transport.on("POST", path, decisionReply(item.requestId, "approve"))
        h.transport.hold("POST", path)
        let decision = Task { await h.model.decidePairRequestOutcome(item, approve: true) }
        await h.waitUntil { h.transport.waiting("POST", path) == 1 }
        #expect(h.transport.waiting("POST", path) == 1)

        var duplicateOutcome: PairDecisionOutcome?
        let duplicate = Task { duplicateOutcome = await h.model.decidePairRequestOutcome(item, approve: false) }
        await h.waitUntil { duplicateOutcome != nil || h.transport.waiting("POST", path) == 2 }
        #expect(duplicateOutcome == .ignored)

        await h.model.forgetHost()
        h.transport.release("POST", path)
        await duplicate.value
        #expect(await decision.value == .ignored)
        #expect(h.transport.count("POST", path) == 1)
        #expect(h.model.decidingPairRequestID == nil)
    }

    @Test(arguments: [
        (Reply.fail(.notConnectedToInternet), HostAPIError.connectionFailed("").userMessage),
        (.error("internal", status: 500), "Mac 앱에서 오류가 났습니다. 잠시 뒤 다시 시도하세요."),
        (.json(#"{"ok":true,"requestId":"req_active","decision":"approve"}"#, status: 201),
         HostAPIError.invalidResponse(status: 201, "").userMessage),
        (.json(#"{"ok":false,"requestId":"req_active","decision":"approve"}"#), HostAPIError.invalidResponse(status: 200, "").userMessage),
        (.json(#"{"ok":true,"requestId":"req_other","decision":"approve"}"#), HostAPIError.invalidResponse(status: 200, "").userMessage),
        (.json(#"{"ok":true,"requestId":"req_active","decision":"deny"}"#), HostAPIError.invalidResponse(status: 200, "").userMessage),
    ])
    func decisionOutcomeReportsFailures(_ reply: Reply, _ message: String) async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        #expect(h.model.loadSavedHost())
        let item = pairingRequest("req_active")
        h.transport.on("GET", listPath, try listReply([item]))
        h.transport.on("POST", "\(listPath)/\(item.requestId)/decide", reply)
        await h.model.refreshPairRequests()

        #expect(await h.model.decidePairRequestOutcome(item, approve: true) == .failed(message))
        #expect(h.model.pendingPairRequests == [item])
        #expect(h.model.decidingPairRequestID == nil)
    }

    @Test(arguments: [
        (403, "pair_approval_disabled", "이 Mac이 이 기기의 페어링 대리 승인을 받아들이지 않았습니다. Mac의 RemoteDebug 앱이 최신 버전인지 확인하세요."),
        (404, "not_found", "이미 처리되었거나 만료된 요청입니다."),
        (410, "pair_request_expired", "이미 처리되었거나 만료된 요청입니다."),
        (500, "internal", "Mac 앱에서 오류가 났습니다. 잠시 뒤 다시 시도하세요."),
    ])
    func decisionErrorsUpdateOnlyTheAffectedState(_ status: Int, _ code: String, _ message: String) async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        #expect(h.model.loadSavedHost())
        let decided = pairingRequest("req_decided")
        let other = pairingRequest("req_other")
        h.transport.on("GET", listPath, try listReply([decided, other]))
        h.transport.on("POST", "\(listPath)/\(decided.requestId)/decide", .error(code, status: status))
        await h.model.refreshPairRequests()

        #expect(await h.model.decidePairRequest(decided, approve: true) == message)

        let remaining: [PendingPairingRequest] = switch status {
        case 403: []
        case 500: [decided, other]
        default: [other]
        }
        #expect(h.model.pendingPairRequests == remaining)
        #expect(h.model.canApprovePairing == (status != 403))
        #expect(h.model.decidingPairRequestID == nil)
    }

    @Test func duplicateDecisionAndOlderListCannotRestoreTheDecidedItem() async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        #expect(h.model.loadSavedHost())
        let item = pairingRequest("req_active")
        h.transport.on("GET", listPath, try listReply([item]))
        let path = "\(listPath)/\(item.requestId)/decide"
        h.transport.on("POST", path, decisionReply(item.requestId, "approve"))
        await h.model.refreshPairRequests()
        h.transport.hold("GET", listPath)
        let refresh = Task { await h.model.refreshPairRequests() }
        await h.waitUntil { h.transport.waiting("GET", listPath) == 1 }
        #expect(h.transport.waiting("GET", listPath) == 1)
        h.transport.hold("POST", path)
        let decision = Task { await h.model.decidePairRequest(item, approve: true) }
        await h.waitUntil { h.transport.waiting("POST", path) == 1 }
        #expect(h.model.decidingPairRequestID == item.requestId)

        var duplicateFinished = false
        let duplicate = Task {
            let message = await h.model.decidePairRequest(item, approve: false)
            duplicateFinished = true
            return message
        }
        await h.waitUntil { duplicateFinished || h.transport.waiting("POST", path) == 2 }
        #expect(duplicateFinished)
        h.transport.release("POST", path)
        #expect(await decision.value == nil)
        #expect(await duplicate.value == nil)
        #expect(h.transport.count("POST", path) == 1)

        h.transport.release("GET", listPath)
        await refresh.value
        #expect(h.model.pendingPairRequests.isEmpty)
        #expect(h.model.decidingPairRequestID == nil)
    }

    @Test func forgettingHostClearsStateAndIgnoresInFlightRequests() async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        #expect(h.model.loadSavedHost())
        let item = pairingRequest("req_active")
        h.transport.on("GET", listPath, try listReply([item]))
        let path = "\(listPath)/\(item.requestId)/decide"
        h.transport.on("POST", path, .error("not_found", status: 404))
        await h.model.refreshPairRequests()
        h.transport.hold("GET", listPath)
        h.transport.hold("POST", path)
        let refresh = Task { await h.model.refreshPairRequests() }
        let decision = Task { await h.model.decidePairRequest(item, approve: true) }
        await h.waitUntil { h.transport.waiting("GET", listPath) == 1 && h.transport.waiting("POST", path) == 1 }
        #expect(h.transport.waiting("GET", listPath) == 1)
        #expect(h.transport.waiting("POST", path) == 1)
        #expect(h.model.isLoadingPairRequests)

        await h.model.forgetHost()
        #expect(h.model.host == nil)
        #expect(h.model.pendingPairRequests.isEmpty)
        #expect(!h.model.canApprovePairing)
        #expect(h.model.decidingPairRequestID == nil)
        #expect(!h.model.isLoadingPairRequests)
        #expect(h.model.pairRequestsError == nil)

        h.transport.release("GET", listPath)
        h.transport.release("POST", path)
        await refresh.value
        #expect(await decision.value == nil)
        #expect(h.model.pendingPairRequests.isEmpty)
        #expect(!h.model.canApprovePairing)
        #expect(!h.model.isLoadingPairRequests)
        #expect(h.model.pairRequestsError == nil)
    }

    @Test(arguments: [
        ("이미 다른 기기에서 승인했습니다.", "이미 다른 기기에서 승인했습니다."),
        ("", "이미 다른 기기에서 처리되었거나 처리 중인 요청입니다."),
    ])
    func conflictDecisionRefreshesAndReconcilesStaleRows(_ serverMessage: String, _ expectedMessage: String) async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        #expect(h.model.loadSavedHost())
        let stale = pairingRequest("req_stale")
        let remaining = pairingRequest("req_remaining")
        h.transport.on("GET", listPath, try listReply([stale, remaining]), try listReply([remaining]))
        let path = "\(listPath)/\(stale.requestId)/decide"
        h.transport.on("POST", path, .json(#"{"error":{"code":"conflict","message":"\#(serverMessage)"}}"#, status: 409))
        await h.model.refreshPairRequests()
        #expect(h.model.pendingPairRequests == [stale, remaining])

        let message = await h.model.decidePairRequest(stale, approve: true)

        #expect(message == expectedMessage)
        #expect(h.transport.count("GET", listPath) == 2)
        #expect(h.model.pendingPairRequests == [remaining])
        #expect(h.model.canApprovePairing)
        #expect(h.model.decidingPairRequestID == nil)
        #expect(!h.model.isLoadingPairRequests)
        #expect(h.model.pairRequestsError == nil)
    }

    @Test(arguments: ["not_paired", "forbidden"])
    func forbiddenRefreshClearsSensitivePairRequestStateImmediately(_ code: String) async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        #expect(h.model.loadSavedHost())
        let active = pairingRequest("req_active")
        h.transport.on("GET", listPath, try listReply([active]), .error(code, status: 403))

        await h.model.refreshPairRequests()
        #expect(h.model.pendingPairRequests == [active])
        #expect(h.model.canApprovePairing)
        #expect(h.model.pairRequestsError == nil)

        await h.model.refreshPairRequests()
        #expect(h.model.pendingPairRequests.isEmpty)
        #expect(!h.model.canApprovePairing)
        #expect(h.model.pairRequestsError == nil)
        #expect(!h.model.isLoadingPairRequests)
    }

    @Test func networkErrorSetsPairRequestsErrorAndNextSuccessClearsIt() async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        #expect(h.model.loadSavedHost())
        let active = pairingRequest("req_active")
        h.transport.on("GET", listPath, .fail(.notConnectedToInternet), try listReply([active]))

        await h.model.refreshPairRequests()
        #expect(h.model.pairRequestsError == HostAPIError.connectionFailed("").userMessage)
        #expect(!h.model.isLoadingPairRequests)
        #expect(h.model.pendingPairRequests.isEmpty)

        await h.model.refreshPairRequests()
        #expect(h.model.pairRequestsError == nil)
        #expect(!h.model.isLoadingPairRequests)
        #expect(h.model.pendingPairRequests == [active])
        #expect(h.model.canApprovePairing)
    }

    private func directAPI(transport: FakeTransport) throws -> HostAPI {
        try #require(HostAPI(direct: DirectEndpoint(host: "192.168.0.10", port: 49152), authorization: "RD-Device test-device-token",
                             transport: transport, client: ClientInfo(osVersion: "26.1", appVersion: "0.1.0")))
    }

    private func expectRejectedOffer(_ offer: DelegatedPairingOfferResponse) async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        #expect(h.model.loadSavedHost())
        h.transport.on("POST", offerPath, try offerReply(offer))

        do {
            _ = try await h.model.openDelegatedPairOffer()
            Issue.record("Expected the model to reject the offer")
        } catch {
            #expect(error.localizedDescription == "Mac에서 안전한 페어링 초대 링크를 받지 못했습니다.")
            #expect(!String(reflecting: error).contains(offer.link))
            #expect(!String(reflecting: error).contains("secret-offer"))
        }
    }

    private func expectOfferApprovalDisabled(_ model: ClientModel) async {
        do {
            _ = try await model.openDelegatedPairOffer()
            Issue.record("Expected the model to report disabled pairing approval")
        } catch {
            #expect(error.localizedDescription == "이 Mac이 이 기기의 페어링 대리 승인을 받아들이지 않았습니다. Mac의 RemoteDebug 앱이 최신 버전인지 확인하세요.")
        }
    }

    private func expectDirectHeaders(_ request: URLRequest, path: String, method: String) {
        #expect(request.url?.absoluteString == "https://192.168.0.10:49152\(path)")
        #expect(request.httpMethod == method)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "RD-Device test-device-token")
        #expect(request.value(forHTTPHeaderField: "X-RD-Client") == "iOS/26.1")
    }
}
