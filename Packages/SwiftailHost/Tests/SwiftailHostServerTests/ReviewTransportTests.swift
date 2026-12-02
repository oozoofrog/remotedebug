import CryptoKit
import Foundation
import RDHostLogic
import RDModels
import Synchronization
import Testing

@testable import PhoneClientKit
@testable import SwiftailHostServer

/// 검토 요청(docs/protocol-addenda.md U): iPhone 앱의 `HostAPI`가 만든 요청을 tailnet 리스너와 직접 연결 리스너에 보낸다.
@Suite("검토 요청 전송", .serialized, .timeLimit(.minutes(2)))
struct ReviewTransportTests {
    static func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    /// 동영상 둘, 썸네일 하나, 자막 하나를 게시한다.
    static func publishBundle(_ harness: LogicHarness) throws -> ReviewItem {
        func write(_ name: String, _ data: Data, id: String, role: ReviewMediaRole = .primary, label: String? = nil) throws -> (ReviewMedia, String) {
            let url = harness.directory.appending(path: name)
            try data.write(to: url)
            let type = try #require(ReviewRules.mediaType(forName: name))
            return (ReviewMedia(id: id, kind: type.kind, role: role, name: name, contentType: type.contentType, size: Int64(data.count),
                                sha256: sha(data), label: label), url.path)
        }
        let video = Data((0..<20_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let (main, mainPath) = try write("main.mp4", video, id: "main", label: "본편 16:9")
        let (shorts, shortsPath) = try write("shorts.mp4", video.prefix(5000), id: "shorts", label: "쇼츠 9:16")
        let (thumb, thumbPath) = try write("thumb.jpg", Data("jpeg".utf8), id: "t1", role: .thumbnail, label: "썸네일 A")
        var (sub, subPath) = try write("main.vtt", Data("WEBVTT\n\n00:01.000 --> 00:02.000\n안녕\n".utf8), id: "sub", label: "본편 자막")
        sub.forMedia = "main"
        let now = RDTimestamp.string(Date())
        let item = ReviewItem(id: ReviewRules.makeID(sourceBot: "스위프티", itemId: "SE-0010"), itemId: "SE-0010", sourceBot: "스위프티",
                              title: "SE-0010", summary: "요약", metadata: [.init(key: "회차", value: "10")], createdAt: now, updatedAt: now,
                              media: [main, shorts, thumb, sub], delivery: ReviewDelivery(state: .pending))
        try harness.logic.publishReview(ReviewPublishRequest(item: item, mediaPaths: ["main": mainPath, "shorts": shortsPath, "t1": thumbPath, "sub": subPath]))
        return item
    }

    @Test func reviewMediaStreamsSingleRangesOverHTTP() async throws {
        let harness = try LogicHarness()
        try harness.pair(testPeer)
        let server = try await startPlain(harness.logic)
        defer { server.close() }
        let item = try Self.publishBundle(harness)
        let etag = "\"" + (item.media[0].sha256) + "\""
        let path = "/v1/reviews/\(item.id)/media/main"
        func fetch(_ method: String, _ extra: String = "") async throws -> RawClient.Response {
            let client = try await RawClient(port: server.port)
            await client.send("\(method) \(path) HTTP/1.1\r\nHost: x\r\n\(extra)Connection: close\r\n\r\n")
            return try #require(await client.response(headOnly: method == "HEAD"))
        }
        let probe = try await fetch("GET", "Range: bytes=0-1\r\n")
        #expect(probe.status == 206 && probe.headers["content-range"] == "bytes 0-1/20000" && probe.headers["content-length"] == "2")
        #expect(probe.headers["content-type"] == "video/mp4" && probe.headers["accept-ranges"] == "bytes" && probe.body.count == 2)
        let tail = try await fetch("GET", "Range: bytes=19000-\r\n")
        #expect(tail.status == 206 && tail.body.count == 1000 && tail.headers["content-range"] == "bytes 19000-19999/20000")
        let multi = try await fetch("GET", "Range: bytes=0-1,100-101\r\n")
        #expect(multi.status == 200 && multi.headers["content-type"] == "video/mp4" && multi.body.count == 20_000)
        let beyond = try await fetch("GET", "Range: bytes=20000-\r\n")
        #expect(beyond.status == 416 && beyond.headers["content-range"] == "bytes */20000")
        let match = try await fetch("GET", "Range: bytes=0-1\r\nIf-Range: \(etag)\r\n")
        #expect(match.status == 206)
        let mismatch = try await fetch("GET", "Range: bytes=0-1\r\nIf-Range: \"stale\"\r\n")
        #expect(mismatch.status == 200 && mismatch.body.count == 20_000)
        let head = try await fetch("HEAD")
        #expect(head.status == 200 && head.headers["content-length"] == "20000" && head.headers["accept-ranges"] == "bytes")
    }

    @Test func phoneReviewCallsWorkOnBothListeners() async throws {
        let directDirectory = try makeTestDirectory("review-direct")
        defer { try? FileManager.default.removeItem(at: directDirectory) }
        let identity = try DirectIdentity(directory: directDirectory)
        let portBox = Mutex(0)
        let harness = try LogicHarness(direct: { HostLogic.DirectInfo(id: identity.id, port: portBox.withLock { $0 }, spki: identity.spki) })
        let logic = harness.logic
        try harness.pair(testPeer)
        let tailnet = try await startPlain(logic)
        defer { tailnet.close() }
        let direct = try await DirectListener.start(identity: identity, handler: logic, loopbackOnly: true)
        defer { direct.close() }
        portBox.withLock { $0 = Int(direct.port) }
        let client = ClientInfo(osVersion: "26.1", appVersion: "0.2.0")
        let item = try Self.publishBundle(harness)

        let phone = try #require(HostAPI(host: LogicHarness.fqdn, transport: LoopbackTransport(port: tailnet.port, tls: false), client: client))
        let list = try await phone.reviews()
        #expect(list.map(\.id) == [item.id])
        #expect(list.first?.videos.count == 2 && list.first?.subtitles.first?.forMedia == "main")
        #expect(try await phone.review(id: item.id).metadata.first?.value == "10")
        for media in item.media {
            let file = try await phone.downloadReviewMedia(reviewID: item.id, media: media)
            defer { try? FileManager.default.removeItem(at: file) }
            #expect(Self.sha(try Data(contentsOf: file)) == media.sha256)
        }
        let held = try await phone.submitReviewDecision(reviewID: item.id, ReviewDecisionRequest(decision: .hold, revision: 1, decisionId: "T-1", via: .app))
        #expect(held.state == .held)

        let enrollment = try await phone.enrollDirect()
        let viaDirect = try #require(HostAPI(direct: DirectEndpoint(host: "192.168.1.20", port: Int(direct.port)),
                                             authorization: "RD-Device \(enrollment.deviceId).\(enrollment.token)",
                                             transport: LoopbackTransport(port: direct.port, tls: true), client: client))
        #expect(try await viaDirect.reviews().first?.state == .held)
        let approved = try await viaDirect.submitReviewDecision(reviewID: item.id,
            ReviewDecisionRequest(decision: .approve, note: "좋아요", revision: 1, decisionId: "T-2", via: .notification))
        #expect(approved.state == .approved && approved.history.count == 1 && approved.decision?.via == .notification)
        do {
            _ = try await viaDirect.submitReviewDecision(reviewID: item.id, ReviewDecisionRequest(decision: .hold, revision: 1, decisionId: "T-3", via: .app))
            Issue.record("닫힌 검토에 답이 들어감")
        } catch let error as HostAPIError {
            #expect(error.status == 409 && error.code == "review_closed")
        }
        let decided = harness.events.all.compactMap { if case .reviewDecided(let e) = $0.event { e } else { nil } }
        #expect(decided.map(\.decision) == [.hold, .approve])
        #expect(decided.allSatisfy { $0.deviceId == "d_1" })

        // 다중 리비전 및 초안 PUT 경로 전송 확인
        let doc1 = Data("rev1".utf8)
        let doc2 = Data("rev2".utf8)
        let doc1URL = harness.directory.appending(path: "doc1.md")
        let doc2URL = harness.directory.appending(path: "doc2.md")
        try doc1.write(to: doc1URL)
        try doc2.write(to: doc2URL)
        let mDoc1 = ReviewMedia(id: "doc", kind: .document, role: .primary, name: "doc.md",
                                contentType: "text/markdown; charset=utf-8", size: Int64(doc1.count), sha256: Self.sha(doc1))
        let mDoc2 = ReviewMedia(id: "doc", kind: .document, role: .primary, name: "doc.md",
                                contentType: "text/markdown; charset=utf-8", size: Int64(doc2.count), sha256: Self.sha(doc2))
        let snap1 = ReviewRevisionSnapshot(revision: 1, updatedAt: RDTimestamp.string(Date()), title: "문서 v1",
                                           media: [mDoc1], availableMediaIds: ["doc"])
        let extID = ReviewRules.makeID(sourceBot: "스위프티", itemId: "TR-EXT")
        let extItem = ReviewItem(id: extID, itemId: "TR-EXT", sourceBot: "스위프티", title: "문서 v2",
                                 revision: 2, createdAt: RDTimestamp.string(Date()), updatedAt: RDTimestamp.string(Date()),
                                 media: [mDoc2], revisions: [snap1])
        try logic.publishReview(ReviewPublishRequest(
            item: extItem,
            mediaPaths: ["doc": doc2URL.path],
            revisionMediaPaths: ["1/doc": doc1URL.path]
        ))
        let savedDraft = try await phone.saveReviewDraft(reviewID: extID, ReviewDraftRequest(revision: 2, baseVersion: 0, note: "실시간 초안"))
        #expect(savedDraft.draft?.version == 1 && savedDraft.draft?.note == "실시간 초안")
        let downloadedOld = try await viaDirect.downloadReviewMedia(reviewID: extID, revision: 1, media: mDoc1)
        defer { try? FileManager.default.removeItem(at: downloadedOld) }
        #expect(try Data(contentsOf: downloadedOld) == doc1)
    }
}
