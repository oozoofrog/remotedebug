import Foundation
import RDModels
import Security

// 검토 답을 봇에 전달하는 길(docs/protocol-addenda.md U.9): 결정 파일과 이 Mac의 웹훅.

/// 결정 파일과 웹훅 본문(같은 JSON).
public struct ReviewDecisionDocument: Codable, Sendable, Hashable {
    public struct Device: Codable, Sendable, Hashable {
        public var id: String
        public var name: String
    }

    public var type = "rd.review.decision"
    public var version = 1
    public var reviewId: String
    public var itemId: String?
    public var sourceBot: String?
    public var title: String
    public var revision: Int
    public var decision: ReviewDecisionKind
    public var note: String
    public var decidedAt: String
    public var via: ReviewDecisionVia
    public var decisionId: String
    public var device: Device
    public var checklist: [ReviewChecklistResult]?
    public var annotations: [ReviewAnnotation]?
    public var mediaDecisions: [ReviewMediaDecision]?
    public var selections: [String: [String]]?

    public init(item: ReviewItem, decision: ReviewDecision) {
        reviewId = item.id
        itemId = item.itemId
        sourceBot = item.sourceBot
        title = item.title
        revision = decision.revision
        self.decision = decision.decision
        note = decision.note
        decidedAt = decision.decidedAt
        via = decision.via
        decisionId = decision.decisionId
        device = Device(id: decision.deviceId, name: decision.deviceName)
        checklist = decision.checklist
        annotations = decision.annotations
        mediaDecisions = decision.mediaDecisions
        selections = decision.selections
    }

    public func encoded() -> Data { (try? RDJSON.encoder(pretty: true).encode(self)) ?? Data() }
}

/// 웹훅 요청 하나를 보낸다. 시험은 가짜를 넣는다.
public protocol ReviewWebhookTransport: Sendable {
    /// 상태 코드를 돌려준다. 연결하지 못하면 던진다.
    func post(_ request: URLRequest) async throws -> Int
}

/// 실제 전송: 임시 세션, 리다이렉트를 따르지 않는다, 10초 제한.
public final class URLSessionReviewWebhookTransport: NSObject, ReviewWebhookTransport, URLSessionTaskDelegate, @unchecked Sendable {
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = ReviewWebhook.timeout
        configuration.timeoutIntervalForResource = ReviewWebhook.timeout
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    public override init() { super.init() }

    public func post(_ request: URLRequest) async throws -> Int {
        let (_, response) = try await session.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest) async -> URLRequest? { nil }
}

public enum ReviewWebhook {
    public static let timeout: TimeInterval = 10
    /// 시도 사이의 기다림(초). 첫 시도는 바로 하고 모두 여섯 번 시도한다.
    public static let retryDelays: [TimeInterval] = [0, 5, 30, 120, 600, 1800]
    public static var maxAttempts: Int { retryDelays.count }

    /// `attempts`번 시도한 뒤 다음 시도까지 기다릴 시간. 더 시도하지 않으면 nil.
    public static func delay(afterAttempts attempts: Int) -> TimeInterval? {
        attempts < retryDelays.count ? retryDelays[attempts] : nil
    }

    public static func request(url: URL, document: ReviewDecisionDocument, token: String?) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpBody = (try? RDJSON.encoder().encode(document)) ?? Data()
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("review.decision", forHTTPHeaderField: "X-RD-Event")
        request.setValue(document.decisionId, forHTTPHeaderField: "X-RD-Delivery")
        if let token, !token.isEmpty { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        return request
    }

    /// 실패 이유(검토 항목에 남기는 짧은 글). 주소와 토큰은 넣지 않는다.
    public static func failureText(status: Int) -> String { "HTTP \(status)" }

    public static func failureText(_ error: any Error) -> String {
        guard let error = error as? URLError else { return String(localized: "전송 오류") }
        switch error.code {
        case .timedOut: return String(localized: "시간 초과")
        case .cannotConnectToHost, .networkConnectionLost: return String(localized: "연결 거부")
        case .cannotFindHost: return String(localized: "주소를 찾지 못함")
        default: return "URLError \(error.code.rawValue)"
        }
    }

    /// 결정 파일을 원자적으로 쓴다(임시 파일 → 이름 바꾸기, 권한 0600).
    public static func writeDecisionFile(_ document: ReviewDecisionDocument, to path: String) throws {
        try writeAtomicJSON(document.encoded(), to: URL(fileURLWithPath: path))
    }

    /// Mac 앱 내부 `agent/review-decisions/<id>.json` 스냅샷을 원자적으로 쓴다(폴더 0700, 파일 0600).
    public static func writeCanonicalSnapshot(_ snapshot: ReviewDecisionStateSnapshot, to url: URL) throws {
        let fm = FileManager.default
        let parent = url.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try writeAtomicJSON(snapshot.encoded(), to: url)
    }

    private static func writeAtomicJSON(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let temp = url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".\(UUID().uuidString.prefix(8)).tmp")
        defer { try? fm.removeItem(at: temp) }
        guard fm.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        if rename(temp.path, url.path) != 0 { throw CocoaError(.fileWriteUnknown) }
    }
}

/// 웹훅의 Bearer 토큰 보관. 키체인에만 둔다(검토 id마다 하나).
public protocol ReviewTokenStoring: Sendable {
    func token(for reviewID: String) -> String?
    func setToken(_ token: String?, for reviewID: String)
}

public struct KeychainReviewTokenStore: ReviewTokenStoring {
    let service: String

    public init(service: String = "RemoteDebug.reviewCallback") { self.service = service }

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    public func token(for reviewID: String) -> String? {
        var q = query(reviewID)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let raw = item as? Data else { return nil }
        return String(data: raw, encoding: .utf8)
    }

    public func setToken(_ token: String?, for reviewID: String) {
        let q = query(reviewID)
        guard let token, !token.isEmpty else { SecItemDelete(q as CFDictionary); return }
        let data = Data(token.utf8)
        if SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecItemNotFound {
            var add = q
            add[kSecAttrLabel as String] = service
            add[kSecValueData as String] = data
            SecItemAdd(add as CFDictionary, nil)
        }
    }
}

public final class MemoryReviewTokenStore: ReviewTokenStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [String: String] = [:]
    public init() {}
    public func token(for reviewID: String) -> String? { lock.withLock { tokens[reviewID] } }
    public func setToken(_ token: String?, for reviewID: String) { lock.withLock { tokens[reviewID] = token?.isEmpty == false ? token : nil } }
}
