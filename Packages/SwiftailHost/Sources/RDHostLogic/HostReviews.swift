import Foundation
import RDModels

// 검토 요청(docs/protocol-addenda.md U). 호스트 로직은 Mac 앱이 넘긴 항목을 메모리에 두고 iPhone의 답을 받아 이벤트로 넘긴다.
// 저장, 결정 파일, 웹훅, 알림은 Mac 앱이 한다.
extension HostLogic {
    struct Review {
        var item: ReviewItem
        /// 미디어 id → `.rd-snapshots` 안의 사본.
        var files: [String: Snapshot]
    }

    struct ReviewList: Encodable { var reviews: [ReviewItem] }
    struct ReviewEnvelope: Encodable { var review: ReviewItem }

    /// 검토 항목을 게시한다. 같은 id면 바꾼다. 미디어는 `publishDir` 안의 파일이어야 하고 사본을 만들어 크기·SHA-256을 확인한다.
    /// 같은 id·같은 SHA-256의 사본이 이미 있으면 다시 복사하지 않는다.
    @discardableResult
    public func publishReview(_ request: ReviewPublishRequest) throws -> String {
        let item = request.item
        try Self.validateReview(item)
        let existing = locked { reviews[item.id] }
        var temporaries: [String: String] = [:]
        defer { for path in temporaries.values { try? FileManager.default.removeItem(atPath: path) } }
        var reused: [String: Snapshot] = [:]
        for media in item.media {
            if let old = existing?.item.media.first(where: { $0.id == media.id }), old.sha256 == media.sha256.lowercased(), old.size == media.size,
               let file = existing?.files[media.id], file.unchanged(checkTime: false) {
                reused[media.id] = file
                continue
            }
            guard let path = request.mediaPaths[media.id] else { throw HostErrors.make("bad_request", "미디어 경로가 없습니다: " + media.id) }
            let source = try resolveFile(path)
            let temporary: String
            do { temporary = try snapshot(source) }
            catch { throw HostErrors.make("internal", "미디어 사본을 만들지 못했습니다.") }
            temporaries[media.id] = temporary
            let file: Snapshot, sum: String
            do { file = try Snapshot(path: temporary); sum = try file.hash() }
            catch { throw HostErrors.make("internal", "미디어를 읽지 못했습니다.") }
            guard UInt64(media.size) == file.size, media.sha256.lowercased() == sum else {
                throw HostErrors.make("hash_mismatch", "미디어 크기 또는 SHA-256이 설명과 다릅니다: " + media.id)
            }
        }
        var stored = item
        stored.media = item.media.map { var m = $0; m.sha256 = m.sha256.lowercased(); return m }
        return try locked {
            guard !closed else { throw HostErrors.make("not_running", "노드가 종료되었습니다.") }
            let previous = reviews[item.id]
            if previous == nil && reviews.count >= ReviewRules.maxReviews {
                throw HostErrors.make("bad_request", "검토 항목은 \(ReviewRules.maxReviews)개까지 둘 수 있습니다.")
            }
            var files = reused
            for (mediaID, temporary) in temporaries {
                let final = snapshotDirectory + "/" + item.id + "-" + mediaID + "-" + HostIDs.newID("") + ".rv"
                do {
                    try FileManager.default.moveItem(atPath: temporary, toPath: final)
                    files[mediaID] = try Snapshot(path: final)
                } catch { throw HostErrors.make("internal", "미디어 사본을 저장하지 못했습니다.") }
                temporaries.removeValue(forKey: mediaID)
            }
            let kept = Set(files.values.map(\.path))
            for file in (previous?.files ?? [:]).values where !kept.contains(file.path) {
                try? FileManager.default.removeItem(atPath: file.path)
            }
            reviews[item.id] = Review(item: stored, files: files)
            return item.id
        }
    }

    /// JSON 입력 접점(`ReviewPublishRequest`의 JSON).
    @discardableResult
    public func publishReview(json data: Data) throws -> String {
        let request: ReviewPublishRequest
        do { request = try JSONDecoder().decode(ReviewPublishRequest.self, from: data) }
        catch { throw HostErrors.make("bad_request", "검토 JSON을 읽지 못했습니다.") }
        return try publishReview(request)
    }

    public func unpublishReview(id: String) throws {
        try locked {
            guard let review = reviews.removeValue(forKey: id) else { throw HostErrors.make("review_not_found") }
            for file in review.files.values { try? FileManager.default.removeItem(atPath: file.path) }
        }
    }

    /// 지금 게시된 검토 항목(시험과 Mac 앱 확인용).
    public func reviewItems() -> [ReviewItem] { locked { reviews.values.map(\.item).sorted(by: ReviewItem.inboxOrder) } }

    static func validateReview(_ item: ReviewItem) throws {
        func bad(_ message: String) -> APIErrorBody { HostErrors.make("bad_request", message) }
        guard ReviewRules.isValidReviewID(item.id) else { throw bad("검토 id가 올바르지 않습니다.") }
        guard ReviewRules.isValidTitle(item.title) else { throw bad("title은 1~\(ReviewRules.maxTitleBytes)바이트이고 제어 문자가 없어야 합니다.") }
        if let summary = item.summary, !ReviewRules.isValidSummary(summary) { throw bad("summary는 8KiB 이하여야 합니다.") }
        if let url = item.reviewUrl, !ReviewRules.isValidReviewURL(url) { throw bad("reviewUrl은 8KiB 이하의 https 주소여야 합니다.") }
        if let itemId = item.itemId, !ReviewRules.isValidItemID(itemId) { throw bad("itemId는 영문자·숫자·.·_·:·- 128바이트 이하여야 합니다.") }
        if let bot = item.sourceBot, !ReviewRules.isValidSourceBot(bot) { throw bad("sourceBot은 64바이트 이하여야 합니다.") }
        guard validProject(item.project) else { throw bad("project는 id(영문자·숫자·_·- 64바이트 이하)와 name(255바이트 이하)이 있어야 합니다.") }
        guard item.revision >= 1 else { throw bad("revision은 1 이상이어야 합니다.") }
        guard ReviewRules.isValidMetadata(item.metadata) else {
            throw bad("metadata는 \(ReviewRules.maxMetadata)개까지, key는 64바이트, value는 1KiB 이하여야 합니다.")
        }
        guard item.media.count <= ReviewRules.maxMedia else { throw bad("미디어는 \(ReviewRules.maxMedia)개까지 붙일 수 있습니다.") }
        guard Set(item.media.map(\.id)).count == item.media.count else { throw bad("미디어 id가 겹칩니다.") }
        let videoIDs = Set(item.media.filter { $0.kind == .video }.map(\.id))
        var total: Int64 = 0
        for media in item.media {
            guard ReviewRules.isValidMediaID(media.id), validResourceName(media.name) else { throw bad("미디어 id나 이름이 올바르지 않습니다.") }
            guard let type = ReviewRules.mediaType(forName: media.name), type.kind == media.kind else {
                throw bad("미디어는 동영상(mp4, mov, m4v), 이미지(png, jpg, heic, gif, webp), 자막(vtt)이어야 합니다: " + media.name)
            }
            if let label = media.label, !ReviewRules.isValidLabel(label) { throw bad("label은 64바이트 이하여야 합니다.") }
            guard media.size >= 0, media.size <= ReviewRules.maxMediaBytes else { throw bad("미디어 하나는 2GiB 이하여야 합니다.") }
            switch (media.kind, media.role) {
            case (.subtitle, .thumbnail), (.video, .thumbnail): throw bad("thumbnail은 이미지여야 합니다.")
            case (.image, .thumbnail) where media.size > ReviewRules.maxThumbnailBytes: throw bad("thumbnail은 5MiB 이하여야 합니다.")
            case (.subtitle, _) where media.size > ReviewRules.maxSubtitleBytes: throw bad("자막은 2MiB 이하여야 합니다.")
            default: break
            }
            if let target = media.forMedia {
                guard media.kind == .subtitle, videoIDs.contains(target) else { throw bad("forMedia는 자막이 붙는 동영상의 미디어 id여야 합니다.") }
            }
            total += media.size
        }
        guard total <= ReviewRules.maxTotalMediaBytes else { throw bad("미디어는 모두 합쳐 6GiB 이하여야 합니다.") }
        guard item.reviewUrl != nil || item.media.contains(where: { $0.role == .primary && $0.kind != .subtitle }) || !item.images.isEmpty else {
            throw bad("reviewUrl이나 동영상·이미지가 하나 이상 있어야 합니다.")
        }
    }

    // MARK: - iPhone 경로

    func listReviews() -> HostResponse {
        var response = json(ReviewList(reviews: reviews.values.map(\.item).filter { $0.state != .withdrawn }.sorted(by: ReviewItem.inboxOrder)))
        response.headers.append(("Cache-Control", "no-store"))
        return response
    }

    func showReview(_ id: String) throws -> HostResponse {
        guard let review = reviews[id], review.item.state != .withdrawn else { throw HostErrors.make("review_not_found") }
        var response = json(review.item)
        response.headers.append(("Cache-Control", "no-store"))
        return response
    }

    func serveReviewMedia(_ id: String, mediaID: String, request: HostRequest) throws -> HostResponse {
        guard let review = reviews[id], review.item.state != .withdrawn, let media = review.item.media.first(where: { $0.id == mediaID }),
              let file = review.files[mediaID], file.unchanged(checkTime: false) else { throw HostErrors.make("review_not_found") }
        var response = serveFile(file, request: request, headers: [
            ("Content-Disposition", Self.contentDisposition(media.name)),
            ("X-Content-Type-Options", "nosniff"), ("Cache-Control", "no-store"), ("ETag", "\"" + media.sha256 + "\"")
        ])
        if let index = response.headers.firstIndex(where: { $0.0.lowercased() == "content-type" }), response.status < 300 {
            response.headers[index].1 = media.contentType
        }
        return response
    }

    /// `POST /v1/reviews/{id}/decision`(addenda U.5). 확인 순서: 기기, 본문, 항목, 같은 결정 id, 수정본, 닫힘.
    func decideReview(_ id: String, input: HostJSON, peer: HostPeer, path: String) throws -> HostResponse {
        guard let device = devices[peer.stableID] else { return deny("not_paired", peer: peer, path: path) }
        guard let decision = ReviewDecisionKind(rawValue: try input.string("decision")) else {
            throw HostErrors.make("bad_request", "decision은 approve, revise, hold 가운데 하나여야 합니다.")
        }
        let note = try input.string("note").trimmingCharacters(in: .whitespacesAndNewlines)
        guard ReviewRules.isValidNote(note) else { throw HostErrors.make("bad_request", "note는 4000바이트 이하여야 합니다.") }
        if decision == .revise && note.isEmpty { throw HostErrors.make("bad_request", "수정 요청에는 메모가 필요합니다.") }
        let decisionID = try input.string("decisionId")
        guard ReviewRules.isValidDecisionID(decisionID) else { throw HostErrors.make("bad_request", "decisionId는 영문자·숫자·- 64바이트 이하여야 합니다.") }
        let rawVia = try input.string("via")
        guard let via = rawVia.isEmpty ? .app : ReviewDecisionVia(rawValue: rawVia) else {
            throw HostErrors.make("bad_request", "via는 app이나 notification이어야 합니다.")
        }
        let revision = try input.integer("revision")
        guard var review = reviews[id], review.item.state != .withdrawn else { throw HostErrors.make("review_not_found") }
        if review.item.hasDecision(decisionID) { return json(ReviewEnvelope(review: review.item)) }
        guard revision == Int64(review.item.revision) else { throw HostErrors.make("review_changed") }
        guard review.item.state.isOpen else { throw HostErrors.make("review_closed") }
        let now = hostTimestamp(options.now())
        let record = ReviewDecision(decision: decision, note: note, revision: review.item.revision, decidedAt: now, deviceId: device.id,
                                    deviceName: device.name, via: via, decisionId: decisionID)
        if let previous = review.item.decision { review.item.history.insert(previous, at: 0) }
        if review.item.history.count > ReviewItem.maxHistory { review.item.history.removeLast(review.item.history.count - ReviewItem.maxHistory) }
        review.item.decision = record
        review.item.state = decision.resultingState
        review.item.updatedAt = now
        if let delivery = review.item.delivery, delivery.state != .none { review.item.delivery = ReviewDelivery(state: .pending) }
        reviews[id] = review
        emit(.reviewDecided(ReviewDecidedEvent(reviewId: id, revision: record.revision, decision: decision, note: note, decisionId: decisionID,
                                               via: via, decidedAt: now, deviceId: device.id, deviceName: device.name, nodeName: device.nodeName)))
        return json(ReviewEnvelope(review: review.item))
    }
}
