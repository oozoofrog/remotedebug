import Foundation
import RDModels
import Testing
@testable import RDHostLogic

private final class StubHandler: DelegatedPairingHandler, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [PendingPairingRequest]?
    private var _result: DelegatedPairingDecisionResult = .decided(approvedByDeviceId: "d_1")
    private var _listCalls: [String] = []
    private var _calls: [(String, Bool, String)] = []
    var requests: [PendingPairingRequest]? {
        get { lock.withLock { _requests } }
        set { lock.withLock { _requests = newValue } }
    }
    var result: DelegatedPairingDecisionResult {
        get { lock.withLock { _result } }
        set { lock.withLock { _result = newValue } }
    }
    var listCalls: [String] { lock.withLock { _listCalls } }
    var calls: [(String, Bool, String)] { lock.withLock { _calls } }
    init(requests: [PendingPairingRequest]?) { _requests = requests }
    func pendingPairingRequests(for requester: DeviceEntry) async -> [PendingPairingRequest]? {
        lock.withLock {
            _listCalls.append(requester.id)
            return _requests
        }
    }
    func decidePairingRequest(requestId: String, approve: Bool, approver: DeviceEntry) async -> DelegatedPairingDecisionResult {
        lock.withLock { _calls.append((requestId, approve, approver.id)) }
        return result
    }
}

private func approverFixture(direct: Bool = false) throws -> HostFixture {
    let fixture = try HostFixture(paired: false, direct: direct)
    var device = fixture.device()
    device.canApprovePairing = true
    try fixture.host.setDevices([device])
    return fixture
}

private func pending(_ fixture: HostFixture, id: String = "pr_1", offset: TimeInterval = 60) -> PendingPairingRequest {
    PendingPairingRequest(requestId: id, deviceName: "새 iPad", nodeName: "rd-ipad", loginName: "",
                          expiresAt: fixture.clock.now().addingTimeInterval(offset), confirmationCode: "123456")
}

private func decideBody(_ decision: String) -> String { #"{"decision":"\#(decision)"}"# }

@Suite struct DelegatedPairingTests {
    @Test func unpairedNodeIsDenied() async throws {
        let fixture = try HostFixture(paired: false)
        let stranger = HostOrigin.tailnet(HostPeer(stableID: "n_stranger", nodeName: "x", loginName: ""))
        let list = await fixture.request("GET", "/v1/pair-requests", origin: stranger)
        #expect(list.status == 403)
        #expect(try errorCode(list) == "not_paired")
        #expect(header(list, "Cache-Control") == "no-store")
        let decide = await fixture.request("POST", "/v1/pair-requests/pr_1/decide", body: decideBody("approve"), origin: stranger)
        #expect(decide.status == 403)
        #expect(try errorCode(decide) == "not_paired")
        #expect(header(decide, "Cache-Control") == "no-store")
    }

    @Test func approverSeesRequestsWithCodeAndDecides() async throws {
        let fixture = try approverFixture()
        let handler = StubHandler(requests: [pending(fixture), pending(fixture, id: "pr_old", offset: -1)])
        fixture.host.setDelegatedPairingHandler(handler)
        let listResponse = await fixture.request("/v1/pair-requests")
        #expect(listResponse.status == 200)
        #expect(header(listResponse, "Cache-Control") == "no-store")
        let list: PairRequestsResponse = try decode(listResponse)
        #expect(list.canApprove)
        #expect(list.requests.map(\.requestId) == ["pr_1"])
        #expect(list.requests.first?.confirmationCode == "123456")
        #expect(handler.listCalls == ["d_1"])

        let approved = await fixture.request("POST", "/v1/pair-requests/pr_1/decide", body: decideBody("approve"))
        #expect(approved.status == 200)
        #expect(header(approved, "Cache-Control") == "no-store")
        let body: PairDecisionResponse = try decode(approved)
        #expect(body == PairDecisionResponse(ok: true, requestId: "pr_1", decision: "approve", approvedByDeviceId: "d_1"))
        let denied = await fixture.request("POST", "/v1/pair-requests/pr_1/decide", body: decideBody("deny"))
        #expect(denied.status == 200)
        #expect(header(denied, "Cache-Control") == "no-store")
        #expect(handler.calls.map(\.1) == [true, false])
        #expect(handler.calls.allSatisfy { $0.2 == "d_1" })
    }

    @Test func handlerResultsMapToStatuses() async throws {
        let fixture = try approverFixture()
        let handler = StubHandler(requests: [])
        fixture.host.setDelegatedPairingHandler(handler)
        let cases: [(DelegatedPairingDecisionResult, Int, String)] = [
            (.notFound, 404, "not_found"), (.expired, 410, "expired"),
            (.conflict("이미 처리됨"), 409, "conflict"), (.failed("저장 실패"), 500, "internal")
        ]
        for (result, status, code) in cases {
            handler.result = result
            let response = await fixture.request("POST", "/v1/pair-requests/pr_1/decide", body: decideBody("approve"))
            #expect(response.status == status)
            #expect(try errorCode(response) == code)
            #expect(header(response, "Cache-Control") == "no-store")
        }
    }

    @Test func badInputIs400() async throws {
        let fixture = try approverFixture()
        fixture.host.setDelegatedPairingHandler(StubHandler(requests: []))
        let responses = [
            await fixture.request("POST", "/v1/pair-requests/pr_1/decide", body: decideBody("maybe")),
            await fixture.request("POST", "/v1/pair-requests/pr_1/decide", body: #"{"x":1}"#),
            await fixture.request("POST", "/v1/pair-requests/pr_1/decide", body: "not json"),
            await fixture.request("POST", "/v1/pair-requests/pr%20x/decide", body: decideBody("approve")),
            await fixture.request("POST", "/v1/pair-requests/pr_1/decide",
                                  body: #"{"decision":"approve","pad":"\#(String(repeating: "a", count: 5000))"}"#)
        ]
        for response in responses {
            #expect(response.status == 400)
            #expect(header(response, "Cache-Control") == "no-store")
        }
    }

    @Test func nonApproverGetsNothingAndIsForbidden() async throws {
        let fixture = try HostFixture(paired: false)
        var device = fixture.device()
        device.canApprovePairing = false
        try fixture.host.setDevices([device])
        let handler = StubHandler(requests: [pending(fixture)])
        fixture.host.setDelegatedPairingHandler(handler)
        let list = await fixture.request("/v1/pair-requests")
        #expect(list.status == 200)
        #expect(header(list, "Cache-Control") == "no-store")
        let body: PairRequestsResponse = try decode(list)
        #expect(body == PairRequestsResponse(requests: [], canApprove: false))
        #expect(!String(decoding: try responseData(list), as: UTF8.self).contains("123456"))
        #expect(handler.listCalls.isEmpty)
        let decide = await fixture.request("POST", "/v1/pair-requests/pr_1/decide", body: decideBody("approve"))
        #expect(decide.status == 403)
        #expect(try errorCode(decide) == "forbidden")
        #expect(header(decide, "Cache-Control") == "no-store")
        #expect(handler.calls.isEmpty)
    }

    @Test func revokingTakesEffectImmediatelyAndEmits() async throws {
        let fixture = try approverFixture()
        fixture.host.setDelegatedPairingHandler(StubHandler(requests: [pending(fixture)]))
        #expect(try decode(await fixture.request("/v1/pair-requests"), as: PairRequestsResponse.self).canApprove)
        _ = fixture.drain()
        let updated = fixture.host.setCanApprovePairing(false, for: "d_1")
        #expect(updated?.canApprovePairing == false)
        #expect(fixture.drain().contains { if case .deviceUpdated(let d) = $0 { d.id == "d_1" && !d.canApprovePairing } else { false } })
        #expect(try decode(await fixture.request("/v1/pair-requests"), as: PairRequestsResponse.self) == .init(requests: [], canApprove: false))
        #expect(await fixture.request("POST", "/v1/pair-requests/pr_1/decide", body: decideBody("approve")).status == 403)
        #expect(fixture.host.setCanApprovePairing(true, for: "d_1")?.canApprovePairing == true)
        #expect(fixture.host.setCanApprovePairing(true, for: "missing") == nil)
    }

    @Test func directTokenAuthWorks() async throws {
        let fixture = try approverFixture(direct: true)
        let enrollment = try await fixture.enroll()
        let handler = StubHandler(requests: [pending(fixture)])
        fixture.host.setDelegatedPairingHandler(handler)
        let origin = HostOrigin.direct(remoteIP: "192.168.0.5")
        let headers = [("authorization", auth(enrollment)), ("host", "192.168.0.2:49152")]
        let listResponse = await fixture.request("GET", "/v1/pair-requests", headers: headers, origin: origin)
        #expect(header(listResponse, "Cache-Control") == "no-store")
        let list: PairRequestsResponse = try decode(listResponse)
        #expect(list.canApprove && list.requests.count == 1)
        let decide = await fixture.request("POST", "/v1/pair-requests/pr_1/decide", body: decideBody("approve"), headers: headers, origin: origin)
        #expect(decide.status == 200)
        #expect(header(decide, "Cache-Control") == "no-store")
        let anonymous = await fixture.request("GET", "/v1/pair-requests", headers: [], origin: origin)
        #expect(anonymous.status == 403)
        #expect(header(anonymous, "Cache-Control") == "no-store")
    }

    @Test func standaloneFallbackUsesOwnPairRequests() async throws {
        let fixture = try approverFixture()
        let code = try fixture.host.openPairing(ttlSeconds: 60).code
        let newcomer = HostPeer(stableID: "n_new", nodeName: "rd-new", loginName: "")
        let created = await fixture.request("POST", "/v1/pair/request",
            body: try jsonText(["code": code, "deviceName": "신규", "platform": "iOS", "clientVersion": "1"]), origin: .tailnet(newcomer))
        #expect(created.status == 202)
        let list: PairRequestsResponse = try decode(await fixture.request("/v1/pair-requests"))
        #expect(list.requests.count == 1 && list.requests[0].confirmationCode == nil && list.requests[0].kind == "browser")
        let id = list.requests[0].requestId
        let ok = await fixture.request("POST", "/v1/pair-requests/\(id)/decide", body: decideBody("approve"))
        #expect(ok.status == 200)
        #expect(fixture.host.deviceStableIDs().contains("n_new"))
        #expect(await fixture.request("POST", "/v1/pair-requests/\(id)/decide", body: decideBody("approve")).status == 409)
        #expect(await fixture.request("POST", "/v1/pair-requests/pr_missing/decide", body: decideBody("approve")).status == 404)
    }

    @Test func setDevicesJSONDefaultsCanApproveToFalse() async throws {
        let fixture = try HostFixture(paired: false)
        let payload = """
        {"devices":[
          {"id":"d_absent","name":"A","nodeStableId":"n_absent","nodeName":"rd-a"},
          {"id":"d_str","name":"B","nodeStableId":"n_str","nodeName":"rd-b","canApprovePairing":"true"},
          {"id":"d_num","name":"C","nodeStableId":"n_num","nodeName":"rd-c","canApprovePairing":1},
          {"id":"d_yes","name":"D","nodeStableId":"n_yes","nodeName":"rd-d","canApprovePairing":true}
        ]}
        """
        try fixture.host.setDevices(json: Data(payload.utf8))
        let handler = StubHandler(requests: [pending(fixture)])
        fixture.host.setDelegatedPairingHandler(handler)

        for stableID in ["n_absent", "n_str", "n_num"] {
            let origin = HostOrigin.tailnet(HostPeer(stableID: stableID, nodeName: "rd", loginName: ""))
            let list: PairRequestsResponse = try decode(await fixture.request("GET", "/v1/pair-requests", origin: origin))
            #expect(list == PairRequestsResponse(requests: [], canApprove: false))
            let decide = await fixture.request("POST", "/v1/pair-requests/pr_1/decide", body: decideBody("approve"), origin: origin)
            #expect(decide.status == 403)
            #expect(try errorCode(decide) == "forbidden")
        }
        #expect(handler.listCalls.isEmpty)

        let allowedOrigin = HostOrigin.tailnet(HostPeer(stableID: "n_yes", nodeName: "rd-d", loginName: ""))
        let allowedList: PairRequestsResponse = try decode(await fixture.request("GET", "/v1/pair-requests", origin: allowedOrigin))
        #expect(allowedList.canApprove && allowedList.requests.count == 1)
    }

    @Test func crossOriginGetAndHeadPairRequestsRejectedBeforeHandler() async throws {
        let fixture = try approverFixture(direct: true)
        let enrollment = try await fixture.enroll()
        let handler = StubHandler(requests: [pending(fixture)])
        fixture.host.setDelegatedPairingHandler(handler)

        for method in ["GET", "HEAD"] {
            for supplied in [[("origin", "https://evil.example")], [("origin", "null")], [("sec-fetch-site", "cross-site")]] {
                let response = await fixture.request(method, "/v1/pair-requests", headers: supplied)
                #expect(response.status == 403)
                #expect(try errorCode(response) == "origin_not_allowed")
                #expect(header(response, "Cache-Control") == "no-store")
            }
        }
        let directCross = await fixture.request("GET", "/v1/pair-requests",
            headers: [("authorization", auth(enrollment)), ("host", "192.168.0.2:49152"), ("origin", "https://evil.example")],
            origin: .direct(remoteIP: "192.168.0.5"))
        #expect(directCross.status == 403)
        #expect(try errorCode(directCross) == "origin_not_allowed")
        #expect(header(directCross, "Cache-Control") == "no-store")
        #expect(handler.listCalls.isEmpty)

        let sameOrigin = await fixture.request("GET", "/v1/pair-requests",
            headers: [("origin", "https://rd-mac-1.example.ts.net"), ("sec-fetch-site", "same-origin")])
        #expect(sameOrigin.status == 200)
        #expect(header(sameOrigin, "Cache-Control") == "no-store")
        #expect(handler.listCalls == ["d_1"])
    }

    @Test func handlerReturningNilYieldsCanApproveFalse() async throws {
        let fixture = try approverFixture()
        let handler = StubHandler(requests: nil)
        fixture.host.setDelegatedPairingHandler(handler)
        let response = await fixture.request("/v1/pair-requests")
        #expect(response.status == 200)
        #expect(header(response, "Cache-Control") == "no-store")
        let body: PairRequestsResponse = try decode(response)
        #expect(body == PairRequestsResponse(requests: [], canApprove: false))
        #expect(handler.listCalls == ["d_1"])
    }

    @Test func rePairingPreservesCanApprovePairing() async throws {
        let fixture = try HostFixture(paired: false)
        let approver = DeviceEntry(id: "d_yes", name: "Approver", nodeStableId: "n_yes", nodeName: "rd-yes",
                                   loginName: "", pairedAt: fixture.clock.now(), canApprovePairing: true)
        let nonApprover = DeviceEntry(id: "d_no", name: "Viewer", nodeStableId: "n_no", nodeName: "rd-no",
                                      loginName: "", pairedAt: fixture.clock.now(), canApprovePairing: false)
        try fixture.host.setDevices([approver, nonApprover])

        // App QR re-pairing preserves both true and false, while new node defaults to false.
        let qrYes = fixture.host.admitOfferPairedDevice(requestID: "qr_1",
            peer: HostPeer(stableID: "n_yes", nodeName: "rd-yes", loginName: ""), name: "Approver Renamed")
        #expect(qrYes.id == "d_yes" && qrYes.canApprovePairing)
        let qrNo = fixture.host.admitOfferPairedDevice(requestID: "qr_2",
            peer: HostPeer(stableID: "n_no", nodeName: "rd-no", loginName: ""), name: "Viewer Renamed")
        #expect(qrNo.id == "d_no" && !qrNo.canApprovePairing)
        let qrNew = fixture.host.admitOfferPairedDevice(requestID: "qr_3",
            peer: HostPeer(stableID: "n_brand_new", nodeName: "rd-new", loginName: ""), name: "Brand New")
        #expect(!qrNew.canApprovePairing)

        // Browser code re-pairing preserves both true and false.
        for (stableID, expectedID, expectedCanApprove) in [("n_yes", "d_yes", true), ("n_no", "d_no", false)] {
            let code = try fixture.host.openPairing(ttlSeconds: 60).code
            let peer = HostPeer(stableID: stableID, nodeName: "rd-" + stableID, loginName: "")
            let created = await fixture.request("POST", "/v1/pair/request",
                body: try jsonText(["code": code, "deviceName": "Re-paired", "platform": "iOS", "clientVersion": "1"]),
                origin: .tailnet(peer))
            #expect(created.status == 202)
            let createdObj = try JSONSerialization.jsonObject(with: responseData(created)) as? [String: Any]
            let requestID = try #require(createdObj?["requestId"] as? String)
            let admitted = try #require(try fixture.host.decidePairing(requestID: requestID, allow: true))
            #expect(admitted.id == expectedID)
            #expect(admitted.canApprovePairing == expectedCanApprove)
        }
    }
}
