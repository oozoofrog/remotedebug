import Foundation
import RDModels

public enum DelegatedPairingDecisionResult: Sendable, Equatable {
    case decided(approvedByDeviceId: String)
    case notFound
    case expired
    case conflict(String)
    case failed(String)
}

public enum DelegatedPairingOfferResult: Sendable, Equatable, CustomStringConvertible, CustomReflectable {
    case opened(link: String, expiresAt: Date, issuedByDeviceId: String)
    case forbidden
    case notRunning(String)
    case failed(String)

    /// 링크는 비밀에 준하므로 로그·덤프에 나오지 않게 가린다.
    public var description: String {
        switch self {
        case .opened(_, let expiresAt, let issuedBy):
            "opened(link: <redacted>, expiresAt: \(expiresAt), issuedByDeviceId: \(issuedBy))"
        case .forbidden: "forbidden"
        case .notRunning(let message): "notRunning(\(message))"
        case .failed(let message): "failed(\(message))"
        }
    }

    public var customMirror: Mirror {
        Mirror(self, children: [(label: "result", value: description)], displayStyle: .enum)
    }
}

public protocol DelegatedPairingHandler: Sendable {
    func pendingPairingRequests(for requester: DeviceEntry) async -> [PendingPairingRequest]?
    func decidePairingRequest(requestId: String, approve: Bool, approver: DeviceEntry) async -> DelegatedPairingDecisionResult
    func openPairingOffer(for requester: DeviceEntry) async -> DelegatedPairingOfferResult
}

extension DelegatedPairingHandler {
    public func openPairingOffer(for requester: DeviceEntry) async -> DelegatedPairingOfferResult {
        .failed("호스트가 페어링 초대를 열 수 없습니다.")
    }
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

    func handleDelegatedPairing(_ route: Route, peer: HostPeer, rawBody: Data,
                                request: HostRequest, callerStableID: String) async -> HostResponse {
        withNoStore(await delegatedPairingResponse(route, peer: peer, rawBody: rawBody, request: request, callerStableID: callerStableID))
    }

    private func delegatedPairingResponse(_ route: Route, peer: HostPeer, rawBody: Data,
                                          request: HostRequest, callerStableID: String) async -> HostResponse {
        let (device, handler) = locked { (devices[peer.stableID], delegatedPairingHandler) }
        guard let device else { return locked { deny("not_paired", peer: peer, path: route.name == "pairOffers" ? "/v1/pair-offers" : "/v1/pair-requests") } }
        if route.name == "pairOffers" { return await pairOfferResponse(device: device, handler: handler, request: request, callerStableID: callerStableID) }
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

    private func pairOfferResponse(device: DeviceEntry, handler: (any DelegatedPairingHandler)?,
                                   request: HostRequest, callerStableID: String) async -> HostResponse {
        let forbidden = HostErrors.make("forbidden", "이 기기는 새 기기 페어링 초대 권한이 없습니다.")
        guard device.canApprovePairing else { return failure(forbidden) }
        guard let handler else { return failure(HostErrors.make("internal", "호스트가 페어링 초대를 열 수 없습니다.")) }
        switch await handler.openPairingOffer(for: device) {
        case .opened(let link, let expiresAt, let issuedBy):
            // 핸들러를 기다리는 동안 노드 묶음이 풀리거나 토큰이 바뀌거나 권한이 회수됐을 수 있다.
            guard callerStillAuthorized(request, callerStableID: callerStableID, deviceID: device.id) else { return failure(forbidden) }
            guard Self.isKeylessLink(link) else {
                return failure(HostErrors.make("internal", "호스트가 안전한 페어링 초대를 만들지 못했습니다."))
            }
            return json(DelegatedPairingOfferResponse(ok: true, link: link, expiresAt: expiresAt, keyless: true, issuedByDeviceId: issuedBy))
        case .forbidden: return failure(forbidden)
        case .notRunning(let message): return failure(HostErrors.make("conflict", Self.safeOfferMessage(message)))
        case .failed(let message): return failure(HostErrors.make("internal", Self.safeOfferMessage(message)))
        }
    }

    /// 처음 호출한 신원(tailnet 노드 또는 직접 토큰)이 지금도 같은 기기이고 대리 승인 권한이 있는지 다시 본다.
    private func callerStillAuthorized(_ request: HostRequest, callerStableID: String, deviceID: String) -> Bool {
        locked {
            let current: DeviceEntry?
            switch request.origin {
            case .direct: current = deviceForToken(request)
            case .tailnet: current = devices[callerStableID] ?? linkedDevice(callerStableID)
            }
            return current?.id == deviceID && current?.canApprovePairing == true
        }
    }

    /// 핸들러 메시지가 링크를 싣거나 길면 일반 문구로 바꾼다.
    private static func safeOfferMessage(_ message: String) -> String {
        guard !message.isEmpty, message.count <= 200, !message.contains("://") else { return "호스트가 페어링 초대를 열 수 없습니다." }
        return message
    }

    /// 링크에 스킴이 있고, 퍼센트 인코딩이 올바르며, 질의·조각 어디에도 `k` 매개변수가 없으면 true.
    /// URLComponents는 잘못된 `%zz`를 `%25zz`로 고쳐 버리므로 원본 문자열을 직접 나눈다.
    static func isKeylessLink(_ link: String) -> Bool {
        guard let colon = link.firstIndex(of: ":"), colon != link.startIndex,
              link[..<colon].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+-.".contains($0)) }),
              link[..<colon].first?.isLetter == true else { return false }
        let hashIndex = link.firstIndex(of: "#")
        let beforeFragment = hashIndex.map { link[..<$0] } ?? link[...]
        let fragment = hashIndex.map { link[link.index(after: $0)...] } ?? ""
        let query = beforeFragment.firstIndex(of: "?").map { beforeFragment[beforeFragment.index(after: $0)...] } ?? ""
        for section in [query, fragment] {
            for pair in section.split(whereSeparator: { "&?;".contains($0) }) {
                let halves = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard let name = strictPercentDecode(String(halves[0]).replacingOccurrences(of: "+", with: " ")) else { return false }
                if halves.count > 1, strictPercentDecode(String(halves[1])) == nil { return false }
                if name.trimmingCharacters(in: .whitespaces).lowercased() == "k" { return false }
            }
        }
        return true
    }

    private static func strictPercentDecode(_ text: String) -> String? {
        let bytes = Array(text.utf8)
        var output: [UInt8] = [], index = 0
        func hex(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 48...57: byte - 48
            case 65...70: byte - 55
            case 97...102: byte - 87
            default: nil
            }
        }
        while index < bytes.count {
            if bytes[index] == 37 {
                guard index + 2 < bytes.count,
                      let high = hex(bytes[index + 1]), let low = hex(bytes[index + 2]) else { return nil }
                output.append(high * 16 + low)
                index += 3
            } else { output.append(bytes[index]); index += 1 }
        }
        return String(decoding: output, as: UTF8.self)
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
