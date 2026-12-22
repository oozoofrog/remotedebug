import Foundation
import RDModels

/// 요청에 실어 보내는 클라이언트 정보.
public struct ClientInfo: Hashable, Sendable {
    /// iOS 버전(예: `26.1`). `X-RD-Client: iOS/<osVersion>`과 페어링 본문의 `platform`에 쓴다.
    public var osVersion: String
    /// 앱 버전(예: `0.1.0`). 페어링 본문의 `clientVersion`.
    public var appVersion: String

    public init(osVersion: String, appVersion: String) {
        self.osVersion = osVersion
        self.appVersion = appVersion
    }

    var headerValue: String { "iOS/\(osVersion)" }
    var platform: String { "iOS \(osVersion)" }
}

/// 호스트별 목록 응답(`ETag` + 본문)을 메모리에 두고 다음 요청에 `If-None-Match`를 실어 `304 Not Modified`를 활용한다.
public final class ConditionalResponseCache: @unchecked Sendable {
    private struct Entry {
        var etag: String
        var data: Data
        var tick: UInt64
    }

    private let lock = NSLock()
    private let limit: Int
    private var entries: [String: Entry] = [:]
    private var tick: UInt64 = 0

    public init(limit: Int = 16) {
        self.limit = max(1, limit)
    }

    func entry(for key: String) -> (etag: String, data: Data)? {
        lock.withLock {
            guard var entry = entries[key] else { return nil }
            tick &+= 1
            entry.tick = tick
            entries[key] = entry
            return (entry.etag, entry.data)
        }
    }

    func store(etag: String, data: Data, for key: String) {
        lock.withLock {
            tick &+= 1
            if entries[key] == nil, entries.count >= limit,
               let oldest = entries.min(by: { $0.value.tick < $1.value.tick })?.key
            {
                entries.removeValue(forKey: oldest)
            }
            entries[key] = Entry(etag: etag, data: data, tick: tick)
        }
    }

    public func clear() {
        lock.withLock { entries.removeAll() }
    }
}

/// 호스트 한 곳(`https://<host>`)의 REST API(protocol §4). 만들 때 정한 주소로만 요청한다.
public struct HostAPI: Sendable {
    /// 요청 하나의 제한 시간(초). 이 시간 동안 응답이 전혀 오지 않으면 끊는다(`HTTPTransport`).
    public struct Timeouts: Hashable, Sendable {
        /// 설치 세션 생성과 목록 조회를 뺀 모든 요청.
        public var request: TimeInterval
        /// 빌드·파일·검토 목록 조회. 큰 JSON 응답(이전 Mac은 아이콘도 포함)을 셀룰러/DERP 경유에서도 받을 수 있도록 넉넉히 둔다.
        public var list: TimeInterval
        /// `POST /v1/builds/{id}/sessions`. 호스트가 응답 전에 IPA 전체의 해시를 다시 계산하므로 길게 둔다.
        public var createSession: TimeInterval
        /// 미디어 스트리밍 Range 조각 요청. 셀룰러·DERP나 동시 다운로드 경합 중에도 조각이 조기 중단되지 않도록 넉넉히 둔다.
        public var streamChunk: TimeInterval

        public init(request: TimeInterval = 10, list: TimeInterval = 30, createSession: TimeInterval = 60, streamChunk: TimeInterval = 45) {
            self.request = request
            self.list = list
            self.createSession = createSession
            self.streamChunk = streamChunk
        }

        public static let standard = Timeouts()
    }

    /// 호스트가 받는 페어링 본문 필드의 최대 길이(UTF-8 바이트. 호스트 로직 `RDHostLogic`의 페어링 검사와 같은 값).
    public static let maxDeviceNameBytes = 200
    public static let maxPlatformBytes = 200
    public static let maxClientVersionBytes = 100

    public let host: String
    public let timeouts: Timeouts
    private let baseURL: URL
    private let transport: any HTTPTransport
    private let client: ClientInfo
    private let conditionalCache: ConditionalResponseCache?
    private let cacheScope: String?
    /// 직접 연결(docs/protocol-addenda.md O)의 `Authorization` 값. tailnet 경로에서는 `nil`.
    private let authorization: String?

    /// 같은 네트워크 직접 연결인가.
    public var isDirect: Bool { directLink != nil }
    /// Mac 공식 Tailscale HTTPS 직접 전송 경로인가.
    public let isOfficialTailscale: Bool
    /// 직접 연결이 지나는 길. tailnet 경로에서는 `nil`.
    public let directLink: DirectLinkKind?

    /// 직접 연결용: `https://<사설 IP>:<포트>`로 보내고 요청마다 기기 토큰을 싣는다.
    /// `transport`는 인증서의 공개 키를 고정한 전송이어야 한다(`DirectTransportMaking`).
    /// 주소가 사설·링크 로컬 IP가 아니면 `nil`(토큰을 다른 곳으로 보내지 않는다).
    init?(direct endpoint: DirectEndpoint, authorization: String, transport: any HTTPTransport, client: ClientInfo,
          timeouts: Timeouts = .standard, cache: ConditionalResponseCache? = nil, cacheScope: String? = nil) {
        guard (1...65535).contains(endpoint.port), let authority = Self.directAuthority(endpoint.host),
              Self.isAllowedDirectAuthority(authority, port: endpoint.port),
              let base = URL(string: "https://\(authority):\(endpoint.port)") else { return nil }
        self.host = endpoint.host
        self.baseURL = base
        self.transport = transport
        self.client = client
        self.timeouts = timeouts
        self.authorization = authorization
        self.isOfficialTailscale = false
        self.directLink = endpoint.link
        self.conditionalCache = cache
        self.cacheScope = cacheScope
    }

    /// Mac 공식 Tailscale 직접 전송용: 시스템 신뢰 TLS(`https://<MagicDNS>:<포트>`)로 보내고, 기기 토큰이 있으면 함께 싣는다.
    /// 같은 Tailscale 계정의 기기는 토큰이 없어도 Mac이 `Tailscale-User-Login`으로 인증한다.
    /// `.ts.net` 호스트와 포트가 유효하지 않으면 `nil`(토큰을 tailnet 밖으로 보내지 않는다).
    public init?(tailscaleHost: String, authorization: String? = nil, transport: any HTTPTransport, client: ClientInfo,
                 timeouts: Timeouts = .standard, cache: ConditionalResponseCache? = nil, cacheScope: String? = nil) {
        guard let valid = PairedHost.validTailscaleHost(tailscaleHost),
              let base = URL(string: "https://\(valid)") else { return nil }
        self.host = valid
        self.baseURL = base
        self.transport = transport
        self.client = client
        self.timeouts = timeouts
        self.authorization = (authorization?.isEmpty == false) ? authorization : nil
        self.isOfficialTailscale = true
        self.directLink = nil
        self.conditionalCache = cache
        self.cacheScope = cacheScope
    }

    private static func isAllowedDirectAuthority(_ authority: String, port: Int) -> Bool {
        if PeerPath.isPrivateEndpoint("\(authority):\(port)") { return true }
        #if DEBUG && targetEnvironment(simulator)
        return DirectEndpoint.allowsSimulatorLoopback && (authority == "127.0.0.1" || authority == "[::1]")
        #else
        return false
        #endif
    }

    /// 직접 연결 주소의 URL authority. IPv6는 대괄호로 싸고, 링크 로컬 주소의 인터페이스(`%anpi0`)는 `%25`로 쓴다(RFC 6874).
    /// 인터페이스는 링크 로컬 IPv6(fe80::/10)에만 붙을 수 있고 영문자와 숫자뿐이어야 한다. 아니면 `nil`.
    static func directAuthority(_ host: String) -> String? {
        let parts = host.split(separator: "%", omittingEmptySubsequences: false)
        guard let address = parts.first, !address.isEmpty, parts.count <= 2 else { return nil }
        let allowed = address.unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0) || $0 == ":" || $0 == "." }
        guard allowed else { return nil }
        guard parts.count == 2 else { return address.contains(":") ? "[\(address)]" : String(address) }
        let zone = parts[1]
        let zoneOK = !zone.isEmpty && zone.count <= 15 && zone.unicodeScalars.allSatisfy {
            ("0"..."9").contains($0) || ("a"..."z").contains($0) || ("A"..."Z").contains($0)
        }
        guard zoneOK, address.lowercased().hasPrefix("fe80:") else { return nil }
        return "[\(address)%25\(zone)]"
    }

    /// 호스트가 정책을 통과하지 못하면 `nil`.
    public init?(
        host: String,
        policy: HostPolicy = .tailnetOnly,
        transport: any HTTPTransport,
        client: ClientInfo,
        timeouts: Timeouts = .standard,
        cache: ConditionalResponseCache? = nil,
        cacheScope: String? = nil
    ) {
        guard let valid = policy.validatedHost(host) else { return nil }
        let authority = valid.contains(":") ? "[\(valid)]" : valid
        guard let base = URL(string: "https://\(authority)") else { return nil }
        self.host = valid
        self.baseURL = base
        self.transport = transport
        self.client = client
        self.timeouts = timeouts
        self.authorization = nil
        self.isOfficialTailscale = false
        self.directLink = nil
        self.conditionalCache = cache
        self.cacheScope = cacheScope
    }

    /// 직접 연결에 등록한다(docs/protocol-addenda.md O). tailnet 경로에서만 부른다. 다시 부르면 토큰이 바뀐다.
    public func enrollDirect() async throws -> DirectEnrollment {
        try await call("POST", ["v1", "direct", "enroll"], bodyData: nil, timeout: timeouts.request, expect: DirectEnrollment.self)
    }

    /// 이 요청이 지나는 tailnet 노드(다른 앱이 켠 VPN의 노드)를 이 기기 항목에 묶는다(docs/protocol-addenda.md S).
    /// tailnet 경로에서만 부른다. `authorization`은 직접 연결 등록에서 받은 기기 토큰의 `Authorization` 값이다.
    /// 토큰은 시스템이 신뢰하는 페어링한 Mac의 tailnet 이름(`*.ts.net`)으로만 나간다.
    public func linkNode(authorization: String) async throws -> NodeLinkResponse {
        guard !isDirect else { throw HostAPIError(status: 0, code: "bad_request", message: "node link over direct link") }
        return try await call("POST", ["v1", "devices", "self", "nodes"], bodyData: nil, timeout: timeouts.request,
                              expect: NodeLinkResponse.self, authorization: authorization)
    }

    /// APNs 기기 토큰을 이 기기 항목에 등록한다(docs/protocol-addenda.md P). 직접 경로와 tailnet 경로 모두 쓴다.
    /// 이 경로를 모르는 이전 Mac은 `404 not_found`를 준다.
    public func registerPushToken(token: String, bundleId: String) async throws {
        let body = PushTokenBody(token: token, bundleId: bundleId, environment: Self.pushEnvironment)
        let reply = try await call("PUT", Self.pushTokenPath, body: body, expect: PushTokenReply.self)
        guard reply.registered else { throw HostAPIError.invalidResponse(status: 200, "registered false") }
    }

    /// 등록한 기기 토큰을 지운다. 본문이 없고 여러 번 불러도 같다.
    public func removePushToken() async throws {
        _ = try await call("DELETE", Self.pushTokenPath, bodyData: nil, timeout: timeouts.request, expect: PushTokenReply.self)
    }

    /// 디버그 빌드만 쓰므로 APNs 개발(sandbox) 환경만 등록한다.
    public static let pushEnvironment = "development"
    private static let pushTokenPath = ["v1", "devices", "self", "push-token"]
    private struct PushTokenBody: Encodable { var token: String; var bundleId: String; var environment: String }
    private struct PushTokenReply: Decodable { var registered: Bool }

    public func info() async throws -> InfoResponse {
        try await call("GET", ["v1", "info"], expect: InfoResponse.self)
    }

    /// 게시된 빌드 목록. `omitInlineIcons`면 아이콘 대신 `iconHash`만 받는다(docs/protocol-addenda.md F).
    /// 이 요청을 모르는 이전 Mac은 아이콘을 함께 보낸다.
    public func builds(omitInlineIcons: Bool = false) async throws -> [BuildDescriptor] {
        try await call("GET", ["v1", "builds"], bodyData: nil, timeout: timeouts.list, expect: BuildsResponse.self, useConditionalCache: true,
                       headers: omitInlineIcons ? ["X-RD-Icons": "none"] : [:], cacheVariant: omitInlineIcons ? "|icons=none" : "").builds
    }

    /// 빌드 하나의 아이콘 PNG(docs/protocol-addenda.md F). 내용이 `iconHash`와 같은지는 부른 쪽이 확인한다.
    public func buildIcon(buildID: String) async throws -> Data {
        var url = baseURL
        for component in ["v1", "builds", try Self.checkedID(buildID), "icon"] { url.append(path: component, directoryHint: .notDirectory) }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeouts.request
        request.setValue(client.headerValue, forHTTPHeaderField: "X-RD-Client")
        request.setValue("image/png", forHTTPHeaderField: "Accept")
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await sendChecked(request)
        guard response.statusCode == 200, data.count <= BuildDescriptor.maxIconBytes, BuildDescriptor.isPNG(data) else {
            throw HostAPIError.invalidResponse(status: response.statusCode, "build icon")
        }
        return data
    }

    public func requestPairing(code: PairingCode, deviceName: String) async throws -> PairRequestState {
        let body = PairRequestBody(
            code: code.normalized,
            deviceName: Self.truncated(deviceName, maxBytes: Self.maxDeviceNameBytes),
            platform: Self.truncated(client.platform, maxBytes: Self.maxPlatformBytes),
            clientVersion: Self.truncated(client.appVersion, maxBytes: Self.maxClientVersionBytes)
        )
        return try await call("POST", ["v1", "pair", "request"], body: body, expect: PairRequestState.self)
    }

    /// 같은 Tailscale 계정의 기기로 페어링 없이 연결한다(docs/protocol-addenda.md W). tailnet 경로에서만 부른다.
    /// Mac이 이 요청이 지나온 tailnet 노드의 계정을 자기 계정과 견준다. 요청에는 비밀이 없다.
    public func joinByAccount(deviceName: String) async throws -> AccountJoinResponse {
        guard !isDirect else { throw HostAPIError(status: 0, code: "bad_request", message: "account join over direct link") }
        let body = AccountJoinBody(
            deviceName: Self.truncated(deviceName, maxBytes: Self.maxDeviceNameBytes),
            platform: Self.truncated(client.platform, maxBytes: Self.maxPlatformBytes),
            clientVersion: Self.truncated(client.appVersion, maxBytes: Self.maxClientVersionBytes)
        )
        return try await call("POST", ["v1", "pair", "account"], body: body, expect: AccountJoinResponse.self)
    }

    public func pairingState(requestID: String) async throws -> PairRequestState {
        try await call("GET", ["v1", "pair", "request", Self.checkedID(requestID)], expect: PairRequestState.self)
    }

    public func pairRequests() async throws -> PairRequestsResponse {
        try await call("GET", ["v1", "pair-requests"], expect: PairRequestsResponse.self)
    }

    public func openPairOffer() async throws -> DelegatedPairingOfferResponse {
        try await call("POST", ["v1", "pair-offers"], body: [String: String](), expect: DelegatedPairingOfferResponse.self)
    }

    public func decidePairRequest(id: String, approve: Bool) async throws -> PairDecisionResponse {
        let body = PairDecisionBody(decision: approve ? "approve" : "deny")
        return try await call("POST", ["v1", "pair-requests", Self.checkedID(id), "decide"],
                              body: body, expect: PairDecisionResponse.self, expectedSuccessStatus: 200)
    }

    public func createSession(buildID: String) async throws -> SessionResponse {
        try await call("POST", ["v1", "builds", Self.checkedID(buildID), "sessions"], bodyData: nil, timeout: timeouts.createSession, expect: SessionResponse.self)
    }

    /// USB 케이블로 꽂은 이 iPhone에 Mac이 빌드를 설치하게 한다(docs/protocol-addenda.md R). 케이블 직접 경로에서만 부른다.
    /// 진행은 `sessionStatus(sessionID:)`로 본다. 이 경로를 모르는 이전 Mac은 `404 not_found`를 준다.
    public func startCableInstall(buildID: String) async throws -> CableInstallResponse {
        try await call("POST", ["v1", "builds", Self.checkedID(buildID), "cable-install"], bodyData: nil, timeout: timeouts.createSession,
                       expect: CableInstallResponse.self)
    }

    public func sessionStatus(sessionID: String) async throws -> SessionStatus {
        try await call("GET", ["v1", "sessions", Self.checkedID(sessionID)], expect: SessionStatus.self)
    }

    /// Mac이 보낸 파일 목록(docs/protocol-addenda.md H).
    public func resources() async throws -> [ResourceDescriptor] {
        try await call("GET", ["v1", "resources"], bodyData: nil, timeout: timeouts.list, expect: ResourcesResponse.self, useConditionalCache: true).resources
    }

    /// 파일 하나를 임시 파일로 받고 크기와 SHA-256을 목록과 대조한다. 돌려준 파일은 부른 쪽이 옮기거나 지운다.
    public func download(_ resource: ResourceDescriptor, progress: @escaping FileDownloader.Progress = { _, _ in }) async throws -> URL {
        var url = baseURL
        for component in ["v1", "resources", try Self.checkedID(resource.id)] { url.append(path: component, directoryHint: .notDirectory) }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(client.headerValue, forHTTPHeaderField: "X-RD-Client")
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        let file: URL
        let response: HTTPURLResponse
        do {
            let context = try? RDJSON.encoder().encode(resource)
            (file, response) = try await transport.download(request, key: resource.id, context: context, progress: progress)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError where error.code == .timedOut {
            throw HostAPIError.timedOut("URLError \(error.code.rawValue)")
        } catch let error as URLError {
            throw HostAPIError.connectionFailed("URLError \(error.code.rawValue)")
        } catch {
            throw HostAPIError.connectionFailed(String(describing: type(of: error)))
        }
        try Task.checkCancellation()
        try Self.checkDownloaded(file: file, response: response, resource: resource)
        return file
    }

    /// 받은 파일을 확인한다: 프로토콜 헤더, 상태, 크기와 SHA-256. 틀리면 파일을 지우고 던진다.
    /// 앱을 다시 띄운 뒤 넘겨받은 전송(`FileDownloader.attach`)도 이것으로 확인한다.
    public static func checkDownloaded(file: URL, response: HTTPURLResponse, resource: ResourceDescriptor) throws {
        var keep = false
        defer { if !keep { try? FileManager.default.removeItem(at: file) } }
        guard response.value(forHTTPHeaderField: "X-RD-Protocol")?.trimmingCharacters(in: .whitespaces) == "1" else {
            if response.statusCode >= 400 { throw HostAPIError.connectionFailed("HTTP \(response.statusCode) without X-RD-Protocol") }
            throw HostAPIError.protocolMismatch("X-RD-Protocol")
        }
        guard (200..<300).contains(response.statusCode) else {
            if let data = try? Data(contentsOf: file), let body = try? RDJSON.decoder().decode(APIErrorBody.self, from: data) {
                throw HostAPIError(status: response.statusCode, code: body.error.code, message: body.error.message)
            }
            throw HostAPIError.invalidResponse(status: response.statusCode, "undecodable error body")
        }
        let (size, sha) = try FileDigest.sha256(of: file)
        guard size == resource.size, sha.caseInsensitiveCompare(resource.sha256) == .orderedSame else {
            FileDownloader.shared.discardResumeData(key: resource.id)
            throw HostAPIError(status: response.statusCode, code: HostAPIError.fileMismatchCode, message: "size or sha256 differs")
        }
        keep = true
    }

    /// 진단 로그 묶음을 보낸다(docs/protocol-addenda.md G). 호스트가 받은 줄 수를 돌려준다.
    @discardableResult
    public func sendLogs(_ entries: [DeviceLogEntry]) async throws -> Int {
        struct Accepted: Decodable { var accepted: Int }
        return try await call("POST", ["v1", "logs"], body: DeviceLogBatch(entries: entries), expect: Accepted.self).accepted
    }

    /// 크래시 기록 하나를 보낸다(docs/protocol-addenda.md L).
    public func sendCrash(_ report: CrashReport) async throws {
        struct Accepted: Decodable { var accepted: Int }
        _ = try await call("POST", ["v1", "crashes"], body: report, expect: Accepted.self)
    }

    // MARK: 검토 요청(addenda U)

    struct ReviewList: Decodable { var reviews: [ReviewItem] }
    struct ReviewEnvelope: Decodable { var review: ReviewItem }

    /// 검토 항목 목록. 이전 Mac은 404 `not_found`를 준다.
    public func reviews() async throws -> [ReviewItem] {
        try await call("GET", ["v1", "reviews"], bodyData: nil, timeout: timeouts.list, expect: ReviewList.self, useConditionalCache: true).reviews
    }

    public func review(id: String) async throws -> ReviewItem {
        try await call("GET", ["v1", "reviews", Self.checkedID(id)], expect: ReviewItem.self)
    }

    /// 답을 보낸다. 같은 `decisionId`로 다시 보내도 Mac은 한 번만 기록한다.
    public func submitReviewDecision(reviewID: String, _ decision: ReviewDecisionRequest) async throws -> ReviewItem {
        try await call("POST", ["v1", "reviews", Self.checkedID(reviewID), "decision"], body: decision, expect: ReviewEnvelope.self).review
    }

    /// 작성 중 초안을 Mac에 저장한다(`PUT /v1/reviews/{id}/draft`).
    public func saveReviewDraft(reviewID: String, _ draft: ReviewDraftRequest) async throws -> ReviewItem {
        try await call("PUT", ["v1", "reviews", Self.checkedID(reviewID), "draft"], body: draft, expect: ReviewEnvelope.self).review
    }

    /// 검토 요청을 취소(철회)한다(`POST /v1/reviews/{id}/withdraw`).
    public func withdrawReview(id: String) async throws {
        _ = try await call("POST", ["v1", "reviews", Self.checkedID(id), "withdraw"], bodyData: nil, timeout: timeouts.request, expect: DeleteItemResponse.self)
    }

    /// Mac의 공유 목록에서 파일·링크 하나를 삭제한다(`DELETE /v1/resources/{id}`).
    public func deleteResource(id: String) async throws {
        _ = try await call("DELETE", ["v1", "resources", Self.checkedID(id)], bodyData: nil, timeout: timeouts.request, expect: DeleteItemResponse.self)
    }

    /// Mac의 게시 목록에서 빌드 하나를 삭제한다(`DELETE /v1/builds/{id}`).
    public func deleteBuild(id: String) async throws {
        _ = try await call("DELETE", ["v1", "builds", Self.checkedID(id)], bodyData: nil, timeout: timeouts.request, expect: DeleteItemResponse.self)
    }

    /// Mac의 게시 목록에서 한 앱(번들 ID)의 모든 버전을 삭제한다(`DELETE /v1/apps/{bundleId}`).
    @discardableResult
    public func deleteApp(bundleID: String) async throws -> [String] {
        guard FeedbackChecklist.isValidBundleID(bundleID) else {
            throw HostAPIError(status: 0, code: "bad_request", message: "invalid bundleId")
        }
        return try await call("DELETE", ["v1", "apps", bundleID], bodyData: nil, timeout: timeouts.request, expect: DeleteAppResponse.self).deletedBuildIds
    }

    /// Mac에 연결된 Xcode 프로젝트 목록(`GET /v1/projects`).
    public func projects() async throws -> [RemoteProjectSummary] {
        try await call("GET", ["v1", "projects"], bodyData: nil, timeout: timeouts.list, expect: RemoteProjectsResponse.self).projects
    }

    /// Mac의 RemoteDebug 프로젝트 목록에서 프로젝트 하나를 삭제한다(`DELETE /v1/projects/{id}`).
    public func deleteProject(id: String) async throws {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 128, !trimmed.contains("/"), !trimmed.contains("\\") else {
            throw HostAPIError(status: 0, code: "bad_request", message: "invalid project id")
        }
        _ = try await call("DELETE", ["v1", "projects", trimmed], bodyData: nil, timeout: timeouts.request, expect: DeleteItemResponse.self)
    }

    /// 검토 미디어 하나를 임시 파일로 받고 크기와 SHA-256을 대조한다. 돌려준 파일은 부른 쪽이 옮기거나 지운다.
    public func downloadReviewMedia(
        reviewID: String,
        revision: Int? = nil,
        media: ReviewMedia,
        progress: @escaping FileDownloader.Progress = { _, _ in }
    ) async throws -> URL {
        var url = baseURL
        let checkedReview = try Self.checkedID(reviewID)
        let checkedMedia = try Self.checkedID(media.id)
        let components: [String]
        if let revision {
            components = ["v1", "reviews", checkedReview, "revisions", String(revision), "media", checkedMedia]
        } else {
            components = ["v1", "reviews", checkedReview, "media", checkedMedia]
        }
        for component in components {
            url.append(path: component, directoryHint: .notDirectory)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(client.headerValue, forHTTPHeaderField: "X-RD-Client")
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        let file: URL
        let response: HTTPURLResponse
        let key = Self.reviewMediaKey(reviewID: reviewID, mediaID: media.id, sha256: media.sha256)
        do {
            (file, response) = try await transport.download(request, key: key, context: nil, progress: progress)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError where error.code == .timedOut {
            throw HostAPIError.timedOut("URLError \(error.code.rawValue)")
        } catch let error as URLError {
            throw HostAPIError.connectionFailed("URLError \(error.code.rawValue)")
        } catch {
            throw HostAPIError.connectionFailed(String(describing: type(of: error)))
        }
        try Task.checkCancellation()
        let check = ResourceDescriptor(id: key, name: media.name, size: media.size, sha256: media.sha256, publishedAt: Date())
        try Self.checkDownloaded(file: file, response: response, resource: check)
        return file
    }

    /// 검토 미디어 받기의 전송 키. 파일 받기(`r_…`) 및 다른 수정본과 겹치지 않는다.
    public static func reviewMediaKey(reviewID: String, mediaID: String, sha256: String = "") -> String {
        let suffix = sha256.isEmpty ? "" : "." + String(sha256.prefix(16))
        return "review." + reviewID + "." + mediaID + suffix
    }

    // MARK: 스트리밍(Range)

    /// 검토 미디어의 `range` 바이트를 받는다. `expectedSHA256`이 있으면 `If-Match`로 보낸다(파일이 바뀌면 호스트가 본문 없이 412를 준다). 응답 ETag도 대조한다.
    public func fetchReviewMediaRange(
        reviewID: String,
        revision: Int?,
        mediaID: String,
        range: Range<Int64>,
        expectedSHA256: String? = nil
    ) async throws -> MediaStreamChunk {
        let checkedReview = try Self.checkedID(reviewID)
        let checkedMedia = try Self.checkedID(mediaID)
        let path = revision.map { ["v1", "reviews", checkedReview, "revisions", String($0), "media", checkedMedia] }
            ?? ["v1", "reviews", checkedReview, "media", checkedMedia]
        return try await fetchRange(path: path, range: range, expectedSHA256: expectedSHA256)
    }

    /// Mac이 보낸 파일의 `range` 바이트를 받는다.
    public func fetchResourceRange(id: String, range: Range<Int64>, expectedSHA256: String? = nil) async throws -> MediaStreamChunk {
        try await fetchRange(path: ["v1", "resources", try Self.checkedID(id)], range: range, expectedSHA256: expectedSHA256)
    }

    /// 검토 동영상의 적응형(ABR) HLS 자산(`master.m3u8`, `v_<tier>.m3u8`, `v_<tier>.mp4`)을 받는다.
    public func fetchReviewStreamAsset(
        reviewID: String,
        revision: Int?,
        mediaID: String,
        asset: String,
        range: Range<Int64>? = nil
    ) async throws -> ReviewStreamFetchResult {
        guard ReviewStreamAsset.isValid(asset) else { return .unavailable }
        let checkedReview = try Self.checkedID(reviewID)
        let checkedMedia = try Self.checkedID(mediaID)
        let path = revision.map { ["v1", "reviews", checkedReview, "revisions", String($0), "media", checkedMedia, "stream", asset] }
            ?? ["v1", "reviews", checkedReview, "media", checkedMedia, "stream", asset]
        var url = baseURL
        for component in path { url.append(path: component, directoryHint: .notDirectory) }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeouts.streamChunk
        request.setValue(client.headerValue, forHTTPHeaderField: "X-RD-Client")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let range {
            guard range.lowerBound >= 0, range.lowerBound < range.upperBound else { throw MediaStreamError.invalidRange }
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        }
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }

        let (data, response) = try await sendChecked(request)
        if response.statusCode == 202 {
            let retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 2.0
            return .preparing(retryAfterSeconds: max(0.5, min(retryAfter, 10.0)))
        }
        if response.statusCode == 404 {
            return .unavailable
        }
        if response.statusCode == 416 {
            throw MediaStreamError.rangeNotSatisfiable(totalLength: Self.unsatisfiedTotal(response.value(forHTTPHeaderField: "Content-Range")))
        }
        guard (200..<300).contains(response.statusCode) else {
            if let body = try? RDJSON.decoder().decode(APIErrorBody.self, from: data) {
                throw HostAPIError(status: response.statusCode, code: body.error.code, message: body.error.message)
            }
            throw HostAPIError.invalidResponse(status: response.statusCode, "undecodable stream error body")
        }
        let contentType = response.value(forHTTPHeaderField: "Content-Type")
            ?? ReviewStreamAsset.contentType(for: asset)
            ?? "application/octet-stream"
        switch response.statusCode {
        case 206:
            guard let range,
                  let part = Self.parseContentRange(response.value(forHTTPHeaderField: "Content-Range")),
                  let total = part.total, part.first == range.lowerBound, part.last >= part.first, part.last < total,
                  part.last < range.upperBound, Int64(data.count) == part.last - part.first + 1 else {
                throw MediaStreamError.invalidResponse
            }
            return .data(data, contentType: contentType, startOffset: part.first, totalLength: total, statusCode: 206)
        case 200:
            if let range {
                let total = Int64(data.count)
                guard range.lowerBound < total else { throw MediaStreamError.rangeNotSatisfiable(totalLength: total) }
                let end = min(range.upperBound, total)
                let slice = Data(data[(data.startIndex + Int(range.lowerBound))..<(data.startIndex + Int(end))])
                return .data(slice, contentType: contentType, startOffset: range.lowerBound, totalLength: total, statusCode: 206)
            }
            return .data(data, contentType: contentType, startOffset: 0, totalLength: Int64(data.count), statusCode: 200)
        default:
            throw MediaStreamError.invalidResponse
        }
    }

    private func fetchRange(path: [String], range: Range<Int64>, expectedSHA256: String?) async throws -> MediaStreamChunk {
        guard range.lowerBound >= 0, range.lowerBound < range.upperBound else { throw MediaStreamError.invalidRange }
        var url = baseURL
        for component in path { url.append(path: component, directoryHint: .notDirectory) }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeouts.streamChunk
        request.setValue(client.headerValue, forHTTPHeaderField: "X-RD-Client")
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        let expected = (expectedSHA256?.isEmpty ?? true) ? nil : expectedSHA256
        if let expected { request.setValue("\"\(expected)\"", forHTTPHeaderField: "If-Match") }
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }

        let (data, response) = try await sendChecked(request)
        if response.statusCode == 412 { throw MediaStreamError.eTagMismatch }
        if response.statusCode == 416 {
            throw MediaStreamError.rangeNotSatisfiable(totalLength: Self.unsatisfiedTotal(response.value(forHTTPHeaderField: "Content-Range")))
        }
        guard (200..<300).contains(response.statusCode) else {
            if let body = try? RDJSON.decoder().decode(APIErrorBody.self, from: data) {
                throw HostAPIError(status: response.statusCode, code: body.error.code, message: body.error.message)
            }
            throw HostAPIError.invalidResponse(status: response.statusCode, "undecodable error body")
        }
        let eTag = response.value(forHTTPHeaderField: "ETag")
        if let expected, let eTag,
           Self.normalizedETag(eTag).caseInsensitiveCompare(Self.normalizedETag(expected)) != .orderedSame {
            throw MediaStreamError.eTagMismatch
        }
        let contentType = response.value(forHTTPHeaderField: "Content-Type")
        switch response.statusCode {
        case 206:
            guard let part = Self.parseContentRange(response.value(forHTTPHeaderField: "Content-Range")),
                  let total = part.total, part.first == range.lowerBound, part.last >= part.first, part.last < total,
                  part.last < range.upperBound, Int64(data.count) == part.last - part.first + 1 else {
                throw MediaStreamError.invalidResponse
            }
            return MediaStreamChunk(data: data, startOffset: part.first, totalLength: total, contentType: contentType, eTag: eTag)
        case 200:
            // 전체 본문(작은 파일이거나 호스트가 Range를 무시했다). 요청한 범위만 잘라 돌려준다.
            // 부분 범위를 요청했는데 큰 전체 본문이 오면 메모리에 올리지 않고 거절한다.
            let total = Int64(data.count)
            let cap = max(range.upperBound - range.lowerBound, MediaStreamType.chunkSize * 2)
            guard range.lowerBound == 0, total <= cap else { throw MediaStreamError.invalidResponse }
            guard range.lowerBound < total else { throw MediaStreamError.rangeNotSatisfiable(totalLength: total) }
            let end = min(range.upperBound, total)
            let slice = Data(data[(data.startIndex + Int(range.lowerBound))..<(data.startIndex + Int(end))])
            return MediaStreamChunk(data: slice, startOffset: range.lowerBound, totalLength: total, contentType: contentType, eTag: eTag)
        default:
            throw MediaStreamError.invalidResponse
        }
    }

    /// `bytes a-b/total`. total이 `*`면 `nil`.
    private static func parseContentRange(_ value: String?) -> (first: Int64, last: Int64, total: Int64?)? {
        guard let value else { return nil }
        let parts = value.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "bytes" else { return nil }
        let spec = parts[1].split(separator: "/", omittingEmptySubsequences: false)
        guard spec.count == 2 else { return nil }
        let bounds = spec[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let first = Int64(bounds[0]), let last = Int64(bounds[1]) else { return nil }
        return (first, last, Int64(spec[1]))
    }

    /// 416의 `bytes */total`.
    private static func unsatisfiedTotal(_ value: String?) -> Int64? {
        guard let value else { return nil }
        let parts = value.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "bytes", parts[1].hasPrefix("*/") else { return nil }
        return Int64(parts[1].dropFirst(2))
    }

    private static func normalizedETag(_ value: String) -> String {
        var text = value.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("W/") { text.removeFirst(2) }
        return text.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    // MARK: 속도 측정

    public enum SpeedTestError: LocalizedError, Equatable, Sendable {
        case unsupportedHost
        case truncatedDownload(expected: Int, actual: Int)
        case uploadCountMismatch(expected: Int64, actual: Int64)

        public var errorDescription: String? {
            switch self {
            case .unsupportedHost:
                String(localized: "Mac 앱이 속도 측정을 지원하지 않습니다. Mac 앱을 최신 버전으로 업데이트하세요.")
            case .truncatedDownload(let expected, let actual):
                String(localized: "다운로드 측정 응답이 잘렸습니다(\(actual)/\(expected)바이트).")
            case .uploadCountMismatch(let expected, let actual):
                String(localized: "업로드 측정 바이트가 일치하지 않습니다(\(actual)/\(expected)바이트).")
            }
        }
    }

    public func speedTestLatency(timeout: TimeInterval = 15) async throws {
        var components = URLComponents(url: baseURL.appending(path: "v1/speedtest"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "bytes", value: "0")]
        guard let url = components?.url else { throw HostAPIError(status: 0, code: "bad_request", message: "invalid speedtest url") }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.setValue(client.headerValue, forHTTPHeaderField: "X-RD-Client")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await sendChecked(request)
        if response.statusCode == 404 { throw SpeedTestError.unsupportedHost }
        guard response.statusCode == 200 else {
            if let body = try? RDJSON.decoder().decode(APIErrorBody.self, from: data) {
                throw HostAPIError(status: response.statusCode, code: body.error.code, message: body.error.message)
            }
            throw HostAPIError.invalidResponse(status: response.statusCode, "speedtest latency failed")
        }
    }

    public func speedTestDownload(bytes: Int, timeout: TimeInterval = 30) async throws -> Data {
        var components = URLComponents(url: baseURL.appending(path: "v1/speedtest"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "bytes", value: String(bytes))]
        guard let url = components?.url else { throw HostAPIError(status: 0, code: "bad_request", message: "invalid speedtest url") }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.setValue(client.headerValue, forHTTPHeaderField: "X-RD-Client")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await sendChecked(request)
        if response.statusCode == 404 { throw SpeedTestError.unsupportedHost }
        guard response.statusCode == 200 else {
            if let body = try? RDJSON.decoder().decode(APIErrorBody.self, from: data) {
                throw HostAPIError(status: response.statusCode, code: body.error.code, message: body.error.message)
            }
            throw HostAPIError.invalidResponse(status: response.statusCode, "speedtest download failed")
        }
        guard data.count == bytes else {
            throw SpeedTestError.truncatedDownload(expected: bytes, actual: data.count)
        }
        return data
    }

    public func speedTestUpload(_ payload: Data, timeout: TimeInterval = 30) async throws -> Int64 {
        let url = baseURL.appending(path: "v1/speedtest")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.httpBody = payload
        request.setValue(client.headerValue, forHTTPHeaderField: "X-RD-Client")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await sendChecked(request)
        if response.statusCode == 404 { throw SpeedTestError.unsupportedHost }
        guard response.statusCode == 200 else {
            if let body = try? RDJSON.decoder().decode(APIErrorBody.self, from: data) {
                throw HostAPIError(status: response.statusCode, code: body.error.code, message: body.error.message)
            }
            throw HostAPIError.invalidResponse(status: response.statusCode, "speedtest upload failed")
        }
        struct UploadReply: Decodable { var receivedBytes: Int64 }
        let reply = try RDJSON.decoder().decode(UploadReply.self, from: data)
        guard reply.receivedBytes == Int64(payload.count) else {
            throw SpeedTestError.uploadCountMismatch(expected: Int64(payload.count), actual: reply.receivedBytes)
        }
        return reply.receivedBytes
    }

    // MARK: 에이전트 요청(addenda K)

    public func agentBoard() async throws -> AgentBoard {
        try await call("GET", ["v1", "agent"], expect: AgentBoard.self)
    }

    /// 요청 id를 돌려준다. 진행과 결과는 `agentBoard()`의 `requests`에 나온다.
    public func submitAgentRequest(_ submission: AgentSubmission) async throws -> String {
        struct Accepted: Decodable { var id: String }
        return try await call("POST", ["v1", "agent", "requests"], body: submission, expect: Accepted.self).id
    }

    public func cancelAgentRequest(id: String) async throws {
        struct Accepted: Decodable {}
        _ = try await call("POST", ["v1", "agent", "requests", Self.checkedID(id), "cancel"], bodyData: nil,
                           timeout: timeouts.request, expect: Accepted.self)
    }

    // MARK: -

    /// 앞뒤 공백을 지우고 UTF-8 `maxBytes` 바이트 안에 들어가게 글자(Character) 경계에서 자른다.
    static func truncated(_ text: String, maxBytes: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count > maxBytes else { return trimmed }
        var out = ""
        var used = 0
        for ch in trimmed {
            let n = String(ch).utf8.count
            if used + n > maxBytes { break }
            out.append(ch)
            used += n
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 경로에 넣는 식별자는 `[A-Za-z0-9_-]`만 허용한다(경로 조작 방지).
    private static func checkedID(_ id: String) throws -> String {
        let ok = !id.isEmpty && id.count <= 128 && id.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "_" || $0 == "-"
        }
        guard ok else { throw HostAPIError(status: 0, code: "bad_request", message: "invalid identifier") }
        return id
    }

    private func call<T: Decodable>(_ method: String, _ path: [String], expect: T.Type) async throws -> T {
        try await call(method, path, bodyData: nil, timeout: timeouts.request, expect: expect)
    }

    private func call<B: Encodable, T: Decodable>(_ method: String, _ path: [String], body: B, expect: T.Type,
                                                expectedSuccessStatus: Int? = nil) async throws -> T {
        let data = try RDJSON.encoder().encode(body)
        return try await call(method, path, bodyData: data, timeout: timeouts.request, expect: expect,
                              expectedSuccessStatus: expectedSuccessStatus)
    }

    /// `authorization`은 이 요청 하나에만 싣는 `Authorization` 값이다(노드 묶기). 직접 연결의 값이 있으면 그것을 쓴다.
    /// 응답을 바꾸는 `headers`를 실으면 `cacheVariant`로 캐시 키를 나눈다(다른 모양의 `ETag`가 섞이지 않게).
    private func call<T: Decodable>(_ method: String, _ path: [String], bodyData: Data?, timeout: TimeInterval, expect: T.Type,
                                    authorization requestAuthorization: String? = nil, expectedSuccessStatus: Int? = nil,
                                    useConditionalCache: Bool = false, headers: [String: String] = [:],
                                    cacheVariant: String = "") async throws -> T {
        var url = baseURL
        for component in path { url.append(path: component, directoryHint: .notDirectory) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue(client.headerValue, forHTTPHeaderField: "X-RD-Client")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let value = authorization ?? requestAuthorization { request.setValue(value, forHTTPHeaderField: "Authorization") }
        if let bodyData {
            request.httpBody = bodyData
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let cacheKey = useConditionalCache && method == "GET" && conditionalCache != nil
            ? "\(cacheScope ?? host)|/\(path.joined(separator: "/"))\(cacheVariant)" : nil
        var cachedEntry = cacheKey.flatMap { conditionalCache?.entry(for: $0) }
        if let cachedEntry {
            request.setValue(cachedEntry.etag, forHTTPHeaderField: "If-None-Match")
        }

        var (data, response) = try await sendChecked(request)
        if response.statusCode == 304, let cacheKey {
            if let fallback = cachedEntry ?? conditionalCache?.entry(for: cacheKey) {
                data = fallback.data
            } else {
                request.setValue(nil, forHTTPHeaderField: "If-None-Match")
                cachedEntry = nil
                (data, response) = try await sendChecked(request)
            }
        }

        guard response.statusCode == 304 || (200..<300).contains(response.statusCode) else {
            if let body = try? RDJSON.decoder().decode(APIErrorBody.self, from: data) {
                throw HostAPIError(status: response.statusCode, code: body.error.code, message: body.error.message)
            }
            throw HostAPIError.invalidResponse(status: response.statusCode, "undecodable error body")
        }
        if response.statusCode != 304, let expectedSuccessStatus, response.statusCode != expectedSuccessStatus {
            throw HostAPIError.invalidResponse(status: response.statusCode, "expected HTTP \(expectedSuccessStatus)")
        }
        if response.statusCode == 200, let cacheKey,
           let eTag = response.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespaces), !eTag.isEmpty
        {
            conditionalCache?.store(etag: eTag, data: data, for: cacheKey)
        }
        do {
            return try RDJSON.decoder().decode(T.self, from: data)
        } catch {
            throw HostAPIError.invalidResponse(status: response.statusCode, "undecodable \(T.self)")
        }
    }

    /// 요청을 보내고 전송 오류를 `HostAPIError`로 바꾼 뒤 `X-RD-Protocol: 1`을 확인한다. 상태 코드는 보지 않는다.
    private func sendChecked(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as HostAPIError {
            throw error
        } catch let error as URLError where error.code == .timedOut {
            throw HostAPIError.timedOut("URLError \(error.code.rawValue)")
        } catch let error as URLError {
            // URL(토큰 포함 가능)은 남기지 않고 오류 종류만 남긴다.
            throw HostAPIError.connectionFailed("URLError \(error.code.rawValue)")
        } catch {
            throw HostAPIError.connectionFailed(String(describing: type(of: error)))
        }
        try Task.checkCancellation()

        // 호스트의 모든 응답에는 X-RD-Protocol이 붙는다. 없으면 중간(로컬 프록시 등)에서 끊긴 것이다.
        guard let proto = response.value(forHTTPHeaderField: "X-RD-Protocol") else {
            if response.statusCode >= 400 { throw HostAPIError.connectionFailed("HTTP \(response.statusCode) without X-RD-Protocol") }
            throw HostAPIError.protocolMismatch("missing X-RD-Protocol")
        }
        guard proto.trimmingCharacters(in: .whitespaces) == "1" else {
            throw HostAPIError.protocolMismatch("X-RD-Protocol \(proto)")
        }
        return (data, response)
    }
}
