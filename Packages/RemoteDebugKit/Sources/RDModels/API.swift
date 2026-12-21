import Foundation

/// `GET /v1/info` (protocol §4.2)
public struct InfoResponse: Codable, Sendable, Hashable {
    public var hostId: String
    public var hostName: String
    public var fqdn: String
    /// JSON 키는 `protocol`.
    public var protocolVersion: Int
    public var appVersion: String
    public var buildCount: Int
    /// 공식 Tailscale로 여는 iPhone 앱 업데이트 페이지(addenda I). Mac이 열지 않았으면 없다.
    public var updatePage: String?
    /// Mac의 공식 Tailscale HTTPS 호스트(`<MagicDNS>:<포트>`). Mac이 공식 Tailscale 직접 전송을 켰을 때만 있다.
    public var tailscaleHost: String?

    public init(hostId: String, hostName: String, fqdn: String, protocolVersion: Int, appVersion: String, buildCount: Int, updatePage: String? = nil, tailscaleHost: String? = nil) {
        self.hostId = hostId
        self.hostName = hostName
        self.fqdn = fqdn
        self.protocolVersion = protocolVersion
        self.appVersion = appVersion
        self.buildCount = buildCount
        self.updatePage = updatePage
        self.tailscaleHost = tailscaleHost
    }

    enum CodingKeys: String, CodingKey {
        case hostId, hostName, fqdn
        case protocolVersion = "protocol"
        case appVersion, buildCount, updatePage, tailscaleHost
    }
}

/// `POST /v1/direct/enroll`(docs/protocol-addenda.md O). tailnet 리스너에서만 받는다.
public struct DirectEnrollment: Codable, Sendable, Hashable {
    /// Mac이 Bonjour로 광고하는 인스턴스 이름.
    public var directId: String
    public var port: Int
    /// 직접 연결 리스너 인증서의 SubjectPublicKeyInfo SHA-256(base64).
    public var tlsSPKI: String
    public var deviceId: String
    /// 이 기기의 직접 연결 토큰. 다시 등록하면 바뀐다.
    public var token: String

    public init(directId: String, port: Int, tlsSPKI: String, deviceId: String, token: String) {
        self.directId = directId
        self.port = port
        self.tlsSPKI = tlsSPKI
        self.deviceId = deviceId
        self.token = token
    }
}

/// `POST /v1/devices/self/nodes`(docs/protocol-addenda.md S). tailnet 리스너에서만 받는다.
/// 요청을 보낸 tailnet 노드를 기기 토큰의 기기 항목에 묶은 결과.
public struct NodeLinkResponse: Codable, Sendable, Hashable {
    /// 노드를 묶은 기기 항목의 `id`.
    public var deviceId: String
    /// 묶은 노드의 이름(Mac이 본 값).
    public var nodeName: String

    public init(deviceId: String, nodeName: String) {
        self.deviceId = deviceId
        self.nodeName = nodeName
    }
}

/// `GET /v1/builds`. `builds` 키는 반드시 있어야 한다(`null`은 빈 목록). 오류 본문(`{"error":…}`)은 디코딩에 실패하므로
/// 호출자는 `APIErrorBody`로 다시 읽는다.
public struct BuildsResponse: Codable, Sendable, Hashable {
    public var builds: [BuildDescriptor]

    public init(builds: [BuildDescriptor]) {
        self.builds = builds
    }

    enum CodingKeys: String, CodingKey { case builds }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard c.contains(.builds) else {
            throw DecodingError.keyNotFound(CodingKeys.builds, .init(codingPath: c.codingPath, debugDescription: "builds 키가 없습니다(오류 응답일 수 있음)"))
        }
        builds = try c.decodeNil(forKey: .builds) ? [] : c.decode([BuildDescriptor].self, forKey: .builds)
    }
}

/// `POST /v1/pair/request` 요청 본문 (protocol §4.3)
public struct PairRequestBody: Codable, Sendable, Hashable {
    public var code: String
    public var deviceName: String
    public var platform: String
    public var clientVersion: String

    public init(code: String, deviceName: String, platform: String, clientVersion: String) {
        self.code = code
        self.deviceName = deviceName
        self.platform = platform
        self.clientVersion = clientVersion
    }
}

public enum PairState: String, Codable, Sendable, Hashable {
    case pending, approved, denied, expired
}

/// `POST /v1/pair/request` 응답(202, `expiresAt` 있음)과
/// `GET /v1/pair/request/{requestId}` 응답(`approved`일 때 `host` 있음)을 함께 표현한다.
public struct PairRequestState: Codable, Sendable, Hashable {
    public var requestId: String
    public var state: PairState
    public var expiresAt: Date?
    public var host: HostSummary?

    public init(requestId: String, state: PairState, expiresAt: Date? = nil, host: HostSummary? = nil) {
        self.requestId = requestId
        self.state = state
        self.expiresAt = expiresAt
        self.host = host
    }

    enum CodingKeys: String, CodingKey { case requestId, state, expiresAt, host }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requestId = try c.decode(String.self, forKey: .requestId)
        state = try c.decode(PairState.self, forKey: .state)
        expiresAt = try c.decodeRDDateIfPresent(forKey: .expiresAt)
        host = try c.decodeIfPresent(HostSummary.self, forKey: .host)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(requestId, forKey: .requestId)
        try c.encode(state, forKey: .state)
        if let expiresAt { try c.encodeRDDate(expiresAt, forKey: .expiresAt) }
        try c.encodeIfPresent(host, forKey: .host)
    }
}

public struct HostSummary: Codable, Sendable, Hashable {
    public var hostId: String
    public var hostName: String
    public var fqdn: String

    public init(hostId: String, hostName: String, fqdn: String) {
        self.hostId = hostId
        self.hostName = hostName
        self.fqdn = fqdn
    }
}

public enum SessionState: String, Codable, Sendable, Hashable {
    case created
    case manifestServed = "manifest_served"
    case downloading
    case completed
    case expired
    case failed
}

/// `POST /v1/builds/{id}/sessions` 응답(201) (protocol §4.4)
public struct SessionResponse: Codable, Sendable, Hashable {
    public var sessionId: String
    public var state: SessionState
    public var manifestUrl: URL
    public var installUrl: URL
    public var expiresAt: Date

    public init(sessionId: String, state: SessionState, manifestUrl: URL, installUrl: URL, expiresAt: Date) {
        self.sessionId = sessionId
        self.state = state
        self.manifestUrl = manifestUrl
        self.installUrl = installUrl
        self.expiresAt = expiresAt
    }

    enum CodingKeys: String, CodingKey { case sessionId, state, manifestUrl, installUrl, expiresAt }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        state = try c.decode(SessionState.self, forKey: .state)
        manifestUrl = try c.decode(URL.self, forKey: .manifestUrl)
        installUrl = try c.decode(URL.self, forKey: .installUrl)
        expiresAt = try c.decodeRDDate(forKey: .expiresAt)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(sessionId, forKey: .sessionId)
        try c.encode(state, forKey: .state)
        try c.encode(manifestUrl, forKey: .manifestUrl)
        try c.encode(installUrl, forKey: .installUrl)
        try c.encodeRDDate(expiresAt, forKey: .expiresAt)
    }
}

/// `GET /v1/sessions/{sessionId}` 응답
public struct SessionStatus: Codable, Sendable, Hashable {
    public var sessionId: String
    public var buildId: String
    public var state: SessionState
    public var bytesServed: Int64
    public var size: Int64
    public var expiresAt: Date
    /// USB 케이블 설치(docs/protocol-addenda.md R)가 실패한 이유. 그 밖에는 없다.
    public var message: String?

    public init(sessionId: String, buildId: String, state: SessionState, bytesServed: Int64, size: Int64, expiresAt: Date, message: String? = nil) {
        self.sessionId = sessionId
        self.buildId = buildId
        self.state = state
        self.bytesServed = bytesServed
        self.size = size
        self.expiresAt = expiresAt
        self.message = message
    }

    enum CodingKeys: String, CodingKey { case sessionId, buildId, state, bytesServed, size, expiresAt, message }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        buildId = try c.decode(String.self, forKey: .buildId)
        state = try c.decode(SessionState.self, forKey: .state)
        bytesServed = try c.decode(Int64.self, forKey: .bytesServed)
        size = try c.decode(Int64.self, forKey: .size)
        expiresAt = try c.decodeRDDate(forKey: .expiresAt)
        message = try c.decodeIfPresent(String.self, forKey: .message)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(sessionId, forKey: .sessionId)
        try c.encode(buildId, forKey: .buildId)
        try c.encode(state, forKey: .state)
        try c.encode(bytesServed, forKey: .bytesServed)
        try c.encode(size, forKey: .size)
        try c.encodeRDDate(expiresAt, forKey: .expiresAt)
        try c.encodeIfPresent(message, forKey: .message)
    }
}

/// `POST /v1/builds/{id}/cable-install` 응답(201) (docs/protocol-addenda.md R). 진행은 `GET /v1/sessions/{id}`로 본다.
public struct CableInstallResponse: Codable, Sendable, Hashable {
    public var sessionId: String
    public var state: SessionState

    public init(sessionId: String, state: SessionState) {
        self.sessionId = sessionId
        self.state = state
    }
}

/// protocol §8 오류 본문.
public struct APIErrorBody: Codable, Sendable, Hashable, Error {
    public struct Detail: Codable, Sendable, Hashable {
        public var code: String
        public var message: String

        public init(code: String, message: String) {
            self.code = code
            self.message = message
        }
    }

    public var error: Detail

    public init(code: String, message: String) {
        self.error = Detail(code: code, message: message)
    }

    public init(error: Detail) {
        self.error = error
    }
}

/// Mac에 연결된 Xcode 프로젝트 요약(`GET /v1/projects`).
public struct RemoteProjectSummary: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var container: String

    public init(id: String, name: String, container: String) {
        self.id = id
        self.name = name
        self.container = container
    }
}

/// `GET /v1/projects` 응답.
public struct RemoteProjectsResponse: Codable, Sendable, Equatable {
    public var projects: [RemoteProjectSummary]

    public init(projects: [RemoteProjectSummary]) {
        self.projects = projects
    }
}

/// 단일 항목 삭제·철회 응답(`POST /v1/reviews/{id}/withdraw`, `DELETE /v1/resources/{id}`, `DELETE /v1/builds/{id}`, `DELETE /v1/projects/{id}`).
public struct DeleteItemResponse: Codable, Sendable, Equatable {
    public var id: String

    public init(id: String) {
        self.id = id
    }
}

/// 앱과 속한 모든 버전 삭제 응답(`DELETE /v1/apps/{bundleId}`).
public struct DeleteAppResponse: Codable, Sendable, Equatable {
    public var bundleId: String
    public var deletedBuildIds: [String]

    public init(bundleId: String, deletedBuildIds: [String]) {
        self.bundleId = bundleId
        self.deletedBuildIds = deletedBuildIds
    }
}
