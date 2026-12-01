import Foundation
import RDModels

/// Mac에 닿지 못해 보내지 못한 검토 답(docs/protocol-addenda.md U.10). 같은 `decisionId`로 다시 보내므로 Mac은 한 번만 기록한다.
public struct PendingReviewDecision: Codable, Sendable, Hashable, Identifiable {
    public var reviewId: String
    public var title: String
    public var revision: Int
    public var decision: ReviewDecisionKind
    public var note: String
    public var via: ReviewDecisionVia
    public var decisionId: String
    public var createdAt: Date
    public var hostId: String

    public var id: String { decisionId }

    public init(reviewId: String, title: String, revision: Int, decision: ReviewDecisionKind, note: String, via: ReviewDecisionVia,
                decisionId: String, createdAt: Date, hostId: String) {
        self.reviewId = reviewId
        self.title = title
        self.revision = revision
        self.decision = decision
        self.note = note
        self.via = via
        self.decisionId = decisionId
        self.createdAt = createdAt
        self.hostId = hostId
    }

    public var request: ReviewDecisionRequest {
        ReviewDecisionRequest(decision: decision, note: note, revision: revision, decisionId: decisionId, via: via)
    }
}

/// 보내지 못한 답의 저장소.
public protocol ReviewOutboxStoring: AnyObject, Sendable {
    func load() -> [PendingReviewDecision]
    func save(_ entries: [PendingReviewDecision])
}

/// 앱 전용 설정(`UserDefaults`)에 둔다. 업데이트 앱은 쓰지 않는다.
public final class UserDefaultsReviewOutboxStore: ReviewOutboxStoring, @unchecked Sendable {
    public static let key = "RemoteDebug.reviewOutbox"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func load() -> [PendingReviewDecision] {
        guard let data = defaults.data(forKey: Self.key) else { return [] }
        return (try? JSONDecoder().decode([PendingReviewDecision].self, from: data)) ?? []
    }

    public func save(_ entries: [PendingReviewDecision]) {
        if entries.isEmpty { defaults.removeObject(forKey: Self.key); return }
        if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: Self.key) }
    }
}

public final class MemoryReviewOutboxStore: ReviewOutboxStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [PendingReviewDecision]
    public init(_ entries: [PendingReviewDecision] = []) { self.entries = entries }
    public func load() -> [PendingReviewDecision] { lock.withLock { entries } }
    public func save(_ entries: [PendingReviewDecision]) { lock.withLock { self.entries = entries } }
}

/// 보내지 못한 답 목록의 규칙: 검토 항목마다 마지막 답 하나, 7일이 지났거나 다른 Mac의 답은 버린다.
public enum ReviewOutbox {
    public static let maxAge: TimeInterval = 7 * 24 * 3600
    public static let maxEntries = 50

    /// 같은 검토의 앞선 답을 바꾼다.
    public static func adding(_ entry: PendingReviewDecision, to list: [PendingReviewDecision]) -> [PendingReviewDecision] {
        var result = list.filter { $0.reviewId != entry.reviewId || $0.hostId != entry.hostId }
        result.append(entry)
        if result.count > maxEntries { result.removeFirst(result.count - maxEntries) }
        return result
    }

    /// 지금 Mac에 보낼 답과 버릴 답으로 나눈다.
    public static func partition(_ list: [PendingReviewDecision], hostId: String, now: Date)
        -> (send: [PendingReviewDecision], keep: [PendingReviewDecision], drop: [PendingReviewDecision]) {
        var send: [PendingReviewDecision] = [], keep: [PendingReviewDecision] = [], drop: [PendingReviewDecision] = []
        for entry in list {
            if now.timeIntervalSince(entry.createdAt) > maxAge { drop.append(entry) }
            else if entry.hostId == hostId { send.append(entry) }
            else { keep.append(entry) }
        }
        return (send, keep, drop)
    }
}

/// 검토 답을 보낸 결과.
public enum ReviewSubmitOutcome: Equatable, Sendable {
    /// Mac이 기록했다.
    case sent(ReviewItem)
    /// Mac에 닿지 못해 이 iPhone에 두었다. 앱을 열거나 목록을 새로 받을 때 다시 보낸다.
    case queued
    /// 봇이 새 수정본을 보냈다(409 `review_changed`).
    case changed
    /// 이미 승인했거나 수정을 요청했다(409 `review_closed`).
    case closed
    /// 이 iPhone이 Mac의 허용 목록에 없다.
    case notPaired
    /// 그 밖의 실패. 안내 문구.
    case failed(String)
}

/// 검토 미디어 받기 상태. 키는 `ReviewMediaState.key(reviewID:mediaID:)`.
public enum ReviewMediaState: Equatable, Sendable {
    case downloading(received: Int64, total: Int64)
    case ready(URL)
    case failed(String)

    public static func key(reviewID: String, mediaID: String) -> String { reviewID + "/" + mediaID }
}
