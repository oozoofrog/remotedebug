import Foundation

/// protocol §9 코어 시작 설정(예전 Go 코어의 `rd_start` 입력과 같은 JSON. docs/tunnel.md의 터널 모드, docs/protocol-addenda.md A.1의 선택 필드 포함).
///
/// 선택 필드는 값이 있을 때만 인코딩한다: `utunFd`·`mtu`는 nil이 아닐 때, `hostDisplayName`·`appVersion`은
/// nil도 빈 문자열도 아닐 때. 그래서 호스트·프록시 설정의 JSON은 §9 예시와 키가 같다.
public struct CoreConfig: Codable, Sendable, Hashable {
    public enum Mode: String, Codable, Sendable, Hashable {
        case host
        case proxy
        /// docs/tunnel.md: 패킷 터널 확장. `utunFd`가 필요하다.
        case tunnel
    }

    public var mode: Mode
    public var stateDir: String
    public var hostname: String
    public var authKey: String
    public var controlURL: String
    public var ephemeral: Bool
    public var listenTLS: Bool
    public var port: Int
    public var publishDir: String
    public var allowedTargets: [String]
    public var goMemLimitMiB: Int
    public var logPath: String
    /// 터널 모드: 터널 확장이 찾은 utun 소켓의 파일 디스크립터(코어가 소유권을 가져간다).
    public var utunFd: Int?
    /// 터널 모드: 인터페이스 MTU.
    public var mtu: Int?
    /// `/v1/info`의 `hostName`. 비면 코어가 `hostname`을 쓴다.
    public var hostDisplayName: String?
    /// `/v1/info`의 `appVersion`.
    public var appVersion: String?
    /// docs/protocol-addenda.md O: 호스트 모드에서 같은 네트워크 직접 연결 리스너를 시작할 때 연다. `true`일 때만 인코딩한다.
    public var directListen: Bool

    public init(
        mode: Mode,
        stateDir: String,
        hostname: String,
        authKey: String = "",
        controlURL: String = "",
        ephemeral: Bool = false,
        listenTLS: Bool = true,
        port: Int = 443,
        publishDir: String = "",
        allowedTargets: [String] = [],
        goMemLimitMiB: Int = 0,
        logPath: String = "",
        utunFd: Int? = nil,
        mtu: Int? = nil,
        hostDisplayName: String? = nil,
        appVersion: String? = nil,
        directListen: Bool = false
    ) {
        self.mode = mode
        self.stateDir = stateDir
        self.hostname = hostname
        self.authKey = authKey
        self.controlURL = controlURL
        self.ephemeral = ephemeral
        self.listenTLS = listenTLS
        self.port = port
        self.publishDir = publishDir
        self.allowedTargets = allowedTargets
        self.goMemLimitMiB = goMemLimitMiB
        self.logPath = logPath
        self.utunFd = utunFd
        self.mtu = mtu
        self.hostDisplayName = hostDisplayName
        self.appVersion = appVersion
        self.directListen = directListen
    }

    enum CodingKeys: String, CodingKey {
        case mode, stateDir, hostname, authKey, controlURL, ephemeral, listenTLS, port
        case publishDir, allowedTargets, goMemLimitMiB, logPath
        case utunFd, mtu, hostDisplayName, appVersion, directListen
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decode(Mode.self, forKey: .mode)
        stateDir = try c.decode(String.self, forKey: .stateDir)
        hostname = try c.decode(String.self, forKey: .hostname)
        authKey = try c.decode(String.self, forKey: .authKey)
        controlURL = try c.decode(String.self, forKey: .controlURL)
        ephemeral = try c.decode(Bool.self, forKey: .ephemeral)
        listenTLS = try c.decode(Bool.self, forKey: .listenTLS)
        port = try c.decode(Int.self, forKey: .port)
        publishDir = try c.decode(String.self, forKey: .publishDir)
        allowedTargets = try c.decode([String].self, forKey: .allowedTargets)
        goMemLimitMiB = try c.decode(Int.self, forKey: .goMemLimitMiB)
        logPath = try c.decode(String.self, forKey: .logPath)
        utunFd = try c.decodeIfPresent(Int.self, forKey: .utunFd)
        mtu = try c.decodeIfPresent(Int.self, forKey: .mtu)
        hostDisplayName = try c.decodeIfPresent(String.self, forKey: .hostDisplayName)
        appVersion = try c.decodeIfPresent(String.self, forKey: .appVersion)
        directListen = try c.decodeIfPresent(Bool.self, forKey: .directListen) ?? false
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(mode, forKey: .mode)
        try c.encode(stateDir, forKey: .stateDir)
        try c.encode(hostname, forKey: .hostname)
        try c.encode(authKey, forKey: .authKey)
        try c.encode(controlURL, forKey: .controlURL)
        try c.encode(ephemeral, forKey: .ephemeral)
        try c.encode(listenTLS, forKey: .listenTLS)
        try c.encode(port, forKey: .port)
        try c.encode(publishDir, forKey: .publishDir)
        try c.encode(allowedTargets, forKey: .allowedTargets)
        try c.encode(goMemLimitMiB, forKey: .goMemLimitMiB)
        try c.encode(logPath, forKey: .logPath)
        try c.encodeIfPresent(utunFd, forKey: .utunFd)
        try c.encodeIfPresent(mtu, forKey: .mtu)
        if let hostDisplayName, !hostDisplayName.isEmpty { try c.encode(hostDisplayName, forKey: .hostDisplayName) }
        if let appVersion, !appVersion.isEmpty { try c.encode(appVersion, forKey: .appVersion) }
        if directListen { try c.encode(true, forKey: .directListen) }
    }
}

/// `backendState`. 모르는 값도 그대로 담는다.
public struct BackendState: RawRepresentable, Codable, Sendable, Hashable, ExpressibleByStringLiteral {
    public var rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }

    public static let stopped: BackendState = "Stopped"
    public static let starting: BackendState = "Starting"
    public static let needsLogin: BackendState = "NeedsLogin"
    public static let needsMachineAuth: BackendState = "NeedsMachineAuth"
    public static let running: BackendState = "Running"
    public static let error: BackendState = "Error"
}

/// protocol §9 상태 출력(예전 Go 코어의 `rd_status`와 같은 JSON). 코어가 `null`·누락으로 보낸 값은 빈 값으로 읽는다.
public struct CoreStatus: Codable, Sendable, Hashable {
    public var backendState: BackendState
    public var authURL: String
    public var hostname: String
    public var fqdn: String
    public var tailscaleIPs: [String]
    public var certDomains: [String]
    public var tlsReady: Bool
    public var listening: Bool
    public var publishedBuilds: Int
    public var pairedDevices: Int
    public var rssMiB: Double
    /// docs/protocol-addenda.md A.5: `backendState == Error`일 때만 있다.
    public var errorMessage: String?
    /// docs/tunnel.md: 터널 모드에서만 있다.
    public var tunnel: TunnelStatus?
    /// docs/protocol-addenda.md N: 터널 노드가 페어링한 Mac까지 가는 경로. 모르면 없다.
    public var peerPath: PeerPath?
    /// docs/protocol-addenda.md N: 호스트 노드가 페어링한 기기까지 가는 경로(`nodeStableId` 기준). 모르는 기기는 없다.
    public var peerPaths: [String: PeerPath]?
    /// docs/protocol-addenda.md O: 같은 네트워크 직접 연결 리스너. 이번 실행에서 한 번도 켜지 않았으면 없다.
    public var direct: DirectStatus?
    /// docs/protocol-addenda.md Q: tailnet lock이 켜져 있고 이 노드가 아직 서명되지 않았을 때만 있다.
    public var lockWait: LockWait?
    /// docs/protocol-addenda.md W: 이 노드를 만든 계정의 로그인 이름. 모르면 없다. 태그 노드는 `tagged-devices`다.
    public var loginName: String?
    /// docs/protocol-addenda.md W: 터널 모드에서, 이 노드와 같은 계정으로 로그인한 RemoteDebug Mac. 없으면 키가 없다.
    public var accountHosts: [AccountHost]?

    public init(
        backendState: BackendState,
        authURL: String = "",
        hostname: String = "",
        fqdn: String = "",
        tailscaleIPs: [String] = [],
        certDomains: [String] = [],
        tlsReady: Bool = false,
        listening: Bool = false,
        publishedBuilds: Int = 0,
        pairedDevices: Int = 0,
        rssMiB: Double = 0,
        errorMessage: String? = nil,
        tunnel: TunnelStatus? = nil,
        peerPath: PeerPath? = nil,
        peerPaths: [String: PeerPath]? = nil,
        direct: DirectStatus? = nil,
        lockWait: LockWait? = nil,
        loginName: String? = nil,
        accountHosts: [AccountHost]? = nil
    ) {
        self.backendState = backendState
        self.authURL = authURL
        self.hostname = hostname
        self.fqdn = fqdn
        self.tailscaleIPs = tailscaleIPs
        self.certDomains = certDomains
        self.tlsReady = tlsReady
        self.listening = listening
        self.publishedBuilds = publishedBuilds
        self.pairedDevices = pairedDevices
        self.rssMiB = rssMiB
        self.errorMessage = errorMessage
        self.tunnel = tunnel
        self.peerPath = peerPath
        self.peerPaths = peerPaths
        self.direct = direct
        self.lockWait = lockWait
        self.loginName = loginName
        self.accountHosts = accountHosts
    }

    enum CodingKeys: String, CodingKey {
        case backendState, authURL, hostname, fqdn, tailscaleIPs, certDomains
        case tlsReady, listening, publishedBuilds, pairedDevices, rssMiB
        case errorMessage, tunnel, peerPath, peerPaths, direct, lockWait
        case loginName, accountHosts
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        backendState = try c.decode(BackendState.self, forKey: .backendState)
        authURL = try c.decodeIfPresent(String.self, forKey: .authURL) ?? ""
        hostname = try c.decodeIfPresent(String.self, forKey: .hostname) ?? ""
        fqdn = try c.decodeIfPresent(String.self, forKey: .fqdn) ?? ""
        tailscaleIPs = try c.decodeIfPresent([String].self, forKey: .tailscaleIPs) ?? []
        certDomains = try c.decodeIfPresent([String].self, forKey: .certDomains) ?? []
        tlsReady = try c.decodeIfPresent(Bool.self, forKey: .tlsReady) ?? false
        listening = try c.decodeIfPresent(Bool.self, forKey: .listening) ?? false
        publishedBuilds = try c.decodeIfPresent(Int.self, forKey: .publishedBuilds) ?? 0
        pairedDevices = try c.decodeIfPresent(Int.self, forKey: .pairedDevices) ?? 0
        rssMiB = try c.decodeIfPresent(Double.self, forKey: .rssMiB) ?? 0
        errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
        tunnel = try c.decodeIfPresent(TunnelStatus.self, forKey: .tunnel)
        // 경로는 표시용이다. 모양이 달라도 상태 전체를 버리지 않는다.
        peerPath = (try? c.decodeIfPresent(PeerPath.self, forKey: .peerPath)) ?? nil
        peerPaths = (try? c.decodeIfPresent([String: PeerPath].self, forKey: .peerPaths)) ?? nil
        direct = (try? c.decodeIfPresent(DirectStatus.self, forKey: .direct)) ?? nil
        lockWait = (try? c.decodeIfPresent(LockWait.self, forKey: .lockWait)) ?? nil
        loginName = (try? c.decodeIfPresent(String.self, forKey: .loginName)) ?? nil
        accountHosts = (try? c.decodeIfPresent([AccountHost].self, forKey: .accountHosts)) ?? nil
    }
}

/// docs/protocol-addenda.md Q 상태의 `lockWait`: 서명 기기에서 이 노드에 서명할 때 넣는 공개 키 둘.
public struct LockWait: Codable, Sendable, Hashable {
    /// `nodekey:<hex>`
    public var nodeKey: String
    /// `tlpub:<hex>`
    public var lockKey: String

    public init(nodeKey: String, lockKey: String) {
        self.nodeKey = nodeKey
        self.lockKey = lockKey
    }

    /// 서명 기기의 터미널에서 실행할 명령.
    public var signCommand: String { "tailscale lock sign \(nodeKey) \(lockKey)" }
}

/// docs/protocol-addenda.md O 상태의 `direct`: 같은 네트워크 직접 연결 리스너.
public struct DirectStatus: Codable, Sendable, Hashable {
    /// 지금 연결을 받고 있다.
    public var listening: Bool
    /// 처음 한 번 정해 저장한 포트.
    public var port: Int
    /// Bonjour 인스턴스 이름으로 쓰는 무작위 식별자(16진수 16자).
    public var id: String

    public init(listening: Bool, port: Int, id: String) {
        self.listening = listening
        self.port = port
        self.id = id
    }
}

/// docs/protocol-addenda.md N: 피어 하나까지 가는 경로.
public struct PeerPath: Codable, Sendable, Hashable {
    /// 중계 서버를 거치지 않고 피어와 직접 주고받는다.
    public var direct: Bool
    /// 직접 연결일 때 피어의 UDP 주소(`192.168.0.10:41641`).
    public var addr: String?
    /// 피어의 중계 지역 코드.
    public var relay: String?

    public init(direct: Bool, addr: String? = nil, relay: String? = nil) {
        self.direct = direct
        self.addr = addr
        self.relay = relay
    }

    /// 직접 연결이고 피어 주소가 사설·링크 로컬 대역이다(같은 네트워크에 있다).
    public var isLocalNetwork: Bool {
        guard direct, let addr else { return false }
        return Self.isPrivateEndpoint(addr)
    }

    /// 화면에 보여 줄 경로 이름.
    public var label: String {
        if !direct { return String(localized: "중계 서버 경유") }
        return isLocalNetwork ? String(localized: "직접 연결(같은 네트워크)") : String(localized: "직접 경로(중계 없음)")
    }

    /// 중계 지역 표시 문구(예: 숫자 ID `"26"` → `"지역 26"`, 지역 코드 `"tok"` → `"tok"`).
    public var relayDisplay: String? {
        guard let trimmed = relay?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        if trimmed.allSatisfy(\.isASCII), trimmed.allSatisfy(\.isNumber) {
            return String(localized: "지역 \(trimmed)")
        }
        return trimmed
    }

    /// 경로 종류와 세부 정보(직접 UDP 주소 또는 중계 지역)를 함께 묶은 표시 문구.
    public var detailLabel: String {
        if direct {
            guard let addr, !addr.isEmpty else { return label }
            return "\(label) · \(addr)"
        }
        guard let relayDisplay else { return label }
        return "\(label) · \(relayDisplay)"
    }

    /// `주소:포트`의 주소가 사설(10/8, 172.16/12, 192.168/16)·링크 로컬(169.254/16, fe80::/10)·고유 로컬(fc00::/7)인가.
    public static func isPrivateEndpoint(_ endpoint: String) -> Bool {
        var host = endpoint
        if host.hasPrefix("[") {
            guard let end = host.firstIndex(of: "]") else { return false }
            host = String(host[host.index(after: host.startIndex)..<end])
        } else if let colon = host.lastIndex(of: ":"), host.firstIndex(of: ":") == colon {
            host = String(host[..<colon])
        }
        if host.contains(":") {
            let head = host.lowercased().split(separator: ":", omittingEmptySubsequences: false).first.map(String.init) ?? ""
            guard let value = UInt16(head, radix: 16) else { return false }
            return value & 0xFFC0 == 0xFE80 || value & 0xFE00 == 0xFC00
        }
        let parts = host.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4, host.split(separator: ".").count == 4 else { return false }
        switch (parts[0], parts[1]) {
        case (10, _), (192, 168), (169, 254): return true
        case (172, 16...31): return true
        default: return false
        }
    }
}

/// docs/tunnel.md 상태의 `tunnel`. 코어가 `null`로 보낸 배열은 빈 배열로 읽는다.
public struct TunnelStatus: Codable, Sendable, Hashable {
    public var addresses: [String]
    public var routes: [String]
    public var dnsServers: [String]
    public var dnsMatchDomains: [String]
    public var mtu: Int
    public var peerCount: Int

    public init(addresses: [String] = [], routes: [String] = [], dnsServers: [String] = [], dnsMatchDomains: [String] = [], mtu: Int = 0, peerCount: Int = 0) {
        self.addresses = addresses
        self.routes = routes
        self.dnsServers = dnsServers
        self.dnsMatchDomains = dnsMatchDomains
        self.mtu = mtu
        self.peerCount = peerCount
    }

    enum CodingKeys: String, CodingKey { case addresses, routes, dnsServers, dnsMatchDomains, mtu, peerCount }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        addresses = try c.decodeIfPresent([String].self, forKey: .addresses) ?? []
        routes = try c.decodeIfPresent([String].self, forKey: .routes) ?? []
        dnsServers = try c.decodeIfPresent([String].self, forKey: .dnsServers) ?? []
        dnsMatchDomains = try c.decodeIfPresent([String].self, forKey: .dnsMatchDomains) ?? []
        mtu = try c.decodeIfPresent(Int.self, forKey: .mtu) ?? 0
        peerCount = try c.decodeIfPresent(Int.self, forKey: .peerCount) ?? 0
    }
}

/// 예전 Go 코어의 `rd_next_event`가 돌려주던 래퍼: `{"event":{…}}` 또는 `{"event":null}`(시간 초과).
/// `event` 키는 반드시 있어야 한다. C API 오류 응답(`{"error":{…}}`)은 "이벤트 없음"으로 읽지 않고 디코딩에 실패한다.
/// 호출자는 그때 `APIErrorBody`로 다시 읽는다.
public struct NextEventResponse: Codable, Sendable, Hashable {
    public var event: CoreEvent?

    public init(event: CoreEvent?) { self.event = event }

    enum CodingKeys: String, CodingKey { case event }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard c.contains(.event) else {
            throw DecodingError.keyNotFound(CodingKeys.event, .init(codingPath: c.codingPath, debugDescription: "event 키가 없습니다(오류 응답일 수 있음)"))
        }
        event = try c.decodeNil(forKey: .event) ? nil : c.decode(CoreEvent.self, forKey: .event)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if let event { try c.encode(event, forKey: .event) } else { try c.encodeNil(forKey: .event) }
    }
}
