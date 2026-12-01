import Foundation
import Observation
import RDModels
import RDPackaging

/// Mac에 저장한 검토 항목. iPhone에 가는 `item`과 Mac에만 남는 받을 곳·원본 경로.
public struct StoredReview: Codable, Sendable, Hashable, Identifiable {
    public var item: ReviewItem
    public var callbackUrl: String?
    public var decisionFile: String?
    /// 웹훅 Bearer 토큰이 키체인에 있다. 토큰 자체는 여기 두지 않는다.
    public var hasCallbackToken: Bool
    /// 미디어 id → 봇이 넘긴 원본 경로(화면 표시용).
    public var mediaSources: [String: String]
    /// 결정 파일을 쓰지 못한 이유.
    public var fileError: String?

    public var id: String { item.id }

    public init(item: ReviewItem, callbackUrl: String? = nil, decisionFile: String? = nil, hasCallbackToken: Bool = false,
                mediaSources: [String: String] = [:], fileError: String? = nil) {
        self.item = item
        self.callbackUrl = callbackUrl
        self.decisionFile = decisionFile
        self.hasCallbackToken = hasCallbackToken
        self.mediaSources = mediaSources
        self.fileError = fileError
    }
}

/// 에이전트 응답에 싣는 검토 항목: `ReviewItem`의 키에 받을 곳을 더한다. 토큰은 넣지 않는다.
public struct AgentReview: Codable, Sendable {
    public var stored: StoredReview

    public init(stored: StoredReview) { self.stored = stored }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: ExtraKeys.self)
        stored = StoredReview(item: try ReviewItem(from: decoder), callbackUrl: try c.decodeIfPresent(String.self, forKey: .callbackUrl),
                              decisionFile: try c.decodeIfPresent(String.self, forKey: .decisionFile),
                              hasCallbackToken: try c.decodeIfPresent(Bool.self, forKey: .hasCallbackToken) ?? false,
                              fileError: try c.decodeIfPresent(String.self, forKey: .fileError))
    }

    enum ExtraKeys: String, CodingKey { case callbackUrl, decisionFile, hasCallbackToken, fileError }

    public func encode(to encoder: any Encoder) throws {
        try stored.item.encode(to: encoder)
        var c = encoder.container(keyedBy: ExtraKeys.self)
        try c.encodeIfPresent(stored.callbackUrl, forKey: .callbackUrl)
        try c.encodeIfPresent(stored.decisionFile, forKey: .decisionFile)
        if stored.hasCallbackToken { try c.encode(true, forKey: .hasCallbackToken) }
        try c.encodeIfPresent(stored.fileError, forKey: .fileError)
    }
}

public struct ReviewDeskFailure: Error, Equatable, Sendable {
    public var code: String?
    public var message: String
    public init(_ message: String, code: String? = nil) {
        self.code = code
        self.message = message
    }
}

/// 검토 요청(docs/protocol-addenda.md U.8). 봇·사용자의 등록을 받아 저장·게시하고, Mac·iPhone의 답을 결정 파일과 웹훅으로 봇에 넘긴다.
///
/// 미디어는 `Published/Reviews/<id>/rev-<N>/`에 사본으로 두고 목록은 `reviews.json`에 저장한다. 공유 중(`activate` 뒤)이면 바로 코어에 반영하고,
/// 공유를 시작할 때 저장된 항목을 다시 게시한다. 이전 1개 리비전은 전체 미디어를, 2~5개 이전 리비전은 텍스트 비교 가능한 첨부를 보관한다.
@MainActor
@Observable
public final class ReviewDesk {
    public static let closedRetention: TimeInterval = 14 * 24 * 3600
    public static let maxClosed = 100
    public static let maxSpecBytes = 256 << 10

    public private(set) var reviews: [StoredReview] = []
    /// 마지막 실패 안내(Mac 화면).
    public private(set) var lastError: String?
    /// 열린(대기·보류) 검토 수.
    public var openCount: Int { reviews.count { $0.item.state.isOpen } }
    /// 등록되거나 새 수정본이 왔다. Mac 앱이 iPhone에 알림을 보낸다.
    @ObservationIgnored public var onNotify: (@MainActor (ReviewItem) -> Void)?

    @ObservationIgnored private let paths: HostPaths
    @ObservationIgnored private let core: any HostCore
    @ObservationIgnored private let tokens: any ReviewTokenStoring
    @ObservationIgnored private let transport: any ReviewWebhookTransport
    @ObservationIgnored private let localDeviceName: String
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let sleep: @Sendable (TimeInterval) async throws -> Void
    @ObservationIgnored private let file: JSONFile<[StoredReview]>
    @ObservationIgnored private var isActive = false
    @ObservationIgnored private var deliveries: [String: Task<Void, Never>] = [:]
    /// 등록 중이면 `true`. 다음 등록은 `registrationWaiters`에서 차례를 기다린다.
    @ObservationIgnored private var registering = false
    @ObservationIgnored private var registrationWaiters: [CheckedContinuation<Void, Never>] = []
    /// 미디어 사본을 만드는 일. 메인 액터 밖에서 부른다. 테스트가 바꿔 끼운다.
    @ObservationIgnored var stager: @Sendable ([ReviewSpec.Media], URL) throws(ReviewDeskFailure) -> StagedMedia = { entries, work throws(ReviewDeskFailure) in
        try ReviewDesk.stage(entries, into: work)
    }
    /// 미디어 자동 점검. 메인 액터 밖에서 부른다. 테스트가 바꿔 끼운다.
    @ObservationIgnored var inspector: @Sendable ([ReviewMedia], URL, Int, Set<String>) async -> ReviewInspectionResult = { media, work, reservedSlots, reservedIDs in
        await ReviewAutoVerifier.inspect(media: media, stagingFolder: work, reservedSlots: reservedSlots, reservedIDs: reservedIDs)
    }

    public init(paths: HostPaths, core: any HostCore, tokens: any ReviewTokenStoring = KeychainReviewTokenStore(),
                transport: any ReviewWebhookTransport = URLSessionReviewWebhookTransport(),
                localDeviceName: String = "Mac",
                now: @escaping @Sendable () -> Date = { Date() },
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.paths = paths
        self.core = core
        self.tokens = tokens
        self.transport = transport
        let trimmed = localDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.localDeviceName = trimmed.isEmpty ? "Mac" : trimmed
        self.now = now
        self.sleep = sleep
        self.file = JSONFile(url: paths.reviewsFile)
    }

    // MARK: 수명

    /// 저장된 목록을 읽고 오래된 닫힌 항목을 지운다. 보내다 만 웹훅은 이어 보낸다.
    public func load() {
        do {
            reviews = try file.load() ?? []
        } catch {
            lastError = String(localized: "검토 목록을 읽지 못했습니다: \(HostErrorText.message(for: error))")
            reviews = []
        }
        purge()
        for stored in reviews where stored.item.decision != nil && stored.item.delivery?.state == .pending { startDelivery(stored.id) }
    }

    /// 공유를 시작했다. 저장된 비철회 항목을 코어에 게시하고 실패한 항목 id를 돌려준다.
    @discardableResult
    public func activate() async -> [String] {
        isActive = true
        var failed: [String] = []
        for stored in reviews where stored.item.state != .withdrawn {
            do { try await core.publishReview(request(stored)) } catch { failed.append(stored.id) }
        }
        return failed
    }

    public func deactivate() { isActive = false }

    // MARK: 등록

    /// 봇·사용자의 등록 내용을 받는다. 같은 봇의 같은 `itemId`면 새 수정본으로 바꾸고 대기로 되돌린다.
    @discardableResult
    public func register(_ spec: ReviewSpec, project: ResourceProject?) async throws(ReviewDeskFailure) -> StoredReview {
        try Self.validate(spec)
        // 등록은 한 번에 하나씩 한다. 미디어를 복사·검사하는 동안 메인 액터를 놓으므로, 같은 항목의 두 등록이 사본 폴더와 수정본 번호를 엇갈려 쓰지 않게 한다.
        await acquireRegistration()
        defer { releaseRegistration() }
        let fm = FileManager.default
        let id = spec.itemId.map { ReviewRules.makeID(sourceBot: spec.sourceBot ?? "", itemId: $0) } ?? Self.randomID()
        purge()
        if !reviews.contains(where: { $0.id == id }) && reviews.count >= ReviewRules.maxReviews {
            throw ReviewDeskFailure("검토 항목이 \(ReviewRules.maxReviews)개라 더 넣을 수 없습니다. 끝난 항목을 철회하세요.")
        }

        // 미디어를 작업 폴더에 복사하고 해시를 잰 뒤 자동 검증까지 메인 액터 밖에서 마친다.
        let work = paths.workDir.appendingPathComponent("review-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        let entries = spec.media
        let stager = stager
        let inspector = inspector
        let reservedSlots = spec.checklist.count
        let reservedIDs = Set(spec.checklist.map(\.id))

        let prepared = await Task.detached(priority: .userInitiated) { () -> Result<(StagedMedia, ReviewInspectionResult), ReviewDeskFailure> in
            do throws(ReviewDeskFailure) {
                let staged = try stager(entries, work)
                let inspection = await inspector(staged.media, work, reservedSlots, reservedIDs)
                return .success((staged, inspection))
            } catch {
                return .failure(error)
            }
        }.value

        let staged: StagedMedia
        let inspection: ReviewInspectionResult
        switch prepared {
        case .success(let pair): (staged, inspection) = pair
        case .failure(let failure): throw failure
        }

        // 복사·검사하는 동안 답이나 철회가 들어왔을 수 있으니 지금 목록에서 앞선 수정본을 읽는다.
        let existing = reviews.first { $0.id == id }
        let nextRevision = (existing?.item.revision ?? 0) + 1
        let stamp = RDTimestamp.string(now())
        let itemFolder = paths.reviewsDir.appendingPathComponent(id, isDirectory: true)
        let nextRevFolder = Self.revisionFolder(in: paths.reviewsDir, id: id, revision: nextRevision)

        // 예전 단일 폴더 구조(`Published/Reviews/<id>/m1...`)로 남아 있던 직전 수정본 파일도 `rev-<prev>`로 확보해 둔다.
        if let old = existing?.item {
            Self.ensureLegacyFilesInRevisionFolder(itemFolder: itemFolder, oldItem: old)
        }

        let snapshots = Self.buildRevisionSnapshots(existing: existing?.item, itemFolder: itemFolder)
        let combinedChecklist = spec.checklist + inspection.systemChecklist
        var item = ReviewItem(
            id: id,
            itemId: spec.itemId,
            sourceBot: spec.sourceBot,
            title: spec.title.trimmingCharacters(in: .whitespacesAndNewlines),
            summary: spec.summary,
            reviewUrl: spec.reviewUrl,
            metadata: spec.metadata,
            project: project,
            revision: nextRevision,
            state: .pending,
            createdAt: existing?.item.createdAt ?? stamp,
            updatedAt: stamp,
            media: inspection.media,
            decision: nil,
            history: [],
            delivery: spec.callbackUrl == nil ? nil : ReviewDelivery(state: .pending),
            checklist: combinedChecklist,
            optionGroups: spec.optionGroups,
            draft: nil,
            revisions: snapshots
        )
        if let old = existing?.item {
            item.history = (old.decision.map { [$0] } ?? []) + old.history
            if item.history.count > ReviewItem.maxHistory { item.history.removeLast(item.history.count - ReviewItem.maxHistory) }
        }
        // 코어가 받는 모양인지 먼저 본다(같은 규칙).
        if let problem = Self.problem(item) { throw ReviewDeskFailure(problem, code: "bad_request") }

        // 새 수정본 사본을 `rev-<nextRevision>`에 놓고, 코어 게시가 성공한 뒤에 이전 수정본 정리를 확정한다.
        do {
            try fm.createDirectory(at: itemFolder, withIntermediateDirectories: true)
            try? fm.removeItem(at: nextRevFolder)
            try fm.moveItem(at: work, to: nextRevFolder)
        } catch {
            throw ReviewDeskFailure("미디어 사본을 저장하지 못했습니다: \(HostErrorText.message(for: error))")
        }

        let stored = StoredReview(
            item: item,
            callbackUrl: spec.callbackUrl,
            decisionFile: spec.decisionFile,
            hasCallbackToken: spec.callbackToken?.isEmpty == false,
            mediaSources: staged.sources
        )
        if isActive {
            do {
                try await core.publishReview(request(stored))
            } catch {
                try? fm.removeItem(at: nextRevFolder)
                throw ReviewDeskFailure("iPhone에 게시하지 못했습니다: \(HostErrorText.message(for: error))")
            }
        }

        // 게시까지 끝났으므로 보관 창 밖의 이전 리비전·예전 평면 파일을 정리한다.
        Self.pruneRevisionStorage(itemFolder: itemFolder, currentRevision: nextRevision, snapshots: snapshots)

        deliveries[id]?.cancel()
        deliveries[id] = nil
        tokens.setToken(spec.callbackToken, for: id)
        reviews.removeAll { $0.id == id }
        reviews.insert(stored, at: 0)
        save()
        onNotify?(item)
        return stored
    }

    /// 봇이 철회한다. iPhone 목록에서 빠지고 답을 받지 않는다. 기록은 보관 기간 동안 남는다.
    public func withdraw(_ id: String) async throws(ReviewDeskFailure) {
        guard let index = reviews.firstIndex(where: { $0.id == id }) else { throw ReviewDeskFailure("검토 항목이 없습니다: \(id)") }
        deliveries[id]?.cancel()
        deliveries[id] = nil
        reviews[index].item.state = .withdrawn
        reviews[index].item.draft = nil
        reviews[index].item.updatedAt = RDTimestamp.string(now())
        save()
        await republish(reviews[index])
    }

    /// 마지막 답을 웹훅으로 다시 보낸다(시도 횟수를 처음부터 센다).
    public func redeliver(_ id: String) throws(ReviewDeskFailure) {
        guard let index = reviews.firstIndex(where: { $0.id == id }) else { throw ReviewDeskFailure("검토 항목이 없습니다: \(id)") }
        guard reviews[index].callbackUrl != nil else { throw ReviewDeskFailure("이 검토에는 callbackUrl이 없습니다.") }
        guard let decision = reviews[index].item.decision else { throw ReviewDeskFailure("아직 받은 답이 없습니다.") }
        reviews[index].item.delivery = ReviewDelivery(state: .pending)
        if let path = reviews[index].decisionFile { writeFile(index, ReviewDecisionDocument(item: reviews[index].item, decision: decision), path: path) }
        save()
        startDelivery(id)
    }

    /// 검토 id나 `itemId`로 찾는다.
    public func find(_ key: String) -> StoredReview? {
        reviews.first { $0.id == key } ?? reviews.first { $0.item.itemId == key }
    }

    /// `filter`: pending(대기·보류), held, done(승인·수정 요청), all. `bot`이 있으면 그 봇만.
    public func list(filter: String, bot: String) -> [StoredReview] {
        reviews.filter { stored in
            let state = stored.item.state
            let keep: Bool = switch filter {
            case "", "pending": state.isOpen
            case "held": state == .held
            case "done": state == .approved || state == .revisionRequested
            default: true
            }
            return keep && (bot.isEmpty || stored.item.sourceBot?.compare(bot, options: .caseInsensitive) == .orderedSame)
        }.sorted { ReviewItem.inboxOrder($0.item, $1.item) }
    }

    /// Mac 앱·상세 화면에서 첨부 파일 실제 경로를 얻는다(`revision`이 nil이면 현재 수정본).
    public func mediaURL(for stored: StoredReview, media: ReviewMedia, revision: Int? = nil) -> URL {
        let rev = revision ?? stored.item.revision
        let fileName = Self.mediaFileName(media.id, name: media.name)
        let revURL = Self.revisionFolder(in: paths.reviewsDir, id: stored.id, revision: rev).appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: revURL.path) || rev != stored.item.revision {
            return revURL
        }
        return paths.reviewsDir.appendingPathComponent(stored.id, isDirectory: true).appendingPathComponent(fileName)
    }

    /// Mac 앱에서 웹 번들을 안전하게 풀어 시작 HTML 경로를 준비한다(`RDPackaging`은 `MacHostKit` 안에서만 쓴다).
    public func webBundleRoot(for media: ReviewMedia) -> URL {
        paths.workDir.appendingPathComponent("web-bundles", isDirectory: true)
            .appendingPathComponent(media.sha256.lowercased(), isDirectory: true)
    }

    public func prepareWebBundle(for stored: StoredReview, media: ReviewMedia, revision: Int? = nil) async throws -> URL {
        let source = mediaURL(for: stored, media: media, revision: revision)
        guard let entryPoint = media.entryPoint else {
            return source
        }
        let destination = webBundleRoot(for: media)
        return try await Task.detached(priority: .userInitiated) {
            try ReviewWebBundleArchive.extractArchive(at: source, to: destination, expectedEntryPoint: entryPoint)
        }.value
    }

    // MARK: Mac 로컬 초안·결정 & 이벤트 수신

    /// Mac 앱에서 작성 중 초안을 저장한다. 공유 중이면 코어 락 아래에서 iPhone과 버전 충돌을 검사한다.
    @discardableResult
    public func saveDraftLocally(id: String, request: ReviewDraftRequest) async throws(ReviewDeskFailure) -> StoredReview {
        guard let initialIndex = reviews.firstIndex(where: { $0.id == id }) else {
            throw ReviewDeskFailure("검토 항목이 없습니다: \(id)", code: "review_not_found")
        }
        let updatedItem: ReviewItem
        if isActive {
            do {
                updatedItem = try await core.saveReviewDraftLocally(id: id, request: request, deviceName: localDeviceName)
            } catch let apiError as APIErrorBody {
                throw ReviewDeskFailure(apiError.error.message, code: apiError.error.code)
            } catch {
                throw ReviewDeskFailure(HostErrorText.message(for: error))
            }
        } else {
            let item = reviews[initialIndex].item
            guard item.state != .withdrawn else { throw ReviewDeskFailure("검토 항목이 없습니다: \(id)", code: "review_not_found") }
            guard request.revision == item.revision else { throw ReviewDeskFailure("새 수정본이 도착했습니다. 목록을 확인하세요.", code: "review_changed") }
            guard item.state.isOpen else { throw ReviewDeskFailure("이미 결정이 끝난 검토 항목입니다.", code: "review_closed") }
            if let problem = ReviewRules.validateDraft(request, for: item) {
                throw ReviewDeskFailure(problem, code: "bad_request")
            }
            let currentVersion = (item.draft?.revision == item.revision) ? (item.draft?.version ?? 0) : 0
            guard request.baseVersion == currentVersion else {
                throw ReviewDeskFailure("다른 기기에서 초안이 먼저 바뀌었습니다. 최신 내용을 불러옵니다.", code: "draft_conflict")
            }
            var next = item
            next.draft = ReviewDraft(
                revision: item.revision,
                version: currentVersion + 1,
                updatedAt: RDTimestamp.string(now()),
                updatedBy: localDeviceName,
                note: request.note.trimmingCharacters(in: .whitespacesAndNewlines),
                checklist: request.checklist,
                annotations: request.annotations,
                mediaDecisions: request.mediaDecisions,
                selections: request.selections
            )
            updatedItem = next
        }
        guard let index = reviews.firstIndex(where: { $0.id == id }) else {
            throw ReviewDeskFailure("검토 항목이 없습니다: \(id)", code: "review_not_found")
        }
        reviews[index].item = updatedItem
        save()
        return reviews[index]
    }

    /// Mac 앱에서 최종 결정을 내린다. 공유 중이면 코어 락 아래에서 iPhone 결정과 원자적으로 경쟁한다.
    @discardableResult
    public func decideLocally(id: String, request: ReviewDecisionRequest) async throws(ReviewDeskFailure) -> StoredReview {
        guard let initialIndex = reviews.firstIndex(where: { $0.id == id }) else {
            throw ReviewDeskFailure("검토 항목이 없습니다: \(id)", code: "review_not_found")
        }
        var macRequest = request
        if macRequest.via != .mac {
            macRequest.via = .mac
        }
        let alreadyRecorded = reviews[initialIndex].item.hasDecision(macRequest.decisionId)

        let decidedItem: ReviewItem
        if isActive {
            do {
                decidedItem = try await core.decideReviewLocally(id: id, request: macRequest, deviceName: localDeviceName)
            } catch let apiError as APIErrorBody {
                throw ReviewDeskFailure(apiError.error.message, code: apiError.error.code)
            } catch {
                throw ReviewDeskFailure(HostErrorText.message(for: error))
            }
        } else {
            let item = reviews[initialIndex].item
            guard item.state != .withdrawn else { throw ReviewDeskFailure("검토 항목이 없습니다: \(id)", code: "review_not_found") }
            if item.hasDecision(macRequest.decisionId) {
                return reviews[initialIndex]
            }
            guard macRequest.revision == item.revision else {
                throw ReviewDeskFailure("새 수정본이 도착했습니다. 목록을 확인하세요.", code: "review_changed")
            }
            guard item.state.isOpen else {
                throw ReviewDeskFailure("이미 결정이 끝난 검토 항목입니다.", code: "review_closed")
            }
            if let failure = ReviewRules.validateDecision(macRequest, for: item) {
                throw ReviewDeskFailure(failure.message, code: failure.code)
            }
            let resolved = ReviewRules.resolvedFeedback(for: macRequest, item: item)
            let checklist = (macRequest.checklist != nil || !resolved.checklist.isEmpty) ? resolved.checklist : nil
            let annotations = (macRequest.annotations != nil || !resolved.annotations.isEmpty) ? resolved.annotations : nil
            let mediaDecisions = (macRequest.mediaDecisions != nil || !resolved.mediaDecisions.isEmpty) ? resolved.mediaDecisions : nil
            let selections = (macRequest.selections != nil || !resolved.selections.isEmpty) ? resolved.selections : nil
            let stamp = RDTimestamp.string(now())
            let record = ReviewDecision(
                decision: macRequest.decision,
                note: resolved.note,
                revision: item.revision,
                decidedAt: stamp,
                deviceId: "mac",
                deviceName: localDeviceName,
                via: macRequest.via,
                decisionId: macRequest.decisionId,
                checklist: checklist,
                annotations: annotations,
                mediaDecisions: mediaDecisions,
                selections: selections
            )
            var next = item
            if let prev = next.decision { next.history.insert(prev, at: 0) }
            if next.history.count > ReviewItem.maxHistory {
                next.history.removeLast(next.history.count - ReviewItem.maxHistory)
            }
            next.decision = record
            next.state = macRequest.decision.resultingState
            next.updatedAt = stamp
            if macRequest.decision == .hold {
                let hasStructured = !resolved.note.isEmpty
                    || !resolved.checklist.isEmpty
                    || !resolved.annotations.isEmpty
                    || !resolved.mediaDecisions.isEmpty
                    || !resolved.selections.isEmpty
                if hasStructured {
                    let nextVersion = (next.draft?.revision == item.revision ? (next.draft?.version ?? 0) : 0) + 1
                    next.draft = ReviewDraft(
                        revision: item.revision,
                        version: nextVersion,
                        updatedAt: stamp,
                        updatedBy: localDeviceName,
                        note: resolved.note,
                        checklist: resolved.checklist,
                        annotations: resolved.annotations,
                        mediaDecisions: resolved.mediaDecisions,
                        selections: resolved.selections
                    )
                }
            } else {
                next.draft = nil
            }
            decidedItem = next
        }

        guard let index = reviews.firstIndex(where: { $0.id == id }) else {
            throw ReviewDeskFailure("검토 항목이 없습니다: \(id)", code: "review_not_found")
        }
        var updatedStored = reviews[index]
        updatedStored.item = decidedItem
        if !alreadyRecorded, let decision = decidedItem.decision, updatedStored.item.decision?.decisionId == macRequest.decisionId {
            updatedStored.item.delivery = updatedStored.callbackUrl == nil ? nil : ReviewDelivery(state: .pending)
            reviews[index] = updatedStored
            if let path = updatedStored.decisionFile {
                writeFile(index, ReviewDecisionDocument(item: updatedStored.item, decision: decision), path: path)
            }
            save()
            if isActive, let d = reviews[index].item.delivery {
                try? await core.updateReviewDelivery(id: id, delivery: d)
            }
            if reviews[index].callbackUrl != nil {
                startDelivery(id)
            }
        } else {
            reviews[index] = updatedStored
            save()
        }
        return reviews[index]
    }

    /// 코어의 `review-draft-updated` 이벤트. 버전이 더 새로우면 로컬 목록에 반영한다.
    public func receiveDraft(_ event: ReviewDraftUpdatedEvent) {
        guard let index = reviews.firstIndex(where: { $0.id == event.reviewId }) else { return }
        guard reviews[index].item.state.isOpen, reviews[index].item.revision == event.draft.revision else { return }
        if let existing = reviews[index].item.draft,
           existing.revision == event.draft.revision,
           existing.version >= event.draft.version {
            return
        }
        reviews[index].item.draft = event.draft
        save()
    }

    /// 코어의 `review-decided` 이벤트. 기록하고, 결정 파일을 쓰고, 웹훅을 보낸다.
    public func receive(_ event: ReviewDecidedEvent) {
        guard let index = reviews.firstIndex(where: { $0.id == event.reviewId }) else { return }
        guard !reviews[index].item.hasDecision(event.decisionId) else { return }
        let record = event.record
        var item = reviews[index].item
        let isCurrentRevision = (event.revision == item.revision)
        if isCurrentRevision {
            guard item.state.isOpen else { return }
            if let previous = item.decision { item.history.insert(previous, at: 0) }
            item.decision = record
            item.state = event.decision.resultingState
            item.updatedAt = event.decidedAt
            item.delivery = reviews[index].callbackUrl == nil ? nil : ReviewDelivery(state: .pending)
            if event.decision == .hold {
                let hasStructured = !record.note.isEmpty
                    || (record.checklist?.isEmpty == false)
                    || (record.annotations?.isEmpty == false)
                    || (record.mediaDecisions?.isEmpty == false)
                    || (record.selections?.isEmpty == false)
                if hasStructured {
                    let nextVersion = (item.draft?.revision == item.revision ? (item.draft?.version ?? 0) : 0) + 1
                    item.draft = ReviewDraft(
                        revision: item.revision,
                        version: nextVersion,
                        updatedAt: event.decidedAt,
                        updatedBy: event.deviceName,
                        note: record.note,
                        checklist: record.checklist ?? [],
                        annotations: record.annotations ?? [],
                        mediaDecisions: record.mediaDecisions ?? [],
                        selections: record.selections ?? [:]
                    )
                }
            } else {
                item.draft = nil
            }
        } else {
            // 그사이 새 수정본이 왔다: 기록만 남긴다.
            item.history.insert(record, at: 0)
        }
        if item.history.count > ReviewItem.maxHistory { item.history.removeLast(item.history.count - ReviewItem.maxHistory) }
        reviews[index].item = item
        if isCurrentRevision, let path = reviews[index].decisionFile {
            writeFile(index, ReviewDecisionDocument(item: item, decision: record), path: path)
        }
        save()
        let stored = reviews[index]
        if isCurrentRevision && stored.callbackUrl != nil { startDelivery(stored.id) }
    }

    private func writeFile(_ index: Int, _ document: ReviewDecisionDocument, path: String) {
        do {
            try ReviewWebhook.writeDecisionFile(document, to: path)
            reviews[index].fileError = nil
        } catch {
            reviews[index].fileError = String(localized: "결정 파일을 쓰지 못했습니다: \(HostErrorText.message(for: error))")
        }
    }

    // MARK: 웹훅

    private func startDelivery(_ id: String) {
        deliveries[id]?.cancel()
        deliveries[id] = Task { [weak self] in await self?.runDelivery(id) }
    }

    /// 다 보낼 때까지(또는 여섯 번 실패할 때까지) 기다렸다 보낸다.
    public func waitForDeliveries() async {
        while let task = deliveries.values.first(where: { !$0.isCancelled }) {
            await task.value
            deliveries = deliveries.filter { !$0.value.isCancelled && $0.value != task }
        }
    }

    private func runDelivery(_ id: String) async {
        defer { if deliveries[id]?.isCancelled == false { deliveries[id] = nil } }
        while !Task.isCancelled {
            guard let stored = reviews.first(where: { $0.id == id }), let decision = stored.item.decision,
                  let raw = stored.callbackUrl, let url = URL(string: raw), let delivery = stored.item.delivery, delivery.state == .pending else { return }
            guard let wait = ReviewWebhook.delay(afterAttempts: delivery.attempts) else { return }
            if wait > 0 {
                do { try await sleep(wait) } catch { return }
            }
            guard !Task.isCancelled, let fresh = reviews.first(where: { $0.id == id }), fresh.item.decision?.decisionId == decision.decisionId else { return }
            let request = ReviewWebhook.request(url: url, document: ReviewDecisionDocument(item: fresh.item, decision: decision),
                                                token: stored.hasCallbackToken ? tokens.token(for: id) : nil)
            var failure: String?
            do {
                let status = try await transport.post(request)
                if !(200..<300).contains(status) { failure = ReviewWebhook.failureText(status: status) }
            } catch {
                failure = ReviewWebhook.failureText(error)
            }
            guard !Task.isCancelled, let index = reviews.firstIndex(where: { $0.id == id }),
                  reviews[index].item.decision?.decisionId == decision.decisionId else { return }
            var next = reviews[index].item.delivery ?? ReviewDelivery(state: .pending)
            next.attempts += 1
            next.at = RDTimestamp.string(now())
            next.lastError = failure
            next.state = failure == nil ? .delivered : (next.attempts >= ReviewWebhook.maxAttempts ? .failed : .pending)
            reviews[index].item.delivery = next
            save()
            if isActive {
                try? await core.updateReviewDelivery(id: id, delivery: next)
            }
            if next.state != .pending { return }
        }
    }

    // MARK: 정리

    /// 닫힌 항목 중 14일이 지난 것과 100개를 넘는 오래된 것을 지운다.
    public func purge() {
        let current = now()
        let closed = reviews.filter { !$0.item.state.isOpen }.sorted { ($0.item.updatedAtDate ?? .distantPast) > ($1.item.updatedAtDate ?? .distantPast) }
        var remove = Set(closed.filter { current.timeIntervalSince($0.item.updatedAtDate ?? .distantPast) > Self.closedRetention }.map(\.id))
        remove.formUnion(closed.dropFirst(Self.maxClosed).map(\.id))
        guard !remove.isEmpty else { return }
        for id in remove {
            deliveries[id]?.cancel()
            deliveries[id] = nil
            tokens.setToken(nil, for: id)
            try? FileManager.default.removeItem(at: paths.reviewsDir.appendingPathComponent(id, isDirectory: true))
            if isActive { Task { [core] in try? await core.unpublishReview(id: id) } }
        }
        reviews.removeAll { remove.contains($0.id) }
        save()
    }

    // MARK: 도움

    private func republish(_ stored: StoredReview) async {
        guard isActive else { return }
        do { try await core.publishReview(request(stored)) }
        catch { lastError = String(localized: "검토 항목을 iPhone에 다시 게시하지 못했습니다: \(HostErrorText.message(for: error))") }
    }

    func request(_ stored: StoredReview) -> ReviewPublishRequest {
        let fm = FileManager.default
        var pathsMap: [String: String] = [:]
        for media in stored.item.media {
            pathsMap[media.id] = mediaURL(for: stored, media: media).path
        }
        var revPathsMap: [String: String] = [:]
        for snap in stored.item.revisions {
            let available = Set(snap.availableMediaIds)
            for media in snap.media where available.contains(media.id) {
                let candidate = mediaURL(for: stored, media: media, revision: snap.revision).path
                if fm.fileExists(atPath: candidate) {
                    revPathsMap["\(snap.revision)/\(media.id)"] = candidate
                }
            }
        }
        return ReviewPublishRequest(item: stored.item, mediaPaths: pathsMap, revisionMediaPaths: revPathsMap)
    }

    nonisolated static func revisionFolder(in reviewsDir: URL, id: String, revision: Int) -> URL {
        reviewsDir.appendingPathComponent(id, isDirectory: true)
            .appendingPathComponent("rev-\(revision)", isDirectory: true)
    }

    private nonisolated static func ensureLegacyFilesInRevisionFolder(itemFolder: URL, oldItem: ReviewItem) {
        let fm = FileManager.default
        let oldRevFolder = itemFolder.appendingPathComponent("rev-\(oldItem.revision)", isDirectory: true)
        for media in oldItem.media {
            let fileName = mediaFileName(media.id, name: media.name)
            let target = oldRevFolder.appendingPathComponent(fileName)
            if fm.fileExists(atPath: target.path) { continue }
            let legacy = itemFolder.appendingPathComponent(fileName)
            guard fm.fileExists(atPath: legacy.path) else { continue }
            try? fm.createDirectory(at: oldRevFolder, withIntermediateDirectories: true)
            try? fm.copyItem(at: legacy, to: target)
        }
    }

    private nonisolated static func buildRevisionSnapshots(existing: ReviewItem?, itemFolder: URL) -> [ReviewRevisionSnapshot] {
        guard let existing else { return [] }
        let fm = FileManager.default
        let latestSnap = ReviewRevisionSnapshot(
            revision: existing.revision,
            updatedAt: existing.updatedAt,
            title: existing.title,
            summary: existing.summary,
            metadata: existing.metadata,
            media: existing.media,
            availableMediaIds: existing.media.map(\.id),
            decision: existing.decision
        )
        var combined = [latestSnap] + existing.revisions
        if combined.count > ReviewRules.maxRevisions {
            combined.removeLast(combined.count - ReviewRules.maxRevisions)
        }
        for i in combined.indices {
            let snap = combined[i]
            let revFolder = itemFolder.appendingPathComponent("rev-\(snap.revision)", isDirectory: true)
            let keepAll = (i == 0)
            combined[i].availableMediaIds = snap.media.compactMap { media in
                guard keepAll || media.isTextDiffable else { return nil }
                let path = revFolder.appendingPathComponent(mediaFileName(media.id, name: media.name)).path
                return fm.fileExists(atPath: path) ? media.id : nil
            }
        }
        return combined
    }

    private nonisolated static func pruneRevisionStorage(
        itemFolder: URL,
        currentRevision: Int,
        snapshots: [ReviewRevisionSnapshot]
    ) {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: itemFolder, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        var keptPerFolder: [String: Set<String>] = ["rev-\(currentRevision)": []]
        for snap in snapshots where !snap.availableMediaIds.isEmpty {
            let keptIDs = Set(snap.availableMediaIds)
            let names = Set(snap.media.filter { keptIDs.contains($0.id) }.map { mediaFileName($0.id, name: $0.name) })
            if !names.isEmpty {
                keptPerFolder["rev-\(snap.revision)"] = names
            }
        }
        for child in children {
            let name = child.lastPathComponent
            let isDir = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir, name == "rev-\(currentRevision)" {
                continue
            }
            if isDir, let allowedNames = keptPerFolder[name] {
                if let files = try? fm.contentsOfDirectory(at: child, includingPropertiesForKeys: nil) {
                    for file in files where !allowedNames.contains(file.lastPathComponent) {
                        try? fm.removeItem(at: file)
                    }
                }
            } else {
                // 보관 범위를 벗어난 리비전 폴더나 구버전 루트 파일은 지운다.
                try? fm.removeItem(at: child)
            }
        }
    }

    /// 작업 폴더에 만든 미디어 사본과 원래 경로(미디어 id → 경로).
    struct StagedMedia: Sendable {
        var media: [ReviewMedia]
        var sources: [String: String]
    }

    /// 미디어를 `work`에 복사하고 크기와 해시를 잰다. 파일 입출력만 하고 상태를 건드리지 않아 메인 액터 밖에서 부른다.
    nonisolated static func stage(_ entries: [ReviewSpec.Media], into work: URL) throws(ReviewDeskFailure) -> StagedMedia {
        let fm = FileManager.default
        var staged = StagedMedia(media: [], sources: [:])
        var totalBytes: Int64 = 0
        do {
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            for (index, entry) in entries.enumerated() {
                let mediaID = entry.id ?? "m\(index + 1)"
                let source = URL(fileURLWithPath: entry.path).resolvingSymlinksInPath()
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: source.path, isDirectory: &isDir) else {
                    throw ReviewDeskFailure("파일을 찾을 수 없습니다: \(entry.path)")
                }

                if isDir.boolValue {
                    guard entry.role == .primary else {
                        throw ReviewDeskFailure("폴더 웹 번들은 primary 역할만 쓸 수 있습니다: \(entry.path)")
                    }
                    guard entry.forMedia == nil else {
                        throw ReviewDeskFailure("폴더 웹 번들에는 forMedia를 지정할 수 없습니다: \(entry.path)")
                    }
                    let rawName = ResourceLibrary.safeName(entry.displayName ?? source.lastPathComponent)
                    let bundleName = rawName.lowercased().hasSuffix(".zip") ? rawName : rawName + ".zip"
                    let zipCopy = work.appendingPathComponent(mediaFileName(mediaID, name: bundleName))
                    let packed: (entryPoint: String, filePaths: [String], totalBytes: Int64)
                    do {
                        packed = try ReviewWebBundleArchive.packFolder(at: source, to: zipCopy, entryPoint: entry.entryPoint)
                    } catch {
                        throw ReviewDeskFailure("웹 번들을 묶지 못했습니다(\(entry.path)): \(HostErrorText.message(for: error))")
                    }
                    let (size, sha) = try ResourceLibrary.hash(zipCopy)
                    guard size <= ReviewRules.maxMediaBytes else {
                        throw ReviewDeskFailure("웹 번들 압축 크기가 2GiB를 넘습니다: \(bundleName)")
                    }
                    totalBytes += size
                    guard totalBytes <= ReviewRules.maxTotalMediaBytes else {
                        throw ReviewDeskFailure("미디어는 모두 합쳐 6GiB 이하여야 합니다.")
                    }
                    staged.media.append(ReviewMedia(
                        id: mediaID,
                        kind: .webBundle,
                        role: entry.role,
                        name: bundleName,
                        contentType: "application/zip",
                        size: size,
                        sha256: sha,
                        label: entry.label,
                        entryPoint: packed.entryPoint
                    ))
                    staged.sources[mediaID] = entry.path
                } else {
                    let values = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                    guard values?.isRegularFile == true else {
                        throw ReviewDeskFailure("파일을 찾을 수 없습니다: \(entry.path)")
                    }
                    let resolvedName = ResourceLibrary.safeName(entry.displayName ?? source.lastPathComponent)
                    let preSize = Int64(values?.fileSize ?? 0)
                    let isZipBundle: Bool
                    let kind: ReviewMediaKind
                    let contentType: String
                    var normalizedEntryPoint: String? = nil

                    if let explicitEntry = entry.entryPoint {
                        let ext = (resolvedName as NSString).pathExtension.lowercased()
                        guard ext == "zip" else {
                            throw ReviewDeskFailure("entryPoint는 폴더 또는 .zip 웹 번들에서만 쓸 수 있습니다: \(resolvedName)")
                        }
                        isZipBundle = true
                        kind = .webBundle
                        contentType = "application/zip"
                        do {
                            normalizedEntryPoint = try ReviewWebBundleArchive.normalizedEntryPoint(explicitEntry)
                        } catch {
                            throw ReviewDeskFailure("웹 번들 entryPoint가 올바르지 않습니다: \(explicitEntry)")
                        }
                    } else {
                        isZipBundle = false
                        guard let type = ReviewRules.mediaType(forName: resolvedName, allowGeneric: true) else {
                            throw ReviewDeskFailure("지원하지 않는 파일 이름입니다: \(entry.path)")
                        }
                        kind = type.kind
                        contentType = type.contentType
                    }

                    guard preSize <= ReviewRules.maxMediaBytes else {
                        throw ReviewDeskFailure("첨부 파일 하나는 2GiB 이하여야 합니다: \(resolvedName)")
                    }
                    if entry.role == .thumbnail {
                        guard kind == .image else { throw ReviewDeskFailure("thumbnail은 이미지여야 합니다: \(resolvedName)") }
                        guard preSize <= ReviewRules.maxThumbnailBytes else {
                            throw ReviewDeskFailure("thumbnail은 5MiB 이하여야 합니다: \(resolvedName)")
                        }
                    }
                    if kind == .subtitle {
                        guard preSize <= ReviewRules.maxSubtitleBytes else {
                            throw ReviewDeskFailure("자막은 2MiB 이하여야 합니다: \(resolvedName)")
                        }
                    }
                    totalBytes += preSize
                    guard totalBytes <= ReviewRules.maxTotalMediaBytes else {
                        throw ReviewDeskFailure("미디어는 모두 합쳐 6GiB 이하여야 합니다.")
                    }

                    let copy = work.appendingPathComponent(mediaFileName(mediaID, name: resolvedName))
                    try fm.copyItem(at: source, to: copy)
                    if isZipBundle, let ep = normalizedEntryPoint {
                        do {
                            let reader = try ZipReader(url: copy)
                            var found = false
                            var fileCount = 0
                            var totalUncompressed: UInt64 = 0
                            var seenLower: Set<String> = []
                            for z in reader.entries {
                                if z.isSymlink {
                                    throw ReviewDeskFailure("웹 번들에서 심볼릭 링크는 허용되지 않습니다: \(z.name)")
                                }
                                let comps = try ZipReader.safeComponents(z.name)
                                guard !comps.isEmpty else { continue }
                                let norm = comps.joined(separator: "/")
                                guard seenLower.insert(norm.lowercased()).inserted else {
                                    throw ReviewDeskFailure("웹 번들에 대소문자만 다른 경로가 겹칩니다: \(norm)")
                                }
                                if !z.isDirectory {
                                    fileCount += 1
                                    guard fileCount <= ReviewWebBundleArchive.maxFiles else {
                                        throw ReviewDeskFailure("웹 번들 파일이 \(ReviewWebBundleArchive.maxFiles)개를 넘습니다.")
                                    }
                                    totalUncompressed += z.uncompressedSize
                                    guard totalUncompressed <= UInt64(ReviewWebBundleArchive.maxUncompressedBytes) else {
                                        throw ReviewDeskFailure("웹 번들 전체 크기가 제한(100MB)을 넘습니다.")
                                    }
                                    if norm == ep { found = true }
                                }
                            }
                            guard found else {
                                throw ReviewDeskFailure("웹 번들 시작 HTML을 아카이브에서 찾지 못했습니다: \(ep)")
                            }
                        } catch let f as ReviewDeskFailure {
                            throw f
                        } catch {
                            throw ReviewDeskFailure("웹 번들 ZIP을 읽지 못했습니다: \(HostErrorText.message(for: error))")
                        }
                    }
                    let (size, sha) = try ResourceLibrary.hash(copy)
                    staged.media.append(ReviewMedia(
                        id: mediaID,
                        kind: kind,
                        role: entry.role,
                        name: resolvedName,
                        contentType: contentType,
                        size: size,
                        sha256: sha,
                        label: entry.label,
                        forMedia: entry.forMedia,
                        entryPoint: normalizedEntryPoint
                    ))
                    staged.sources[mediaID] = entry.path
                }
            }
        } catch let failure as ReviewDeskFailure {
            throw failure
        } catch {
            throw ReviewDeskFailure("미디어를 복사하지 못했습니다: \(HostErrorText.message(for: error))")
        }
        return staged
    }

    private func acquireRegistration() async {
        guard registering else { registering = true; return }
        await withCheckedContinuation { registrationWaiters.append($0) }
    }

    private func releaseRegistration() {
        if registrationWaiters.isEmpty { registering = false } else { registrationWaiters.removeFirst().resume() }
    }

    private func save() {
        do { try file.save(reviews) }
        catch { lastError = String(localized: "검토 목록을 저장하지 못했습니다: \(HostErrorText.message(for: error))") }
    }

    nonisolated static func mediaFileName(_ id: String, name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        return ext.isEmpty ? id : id + "." + ext
    }

    static func randomID() -> String {
        "rv_" + (0..<6).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
    }

    /// 등록 내용의 형식 검사(파일을 읽기 전).
    static func validate(_ spec: ReviewSpec) throws(ReviewDeskFailure) {
        guard ReviewRules.isValidTitle(spec.title) else { throw ReviewDeskFailure("title은 1~200바이트이고 제어 문자가 없어야 합니다.") }
        if let summary = spec.summary, !ReviewRules.isValidSummary(summary) { throw ReviewDeskFailure("summary는 8KiB 이하여야 합니다.") }
        if let url = spec.reviewUrl, !ReviewRules.isValidReviewURL(url) { throw ReviewDeskFailure("reviewUrl은 https 주소여야 합니다(8KiB 이하).") }
        if let itemId = spec.itemId, !ReviewRules.isValidItemID(itemId) {
            throw ReviewDeskFailure("itemId는 영문자·숫자·.·_·:·- 128바이트 이하여야 합니다.")
        }
        if let bot = spec.sourceBot, !ReviewRules.isValidSourceBot(bot) { throw ReviewDeskFailure("sourceBot은 64바이트 이하여야 합니다.") }
        guard ReviewRules.isValidMetadata(spec.metadata) else {
            throw ReviewDeskFailure("metadata는 \(ReviewRules.maxMetadata)개까지, key는 64바이트, value는 1KiB 이하여야 합니다.")
        }
        if let callback = spec.callbackUrl, !ReviewRules.isLoopbackCallback(callback) {
            throw ReviewDeskFailure("callbackUrl은 이 Mac의 주소(127.0.0.1, ::1, localhost)만 받습니다.")
        }
        if let path = spec.decisionFile {
            var isDirectory: ObjCBool = false
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
            guard path.hasPrefix("/"), !path.hasSuffix("/"), FileManager.default.fileExists(atPath: parent, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw ReviewDeskFailure("decisionFile은 있는 폴더 안의 절대 경로여야 합니다: \(path)")
            }
        }
        guard spec.media.count <= ReviewRules.maxMedia else { throw ReviewDeskFailure("미디어는 \(ReviewRules.maxMedia)개까지 붙일 수 있습니다.") }
        guard spec.checklist.count <= ReviewRules.maxChecklistItems else {
            throw ReviewDeskFailure("체크리스트는 \(ReviewRules.maxChecklistItems)개까지 둘 수 있습니다.")
        }
        guard spec.optionGroups.count <= ReviewRules.maxOptionGroups else {
            throw ReviewDeskFailure("선택 그룹은 \(ReviewRules.maxOptionGroups)개까지 둘 수 있습니다.")
        }
        var assignedIDs: Set<String> = []
        for (index, entry) in spec.media.enumerated() {
            guard entry.path.hasPrefix("/") else { throw ReviewDeskFailure("미디어 경로는 절대 경로여야 합니다: \(entry.path)") }
            let resolvedID = entry.id ?? "m\(index + 1)"
            if let id = entry.id, !ReviewRules.isValidMediaID(id) {
                throw ReviewDeskFailure("미디어 id는 영문자·숫자·_·- 32바이트 이하여야 합니다: \(id)")
            }
            guard assignedIDs.insert(resolvedID).inserted else {
                throw ReviewDeskFailure("미디어 id가 겹칩니다: \(resolvedID)")
            }
            if let label = entry.label, !ReviewRules.isValidLabel(label) { throw ReviewDeskFailure("label은 64바이트 이하여야 합니다.") }
            if let displayName = entry.displayName, !ReviewRules.isValidMediaName(displayName) {
                throw ReviewDeskFailure("displayName이 올바르지 않습니다: \(displayName)")
            }
            if let entryPoint = entry.entryPoint, !ReviewRules.isValidEntryPoint(entryPoint) {
                throw ReviewDeskFailure("entryPoint는 안전한 상대 HTML 경로여야 합니다: \(entryPoint)")
            }
        }
        guard spec.reviewUrl != nil || !spec.media.isEmpty else { throw ReviewDeskFailure("reviewUrl이나 media가 하나 이상 있어야 합니다.") }
    }

    /// 코어와 같은 규칙으로 본 문제. 없으면 nil.
    static func problem(_ item: ReviewItem) -> String? {
        ReviewRules.validateItem(item)
    }
}
