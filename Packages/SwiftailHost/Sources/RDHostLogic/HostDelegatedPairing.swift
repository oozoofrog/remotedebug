import Foundation
import RDModels

public enum DelegatedPairingDecisionResult: Sendable, Equatable {
    case decided(approvedByDeviceId: String)
    case notFound
    case expired
    case conflict(String)
    case failed(String)
}

public protocol DelegatedPairingHandler: Sendable {
    func pendingPairingRequests(for requester: DeviceEntry) async -> [PendingPairingRequest]?
    func decidePairingRequest(requestId: String, approve: Bool, approver: DeviceEntry) async -> DelegatedPairingDecisionResult
}

extension HostLogic {
    public func setDelegatedPairingHandler(_ handler: (any DelegatedPairingHandler)?) {
        locked { delegatedPairingHandler = handler }
    }

    /// 기기의 페어링 대리 승인 권한을 바꾼다. 값이 바뀌었을 때만 `.deviceUpdated`를 내보낸다(저장은 그 사건을 받는 쪽이 한다).
    @discardableResult
    public func setCanApprovePairing(_ allowed: Bool, for deviceID: String) -> DeviceEntry? {
        locked {
            guard var device = devices.values.first(where: { $0.id == deviceID }) else { return nil }
            if device.canApprovePairing != allowed {
                device.canApprovePairing = allowed
                devices[device.nodeStableId] = device
                emit(.deviceUpdated(device))
            }
            return device
        }
    }

    static func checkedID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 128 && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 || $0 == 45
        }
    }

    func handleDelegatedPairing(_ route: Route, peer: HostPeer, rawBody: Data) async -> HostResponse {
        withNoStore(await delegatedPairingResponse(route, peer: peer, rawBody: rawBody))
    }

    private func delegatedPairingResponse(_ route: Route, peer: HostPeer, rawBody: Data) async -> HostResponse {
        let (device, handler) = locked { (devices[peer.stableID], delegatedPairingHandler) }
        guard let device else { return locked { deny("not_paired", peer: peer, path: "/v1/pair-requests") } }
        if route.name == "pairRequests" {
            guard device.canApprovePairing else { return json(PairRequestsResponse(requests: [], canApprove: false)) }
            let now = options.now()
            let requests: [PendingPairingRequest]
            if let handler {
                guard let live = await handler.pendingPairingRequests(for: device) else {
                    return json(PairRequestsResponse(requests: [], canApprove: false))
                }
                requests = live.filter { $0.expiresAt > now }
            } else {
                requests = locked { standalonePendingRequests() }
            }
            return json(PairRequestsResponse(requests: requests, canApprove: true))
        }
        guard device.canApprovePairing else {
            return failure(HostErrors.make("forbidden", "이 기기는 페어링 대리 승인 권한이 없습니다."))
        }
        let id = route.parameter
        guard Self.checkedID(id), let body = try? JSONDecoder().decode(PairDecisionBody.self, from: rawBody),
              body.decision == "approve" || body.decision == "deny" else {
            return failure(HostErrors.make("bad_request", "요청 본문이 올바르지 않습니다."))
        }
        let approve = body.decision == "approve"
        let result: DelegatedPairingDecisionResult
        if let handler { result = await handler.decidePairingRequest(requestId: id, approve: approve, approver: device) }
        else { result = locked { standaloneDecide(id, approve: approve, approver: device) } }
        switch result {
        case .decided(let approver):
            return json(PairDecisionResponse(ok: true, requestId: id, decision: body.decision, approvedByDeviceId: approver))
        case .notFound: return failure(HostErrors.make("not_found", "페어링 요청을 찾을 수 없습니다."))
        case .expired: return failure(HostErrors.make("expired", "페어링 요청이 만료되었습니다."))
        case .conflict(let message): return failure(HostErrors.make("conflict", message))
        case .failed(let message): return failure(HostErrors.make("internal", message))
        }
    }

    private func standalonePendingRequests() -> [PendingPairingRequest] {
        let now = options.now()
        return pairRequests.values.compactMap { request in
            expirePair(request, now: now)
            guard request.state == .pending else { return nil }
            return PendingPairingRequest(requestId: request.id, deviceName: request.name, nodeName: request.peer.nodeName,
                                         loginName: request.peer.loginName, expiresAt: request.expires, kind: "browser")
        }.sorted { $0.expiresAt == $1.expiresAt ? $0.requestId < $1.requestId : $0.expiresAt < $1.expiresAt }
    }

    private func standaloneDecide(_ id: String, approve: Bool, approver: DeviceEntry) -> DelegatedPairingDecisionResult {
        guard let request = pairRequests[id] else { return .notFound }
        expirePair(request, now: options.now())
        if request.state == .expired { return .expired }
        guard request.state == .pending else { return .conflict("이미 처리된 페어링 요청입니다: " + request.state.rawValue) }
        do { _ = try decidePairing(requestID: id, allow: approve) }
        catch { return .failed(HostErrors.from(error).error.message) }
        return .decided(approvedByDeviceId: approver.id)
    }
}
