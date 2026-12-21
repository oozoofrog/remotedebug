import Foundation
import RDModels

/// 페어링 코드 열기의 결과(protocol §2, §9).
public struct PairingCode: Codable, Sendable, Hashable {
    /// 8자 Crockford base32 코드(구분자 없음).
    public var code: String
    public var expiresAt: Date

    public init(code: String, expiresAt: Date) {
        self.code = code
        self.expiresAt = expiresAt
    }

    enum CodingKeys: String, CodingKey {
        case code, expiresAt
    }

    /// 코어 JSON `{"code":"K7M29QXD","expiresAt":"2026-11-11T09:07:00Z"}`(RFC 3339 문자열)을 읽는다.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        code = try c.decode(String.self, forKey: .code)
        let text = try c.decode(String.self, forKey: .expiresAt)
        guard let date = RDTimestamp.parse(text) else {
            throw DecodingError.dataCorruptedError(forKey: .expiresAt, in: c, debugDescription: "ISO-8601 시각이 아닙니다: \(text)")
        }
        expiresAt = date
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(code, forKey: .code)
        try c.encode(RDTimestamp.string(expiresAt), forKey: .expiresAt)
    }

    /// 화면 표시용 `K7M2-9QXD`.
    public var displayCode: String {
        guard code.count == 8 else { return code }
        return code.prefix(4) + "-" + code.suffix(4)
    }
}

/// 호스트 모드 코어(RDNode)의 추상화. 실제 어댑터는 C API를 이 프로토콜로 감싼다.
public protocol HostCore: Sendable {
    func start(_ config: CoreConfig) async throws
    func stop() async
    func status() async throws -> CoreStatus
    /// 실패는 `APIErrorBody`(protocol §8·§9 코드)로 던진다.
    func publish(_ request: PublishRequest) async throws
    /// 코어에 없는 id면 `APIErrorBody(code: "build_not_found")`를 던진다(라이브러리는 성공으로 본다).
    func unpublish(buildID: String) async throws
    /// 파일 하나를 페어링한 기기에 공유한다(addenda H).
    func publishResource(_ request: ResourcePublishRequest) async throws
    /// 코어에 없는 id면 `APIErrorBody(code: "resource_not_found")`를 던진다.
    func unpublishResource(id: String) async throws
    /// `GET /v1/agent`가 내는 JSON을 바꾼다(addenda K).
    func setAgentBoard(_ board: Data) async throws
    /// 검토 항목 하나를 게시하거나 바꾼다(addenda U.1). 미디어는 `publishDir` 안의 사본이어야 한다.
    func publishReview(_ request: ReviewPublishRequest) async throws
    /// 코어에 없는 id면 `APIErrorBody(code: "review_not_found")`를 던진다.
    func unpublishReview(id: String) async throws
    /// Mac 앱에서 직접 결정을 내린다(공유 중일 때 호스트 락 아래에서 iPhone 요청과 원자적으로 경쟁한다).
    func decideReviewLocally(id: String, request: ReviewDecisionRequest, deviceName: String) async throws -> ReviewItem
    /// Mac 앱에서 작성 중 초안을 저장한다.
    func saveReviewDraftLocally(id: String, request: ReviewDraftRequest, deviceName: String) async throws -> ReviewItem
    /// 웹훅 전달 상태만 호스트에 반영한다.
    func updateReviewDelivery(id: String, delivery: ReviewDelivery) async throws
    /// 허용 목록 전체를 바꾼다. 모델은 이 호출을 한 번에 하나씩 순서대로 보낸다(앞 호출이 끝난 뒤 다음 호출).
    func setDevices(_ devices: [DeviceEntry]) async throws
    /// 같은 네트워크 직접 연결 리스너를 켜거나 끈다(addenda O). 결과는 다음 `status()`의 `direct`에 나온다.
    func setDirect(_ on: Bool) async throws
    /// 같은 Tailscale 계정 기기의 페어링 없는 연결 설정을 넣는다(addenda W). 코어는 기본으로 받지 않는다.
    func setAccountJoin(_ policy: AccountJoinPolicy) async throws
    func openPairing(ttlSeconds: Int) async throws -> PairingCode
    /// 승인하면 허용 목록에 들어간 기기, 거절하면 nil. 코드 페어링과 QR·링크 페어링(`openPairingOffer`)의 요청을 함께 받는다.
    func decidePairing(requestID: String, allow: Bool) async throws -> DeviceEntry?
    /// QR·링크 페어링 제안을 연다(protocol-addenda B.5). 앞의 제안은 그 자리에서 못 쓴다. OAuth 클라이언트가 있으면 1회용
    /// Tailscale 키를 만들어 싣고, 만들지 못하면 키 없이 연다(`PairingInvite.authKey`). 제안을 열 수 없으면 던진다.
    func openPairingOffer(_ request: PairingInviteRequest) async throws -> PairingInvite
    /// 열린 제안을 닫는다. 이미 승인을 기다리는 요청은 그대로 간다.
    func closePairingOffer() async
    /// OAuth 클라이언트의 형식 오류. 관리 API에 보내지 않는다. 맞으면 nil.
    func checkOAuthClient(_ client: TailscaleAPI.OAuthClient) -> TailscaleAPI.Failure?
    /// `start` 이후의 코어 이벤트. `stop`하면 끝난다.
    func events() -> AsyncStream<CoreEvent>
    /// 제어 서버에 이 노드의 로그아웃을 알린다. `stop()`이 끝난 뒤, 상태 폴더를 지우기 전에 부른다.
    /// 실패해도 돌아온다(부르는 쪽은 상태 폴더를 지운다. 서버가 이미 적용한 뒤일 수 있다).
    func logOut(_ config: CoreConfig) async
    /// 이미 페어링한 기기가 다른 기기의 페어링 요청을 보고 답하는 통로(대리 승인, issue #1). nil이면 뗀다.
    /// 코어는 이 값을 들고 있다가 다음 `start`에도 다시 붙인다.
    func setDelegatedPairingBridge(_ bridge: DelegatedPairingBridge?) async
    /// iPhone·iPad에서 Mac의 검토 취소·파일 삭제·빌드/앱 삭제·프로젝트 조회/삭제를 실행하는 통로.
    func setRemoteManagementBridge(_ bridge: RemoteManagementBridge?) async
}

/// 원격 삭제·취소 결과(RDHostLogic `RemoteManagementResult`와 같은 모양).
public enum RemoteManagementOutcome: Sendable, Equatable {
    case ok
    case notFound
    case failed(String)
}

/// 원격 앱 전체 삭제 결과(RDHostLogic `RemoteAppDeleteResult`와 같은 모양).
public enum RemoteAppDeleteOutcome: Sendable, Equatable {
    case deleted([String])
    case notFound
    case failed(String)
}

/// iPhone·iPad 원격 관리 통로. 모델이 만들어 코어에 넘긴다.
public struct RemoteManagementBridge: Sendable {
    public var withdrawReview: @Sendable (_ id: String) async -> RemoteManagementOutcome
    public var deleteResource: @Sendable (_ id: String) async -> RemoteManagementOutcome
    public var deleteBuild: @Sendable (_ id: String) async -> RemoteManagementOutcome
    public var deleteApp: @Sendable (_ bundleID: String) async -> RemoteAppDeleteOutcome
    public var listProjects: @Sendable () async -> [RemoteProjectSummary]
    public var deleteProject: @Sendable (_ id: String) async -> RemoteManagementOutcome

    public init(
        withdrawReview: @escaping @Sendable (_ id: String) async -> RemoteManagementOutcome,
        deleteResource: @escaping @Sendable (_ id: String) async -> RemoteManagementOutcome,
        deleteBuild: @escaping @Sendable (_ id: String) async -> RemoteManagementOutcome,
        deleteApp: @escaping @Sendable (_ bundleID: String) async -> RemoteAppDeleteOutcome,
        listProjects: @escaping @Sendable () async -> [RemoteProjectSummary] = { [] },
        deleteProject: @escaping @Sendable (_ id: String) async -> RemoteManagementOutcome = { _ in .notFound }
    ) {
        self.withdrawReview = withdrawReview
        self.deleteResource = deleteResource
        self.deleteBuild = deleteBuild
        self.deleteApp = deleteApp
        self.listProjects = listProjects
        self.deleteProject = deleteProject
    }
}

/// 대리 승인 결정의 결과. 코어의 HTTP 응답 코드로 옮겨진다(RDHostLogic `DelegatedPairingDecisionResult`와 같은 모양).
/// MacHostKit은 RDHostLogic을 링크하지 않으므로 같은 모양을 따로 둔다. MacHostCore가 서로 바꾼다.
public enum DelegatedPairingOutcome: Sendable, Equatable {
    case decided(approvedByDeviceId: String)
    case notFound
    case expired
    case conflict(String)
    case failed(String)
}

/// 대리 초대(`POST /v1/pair-offers`)의 결과. RDHostLogic `DelegatedPairingOfferResult`와 같은 모양이다.
/// `opened`의 링크는 요청한 기기의 응답에만 싣는다. 로그·활동에는 남기지 않는다.
public enum DelegatedPairingOfferOutcome: Sendable, Equatable {
    case opened(link: String, expiresAt: Date, issuedByDeviceId: String)
    /// 요청한 기기가 지금 허용 목록에 없다.
    case forbidden
    case notRunning(String)
    case failed(String)
}

/// 문자열 보간·`dump`에서 링크(제안 비밀)를 가린다.
extension DelegatedPairingOfferOutcome: CustomStringConvertible, CustomReflectable {
    public var description: String {
        switch self {
        case .opened(_, let expiresAt, let id):
            "opened(link: <redacted>, expiresAt: \(RDTimestamp.string(expiresAt)), issuedByDeviceId: \(id))"
        case .forbidden: "forbidden"
        case .notRunning(let message): "notRunning(\(message))"
        case .failed(let message): "failed(\(message))"
        }
    }

    public var customMirror: Mirror {
        switch self {
        case .opened(_, let expiresAt, let id):
            Mirror(self, children: ["link": "<redacted>", "expiresAt": expiresAt, "issuedByDeviceId": id], displayStyle: .enum)
        case .forbidden: Mirror(self, children: [:], displayStyle: .enum)
        case .notRunning(let message): Mirror(self, children: ["notRunning": message], displayStyle: .enum)
        case .failed(let message): Mirror(self, children: ["failed": message], displayStyle: .enum)
        }
    }
}

/// 대리 승인 통로. 모델이 만들어 코어에 넘긴다. 승인 대기 목록과 결정은 Mac 화면과 같은 모델 상태를 쓴다.
public struct DelegatedPairingBridge: Sendable {
    /// 승인을 기다리는 요청(만료되지 않은 것). 앱 QR 요청은 6자리 확인 숫자를 싣는다.
    /// 요청한 기기가 지금 허용 목록에 없으면 nil을 돌려준다.
    public var pendingRequests: @Sendable (_ requester: DeviceEntry) async -> [PendingPairingRequest]?
    /// 승인자 기기가 요청에 답한다.
    public var decide: @Sendable (_ requestId: String, _ approve: Bool, _ approver: DeviceEntry) async -> DelegatedPairingOutcome
    /// 허용 목록의 기기가 새 기기용 키 없는 앱 페어링 제안을 연다.
    public let openOffer: @Sendable (_ requester: DeviceEntry) async -> DelegatedPairingOfferOutcome

    public init(pendingRequests: @escaping @Sendable (_ requester: DeviceEntry) async -> [PendingPairingRequest]?,
                decide: @escaping @Sendable (_ requestId: String, _ approve: Bool, _ approver: DeviceEntry) async -> DelegatedPairingOutcome,
                openOffer: @escaping @Sendable (_ requester: DeviceEntry) async -> DelegatedPairingOfferOutcome = { _ in .forbidden }) {
        self.pendingRequests = pendingRequests
        self.decide = decide
        self.openOffer = openOffer
    }
}

extension HostCore {
    public func openPairingOffer(_ request: PairingInviteRequest) async throws -> PairingInvite {
        throw APIErrorBody(code: "not_supported", message: String(localized: "이 코어는 QR 페어링을 지원하지 않습니다."))
    }
    public func closePairingOffer() async {}
    public func checkOAuthClient(_ client: TailscaleAPI.OAuthClient) -> TailscaleAPI.Failure? {
        TailscaleAPI.isWellFormed(id: client.id, secret: client.secret) ? nil : .badClient
    }
    public func setAgentBoard(_ board: Data) async throws {}
    public func publishReview(_ request: ReviewPublishRequest) async throws {}
    public func unpublishReview(id: String) async throws {}
    public func decideReviewLocally(id: String, request: ReviewDecisionRequest, deviceName: String) async throws -> ReviewItem {
        throw APIErrorBody(code: "not_supported", message: String(localized: "이 코어는 Mac 검토 결정을 지원하지 않습니다."))
    }
    public func saveReviewDraftLocally(id: String, request: ReviewDraftRequest, deviceName: String) async throws -> ReviewItem {
        throw APIErrorBody(code: "not_supported", message: String(localized: "이 코어는 Mac 검토 초안 동기화를 지원하지 않습니다."))
    }
    public func updateReviewDelivery(id: String, delivery: ReviewDelivery) async throws {}
    public func setDirect(_ on: Bool) async throws {}
    public func setAccountJoin(_ policy: AccountJoinPolicy) async throws {}
    public func logOut(_ config: CoreConfig) async {}
    public func setDelegatedPairingBridge(_ bridge: DelegatedPairingBridge?) async {}
    public func setRemoteManagementBridge(_ bridge: RemoteManagementBridge?) async {}
}
