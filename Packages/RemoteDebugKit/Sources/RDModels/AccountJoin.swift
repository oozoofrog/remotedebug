import Foundation

/// docs/protocol-addenda.md W: 같은 Tailscale 계정의 기기를 페어링 없이 허용 목록에 넣는 동선의 공용 값.
public enum AccountIdentity {
    /// 태그 노드의 로그인 이름. 태그 노드는 사람 계정이 아니고, 서로 다른 태그 노드도 이 이름이 같다.
    public static let taggedLoginName = "tagged-devices"

    /// 로그인 이름이 사람 계정을 가리키는가. 비어 있거나, 태그 노드의 이름이거나, `@`가 없으면 아니다.
    /// 판단할 수 없는 이름은 계정으로 보지 않는다(페어링으로 돌아간다).
    public static func isUserLogin(_ loginName: String) -> Bool {
        let name = loginName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name == loginName, name.lowercased() != taggedLoginName else { return false }
        guard let at = name.firstIndex(of: "@") else { return false }
        return at != name.startIndex && name.index(after: at) != name.endIndex
    }

    /// 두 노드가 같은 사람 계정의 것인가. 둘 다 사람 계정이고 로그인 이름이 같을 때만 `true`다.
    public static func isSameAccount(_ a: String, _ b: String) -> Bool {
        isUserLogin(a) && isUserLogin(b) && a.lowercased() == b.lowercased()
    }
}

/// 호스트의 계정 연결 설정. Mac 앱이 코어에 넣는다(`HostCore.setAccountJoin`).
public struct AccountJoinPolicy: Codable, Sendable, Hashable {
    /// 같은 계정의 노드를 페어링 없이 받는다. 기본은 꺼짐이다.
    public var enabled: Bool
    /// Mac에서 허용 목록에서 뺀 노드의 StableID. 이 노드는 계정이 같아도 받지 않는다(다시 페어링해야 한다).
    public var blockedNodes: [String]

    public init(enabled: Bool = false, blockedNodes: [String] = []) {
        self.enabled = enabled
        self.blockedNodes = blockedNodes
    }

    public static let off = AccountJoinPolicy()
}

/// `POST /v1/pair/account` 요청 본문.
public struct AccountJoinBody: Codable, Sendable, Hashable {
    public var deviceName: String
    public var platform: String
    public var clientVersion: String

    public init(deviceName: String, platform: String, clientVersion: String) {
        self.deviceName = deviceName
        self.platform = platform
        self.clientVersion = clientVersion
    }
}

/// `POST /v1/pair/account` 응답(200). `state`는 늘 `approved`다.
public struct AccountJoinResponse: Codable, Sendable, Hashable {
    public var state: PairState
    /// 허용 목록 항목의 `id`.
    public var deviceId: String
    public var host: HostSummary

    public init(state: PairState = .approved, deviceId: String, host: HostSummary) {
        self.state = state
        self.deviceId = deviceId
        self.host = host
    }
}

/// 터널 상태의 `accountHosts` 항목: 이 iPhone과 같은 Tailscale 계정으로 로그인한 RemoteDebug Mac.
public struct AccountHost: Codable, Sendable, Hashable, Identifiable {
    /// Mac의 MagicDNS 이름(끝의 점 없음, 소문자).
    public var fqdn: String
    /// 노드 이름(`rd-mac-<id8>`).
    public var nodeName: String

    public var id: String { fqdn }

    public init(fqdn: String, nodeName: String) {
        self.fqdn = fqdn
        self.nodeName = nodeName
    }

    /// RemoteDebug Mac 호스트의 노드 이름 앞부분(protocol §1).
    public static let nodePrefix = "rd-mac-"
    /// 상태에 싣는 최대 개수.
    public static let limit = 8

    /// MagicDNS 이름이 RemoteDebug Mac 호스트의 것이면 그 항목. 이름이 중복되면 Tailscale이 뒤에 `-1`을 붙이므로 앞부분만 본다.
    public static func make(fqdn: String) -> AccountHost? {
        var name = fqdn.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.allSatisfy({ !$0.isEmpty }), let first = labels.first,
              first.hasPrefix(nodePrefix), first.count > nodePrefix.count else { return nil }
        return AccountHost(fqdn: name, nodeName: String(first))
    }

    /// netmap의 피어 가운데 이 노드와 같은 사람 계정으로 로그인한 RemoteDebug Mac. 이름순이고 `limit`개까지다.
    /// 이 노드가 태그 노드이거나 계정을 모르면 빈 목록이다.
    public static func candidates(selfLogin: String, peers: [(fqdn: String, loginName: String)]) -> [AccountHost] {
        guard AccountIdentity.isUserLogin(selfLogin) else { return [] }
        var seen: Set<String> = []
        let hosts = peers.compactMap { peer -> AccountHost? in
            guard AccountIdentity.isSameAccount(selfLogin, peer.loginName), let host = make(fqdn: peer.fqdn),
                  seen.insert(host.fqdn).inserted else { return nil }
            return host
        }
        return Array(hosts.sorted { $0.fqdn < $1.fqdn }.prefix(limit))
    }
}
