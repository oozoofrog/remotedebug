import Foundation
import Observation
import RDModels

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
    public var message: String
    public init(_ message: String) { self.message = message }
}

/// 검토 요청(docs/protocol-addenda.md U.8). 봇의 등록을 받아 저장·게시하고, iPhone의 답을 결정 파일과 웹훅으로 봇에 넘긴다.
///
/// 미디어는 `Published/Reviews/<id>/`에 사본으로 두고 목록은 `reviews.json`에 저장한다. 공유 중(`activate` 뒤)이면 바로 코어에 반영하고,
/// 공유를 시작할 때 저장된 항목을 모두 다시 게시한다. 닫힌 항목은 14일 뒤, 또는 100개를 넘으면 오래된 것부터 지운다.
/// 대기·보류 항목은 저절로 지우지 않는다.
@MainActor
@Observable
public final class ReviewDesk {
    public static let closedRetention: TimeInterval = 14 * 24 * 3600
    public static let maxClosed = 100
    public static let maxSpecBytes = 64 << 10

    public private(set) var reviews: [StoredReview] = []
    /// 마지막 실패 안내(Mac 화면).
    public private(set) var lastError: String?
    /// 등록되거나 새 수정본이 왔다. Mac 앱이 iPhone에 알림을 보낸다.
    @ObservationIgnored public var onNotify: (@MainActor (ReviewItem) -> Void)?

    @ObservationIgnored private let paths: HostPaths
    @ObservationIgnored private let core: any HostCore
    @ObservationIgnored private let tokens: any ReviewTokenStoring
    @ObservationIgnored private let transport: any ReviewWebhookTransport
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let sleep: @Sendable (TimeInterval) async throws -> Void
    @ObservationIgnored private let file: JSONFile<[StoredReview]>
    @ObservationIgnored private var isActive = false
    @ObservationIgnored private var deliveries: [String: Task<Void, Never>] = [:]

    public init(paths: HostPaths, core: any HostCore, tokens: any ReviewTokenStoring = KeychainReviewTokenStore(),
                transport: any ReviewWebhookTransport = URLSessionReviewWebhookTransport(),
                now: @escaping @Sendable () -> Date = { Date() },
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.paths = paths
        self.core = core
        self.tokens = tokens
        self.transport = transport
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

    /// 공유를 시작했다. 저장된 항목을 모두 코어에 게시하고 실패한 항목 id를 돌려준다.
    @discardableResult
    public func activate() async -> [String] {
        isActive = true
        var failed: [String] = []
        for stored in reviews {
            do { try await core.publishReview(request(stored)) } catch { failed.append(stored.id) }
        }
        return failed
    }

    public func deactivate() { isActive = false }

    // MARK: 등록

    /// 봇의 등록 내용을 받는다. 같은 봇의 같은 `itemId`면 새 수정본으로 바꾸고 대기로 되돌린다.
    @discardableResult
    public func register(_ spec: ReviewSpec, project: ResourceProject?) async throws(ReviewDeskFailure) -> StoredReview {
        try Self.validate(spec)
        let fm = FileManager.default
        let id = spec.itemId.map { ReviewRules.makeID(sourceBot: spec.sourceBot ?? "", itemId: $0) } ?? Self.randomID()
        let existing = reviews.first { $0.id == id }
        purge()
        if existing == nil && reviews.count >= ReviewRules.maxReviews {
            throw ReviewDeskFailure("검토 항목이 \(ReviewRules.maxReviews)개라 더 넣을 수 없습니다. 끝난 항목을 철회하세요.")
        }
        // 미디어를 작업 폴더에 복사하고 해시를 잰다.
        let work = paths.workDir.appendingPathComponent("review-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        var media: [ReviewMedia] = []
        var sources: [String: String] = [:]
        do {
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            for (index, entry) in spec.media.enumerated() {
                let mediaID = entry.id ?? "m\(index + 1)"
                let source = URL(fileURLWithPath: entry.path).resolvingSymlinksInPath()
                let name = ResourceLibrary.safeName(source.lastPathComponent)
                guard let type = ReviewRules.mediaType(forName: name) else {
                    throw ReviewDeskFailure("받지 않는 파일 종류입니다(mp4, mov, m4v, png, jpg, heic, gif, webp, vtt): \(entry.path)")
                }
                let values = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values?.isRegularFile == true else { throw ReviewDeskFailure("파일을 찾을 수 없습니다: \(entry.path)") }
                let copy = work.appendingPathComponent(Self.mediaFileName(mediaID, name: name))
                try fm.copyItem(at: source, to: copy)
                let (size, sha) = try ResourceLibrary.hash(copy)
                media.append(ReviewMedia(id: mediaID, kind: type.kind, role: entry.role, name: name, contentType: type.contentType,
                                         size: size, sha256: sha, label: entry.label, forMedia: entry.forMedia))
                sources[mediaID] = entry.path
            }
        } catch let failure as ReviewDeskFailure {
            throw failure
        } catch {
            throw ReviewDeskFailure("미디어를 복사하지 못했습니다: \(HostErrorText.message(for: error))")
        }
        let stamp = RDTimestamp.string(now())
        var item = ReviewItem(id: id, itemId: spec.itemId, sourceBot: spec.sourceBot, title: spec.title.trimmingCharacters(in: .whitespacesAndNewlines),
                              summary: spec.summary, reviewUrl: spec.reviewUrl, metadata: spec.metadata, project: project,
                              revision: (existing?.item.revision ?? 0) + 1, state: .pending, createdAt: existing?.item.createdAt ?? stamp,
                              updatedAt: stamp, media: media, decision: nil, history: [],
                              delivery: spec.callbackUrl == nil ? nil : ReviewDelivery(state: .pending))
        if let old = existing?.item {
            item.history = (old.decision.map { [$0] } ?? []) + old.history
            if item.history.count > ReviewItem.maxHistory { item.history.removeLast(item.history.count - ReviewItem.maxHistory) }
        }
        // 코어가 받는 모양인지 먼저 본다(같은 규칙).
        if let problem = Self.problem(item) { throw ReviewDeskFailure(problem) }
        // 사본을 제자리로 옮긴다. 이전 수정본의 사본은 지운다.
        let folder = paths.reviewsDir.appendingPathComponent(id, isDirectory: true)
        do {
            try fm.createDirectory(at: paths.reviewsDir, withIntermediateDirectories: true)
            try? fm.removeItem(at: folder)
            try fm.moveItem(at: work, to: folder)
        } catch {
            throw ReviewDeskFailure("미디어 사본을 저장하지 못했습니다: \(HostErrorText.message(for: error))")
        }
        let stored = StoredReview(item: item, callbackUrl: spec.callbackUrl, decisionFile: spec.decisionFile,
                                  hasCallbackToken: spec.callbackToken?.isEmpty == false, mediaSources: sources)
        if isActive {
            do { try await core.publishReview(request(stored)) }
            catch { throw ReviewDeskFailure("iPhone에 게시하지 못했습니다: \(HostErrorText.message(for: error))") }
        }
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

    // MARK: 답

    /// 코어의 `review-decided` 이벤트. 기록하고, 결정 파일을 쓰고, 웹훅을 보낸다.
    public func receive(_ event: ReviewDecidedEvent) {
        guard let index = reviews.firstIndex(where: { $0.id == event.reviewId }) else { return }
        guard !reviews[index].item.hasDecision(event.decisionId) else { return }
        let record = event.record
        var item = reviews[index].item
        if event.revision == item.revision {
            if let previous = item.decision { item.history.insert(previous, at: 0) }
            item.decision = record
            item.state = event.decision.resultingState
            item.updatedAt = event.decidedAt
            item.delivery = reviews[index].callbackUrl == nil ? nil : ReviewDelivery(state: .pending)
        } else {
            // 그사이 새 수정본이 왔다: 기록만 남긴다.
            item.history.insert(record, at: 0)
        }
        if item.history.count > ReviewItem.maxHistory { item.history.removeLast(item.history.count - ReviewItem.maxHistory) }
        reviews[index].item = item
        let current = event.revision == item.revision
        if current, let path = reviews[index].decisionFile { writeFile(index, ReviewDecisionDocument(item: item, decision: record), path: path) }
        save()
        let stored = reviews[index]
        Task { await republish(stored) }
        if current && stored.callbackUrl != nil { startDelivery(stored.id) }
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
            await republish(reviews[index])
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
        let folder = paths.reviewsDir.appendingPathComponent(stored.id, isDirectory: true)
        var paths: [String: String] = [:]
        for media in stored.item.media { paths[media.id] = folder.appendingPathComponent(Self.mediaFileName(media.id, name: media.name)).path }
        return ReviewPublishRequest(item: stored.item, mediaPaths: paths)
    }

    private func save() {
        do { try file.save(reviews) }
        catch { lastError = String(localized: "검토 목록을 저장하지 못했습니다: \(HostErrorText.message(for: error))") }
    }

    static func mediaFileName(_ id: String, name: String) -> String {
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
        for entry in spec.media {
            guard entry.path.hasPrefix("/") else { throw ReviewDeskFailure("미디어 경로는 절대 경로여야 합니다: \(entry.path)") }
            if let id = entry.id, !ReviewRules.isValidMediaID(id) { throw ReviewDeskFailure("미디어 id는 영문자·숫자·_·- 32바이트 이하여야 합니다: \(id)") }
            if let label = entry.label, !ReviewRules.isValidLabel(label) { throw ReviewDeskFailure("label은 64바이트 이하여야 합니다.") }
        }
        guard spec.reviewUrl != nil || !spec.media.isEmpty else { throw ReviewDeskFailure("reviewUrl이나 media가 하나 이상 있어야 합니다.") }
    }

    /// 코어와 같은 규칙으로 본 문제. 없으면 nil.
    static func problem(_ item: ReviewItem) -> String? {
        guard Set(item.media.map(\.id)).count == item.media.count else { return "미디어 id가 겹칩니다." }
        let videos = Set(item.videos.map(\.id))
        var total: Int64 = 0
        for media in item.media {
            if media.size > ReviewRules.maxMediaBytes { return "미디어 하나는 2GiB 이하여야 합니다: \(media.name)" }
            if media.role == .thumbnail && media.kind != .image { return "thumbnail은 이미지여야 합니다: \(media.name)" }
            if media.role == .thumbnail && media.size > ReviewRules.maxThumbnailBytes { return "thumbnail은 5MiB 이하여야 합니다: \(media.name)" }
            if media.kind == .subtitle && media.size > ReviewRules.maxSubtitleBytes { return "자막은 2MiB 이하여야 합니다: \(media.name)" }
            if let target = media.forMedia, media.kind != .subtitle || !videos.contains(target) {
                return "forMedia는 자막이 붙는 동영상의 미디어 id여야 합니다: \(target)"
            }
            total += media.size
        }
        if total > ReviewRules.maxTotalMediaBytes { return "미디어는 모두 합쳐 6GiB 이하여야 합니다." }
        if item.reviewUrl == nil && item.videos.isEmpty && item.images.isEmpty { return "reviewUrl이나 동영상·이미지가 하나 이상 있어야 합니다." }
        return nil
    }
}
