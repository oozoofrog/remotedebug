import Foundation
import RDModels
import Synchronization
import Testing
@testable import MacHostKit

/// 웹훅 요청을 모으고 정해 둔 결과를 차례로 돌려준다.
final class FakeWebhook: ReviewWebhookTransport, @unchecked Sendable {
    let results = Mutex<[Result<Int, URLError>]>([])
    let requests = Mutex<[URLRequest]>([])
    init(_ results: [Result<Int, URLError>] = []) { self.results.withLock { $0 = results } }
    func post(_ request: URLRequest) async throws -> Int {
        requests.withLock { $0.append(request) }
        let next = results.withLock { $0.isEmpty ? .success(204) : $0.removeFirst() }
        return try next.get()
    }
    var sent: [URLRequest] { requests.withLock { $0 } }
}

/// 기다림을 기록만 하는 시계.
final class SleepLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [TimeInterval] = []
    func add(_ value: TimeInterval) { lock.withLock { values.append(value) } }
    var waits: [TimeInterval] { lock.withLock { values } }
}

final class TestNow: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_795_000_000)
    var now: Date { lock.withLock { date } }
    func advance(_ seconds: TimeInterval) { lock.withLock { date.addTimeInterval(seconds) } }
}

@MainActor
struct ReviewDeskWorld {
    let tmp: TempDir
    let paths: HostPaths
    let core = FakeHostCore()
    let tokens = MemoryReviewTokenStore()
    let webhook: FakeWebhook
    let sleeps = SleepLog()
    let clock = TestNow()
    let desk: ReviewDesk

    init(webhook: FakeWebhook = FakeWebhook()) throws {
        tmp = try TempDir("reviews")
        paths = HostPaths(root: tmp.path("state"))
        self.webhook = webhook
        let clock = clock
        let sleeps = sleeps
        desk = ReviewDesk(paths: paths, core: core, tokens: tokens, transport: webhook, now: { clock.now },
                          sleep: { seconds in sleeps.add(seconds) })
    }

    func reopen() -> ReviewDesk {
        let clock = clock
        return ReviewDesk(paths: paths, core: core, tokens: tokens, transport: webhook, now: { clock.now }, sleep: { _ in })
    }

    func file(_ name: String, _ text: String) throws -> String {
        let url = tmp.path("bot/" + name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url.path
    }

    /// 묶음 하나: 본편·쇼츠 동영상, 썸네일 둘, 본편 자막.
    func bundleSpec(itemId: String = "SE-0010", callback: String? = "http://127.0.0.1:47123/hook", decisionFile: String? = nil) throws -> ReviewSpec {
        ReviewSpec(title: "SE-0010 초안", summary: "요약", metadata: [.init(key: "회차", value: "10")], media: [
            .init(path: try file("main.mp4", "main"), role: .primary, label: "본편 16:9", id: "main"),
            .init(path: try file("shorts.mp4", "shorts"), role: .primary, label: "쇼츠 9:16", id: "shorts"),
            .init(path: try file("a.jpg", "a"), role: .thumbnail, label: "썸네일 A"),
            .init(path: try file("b.png", "b"), role: .thumbnail, label: "썸네일 B"),
            .init(path: try file("main.vtt", "WEBVTT\n"), label: "본편 자막", forMedia: "main"),
        ], itemId: itemId, sourceBot: "스위프티", callbackUrl: callback, callbackToken: "secret", decisionFile: decisionFile)
    }

    func decided(_ item: ReviewItem, _ decision: ReviewDecisionKind, id: String, note: String = "", revision: Int? = nil) -> ReviewDecidedEvent {
        ReviewDecidedEvent(reviewId: item.id, revision: revision ?? item.revision, decision: decision, note: note, decisionId: id, via: .notification,
                           decidedAt: RDTimestamp.string(clock.now), deviceId: "d_1", deviceName: "시험 iPhone", nodeName: "rd-phone")
    }
}

@MainActor
@Suite("검토 요청 보관과 전달")
struct ReviewDeskTests {
    @Test func registerCopiesMediaPublishesAndBumpsRevision() async throws {
        let w = try ReviewDeskWorld()
        w.desk.load()
        await w.desk.activate()
        var notified: [Int] = []
        w.desk.onNotify = { notified.append($0.revision) }
        let first = try await w.desk.register(try w.bundleSpec(), project: nil)
        #expect(first.id == ReviewRules.makeID(sourceBot: "스위프티", itemId: "SE-0010"))
        #expect(first.item.media.map(\.id) == ["main", "shorts", "m3", "m4", "m5"])
        #expect(first.item.media.last?.kind == .subtitle && first.item.media.last?.forMedia == "main")
        #expect(first.item.delivery?.state == .pending)
        #expect(first.hasCallbackToken && w.tokens.token(for: first.id) == "secret")
        let published = try #require(w.core.coreReviews[first.id])
        for (id, path) in published.mediaPaths {
            #expect(path.hasPrefix(w.paths.reviewsDir.path))
            #expect(FileManager.default.fileExists(atPath: path), "\(id)")
        }
        // 원본을 지워도 사본이 남는다.
        try FileManager.default.removeItem(atPath: try #require(first.mediaSources["main"]))
        let again = try await w.desk.register(try w.bundleSpec(), project: nil)
        #expect(again.item.revision == 2 && again.item.state == .pending)
        #expect(notified == [1, 2])
        // 저장한 파일에는 토큰이 없다.
        let saved = try String(contentsOf: w.paths.reviewsFile, encoding: .utf8)
        #expect(!saved.contains("secret"))
        #expect(saved.contains("127.0.0.1:47123"))
    }

    @Test func rejectsBadSpecs() async throws {
        let w = try ReviewDeskWorld()
        w.desk.load()
        let good = try w.bundleSpec()
        var cases: [ReviewSpec] = []
        var remote = good; remote.callbackUrl = "https://example.com/hook"; cases.append(remote)
        var noFolder = good; noFolder.decisionFile = w.tmp.path("missing/d.json").path; cases.append(noFolder)
        var relative = good; relative.media[0].path = "main.mp4"; cases.append(relative)
        var subtitleOnly = good; subtitleOnly.reviewUrl = nil; subtitleOnly.media = [.init(path: try w.file("only.vtt", "WEBVTT\n"))]; cases.append(subtitleOnly)
        var jsURL = good; jsURL.reviewUrl = "javascript:alert(1)"; cases.append(jsURL)
        var fileURL = good; fileURL.reviewUrl = "file:///etc/passwd"; cases.append(fileURL)
        var emptyHostHTTP = good; emptyHostHTTP.reviewUrl = "http://"; cases.append(emptyHostHTTP)
        var empty = good; empty.media = []; cases.append(empty)
        var badTarget = good; badTarget.media[4].forMedia = "nope"; cases.append(badTarget)
        var videoThumb = good; videoThumb.media[0].role = .thumbnail; cases.append(videoThumb)
        var title = good; title.title = " "; cases.append(title)
        for spec in cases {
            await #expect(throws: ReviewDeskFailure.self) { try await w.desk.register(spec, project: nil) }
        }
        #expect(w.desk.reviews.isEmpty)
    }

    @Test func decisionWritesFileAndDeliversWebhookWithHeaders() async throws {
        let w = try ReviewDeskWorld()
        let decisionPath = w.tmp.path("bot/decision.json").path
        w.desk.load()
        await w.desk.activate()
        let stored = try await w.desk.register(try w.bundleSpec(decisionFile: decisionPath), project: nil)
        w.desk.receive(w.decided(stored.item, .revise, id: "D-1", note: "자막 위치"))
        await w.desk.waitForDeliveries()
        let item = try #require(w.desk.reviews.first).item
        #expect(item.state == .revisionRequested && item.decision?.note == "자막 위치")
        #expect(item.delivery?.state == .delivered && item.delivery?.attempts == 1)
        let request = try #require(w.webhook.sent.first)
        #expect(request.url?.absoluteString == "http://127.0.0.1:47123/hook")
        #expect(request.value(forHTTPHeaderField: "X-RD-Event") == "review.decision")
        #expect(request.value(forHTTPHeaderField: "X-RD-Delivery") == "D-1")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
        let body = try JSONDecoder().decode(ReviewDecisionDocument.self, from: try #require(request.httpBody))
        #expect(body.type == "rd.review.decision" && body.decision == .revise && body.itemId == "SE-0010" && body.device.id == "d_1")
        let file = try JSONDecoder().decode(ReviewDecisionDocument.self, from: Data(contentsOf: URL(fileURLWithPath: decisionPath)))
        #expect(file == body)
        let mode = try FileManager.default.attributesOfItem(atPath: decisionPath)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        // 같은 결정 id는 다시 받지 않는다.
        w.desk.receive(w.decided(stored.item, .revise, id: "D-1", note: "자막 위치"))
        await w.desk.waitForDeliveries()
        #expect(w.webhook.sent.count == 1)
        // 코어에는 전달 상태가 다시 게시된다.
        #expect(w.core.coreReviews[stored.id]?.item.delivery?.state == .delivered)
    }

    @Test func webhookRetriesSixTimesThenFailsAndRedeliverStartsOver() async throws {
        let failures: [Result<Int, URLError>] = [.success(500), .failure(URLError(.cannotConnectToHost)), .success(502),
                                                 .failure(URLError(.timedOut)), .success(503), .success(500)]
        let w = try ReviewDeskWorld(webhook: FakeWebhook(failures))
        w.desk.load()
        let stored = try await w.desk.register(try w.bundleSpec(), project: nil)
        w.desk.receive(w.decided(stored.item, .approve, id: "D-2"))
        await w.desk.waitForDeliveries()
        var delivery = try #require(w.desk.reviews.first?.item.delivery)
        #expect(delivery.state == .failed && delivery.attempts == 6 && delivery.lastError == "HTTP 500")
        #expect(w.webhook.sent.count == 6)
        #expect(w.sleeps.waits == [5, 30, 120, 600, 1800])
        #expect(Set(w.webhook.sent.compactMap { $0.value(forHTTPHeaderField: "X-RD-Delivery") }) == ["D-2"])
        try w.desk.redeliver(stored.id)
        await w.desk.waitForDeliveries()
        delivery = try #require(w.desk.reviews.first?.item.delivery)
        #expect(delivery.state == .delivered && delivery.attempts == 1)
        #expect(w.webhook.sent.last?.value(forHTTPHeaderField: "X-RD-Delivery") == "D-2")
    }

    @Test func holdThenApproveKeepsHistoryAndOldRevisionOnlyAddsHistory() async throws {
        let w = try ReviewDeskWorld()
        w.desk.load()
        let stored = try await w.desk.register(try w.bundleSpec(callback: nil), project: nil)
        w.desk.receive(w.decided(stored.item, .hold, id: "H-1"))
        w.desk.receive(w.decided(stored.item, .approve, id: "A-1"))
        var item = try #require(w.desk.reviews.first).item
        #expect(item.state == .approved && item.history.map(\.decisionId) == ["H-1"])
        #expect(item.delivery == nil)
        let next = try await w.desk.register(try w.bundleSpec(callback: nil), project: nil)
        #expect(next.item.state == .pending && next.item.history.map(\.decisionId) == ["A-1", "H-1"])
        w.desk.receive(w.decided(stored.item, .hold, id: "OLD", revision: 1))
        item = try #require(w.desk.reviews.first).item
        #expect(item.state == .pending && item.decision == nil && item.history.first?.decisionId == "OLD")
        #expect(w.webhook.sent.isEmpty)
    }

    @Test func persistsAndRepublishesAfterRestart() async throws {
        let w = try ReviewDeskWorld()
        w.desk.load()
        let stored = try await w.desk.register(try w.bundleSpec(itemId: "SE-0011"), project: ResourceProject(id: "0a1b2c3d4e5f", name: "SampleApp"))
        let reopened = w.reopen()
        reopened.load()
        #expect(reopened.reviews.map(\.id) == [stored.id])
        #expect(reopened.reviews.first?.item.project?.name == "SampleApp")
        let failed = await reopened.activate()
        #expect(failed.isEmpty)
        #expect(w.core.coreReviews[stored.id]?.item.media.count == 5)
    }

    @Test func purgesClosedItemsAfterFourteenDaysButNeverOpenOnes() async throws {
        let w = try ReviewDeskWorld()
        w.desk.load()
        let open = try await w.desk.register(try w.bundleSpec(itemId: "OPEN", callback: nil), project: nil)
        let closed = try await w.desk.register(try w.bundleSpec(itemId: "DONE", callback: nil), project: nil)
        w.desk.receive(w.decided(closed.item, .approve, id: "A"))
        try await w.desk.withdraw(open.id)
        let held = try await w.desk.register(try w.bundleSpec(itemId: "HELD", callback: nil), project: nil)
        w.desk.receive(w.decided(held.item, .hold, id: "H"))
        w.clock.advance(ReviewDesk.closedRetention + 60)
        w.desk.purge()
        #expect(w.desk.reviews.map(\.id) == [held.id])
        #expect(!FileManager.default.fileExists(atPath: w.paths.reviewsDir.appendingPathComponent(closed.id).path))
        #expect(w.tokens.token(for: closed.id) == nil)
    }

    @Test func listFiltersAndFindByItemID() async throws {
        let w = try ReviewDeskWorld()
        w.desk.load()
        let a = try await w.desk.register(try w.bundleSpec(itemId: "A", callback: nil), project: nil)
        _ = try await w.desk.register(try w.bundleSpec(itemId: "B", callback: nil), project: nil)
        w.desk.receive(w.decided(a.item, .approve, id: "X"))
        #expect(w.desk.list(filter: "pending", bot: "").map(\.item.itemId) == ["B"])
        #expect(w.desk.list(filter: "done", bot: "").map(\.item.itemId) == ["A"])
        #expect(w.desk.list(filter: "all", bot: "러니").isEmpty)
        #expect(w.desk.find("A")?.id == a.id)
    }

    @Test func agentReviewJSONHasItemKeysAndNoToken() throws {
        let item = ReviewItem(id: "rv_aaaaaaaaaaaa", title: "t", createdAt: "2026-12-01T00:00:00Z", updatedAt: "2026-12-01T00:00:00Z")
        let review = AgentReview(stored: StoredReview(item: item, callbackUrl: "http://127.0.0.1:1/h", hasCallbackToken: true))
        let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(review)) as? [String: Any])
        #expect(object["id"] as? String == item.id && object["callbackUrl"] as? String == "http://127.0.0.1:1/h")
        #expect(object["hasCallbackToken"] as? Bool == true && object["callbackToken"] == nil)
        let back = try JSONDecoder().decode(AgentReview.self, from: JSONEncoder().encode(review))
        #expect(back.stored.item == item && back.stored.callbackUrl == review.stored.callbackUrl)
    }
}

@Suite("검토 알림")
struct ReviewPushTests {
    static let item = ReviewItem(id: "rv_aaaaaaaaaaaa", sourceBot: "스위프티", title: "SE-0010", revision: 2,
                                 createdAt: "2026-12-01T00:00:00Z", updatedAt: "2026-12-01T00:00:00Z")

    @Test func reviewPayloadCarriesCategoryIDRevisionAndThread() throws {
        let payload = PushPlanner.reviewNotification(Self.item, hideNames: false).payload()
        let object = try #require(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
        let aps = try #require(object["aps"] as? [String: Any])
        let rd = try #require(object["rd"] as? [String: Any])
        #expect(aps["category"] as? String == "rd.review" && aps["thread-id"] as? String == "rd.review")
        #expect(rd["kind"] as? String == "review" && rd["id"] as? String == Self.item.id && rd["rev"] as? Int == 2)
        let alert = try #require(aps["alert"] as? [String: Any])
        #expect(alert["title-loc-key"] as? String == "검토 요청 (수정본)" && alert["body"] as? String == "스위프티 · SE-0010")
    }

    @Test func hiddenNamesKeepIDButDropTitle() throws {
        let payload = PushPlanner.reviewNotification(Self.item, hideNames: true).payload()
        let text = String(decoding: payload, as: UTF8.self)
        #expect(!text.contains("SE-0010") && !text.contains("스위프티"))
        #expect(text.contains(Self.item.id) && text.contains(#""loc-key":"새 검토 요청이 있습니다""#))
    }

    @Test func existingPayloadsAreByteIdentical() {
        let build = APNsNotification(title: "새 빌드", body: "예시 앱 1.0 (35)", kind: .build, id: "b_0123abcd", category: .build, titleLocKey: "새 빌드")
        #expect(String(decoding: build.payload(), as: UTF8.self)
            == #"{"aps":{"alert":{"body":"예시 앱 1.0 (35)","title":"새 빌드","title-loc-key":"새 빌드"},"category":"rd.build","sound":"default"},"rd":{"id":"b_0123abcd","kind":"build"}}"#)
        #expect(String(decoding: PushPlanner.test.payload(), as: UTF8.self)
            == #"{"aps":{"alert":{"body":"시험 알림입니다","loc-key":"시험 알림입니다","title":"RemoteDebug"},"sound":"default"},"rd":{"kind":"test"}}"#)
    }

    @Test func requiredVerificationSelectsInspectCategory() throws {
        var inspected = Self.item
        inspected.checklist = [ReviewChecklistItem(id: "chk_1", title: "확인", required: true)]
        let payload = PushPlanner.reviewNotification(inspected, hideNames: false).payload()
        let object = try #require(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
        let aps = try #require(object["aps"] as? [String: Any])
        #expect(aps["category"] as? String == PushCategory.reviewInspect.rawValue)
    }
}
