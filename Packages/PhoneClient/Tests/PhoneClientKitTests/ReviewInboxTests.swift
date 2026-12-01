import Foundation
import RDModels
import Testing

@testable import PhoneClientKit

/// 검토 요청(docs/protocol-addenda.md U.10): 목록, 답 보내기, 보내지 못한 답, 알림 동작 버튼.
@MainActor
@Suite("검토 요청")
struct ReviewInboxTests {
    static let id = "rv_3f9a1c2e7b10"

    static func item(state: ReviewState = .pending, revision: Int = 1, decision: String? = nil) -> String {
        let answer = decision.map { #","decision":{"decision":"\#($0)","note":"","revision":\#(revision),"decidedAt":"2026-11-11T09:05:00Z","deviceId":"d_1","deviceName":"내 iPhone","via":"app","decisionId":"X"}"# } ?? ""
        return #"{"id":"\#(id)","title":"SE-0010","sourceBot":"스위프티","revision":\#(revision),"state":"\#(state.rawValue)","createdAt":"2026-11-11T09:00:00Z","updatedAt":"2026-11-11T09:00:00Z","media":[{"id":"main","kind":"video","role":"primary","name":"main.mp4","contentType":"video/mp4","size":4,"sha256":"3a6eb0790f39ac87c94f3856b2dd2c5d110e6811602261a9a923d3bb23adc8b7","label":"본편 16:9"}]\#(answer)}"#
    }

    static func list(_ items: String...) -> String { #"{"reviews":["# + items.joined(separator: ",") + "]}" }

    func paired(tunnel: TunnelState = .connected, outbox: MemoryReviewOutboxStore = MemoryReviewOutboxStore()) async -> Harness {
        let h = Harness(tunnel: tunnel, storedHost: Harness.pairedHost, reviewOutbox: outbox)
        h.serveHostInfoAndBuilds()
        return h
    }

    @Test func refreshLoadsReviewsAndUnsupportedMacHidesTab() async throws {
        let h = await paired()
        h.transport.on("GET", "/v1/reviews", .json(Self.list(Self.item())))
        await h.model.restore()
        #expect(h.model.reviewsSupported)
        #expect(h.model.reviews.map(\.id) == [Self.id])
        #expect(h.model.pendingReviewCount == 1)

        let old = await paired()
        await old.model.restore()
        #expect(!old.model.reviewsSupported && old.model.reviews.isEmpty)
    }

    @Test func decideSendsBodyAndUpdatesItem() async throws {
        let h = await paired()
        h.transport.on("GET", "/v1/reviews", .json(Self.list(Self.item())))
        h.transport.on("POST", "/v1/reviews/\(Self.id)/decision", .json(#"{"review":"# + Self.item(state: .revisionRequested, decision: "revise") + "}"))
        await h.model.restore()
        let item = try #require(h.model.reviews.first)
        let outcome = await h.model.decide(item, .revise, note: "  자막 위로 ")
        guard case .sent(let updated) = outcome else { Issue.record("보내지 못함: \(outcome)"); return }
        #expect(updated.state == .revisionRequested)
        #expect(h.model.reviews.first?.state == .revisionRequested)
        let body = try #require(h.transport.requests.last { $0.url?.path.hasSuffix("/decision") == true }?.jsonBody)
        #expect(body["decision"] as? String == "revise" && body["note"] as? String == "자막 위로" && body["revision"] as? Int == 1)
        #expect(body["via"] as? String == "app" && (body["decisionId"] as? String)?.isEmpty == false)
        #expect(await h.model.decide(item, .revise, note: " ") == .failed("수정 요청에는 메모가 필요합니다."))
    }

    @Test func unreachableMacQueuesAndRefreshResendsSameDecisionID() async throws {
        let outbox = MemoryReviewOutboxStore()
        let h = await paired(outbox: outbox)
        h.transport.on("GET", "/v1/reviews", .json(Self.list(Self.item())))
        h.transport.on("POST", "/v1/reviews/\(Self.id)/decision", .fail(.cannotConnectToHost),
                       .json(#"{"review":"# + Self.item(state: .approved, decision: "approve") + "}"))
        await h.model.restore()
        let item = try #require(h.model.reviews.first)
        #expect(await h.model.decide(item, .approve) == .queued)
        #expect(outbox.load().map(\.decision) == [.approve])
        #expect(h.model.queuedDecision(for: Self.id)?.decision == .approve)
        let firstID = try #require(h.transport.requests.last { $0.url?.path.hasSuffix("/decision") == true }?.jsonBody?["decisionId"] as? String)
        await h.model.refresh()
        let posts = h.transport.requests.filter { $0.httpMethod == "POST" && $0.url?.path.hasSuffix("/decision") == true }
        #expect(posts.count == 2, "\(h.transport.requests.map { ($0.httpMethod ?? "") + " " + ($0.url?.path ?? "") })")
        #expect(posts.last?.jsonBody?["decisionId"] as? String == firstID)
        #expect(outbox.load().isEmpty && h.model.pendingReviewDecisions.isEmpty)
    }

    @Test func conflictsAreNotQueued() async throws {
        let h = await paired()
        h.transport.on("GET", "/v1/reviews", .json(Self.list(Self.item())))
        h.transport.on("POST", "/v1/reviews/\(Self.id)/decision", .error("review_changed", status: 409), .error("review_closed", status: 409))
        await h.model.restore()
        let item = try #require(h.model.reviews.first)
        #expect(await h.model.decide(item, .approve) == .changed)
        #expect(await h.model.decide(item, .hold) == .closed)
        #expect(h.model.pendingReviewDecisions.isEmpty)
    }

    @Test func queuedDecisionRejectedLaterIsDroppedWithReason() async throws {
        let entry = PendingReviewDecision(reviewId: Self.id, title: "SE-0010", revision: 1, decision: .hold, note: "", via: .notification,
                                          decisionId: "Q-1", createdAt: t0, hostId: Harness.pairedHost.hostId)
        let outbox = MemoryReviewOutboxStore([entry])
        let h = await paired(outbox: outbox)
        h.transport.on("GET", "/v1/reviews", .json(Self.list(Self.item(revision: 2))))
        h.transport.on("POST", "/v1/reviews/\(Self.id)/decision", .error("review_changed", status: 409))
        await h.model.restore()
        #expect(outbox.load().isEmpty)
        #expect(h.model.reviewOutboxFailures[Self.id]?.contains("새 수정본") == true)
    }

    @Test func notificationDecisionNeverStartsTheVPN() async throws {
        let outbox = MemoryReviewOutboxStore()
        let h = Harness(tunnel: .off, storedHost: Harness.pairedHost, reviewOutbox: outbox)
        h.tunnel.autoStartConfiguration = .ready
        #expect(h.model.loadSavedHost())
        let outcome = await h.model.decideFromNotification(reviewID: Self.id, revision: 3, decision: .approve)
        #expect(outcome == .queued)
        #expect(h.tunnel.autoStartCount == 0 && h.tunnel.connectCount == 0)
        #expect(h.transport.requests.isEmpty)
        #expect(outbox.load().first?.revision == 3 && outbox.load().first?.via == .notification)
    }

    @Test func notificationDecisionSendsOverConnectedVPN() async throws {
        let h = Harness(tunnel: .connected, storedHost: Harness.pairedHost)
        h.transport.on("POST", "/v1/reviews/\(Self.id)/decision", .json(#"{"review":"# + Self.item(state: .held, decision: "hold") + "}"))
        #expect(h.model.loadSavedHost())
        guard case .sent(let item) = await h.model.decideFromNotification(reviewID: Self.id, revision: 1, decision: .hold) else {
            Issue.record("보내지 못함"); return
        }
        #expect(item.state == .held)
        #expect(h.transport.requests.first?.jsonBody?["via"] as? String == "notification")
        // 화면이 뜨면 restore가 목록을 받는다.
        h.serveHostInfoAndBuilds()
        await h.model.restore()
        #expect(h.transport.count("GET", "/v1/builds") == 1)
    }

    @Test func mediaDownloadIsCachedBySHA() async throws {
        let h = await paired()
        h.transport.on("GET", "/v1/reviews", .json(Self.list(Self.item())))
        h.transport.on("GET", "/v1/reviews/\(Self.id)/media/main",
                       Reply(status: 200, body: "data", headers: ["X-RD-Protocol": "1", "Content-Type": "video/mp4"]))
        await h.model.restore()
        let item = try #require(h.model.reviews.first)
        let media = try #require(item.videos.first)
        await h.model.loadReviewMedia(item, media)
        guard case .ready(let url) = h.model.reviewMedia[ReviewMediaState.key(reviewID: item.id, mediaID: "main")] else {
            Issue.record("받지 못함: \(String(describing: h.model.reviewMedia))"); return
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == "data")
        await h.model.loadReviewMedia(item, media)
        #expect(h.transport.count("GET", "/v1/reviews/\(Self.id)/media/main") == 1)
    }
}

@Suite("검토 알림 버튼과 목록 규칙")
struct ReviewPushOpenTests {
    @Test func parsesReviewActions() {
        let info: [AnyHashable: Any] = ["rd": ["kind": "review", "id": "rv_1", "rev": 2]]
        let approve = PushOpen(userInfo: info, actionIdentifier: "rd.review.approve")
        #expect(approve.target == .reviews && approve.action == .approve && approve.id == "rv_1" && approve.revision == 2)
        #expect(approve.action.isBackgroundDecision)
        #expect(PushOpen(userInfo: info, actionIdentifier: "rd.review.hold").action == .hold)
        #expect(PushOpen(userInfo: info, actionIdentifier: "rd.review.open").action == .reviewOpen)
        #expect(PushOpen(userInfo: info, actionIdentifier: "com.apple.UNNotificationDefaultActionIdentifier").action == .reviewOpen)
        // 종류가 맞지 않거나 id가 없으면 목록으로만 간다.
        #expect(PushOpen(userInfo: ["rd": ["kind": "build", "id": "b_1"]], actionIdentifier: "rd.review.approve").action == .show)
        #expect(PushOpen(userInfo: ["rd": ["kind": "review"]], actionIdentifier: "rd.review.approve").action == .show)
        #expect(PushOpen(userInfo: ["rd": ["kind": "review", "id": "rv_1", "rev": true]], actionIdentifier: "rd.review.hold").revision == nil)
        // 예전 알림은 그대로.
        #expect(PushOpen(userInfo: ["rd": ["kind": "build", "id": "b_1"]], actionIdentifier: "rd.install").action == .install)
    }

    @Test func outboxRules() {
        func entry(_ review: String, _ host: String = "h_1", age: TimeInterval = 0, id: String = UUID().uuidString) -> PendingReviewDecision {
            PendingReviewDecision(reviewId: review, title: "", revision: 1, decision: .hold, note: "", via: .app, decisionId: id,
                                  createdAt: t0.addingTimeInterval(-age), hostId: host)
        }
        var list = ReviewOutbox.adding(entry("a", id: "1"), to: [])
        list = ReviewOutbox.adding(entry("a", id: "2"), to: list)
        list = ReviewOutbox.adding(entry("b", "h_2", id: "3"), to: list)
        list = ReviewOutbox.adding(entry("c", age: ReviewOutbox.maxAge + 1, id: "4"), to: list)
        #expect(list.map(\.decisionId) == ["2", "3", "4"])
        let parts = ReviewOutbox.partition(list, hostId: "h_1", now: t0)
        #expect(parts.send.map(\.decisionId) == ["2"] && parts.keep.map(\.decisionId) == ["3"] && parts.drop.map(\.decisionId) == ["4"])
    }

    @Test func rowLimit() {
        let rows = Array(0..<12)
        #expect(RowLimit.visible(rows, expanded: false) == Array(0..<8))
        #expect(RowLimit.visible(rows, expanded: true) == rows)
        #expect(RowLimit.hidden(12, expanded: false) == 4 && RowLimit.hidden(5, expanded: false) == 0 && RowLimit.hidden(12, expanded: true) == 0)
    }
}
