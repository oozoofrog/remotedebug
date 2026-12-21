import Foundation
import RDModels

// docs/protocol-addenda.md W: 같은 Tailscale 계정의 기기를 페어링 없이 허용 목록에 넣는다.
// 판정은 한 번이다: 계정이 맞으면 허용 목록 항목을 만들고, 그 뒤의 요청은 다른 기기와 똑같이 허용 목록으로 본다.
extension HostLogic {
    /// 계정 연결 설정을 바꾼다. 이미 허용 목록에 있는 기기는 건드리지 않는다(끄거나 막아도 남는다. 빼는 것은 화면이 한다).
    public func setAccountJoin(_ policy: AccountJoinPolicy) {
        locked {
            accountJoinEnabled = policy.enabled
            blockedAccountNodes = Set(policy.blockedNodes.filter { !$0.isEmpty })
        }
    }

    /// 지금의 계정 연결 설정.
    public func accountJoin() -> AccountJoinPolicy {
        locked { AccountJoinPolicy(enabled: accountJoinEnabled, blockedNodes: blockedAccountNodes.sorted()) }
    }

    /// 페어링으로 허용한 노드는 막은 목록에서 뺀다. 사람이 Mac 화면에서 다시 허용한 것이다.
    func unblockAccountNode(_ stableID: String) {
        blockedAccountNodes.remove(stableID)
    }

    /// `POST /v1/pair/account`: 요청한 tailnet 노드가 이 Mac과 같은 사람 계정의 것이면 허용 목록에 넣는다.
    /// 라우터는 이 경로에서 노드를 허용 목록과 대조하지 않는다. 여기서 설정, 막은 목록, 두 노드의 계정을 차례로 본다.
    func joinByAccount(_ input: HostJSON, peer: HostPeer, path: String) throws -> HostResponse {
        let name = try input.string("deviceName").trimmingCharacters(in: .whitespacesAndNewlines)
        let platform = try input.string("platform"), version = try input.string("clientVersion")
        guard name.utf8.count <= 200 && platform.utf8.count <= 200 && version.utf8.count <= 100 else {
            throw HostErrors.make("bad_request", "필드가 너무 깁니다.")
        }
        // 이미 허용 목록에 있는 노드(페어링했거나 앞서 계정으로 들어옴)는 그 항목 그대로 답한다.
        if let existing = devices[peer.stableID] { return accountJoinResponse(existing) }
        guard accountJoinEnabled else { return deny("account_join_off", peer: peer, path: path) }
        guard !blockedAccountNodes.contains(peer.stableID) else { return deny("account_join_blocked", peer: peer, path: path) }
        // 이 Mac과 요청한 노드가 모두 사람 계정이고 로그인 이름이 같아야 한다. 태그 노드는 어느 쪽이든 받지 않는다.
        guard AccountIdentity.isSameAccount(options.selfLoginName(), peer.loginName) else {
            return deny("account_mismatch", peer: peer, path: path)
        }
        let entry = admitSameAccountPeer(peer, preferredName: name)
        return accountJoinResponse(entry)
    }

    /// 같은 Tailscale 사람 계정의 노드를 허용 목록에 추가하고 `device-added` 이벤트를 낸다.
    /// 호출 전에 `accountJoinEnabled`, `!blockedAccountNodes.contains(peer.stableID)`, `AccountIdentity.isSameAccount`를 확인해야 한다.
    @discardableResult
    func admitSameAccountPeer(_ peer: HostPeer, preferredName: String = "") -> DeviceEntry {
        if let existing = devices[peer.stableID] { return existing }
        let trimmed = preferredName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmed.isEmpty ? (peer.nodeName.isEmpty ? peer.loginName : peer.nodeName) : trimmed
        let entry = DeviceEntry(id: HostIDs.newID("d_"), name: resolvedName,
                                nodeStableId: peer.stableID, nodeName: peer.nodeName, loginName: peer.loginName,
                                pairedAt: options.now(), accountJoined: true)
        devices[entry.nodeStableId] = entry
        deviceWireDates.removeValue(forKey: entry.nodeStableId)
        emit(.deviceAdded(entry))
        // 따로 허용한 노드는 다른 기기에 묶어 두지 않는다(S절).
        unlinkNode(entry.nodeStableId, keeping: nil)
        rebuildNodeLinks()
        return entry
    }

    /// 공식 Tailscale 프록시(`:53443`)에서 `RD-Device` 토큰 없이 온 같은 계정 요청의 신원을 찾거나 만든다.
    /// 이미 같은 계정의 기기가 허용 목록에 있으면 중복 항목을 늘리지 않고 가장 오래된 항목을 고정해 재사용한다
    /// (새 기기가 합류해도 진행 중인 세션의 소유자가 바뀌지 않게).
    func resolveOfficialTailscaleSameAccountPeer(loginName: String) -> HostPeer? {
        guard accountJoinEnabled, AccountIdentity.isSameAccount(options.selfLoginName(), loginName) else {
            return nil
        }
        let normalized = loginName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let syntheticID = "ts-account:\(normalized)"
        guard !blockedAccountNodes.contains(syntheticID) else { return nil }
        if let existing = devices[syntheticID] {
            return existing.hostPeer
        }
        if let sameAccount = devices.values
            .filter({ AccountIdentity.isSameAccount($0.loginName, loginName) })
            .min(by: { ($0.pairedAt, $0.id) < ($1.pairedAt, $1.id) }) {
            return sameAccount.hostPeer
        }
        let peer = HostPeer(stableID: syntheticID, nodeName: normalized, loginName: normalized)
        return admitSameAccountPeer(peer, preferredName: normalized).hostPeer
    }

    /// 설치 세션 조회·다운로드 권한을 확인한다.
    /// 세션을 만든 기기 자신이거나, 같은 Tailscale 사람 계정 자동 연결이 켜져 있고 양쪽이 모두 이 Mac과 같은 계정의 허용된 기기면 허용한다.
    func canAccessSession(_ session: Session, peer: HostPeer) -> Bool {
        if session.peer.stableID == peer.stableID { return true }
        guard accountJoinEnabled,
              !blockedAccountNodes.contains(peer.stableID),
              let owner = devices[session.peer.stableID],
              AccountIdentity.isSameAccount(options.selfLoginName(), peer.loginName),
              AccountIdentity.isSameAccount(owner.loginName, peer.loginName) else {
            return false
        }
        return true
    }

    private func accountJoinResponse(_ device: DeviceEntry) -> HostResponse {
        let info = options.info()
        var response = json(AccountJoinResponse(deviceId: device.id,
                                                host: HostSummary(hostId: info.hostID, hostName: info.hostName, fqdn: info.fqDN)))
        response.headers.append(("Cache-Control", "no-store"))
        return response
    }
}
