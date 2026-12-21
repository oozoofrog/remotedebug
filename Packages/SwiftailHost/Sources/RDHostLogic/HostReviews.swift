import Foundation
import RDModels

// 검토 요청(docs/protocol-addenda.md U). 호스트 로직은 Mac 앱이 넘긴 항목을 메모리에 두고 iPhone·Mac의 답·초안을 처리한다.
// 저장, 결정 파일, 웹훅, 알림은 Mac 앱이 한다.
extension HostLogic {
    struct Review {
        var item: ReviewItem
        /// 미디어 id → `.rd-snapshots` 안의 사본.
        var files: [String: Snapshot]
        /// 이전 수정본 번호 → (미디어 id → `.rd-snapshots` 안의 사본).
        var revisionFiles: [Int: [String: Snapshot]] = [:]
    }

    struct ReviewList: Encodable { var reviews: [ReviewItem] }
    struct ReviewEnvelope: Encodable { var review: ReviewItem }

    private struct SnapshotHashKey: Hashable {
        var sha256: String
        var size: Int64
    }

    /// 검토 항목을 게시한다. 같은 id면 바꾼다. 미디어는 `publishDir` 안의 파일이어야 하고 사본을 만들어 크기·SHA-256을 확인한다.
    /// 같은 내용(SHA-256과 크기)의 사본이 이미 있으면 다시 복사하지 않는다.
    @discardableResult
    public func publishReview(_ request: ReviewPublishRequest) throws -> String {
        let item = request.item
        try Self.validateReview(item)
        let existing = locked { reviews[item.id] }

        var existingByHash: [SnapshotHashKey: Snapshot] = [:]
        if let existing {
            for (mediaID, file) in existing.files {
                if let media = existing.item.media.first(where: { $0.id == mediaID }),
                   file.unchanged(checkTime: false),
                   file.size == UInt64(media.size) {
                    existingByHash[SnapshotHashKey(sha256: media.sha256.lowercased(), size: media.size)] = file
                }
            }
            for revSnap in existing.item.revisions {
                guard let revMap = existing.revisionFiles[revSnap.revision] else { continue }
                for (mediaID, file) in revMap {
                    if let media = revSnap.media.first(where: { $0.id == mediaID }),
                       file.unchanged(checkTime: false),
                       file.size == UInt64(media.size) {
                        existingByHash[SnapshotHashKey(sha256: media.sha256.lowercased(), size: media.size)] = file
                    }
                }
            }
        }

        var temporariesByHash: [SnapshotHashKey: (temp: String, tag: String)] = [:]
        defer { for entry in temporariesByHash.values { try? FileManager.default.removeItem(atPath: entry.temp) } }

        func stageMedia(_ media: ReviewMedia, path: String?, missingMessage: String) throws -> SnapshotHashKey {
            let key = SnapshotHashKey(sha256: media.sha256.lowercased(), size: media.size)
            if existingByHash[key] != nil || temporariesByHash[key] != nil {
                return key
            }
            guard let path else { throw HostErrors.make("bad_request", missingMessage) }
            let source = try resolveFile(path)
            let temporary: String
            do { temporary = try snapshot(source) }
            catch { throw HostErrors.make("internal", "미디어 사본을 만들지 못했습니다.") }
            let file: Snapshot, sum: String
            do { file = try Snapshot(path: temporary); sum = try file.hash() }
            catch {
                try? FileManager.default.removeItem(atPath: temporary)
                throw HostErrors.make("internal", "미디어를 읽지 못했습니다.")
            }
            guard UInt64(media.size) == file.size, key.sha256 == sum else {
                try? FileManager.default.removeItem(atPath: temporary)
                throw HostErrors.make("hash_mismatch", "미디어 크기 또는 SHA-256이 설명과 다릅니다: " + media.id)
            }
            temporariesByHash[key] = (temporary, media.id)
            return key
        }

        var currentKeys: [String: SnapshotHashKey] = [:]
        for media in item.media {
            currentKeys[media.id] = try stageMedia(
                media,
                path: request.mediaPaths[media.id],
                missingMessage: "미디어 경로가 없습니다: " + media.id
            )
        }

        var revisionKeys: [Int: [String: SnapshotHashKey]] = [:]
        for revSnap in item.revisions where !revSnap.availableMediaIds.isEmpty {
            let mediaByID = Dictionary(uniqueKeysWithValues: revSnap.media.map { ($0.id, $0) })
            var map: [String: SnapshotHashKey] = [:]
            for mediaID in revSnap.availableMediaIds {
                guard let media = mediaByID[mediaID] else { continue }
                let compoundKey = "\(revSnap.revision)/\(mediaID)"
                map[mediaID] = try stageMedia(
                    media,
                    path: request.revisionMediaPaths[compoundKey],
                    missingMessage: "이전 수정본 미디어 경로가 없습니다: " + compoundKey
                )
            }
            revisionKeys[revSnap.revision] = map
        }

        var stored = item
        stored.media = item.media.map { var m = $0; m.sha256 = m.sha256.lowercased(); return m }
        stored.revisions = item.revisions.map { snap in
            var copy = snap
            copy.media = snap.media.map { var m = $0; m.sha256 = m.sha256.lowercased(); return m }
            return copy
        }

        return try locked {
            guard !closed else { throw HostErrors.make("not_running", "노드가 종료되었습니다.") }
            let previous = reviews[item.id]
            if previous == nil && reviews.count >= ReviewRules.maxReviews {
                throw HostErrors.make("bad_request", "검토 항목은 \(ReviewRules.maxReviews)개까지 둘 수 있습니다.")
            }
            var finalByHash = existingByHash
            for (hashKey, entry) in temporariesByHash {
                let final = snapshotDirectory + "/" + item.id + "-" + entry.tag + "-" + HostIDs.newID("") + ".rv"
                do {
                    try FileManager.default.moveItem(atPath: entry.temp, toPath: final)
                    finalByHash[hashKey] = try Snapshot(path: final)
                } catch {
                    throw HostErrors.make("internal", "미디어 사본을 저장하지 못했습니다.")
                }
                temporariesByHash.removeValue(forKey: hashKey)
            }

            var files: [String: Snapshot] = [:]
            for (mediaID, hashKey) in currentKeys {
                if let snap = finalByHash[hashKey] { files[mediaID] = snap }
            }
            var revFiles: [Int: [String: Snapshot]] = [:]
            for (rev, map) in revisionKeys {
                var resolved: [String: Snapshot] = [:]
                for (mediaID, hashKey) in map {
                    if let snap = finalByHash[hashKey] { resolved[mediaID] = snap }
                }
                revFiles[rev] = resolved
            }

            var kept = Set(files.values.map(\.path))
            for map in revFiles.values {
                kept.formUnion(map.values.map(\.path))
            }
            if let previous {
                for file in previous.files.values where !kept.contains(file.path) {
                    try? FileManager.default.removeItem(atPath: file.path)
                }
                for map in previous.revisionFiles.values {
                    for file in map.values where !kept.contains(file.path) {
                        try? FileManager.default.removeItem(atPath: file.path)
                    }
                }
            }
            reviews[item.id] = Review(item: stored, files: files, revisionFiles: revFiles)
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
            for map in review.revisionFiles.values {
                for file in map.values { try? FileManager.default.removeItem(atPath: file.path) }
            }
        }
    }

    /// 지금 게시된 검토 항목(시험과 Mac 앱 확인용).
    public func reviewItems() -> [ReviewItem] { locked { reviews.values.map(\.item).sorted(by: ReviewItem.inboxOrder) } }

    /// Mac 앱의 로컬 결정(공유 중일 때 호스트 락 아래에서 iPhone 요청과 원자적으로 경쟁한다).
    public func decideReviewLocally(id: String, request: ReviewDecisionRequest, deviceName: String) throws -> ReviewItem {
        try locked {
            try applyDecision(
                request,
                id: id,
                deviceId: "mac",
                deviceName: deviceName,
                nodeName: nil,
                emitEvent: false
            )
        }
    }

    /// Mac 앱의 로컬 초안 저장(공유 중일 때 호스트 락 아래에서 버전 충돌을 확인한다).
    public func saveReviewDraftLocally(id: String, request: ReviewDraftRequest, deviceName: String) throws -> ReviewItem {
        try locked {
            try applyDraft(
                request,
                id: id,
                deviceId: "mac",
                deviceName: deviceName,
                nodeName: nil,
                emitEvent: false
            )
        }
    }

    /// 웹훅 전달 상태만 원자적으로 갱신해 동시 도착한 iPhone 초안이나 결정을 덮어쓰지 않는다.
    public func updateReviewDelivery(id: String, delivery: ReviewDelivery) throws {
        try locked {
            guard var review = reviews[id] else { throw HostErrors.make("review_not_found") }
            review.item.delivery = delivery
            reviews[id] = review
        }
    }

    static func validateReview(_ item: ReviewItem) throws {
        func bad(_ message: String) -> APIErrorBody { HostErrors.make("bad_request", message) }
        if let problem = ReviewRules.validateItem(item) { throw bad(problem) }
        guard validProject(item.project) else { throw bad("project는 id(영문자·숫자·_·- 64바이트 이하)와 name(255바이트 이하)이 있어야 합니다.") }
        let revNumbers = item.revisions.map(\.revision)
        guard Set(revNumbers).count == revNumbers.count,
              revNumbers.allSatisfy({ $0 >= 1 && $0 < item.revision }) else {
            throw bad("이전 수정본 번호가 올바르지 않습니다.")
        }
        for revSnap in item.revisions {
            let mediaIDs = Set(revSnap.media.map(\.id))
            for mediaID in revSnap.availableMediaIds where !mediaIDs.contains(mediaID) {
                throw bad("이전 수정본의 보관 미디어 id가 목록에 없습니다: \(mediaID)")
            }
        }
    }

    // MARK: - iPhone 경로

    func listReviews(request: HostRequest) -> HostResponse {
        var response = json(ReviewList(reviews: reviews.values.map(\.item).filter { $0.state != .withdrawn }.sorted(by: ReviewItem.inboxOrder)))
        response.headers.append(("Cache-Control", "no-store"))
        return conditionalJSON(response, request: request)
    }

    func showReview(_ id: String) throws -> HostResponse {
        guard let review = reviews[id], review.item.state != .withdrawn else { throw HostErrors.make("review_not_found") }
        var response = json(review.item)
        response.headers.append(("Cache-Control", "no-store"))
        return response
    }

    func serveReviewMedia(_ id: String, mediaID: String, request: HostRequest) throws -> HostResponse {
        guard let review = reviews[id], review.item.state != .withdrawn,
              let media = review.item.media.first(where: { $0.id == mediaID }),
              let file = review.files[mediaID], file.unchanged(checkTime: false) else {
            throw HostErrors.make("review_not_found")
        }
        return serveReviewMediaSnapshot(media: media, file: file, request: request)
    }

    func serveReviewRevisionMedia(_ id: String, revisionText: String, mediaID: String, request: HostRequest) throws -> HostResponse {
        guard let revision = Int(revisionText), revision >= 1,
              let review = reviews[id], review.item.state != .withdrawn,
              let revSnap = review.item.revisions.first(where: { $0.revision == revision }),
              let media = revSnap.media.first(where: { $0.id == mediaID }),
              let file = review.revisionFiles[revision]?[mediaID], file.unchanged(checkTime: false) else {
            throw HostErrors.make("review_not_found")
        }
        return serveReviewMediaSnapshot(media: media, file: file, request: request)
    }

    func serveReviewMediaStream(_ id: String, mediaID: String, asset: String, request: HostRequest) throws -> HostResponse {
        guard let review = reviews[id], review.item.state != .withdrawn,
              let media = review.item.media.first(where: { $0.id == mediaID }),
              let file = review.files[mediaID], file.unchanged(checkTime: false) else {
            throw HostErrors.make("review_not_found")
        }
        return try serveReviewStreamAsset(media: media, sourceFile: file, asset: asset, request: request)
    }

    func serveReviewRevisionMediaStream(_ id: String, revisionText: String, mediaID: String, asset: String, request: HostRequest) throws -> HostResponse {
        guard let revision = Int(revisionText), revision >= 1,
              let review = reviews[id], review.item.state != .withdrawn,
              let revSnap = review.item.revisions.first(where: { $0.revision == revision }),
              let media = revSnap.media.first(where: { $0.id == mediaID }),
              let file = review.revisionFiles[revision]?[mediaID], file.unchanged(checkTime: false) else {
            throw HostErrors.make("review_not_found")
        }
        return try serveReviewStreamAsset(media: media, sourceFile: file, asset: asset, request: request)
    }

    private func serveReviewStreamAsset(media: ReviewMedia, sourceFile: Snapshot, asset: String, request: HostRequest) throws -> HostResponse {
        guard media.kind == .video, ReviewStreamAsset.isValid(asset) else {
            throw HostErrors.make("stream_unavailable")
        }
        switch options.reviewStreamAsset(media.sha256, asset, sourceFile.path) {
        case .ready(let assetPath, let contentType):
            guard let snap = try? Snapshot(path: assetPath), snap.unchanged(checkTime: false) else {
                throw HostErrors.make("stream_unavailable")
            }
            return serveFile(snap, request: request, headers: [
                ("X-Content-Type-Options", "nosniff"),
                ("Cache-Control", "no-store"),
                ("ETag", "\"\(media.sha256)-\(asset)\"")
            ], contentType: contentType, allowMultipleRanges: false)
        case .preparing:
            var response = object(["status": "preparing"], status: 202)
            response.headers.append(("Retry-After", "2"))
            response.headers.append(("Cache-Control", "no-store"))
            return response
        case .unavailable:
            throw HostErrors.make("stream_unavailable")
        }
    }

    private func serveReviewMediaSnapshot(media: ReviewMedia, file: Snapshot, request: HostRequest) -> HostResponse {
        var response = serveFile(file, request: request, headers: [
            ("Content-Disposition", Self.contentDisposition(media.name)),
            ("X-Content-Type-Options", "nosniff"),
            ("Cache-Control", "no-store"),
            ("ETag", "\"" + media.sha256 + "\"")
        ], allowMultipleRanges: false)
        if let index = response.headers.firstIndex(where: { $0.0.lowercased() == "content-type" }), response.status < 300 {
            response.headers[index].1 = media.contentType
        }
        return response
    }

    /// `PUT /v1/reviews/{id}/draft`
    func saveReviewDraft(_ id: String, rawBody: Data, peer: HostPeer, path: String) throws -> HostResponse {
        guard let device = devices[peer.stableID] else { return deny("not_paired", peer: peer, path: path) }
        let draftRequest: ReviewDraftRequest
        do { draftRequest = try RDJSON.decoder().decode(ReviewDraftRequest.self, from: rawBody) }
        catch { throw HostErrors.make("bad_request", "검토 초안 본문을 읽을 수 없습니다.") }
        let updated = try applyDraft(
            draftRequest,
            id: id,
            deviceId: device.id,
            deviceName: device.name,
            nodeName: device.nodeName,
            emitEvent: true
        )
        return json(ReviewEnvelope(review: updated))
    }

    /// `POST /v1/reviews/{id}/decision`(addenda U.5). 확인 순서: 기기, 본문, 항목, 같은 결정 id, 수정본, 닫힘, 검증 규칙.
    func decideReview(_ id: String, rawBody: Data, peer: HostPeer, path: String) throws -> HostResponse {
        guard let device = devices[peer.stableID] else { return deny("not_paired", peer: peer, path: path) }
        let decisionRequest: ReviewDecisionRequest
        do { decisionRequest = try RDJSON.decoder().decode(ReviewDecisionRequest.self, from: rawBody) }
        catch { throw HostErrors.make("bad_request", "검토 결정 본문을 읽을 수 없습니다.") }
        let updated = try applyDecision(
            decisionRequest,
            id: id,
            deviceId: device.id,
            deviceName: device.name,
            nodeName: device.nodeName,
            emitEvent: true
        )
        return json(ReviewEnvelope(review: updated))
    }

    private func applyDraft(
        _ request: ReviewDraftRequest,
        id: String,
        deviceId: String,
        deviceName: String,
        nodeName: String?,
        emitEvent: Bool
    ) throws -> ReviewItem {
        guard var review = reviews[id], review.item.state != .withdrawn else { throw HostErrors.make("review_not_found") }
        guard request.revision == review.item.revision else { throw HostErrors.make("review_changed") }
        guard review.item.state.isOpen else { throw HostErrors.make("review_closed") }
        if let problem = ReviewRules.validateDraft(request, for: review.item) {
            throw HostErrors.make("bad_request", problem)
        }
        let currentVersion = review.item.draft?.version ?? 0
        guard request.baseVersion == currentVersion else { throw HostErrors.make("draft_conflict") }
        let now = hostTimestamp(options.now())
        let draft = ReviewDraft(
            revision: review.item.revision,
            version: currentVersion + 1,
            updatedAt: now,
            updatedBy: deviceName,
            note: request.note.trimmingCharacters(in: .whitespacesAndNewlines),
            checklist: request.checklist,
            annotations: request.annotations,
            mediaDecisions: request.mediaDecisions,
            selections: request.selections
        )
        review.item.draft = draft
        reviews[id] = review
        if emitEvent {
            emit(.reviewDraftUpdated(ReviewDraftUpdatedEvent(
                reviewId: id,
                draft: draft,
                deviceId: deviceId,
                deviceName: deviceName,
                nodeName: nodeName ?? ""
            )))
        }
        return review.item
    }

    private func applyDecision(
        _ request: ReviewDecisionRequest,
        id: String,
        deviceId: String,
        deviceName: String,
        nodeName: String?,
        emitEvent: Bool
    ) throws -> ReviewItem {
        guard var review = reviews[id], review.item.state != .withdrawn else { throw HostErrors.make("review_not_found") }
        if review.item.hasDecision(request.decisionId) { return review.item }
        guard request.revision == review.item.revision else { throw HostErrors.make("review_changed") }
        guard review.item.state.isOpen else { throw HostErrors.make("review_closed") }
        if let problem = ReviewRules.validateDecision(request, for: review.item) {
            throw HostErrors.make(problem.code, problem.message)
        }

        let resolved = ReviewRules.resolvedFeedback(for: request, item: review.item)
        let checklist = (request.checklist != nil || !resolved.checklist.isEmpty) ? resolved.checklist : nil
        let annotations = (request.annotations != nil || !resolved.annotations.isEmpty) ? resolved.annotations : nil
        let mediaDecisions = (request.mediaDecisions != nil || !resolved.mediaDecisions.isEmpty) ? resolved.mediaDecisions : nil
        let selections = (request.selections != nil || !resolved.selections.isEmpty) ? resolved.selections : nil

        let now = hostTimestamp(options.now())
        let record = ReviewDecision(
            decision: request.decision,
            note: resolved.note,
            revision: review.item.revision,
            decidedAt: now,
            deviceId: deviceId,
            deviceName: deviceName,
            via: request.via,
            decisionId: request.decisionId,
            checklist: checklist,
            annotations: annotations,
            mediaDecisions: mediaDecisions,
            selections: selections
        )
        if let previous = review.item.decision { review.item.history.insert(previous, at: 0) }
        if review.item.history.count > ReviewItem.maxHistory {
            review.item.history.removeLast(review.item.history.count - ReviewItem.maxHistory)
        }
        review.item.decision = record
        review.item.state = request.decision.resultingState
        review.item.updatedAt = now

        if request.decision == .hold {
            let hasStructured = !resolved.note.isEmpty
                || !resolved.checklist.isEmpty
                || !resolved.annotations.isEmpty
                || !resolved.mediaDecisions.isEmpty
                || !resolved.selections.isEmpty
            if hasStructured {
                let nextVersion = (review.item.draft?.version ?? 0) + 1
                review.item.draft = ReviewDraft(
                    revision: review.item.revision,
                    version: nextVersion,
                    updatedAt: now,
                    updatedBy: deviceName,
                    note: resolved.note,
                    checklist: resolved.checklist,
                    annotations: resolved.annotations,
                    mediaDecisions: resolved.mediaDecisions,
                    selections: resolved.selections
                )
            }
        } else {
            review.item.draft = nil
        }

        if let delivery = review.item.delivery, delivery.state != .none {
            review.item.delivery = ReviewDelivery(state: .pending)
        }
        reviews[id] = review
        if emitEvent {
            emit(.reviewDecided(ReviewDecidedEvent(
                reviewId: id,
                revision: record.revision,
                decision: request.decision,
                note: resolved.note,
                decisionId: request.decisionId,
                via: request.via,
                decidedAt: now,
                deviceId: deviceId,
                deviceName: deviceName,
                nodeName: nodeName ?? "",
                checklist: checklist,
                annotations: annotations,
                mediaDecisions: mediaDecisions,
                selections: selections
            )))
        }
        return review.item
    }
}
