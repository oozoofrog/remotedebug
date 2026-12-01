import CryptoKit
import Foundation
import RDModels
import RDPackaging
import Testing

@testable import PhoneClientKit

@MainActor
@Suite("콘텐츠 검증 PhoneClientKit 확장")
struct ReviewVerificationClientTests {
    private static let reviewID = "rv_444455556666"

    private func tempDir(_ name: String) throws -> URL {
        let base = ProcessInfo.processInfo.environment["RD_TEST_TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("rd-client-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func jsonString(_ value: some Encodable) throws -> String {
        String(decoding: try RDJSON.encoder().encode(value), as: UTF8.self)
    }

    private func makeVerifiedItem(
        revision: Int = 1,
        media: [ReviewMedia]? = nil,
        checklist: [ReviewChecklistItem] = [.init(id: "chk_1", title: "확인", required: true)],
        optionGroups: [ReviewOptionGroup] = [
            .init(id: "grp_1", title: "후보", required: true, options: [.init(id: "a", label: "안 A"), .init(id: "b", label: "안 B")]),
        ]
    ) -> ReviewItem {
        let docs = media ?? [
            ReviewMedia(
                id: "doc",
                kind: .document,
                role: .primary,
                name: "notes.md",
                contentType: "text/markdown",
                size: 5,
                sha256: sha256Hex(Data("hello".utf8))
            ),
        ]
        return ReviewItem(
            id: Self.reviewID,
            title: "검증 묶음",
            revision: revision,
            state: .pending,
            createdAt: "2026-12-01T00:00:00Z",
            updatedAt: "2026-12-01T00:00:00Z",
            media: docs,
            checklist: checklist,
            optionGroups: optionGroups
        )
    }

    @Test func fileOutboxMigratesLegacyDefaultsAndPersistsAcrossRestarts() throws {
        let dir = try tempDir("outbox-migrate")
        defer { try? FileManager.default.removeItem(at: dir) }

        let suiteName = "rd.test.outbox.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let legacy = PendingReviewDecision(
            reviewId: Self.reviewID,
            title: "이전 항목",
            revision: 1,
            decision: .revise,
            note: "수정",
            via: .app,
            decisionId: "LEG-1",
            createdAt: t0,
            hostId: Harness.pairedHost.hostId,
            checklist: [.init(id: "chk_1", state: .failed)]
        )
        UserDefaultsReviewOutboxStore(defaults: defaults).save([legacy])

        let fileURL = dir.appendingPathComponent("review-outbox.json")
        let store = FileReviewOutboxStore(fileURL: fileURL, legacyDefaults: defaults)
        let migrated = store.load()
        #expect(migrated == [legacy])
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        #expect(defaults.data(forKey: UserDefaultsReviewOutboxStore.key) == nil)

        let reopened = FileReviewOutboxStore(fileURL: fileURL, legacyDefaults: defaults)
        #expect(reopened.load() == [legacy])
    }

    @Test func activeHostFiltersPendingReviewCountAndOrphans() async throws {
        let otherHostEntry = PendingReviewDecision(
            reviewId: "rv_other",
            title: "다른 Mac",
            revision: 1,
            decision: .hold,
            note: "",
            via: .app,
            decisionId: "O-1",
            createdAt: t0,
            hostId: "h_different_mac"
        )
        let outbox = MemoryReviewOutboxStore([otherHostEntry])
        let h = Harness(tunnel: .connected, storedHost: Harness.pairedHost, reviewOutbox: outbox)
        h.serveHostInfoAndBuilds()
        let item = makeVerifiedItem(checklist: [], optionGroups: [])
        h.transport.set("GET", "/v1/reviews", .json(try jsonString(["reviews": [item]])))
        await h.model.restore()

        #expect(h.model.pendingReviewCount == 1)
        #expect(h.model.activeHostPendingDecisions.isEmpty)
        #expect(h.model.orphanPendingDecisions.map(\.reviewId) == ["rv_other"])
        #expect(!h.model.hasActiveHostPendingReviews)

        var closedItem = item
        closedItem.state = .approved
        h.transport.set("GET", "/v1/reviews", .json(try jsonString(["reviews": [closedItem]])))
        await h.model.refreshReviews()
        #expect(h.model.pendingReviewCount == 0, "다른 Mac의 대기 답은 현재 Mac 배지 수에 포함하지 않는다")
    }

    @Test func structuredDecisionVerificationIncompleteAndReviseWithoutNote() async throws {
        let dir = try tempDir("drafts")
        defer { try? FileManager.default.removeItem(at: dir) }
        let draftStore = FileReviewDraftStore(fileURL: dir.appendingPathComponent("drafts.json"))
        let h = Harness(tunnel: .connected, storedHost: Harness.pairedHost, reviewDrafts: draftStore)
        h.serveHostInfoAndBuilds()

        let item = makeVerifiedItem()
        h.transport.set("GET", "/v1/reviews", .json(try jsonString(["reviews": [item]])))
        h.transport.set("POST", "/v1/reviews/\(Self.reviewID)/decision", .error("verification_incomplete", status: 409))
        await h.model.restore()

        let blocked = await h.model.decide(item, .approve)
        guard case .verificationIncomplete = blocked else {
            Issue.record("expected .verificationIncomplete, got \(blocked)"); return
        }
        #expect(h.model.pendingReviewDecisions.isEmpty)

        var revised = item
        revised.state = .revisionRequested
        h.transport.set("POST", "/v1/reviews/\(Self.reviewID)/decision", .json(try jsonString(["review": revised])))

        let ann = ReviewAnnotation(id: "a1", mediaId: "doc", anchor: .line(1), body: "오타", createdAt: "2026-12-01T00:01:00Z", authorDevice: "내 iPhone", revision: 1)
        let outcome = await h.model.decide(
            item,
            .revise,
            note: "",
            checklist: [.init(id: "chk_1", state: .failed)],
            annotations: [ann],
            mediaDecisions: [.init(mediaId: "doc", verdict: .revise)],
            selections: ["grp_1": ["a"]]
        )
        guard case .sent(let sentItem) = outcome else {
            Issue.record("expected .sent, got \(outcome)"); return
        }
        #expect(sentItem.state == .revisionRequested)
    }

    @Test func draftQueuesOfflineHandlesConflictAndFlushesOnRefresh() async throws {
        let draftStore = MemoryReviewDraftStore()
        let h = Harness(tunnel: .connected, storedHost: Harness.pairedHost, reviewDrafts: draftStore)
        h.serveHostInfoAndBuilds()
        let item = makeVerifiedItem(checklist: [], optionGroups: [])
        h.transport.set("GET", "/v1/reviews", .json(try jsonString(["reviews": [item]])))
        h.transport.set("PUT", "/v1/reviews/\(Self.reviewID)/draft", .fail(.cannotConnectToHost))
        await h.model.restore()

        let req = ReviewDraftRequest(revision: 1, baseVersion: 0, note: "오프라인 메모")
        let queued = await h.model.saveReviewDraft(item, request: req)
        #expect(queued == .queued)
        #expect(draftStore.load().count == 1)
        #expect(h.model.hasActiveHostPendingReviews)

        var saved = item
        saved.draft = ReviewDraft(revision: 1, version: 1, updatedAt: "2026-12-01T00:02:00Z", updatedBy: "내 iPhone", note: "오프라인 메모")
        h.transport.set("PUT", "/v1/reviews/\(Self.reviewID)/draft", .json(try jsonString(["review": saved])))
        await h.model.refreshReviews()
        #expect(draftStore.load().isEmpty)
        #expect(h.model.reviews.first?.draft?.note == "오프라인 메모")

        var newer = saved
        newer.draft = ReviewDraft(revision: 1, version: 2, updatedAt: "2026-12-01T00:03:00Z", updatedBy: "Mac", note: "Mac 메모")
        h.transport.set("PUT", "/v1/reviews/\(Self.reviewID)/draft", .error("draft_conflict", status: 409))
        h.transport.set("GET", "/v1/reviews/\(Self.reviewID)", .json(try jsonString(newer)))
        let conflict = await h.model.saveReviewDraft(saved, request: ReviewDraftRequest(revision: 1, baseVersion: 1, note: "내 메모"))
        #expect(conflict == .conflict(newer))
        #expect(h.model.reviews.first?.draft?.version == 2)
    }

    @Test func mediaStateKeysBySHA256AcrossRevisionsAndExtractsWebBundle() async throws {
        let dir = try tempDir("web-bundle-src")
        defer { try? FileManager.default.removeItem(at: dir) }
        let siteDir = dir.appendingPathComponent("site", isDirectory: true)
        try FileManager.default.createDirectory(at: siteDir, withIntermediateDirectories: true)
        try Data("<!doctype html><h1>v1</h1>".utf8).write(to: siteDir.appendingPathComponent("index.html"))
        let zipV1 = dir.appendingPathComponent("v1.zip")
        _ = try ReviewWebBundleArchive.packFolder(at: siteDir, to: zipV1)
        let dataV1 = try Data(contentsOf: zipV1)

        try Data("<!doctype html><h1>v2</h1>".utf8).write(to: siteDir.appendingPathComponent("index.html"))
        let zipV2 = dir.appendingPathComponent("v2.zip")
        _ = try ReviewWebBundleArchive.packFolder(at: siteDir, to: zipV2)
        let dataV2 = try Data(contentsOf: zipV2)

        let mediaV1 = ReviewMedia(id: "web", kind: .webBundle, role: .primary, name: "site.zip", contentType: "application/zip",
                                  size: Int64(dataV1.count), sha256: sha256Hex(dataV1), entryPoint: "index.html")
        let mediaV2 = ReviewMedia(id: "web", kind: .webBundle, role: .primary, name: "site.zip", contentType: "application/zip",
                                  size: Int64(dataV2.count), sha256: sha256Hex(dataV2), entryPoint: "index.html")
        let snap1 = ReviewRevisionSnapshot(revision: 1, updatedAt: "2026-12-01T00:00:00Z", title: "r1", media: [mediaV1], availableMediaIds: ["web"])
        let itemV1 = ReviewItem(id: Self.reviewID, title: "웹", revision: 1, createdAt: "2026-12-01T00:00:00Z", updatedAt: "2026-12-01T00:00:00Z", media: [mediaV1])
        let itemV2 = ReviewItem(id: Self.reviewID, title: "웹", revision: 2, createdAt: "2026-12-01T00:00:00Z", updatedAt: "2026-12-01T01:00:00Z", media: [mediaV2], revisions: [snap1])

        let h = Harness(tunnel: .connected, storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds()
        h.transport.set("GET", "/v1/reviews", .json(try jsonString(["reviews": [itemV1]])))
        h.transport.set("GET", "/v1/reviews/\(Self.reviewID)/media/web",
                        .binary(dataV1, contentType: "application/zip"),
                        .binary(dataV2, contentType: "application/zip"))
        h.transport.set("GET", "/v1/reviews/\(Self.reviewID)/revisions/1/media/web",
                        .binary(dataV1, contentType: "application/zip"))
        await h.model.restore()

        let (_, entry1) = try await h.model.prepareWebBundle(for: itemV1, media: mediaV1)
        #expect(try String(contentsOf: entry1, encoding: .utf8).contains("v1"))

        let (_, entry2) = try await h.model.prepareWebBundle(for: itemV2, media: mediaV2)
        #expect(try String(contentsOf: entry2, encoding: .utf8).contains("v2"))
        #expect(h.transport.count("GET", "/v1/reviews/\(Self.reviewID)/media/web") == 2)
    }
}
