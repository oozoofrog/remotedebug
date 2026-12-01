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
    public var checklist: [ReviewChecklistResult]?
    public var annotations: [ReviewAnnotation]?
    public var mediaDecisions: [ReviewMediaDecision]?
    public var selections: [String: [String]]?

    public var id: String { decisionId }

    public init(
        reviewId: String,
        title: String,
        revision: Int,
        decision: ReviewDecisionKind,
        note: String,
        via: ReviewDecisionVia,
        decisionId: String,
        createdAt: Date,
        hostId: String,
        checklist: [ReviewChecklistResult]? = nil,
        annotations: [ReviewAnnotation]? = nil,
        mediaDecisions: [ReviewMediaDecision]? = nil,
        selections: [String: [String]]? = nil
    ) {
        self.reviewId = reviewId
        self.title = title
        self.revision = revision
        self.decision = decision
        self.note = note
        self.via = via
        self.decisionId = decisionId
        self.createdAt = createdAt
        self.hostId = hostId
        self.checklist = checklist
        self.annotations = annotations
        self.mediaDecisions = mediaDecisions
        self.selections = selections
    }

    public var request: ReviewDecisionRequest {
        ReviewDecisionRequest(
            decision: decision,
            note: note,
            revision: revision,
            decisionId: decisionId,
            via: via,
            checklist: checklist,
            annotations: annotations,
            mediaDecisions: mediaDecisions,
            selections: selections
        )
    }
}

/// Mac과 동기화 대기 중인 작성 중 초안.
public struct PendingReviewDraft: Codable, Sendable, Hashable, Identifiable {
    public var reviewId: String
    public var title: String
    public var revision: Int
    public var baseVersion: Int
    public var note: String
    public var checklist: [ReviewChecklistResult]
    public var annotations: [ReviewAnnotation]
    public var mediaDecisions: [ReviewMediaDecision]
    public var selections: [String: [String]]
    public var createdAt: Date
    public var hostId: String

    public var id: String { "\(hostId)/\(reviewId)" }

    public init(
        reviewId: String,
        title: String,
        revision: Int,
        baseVersion: Int,
        note: String = "",
        checklist: [ReviewChecklistResult] = [],
        annotations: [ReviewAnnotation] = [],
        mediaDecisions: [ReviewMediaDecision] = [],
        selections: [String: [String]] = [:],
        createdAt: Date,
        hostId: String
    ) {
        self.reviewId = reviewId
        self.title = title
        self.revision = revision
        self.baseVersion = baseVersion
        self.note = note
        self.checklist = checklist
        self.annotations = annotations
        self.mediaDecisions = mediaDecisions
        self.selections = selections
        self.createdAt = createdAt
        self.hostId = hostId
    }

    public var request: ReviewDraftRequest {
        ReviewDraftRequest(
            revision: revision,
            baseVersion: baseVersion,
            note: note,
            checklist: checklist,
            annotations: annotations,
            mediaDecisions: mediaDecisions,
            selections: selections
        )
    }
}

/// 보내지 못한 답의 저장소.
public protocol ReviewOutboxStoring: AnyObject, Sendable {
    func load() -> [PendingReviewDecision]
    func save(_ entries: [PendingReviewDecision])
}

/// 작성 중 초안 큐 저장소.
public protocol ReviewDraftStoring: AnyObject, Sendable {
    func load() -> [PendingReviewDraft]
    func save(_ entries: [PendingReviewDraft])
}

/// 앱 전용 설정(`UserDefaults`)에 둔다(구버전 호환).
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

/// 큰 구조화 코멘트·체크리스트도 손실 없이 보관하는 파일 기반 아웃박스 저장소(구버전 `UserDefaults` 데이터 자동 이전 포함).
public final class FileReviewOutboxStore: ReviewOutboxStoring, @unchecked Sendable {
    public let fileURL: URL
    private let legacyDefaults: UserDefaults?
    private let lock = NSLock()

    public init(fileURL: URL, legacyDefaults: UserDefaults? = nil) {
        self.fileURL = fileURL
        self.legacyDefaults = legacyDefaults
    }

    public static func standard(defaults: UserDefaults = .standard) -> FileReviewOutboxStore {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let url = support.appendingPathComponent("RemoteDebug", isDirectory: true).appendingPathComponent("review-outbox.json")
        return FileReviewOutboxStore(fileURL: url, legacyDefaults: defaults)
    }

    public func load() -> [PendingReviewDecision] {
        lock.withLock {
            let fm = FileManager.default
            if fm.fileExists(atPath: fileURL.path),
               let data = try? Data(contentsOf: fileURL),
               let decoded = try? JSONDecoder().decode([PendingReviewDecision].self, from: data) {
                return decoded
            }
            if let legacyDefaults,
               let legacyData = legacyDefaults.data(forKey: UserDefaultsReviewOutboxStore.key),
               let migrated = try? JSONDecoder().decode([PendingReviewDecision].self, from: legacyData),
               !migrated.isEmpty {
                writeLocked(migrated)
                legacyDefaults.removeObject(forKey: UserDefaultsReviewOutboxStore.key)
                return migrated
            }
            return []
        }
    }

    public func save(_ entries: [PendingReviewDecision]) {
        lock.withLock {
            writeLocked(entries)
            if let legacyDefaults {
                legacyDefaults.removeObject(forKey: UserDefaultsReviewOutboxStore.key)
            }
        }
    }

    private func writeLocked(_ entries: [PendingReviewDecision]) {
        let fm = FileManager.default
        if entries.isEmpty {
            try? fm.removeItem(at: fileURL)
            return
        }
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: fileURL, options: [.atomic])
        }
    }
}

public final class FileReviewDraftStore: ReviewDraftStoring, @unchecked Sendable {
    public let fileURL: URL
    private let lock = NSLock()

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public static func standard() -> FileReviewDraftStore {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let url = support.appendingPathComponent("RemoteDebug", isDirectory: true).appendingPathComponent("review-drafts.json")
        return FileReviewDraftStore(fileURL: url)
    }

    public func load() -> [PendingReviewDraft] {
        lock.withLock {
            guard let data = try? Data(contentsOf: fileURL),
                  let decoded = try? JSONDecoder().decode([PendingReviewDraft].self, from: data) else {
                return []
            }
            return decoded
        }
    }

    public func save(_ entries: [PendingReviewDraft]) {
        lock.withLock {
            let fm = FileManager.default
            if entries.isEmpty {
                try? fm.removeItem(at: fileURL)
                return
            }
            try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(entries) {
                try? data.write(to: fileURL, options: [.atomic])
            }
        }
    }
}

public final class MemoryReviewOutboxStore: ReviewOutboxStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [PendingReviewDecision]
    public init(_ entries: [PendingReviewDecision] = []) { self.entries = entries }
    public func load() -> [PendingReviewDecision] { lock.withLock { entries } }
    public func save(_ entries: [PendingReviewDecision]) { lock.withLock { self.entries = entries } }
}

public final class MemoryReviewDraftStore: ReviewDraftStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [PendingReviewDraft]
    public init(_ entries: [PendingReviewDraft] = []) { self.entries = entries }
    public func load() -> [PendingReviewDraft] { lock.withLock { entries } }
    public func save(_ entries: [PendingReviewDraft]) { lock.withLock { self.entries = entries } }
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

    public static func addingDraft(_ entry: PendingReviewDraft, to list: [PendingReviewDraft]) -> [PendingReviewDraft] {
        var result = list.filter { $0.reviewId != entry.reviewId || $0.hostId != entry.hostId }
        result.append(entry)
        if result.count > maxEntries { result.removeFirst(result.count - maxEntries) }
        return result
    }

    public static func partitionDrafts(_ list: [PendingReviewDraft], hostId: String, now: Date)
        -> (send: [PendingReviewDraft], keep: [PendingReviewDraft], drop: [PendingReviewDraft]) {
        var send: [PendingReviewDraft] = [], keep: [PendingReviewDraft] = [], drop: [PendingReviewDraft] = []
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
    /// 필수 검증 또는 후보 선택이 남았다(409 `verification_incomplete`).
    case verificationIncomplete(String)
    /// 초안 버전이 충돌했다(409 `draft_conflict`).
    case draftConflict
    /// 이 iPhone이 Mac의 허용 목록에 없다.
    case notPaired
    /// 그 밖의 실패. 안내 문구.
    case failed(String)
}

/// 초안 저장·동기화 결과.
public enum ReviewDraftOutcome: Equatable, Sendable {
    case saved(ReviewItem)
    case queued
    case conflict(ReviewItem?)
    case changed
    case closed
    case notPaired
    case failed(String)
}

/// 검토 미디어 받기 상태. 키는 `sha256`과 수정본을 포함해 새 수정본과 겹치지 않게 한다.
public enum ReviewMediaState: Equatable, Sendable {
    case downloading(received: Int64, total: Int64)
    case ready(URL)
    case failed(String)

    public static func key(reviewID: String, mediaID: String, sha256: String, revision: Int? = nil) -> String {
        let revPart = revision.map { "r\($0)/" } ?? ""
        return "\(reviewID)/\(revPart)\(mediaID)#\(sha256.lowercased())"
    }
}
