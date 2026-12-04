import Foundation
import RDModels
import Testing
@testable import RDHostLogic

extension HostFixture {
    /// 미디어 파일을 게시 폴더에 쓰고 그 설명을 돌려준다.
    func writeMedia(_ name: String, _ text: String, id: String, role: ReviewMediaRole = .primary) throws -> (ReviewMedia, String) {
        let url = directory.appendingPathComponent("reviews").appendingPathComponent(UUID().uuidString + "-" + name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data(text.utf8)
        try data.write(to: url)
        let type = try #require(ReviewRules.mediaType(forName: name))
        return (ReviewMedia(id: id, kind: type.kind, role: role, name: name, contentType: type.contentType, size: Int64(data.count), sha256: digest(data)), url.path)
    }

    func reviewRequest(id: String = ReviewRules.makeID(sourceBot: "스위프티", itemId: "mv-1"), revision: Int = 1,
                       callback: Bool = false, url: String? = "https://example.com/review") throws -> ReviewPublishRequest {
        let (video, videoPath) = try writeMedia("draft.mp4", "0123456789", id: "m1")
        let (thumb, thumbPath) = try writeMedia("thumb.jpg", "jpg", id: "m2", role: .thumbnail)
        let now = hostTimestamp(clock.now())
        let item = ReviewItem(id: id, itemId: "mv-1", sourceBot: "스위프티", title: "12월 뮤직비디오 초안", summary: "후렴", reviewUrl: url,
                              revision: revision, createdAt: now, updatedAt: now, media: [video, thumb],
                              delivery: ReviewDelivery(state: callback ? .pending : .none))
        return ReviewPublishRequest(item: item, mediaPaths: ["m1": videoPath, "m2": thumbPath])
    }

    func decide(_ id: String, _ body: [String: Any], origin: HostOrigin = .tailnet(HostFixture.peer), headers: [(String, String)] = []) async throws -> HostResponse {
        await request("POST", "/v1/reviews/" + id + "/decision", body: try jsonText(body), headers: headers, origin: origin)
    }
}

@Suite("검토 요청")
struct ReviewTests {
    func body(_ decision: String, note: String = "", revision: Int = 1, id: String = UUID().uuidString, via: String = "app") -> [String: Any] {
        ["decision": decision, "note": note, "revision": revision, "decisionId": id, "via": via]
    }

    @Test("목록, 항목, 미디어 범위와 게시 취소")
    func 목록과미디어() async throws {
        let fixture = try HostFixture()
        let request = try fixture.reviewRequest()
        let id = try fixture.host.publishReview(request)
        let list = await fixture.request("/v1/reviews")
        #expect(list.status == 200)
        #expect(header(list, "Cache-Control") == "no-store")
        struct List: Decodable { var reviews: [ReviewItem] }
        let items = try decode(list, as: List.self).reviews
        #expect(items.map(\.id) == [id])
        #expect(items.first?.media.count == 2)
        let wire = try JSONSerialization.jsonObject(with: responseData(list)) as? [String: Any]
        let first = (wire?["reviews"] as? [[String: Any]])?.first ?? [:]
        #expect(first["mediaPaths"] == nil && first["callbackUrl"] == nil)
        let one = await fixture.request("/v1/reviews/" + id)
        #expect(try decode(one, as: ReviewItem.self).title == "12월 뮤직비디오 초안")
        // 원본을 바꿔도 사본만 낸다.
        try Data("changed!!!".utf8).write(to: URL(fileURLWithPath: try #require(request.mediaPaths["m1"])))
        let media = await fixture.request("/v1/reviews/" + id + "/media/m1")
        #expect(media.status == 200)
        #expect(try responseData(media) == Data("0123456789".utf8))
        #expect(header(media, "Content-Type") == "video/mp4")
        #expect(header(media, "ETag") == "\"" + request.item.media[0].sha256 + "\"")
        let range = await fixture.request("GET", "/v1/reviews/" + id + "/media/m1", headers: [("range", "bytes=2-4")])
        #expect(range.status == 206)
        #expect(try responseData(range) == Data("234".utf8))
        let head = await fixture.request("HEAD", "/v1/reviews/" + id + "/media/m2")
        #expect(head.status == 200)
        for path in ["/v1/reviews/rv_000000000000", "/v1/reviews/" + id + "/media/m9", "/v1/reviews/rv_000000000000/media/m1"] {
            let missing = await fixture.request(path)
            #expect(try missing.status == 404 && errorCode(missing) == "review_not_found")
        }
        try fixture.host.unpublishReview(id: id)
        let gone = await fixture.request("/v1/reviews/" + id)
        #expect(gone.status == 404)
        expectError("review_not_found") { try fixture.host.unpublishReview(id: id) }
    }

    @Test("검토 미디어 스트리밍 프로브: 범위, If-Range, HEAD, 다중 범위 거절")
    func 미디어스트리밍() async throws {
        let fixture = try HostFixture()
        let request = try fixture.reviewRequest()
        let id = try fixture.host.publishReview(request)
        let path = "/v1/reviews/" + id + "/media/m1"
        try await expectStreaming(fixture, path: path, etag: "\"" + request.item.media[0].sha256 + "\"")
    }

    @Test("이전 수정본 미디어도 같은 스트리밍 규칙을 따른다")
    func 수정본미디어스트리밍() async throws {
        let fixture = try HostFixture()
        let id = ReviewRules.makeID(sourceBot: "스위프티", itemId: "mv-1")
        let (old, oldPath) = try fixture.writeMedia("draft.mp4", "0123456789", id: "m1")
        let (current, currentPath) = try fixture.writeMedia("draft.mp4", "ABCDEFGHIJ", id: "m1")
        let now = hostTimestamp(fixture.clock.now())
        let snapshot = ReviewRevisionSnapshot(revision: 1, updatedAt: now, title: "v1", media: [old], availableMediaIds: ["m1"])
        let item = ReviewItem(id: id, itemId: "mv-1", sourceBot: "스위프티", title: "v2", revision: 2, createdAt: now, updatedAt: now,
                              media: [current], revisions: [snapshot])
        try fixture.host.publishReview(ReviewPublishRequest(item: item, mediaPaths: ["m1": currentPath], revisionMediaPaths: ["1/m1": oldPath]))
        try await expectStreaming(fixture, path: "/v1/reviews/" + id + "/revisions/1/media/m1", etag: "\"" + old.sha256 + "\"")
    }

    private func expectStreaming(_ fixture: HostFixture, path: String, etag: String) async throws {
        let full = await fixture.request(path)
        #expect(full.status == 200 && header(full, "Content-Type") == "video/mp4" && header(full, "Accept-Ranges") == "bytes")
        let head = await fixture.request("HEAD", path)
        #expect(head.status == 200 && header(head, "Content-Type") == "video/mp4" && header(head, "Accept-Ranges") == "bytes")
        let probe = await fixture.request("GET", path, headers: [("range", "bytes=0-1")])
        #expect(probe.status == 206 && header(probe, "Content-Range") == "bytes 0-1/10")
        #expect(try responseData(probe).count == 2)
        let open = await fixture.request("GET", path, headers: [("range", "bytes=0-")])
        #expect(open.status == 206 && header(open, "Content-Range") == "bytes 0-9/10")
        let moov = await fixture.request("GET", path, headers: [("range", "bytes=-4")])
        #expect(moov.status == 206 && header(moov, "Content-Range") == "bytes 6-9/10")
        let beyond = await fixture.request("GET", path, headers: [("range", "bytes=10-")])
        #expect(beyond.status == 416 && header(beyond, "Content-Range") == "bytes */10")
        let multi = await fixture.request("GET", path, headers: [("range", "bytes=0-1,6-7")])
        #expect(multi.status == 200 && header(multi, "Content-Type") == "video/mp4")
        multi.onFinished?(10, true)
        let match = await fixture.request("GET", path, headers: [("range", "bytes=2-3"), ("if-range", etag)])
        #expect(match.status == 206 && header(match, "Content-Range") == "bytes 2-3/10")
        let ifMatch = await fixture.request("GET", path, headers: [("range", "bytes=2-3"), ("if-match", etag)])
        #expect(ifMatch.status == 206 && header(ifMatch, "Content-Range") == "bytes 2-3/10")
        #expect(try responseData(ifMatch).count == 2)
        for sent in [[("range", "bytes=2-3"), ("if-match", "\"stale\"")], [("if-match", "\"stale\"")]] {
            let stale = await fixture.request("GET", path, headers: sent)
            #expect(stale.status == 412 && header(stale, "Content-Range") == nil)
            #expect(try responseData(stale).isEmpty)
        }
        let mismatch = await fixture.request("GET", path, headers: [("range", "bytes=2-3"), ("if-range", "\"stale\"")])
        #expect(mismatch.status == 200 && header(mismatch, "Content-Range") == nil)
    }

    @Test("허용 목록 밖의 기기는 모든 검토 경로에서 거절")
    func 인증() async throws {
        let fixture = try HostFixture(paired: false)
        let id = try fixture.host.publishReview(fixture.reviewRequest())
        for path in ["/v1/reviews", "/v1/reviews/" + id, "/v1/reviews/" + id + "/media/m1"] {
            let response = await fixture.request(path)
            #expect(try response.status == 403 && errorCode(response) == "not_paired")
        }
        let decision = try await fixture.decide(id, body("approve"))
        #expect(try decision.status == 403 && errorCode(decision) == "not_paired")
        #expect(fixture.drain().allSatisfy { if case .reviewDecided = $0 { false } else { true } })
    }

    @Test("승인: 기기 정보는 허용 목록에서, 이벤트 한 번, 같은 결정 id는 다시 받아도 한 번")
    func 승인() async throws {
        let fixture = try HostFixture()
        let id = try fixture.host.publishReview(fixture.reviewRequest(callback: true))
        _ = fixture.drain()
        var request = body("approve", note: "  좋아요  ", id: "D-1", via: "notification")
        request["deviceId"] = "d_fake"
        request["deviceName"] = "가짜"
        let response = try await fixture.decide(id, request)
        #expect(response.status == 200)
        struct Envelope: Decodable { var review: ReviewItem }
        let item = try decode(response, as: Envelope.self).review
        #expect(item.state == .approved)
        #expect(item.decision?.deviceId == "d_1" && item.decision?.deviceName == "시험 iPhone")
        #expect(item.decision?.note == "좋아요" && item.decision?.via == .notification)
        #expect(item.delivery?.state == .pending)
        let events = fixture.drain().compactMap { if case .reviewDecided(let e) = $0 { e } else { nil } }
        #expect(events.count == 1)
        #expect(events.first?.reviewId == id && events.first?.decision == .approve && events.first?.deviceId == "d_1")
        let again = try await fixture.decide(id, request)
        #expect(again.status == 200)
        #expect(fixture.drain().isEmpty)
        // 승인한 수정본은 닫힌다.
        let late = try await fixture.decide(id, body("hold"))
        #expect(try late.status == 409 && errorCode(late) == "review_closed")
    }

    @Test("보류 뒤에는 바꿀 수 있고 기록이 남는다. 수정 요청에는 메모가 필요하다")
    func 보류와수정요청() async throws {
        let fixture = try HostFixture()
        let id = try fixture.host.publishReview(fixture.reviewRequest())
        #expect(try await fixture.decide(id, body("hold")).status == 200)
        #expect(try await fixture.decide(id, body("hold", note: "내일 다시")).status == 200)
        let noNote = try await fixture.decide(id, body("revise"))
        #expect(try noNote.status == 400 && errorCode(noNote) == "bad_request")
        let revise = try await fixture.decide(id, body("revise", note: "자막을 위로"))
        struct Envelope: Decodable { var review: ReviewItem }
        let item = try decode(revise, as: Envelope.self).review
        #expect(item.state == .revisionRequested)
        #expect(item.history.map(\.decision) == [.hold, .hold])
        #expect(item.delivery?.state == ReviewDeliveryState.none)
        #expect(try await fixture.decide(id, body("approve")).status == 409)
    }

    @Test("수정본이 바뀌면 409 review_changed, 다시 게시하면 새 수정본으로 답한다")
    func 수정본() async throws {
        let fixture = try HostFixture()
        let id = try fixture.host.publishReview(fixture.reviewRequest())
        #expect(try await fixture.decide(id, body("approve")).status == 200)
        var next = try fixture.reviewRequest(revision: 2)
        next.item.state = .pending
        try fixture.host.publishReview(next)
        let stale = try await fixture.decide(id, body("approve", revision: 1))
        #expect(try stale.status == 409 && errorCode(stale) == "review_changed")
        #expect(try await fixture.decide(id, body("approve", revision: 2)).status == 200)
    }

    @Test("본문 검증", arguments: [
        ["decision": "maybe", "revision": 1, "decisionId": "a"],
        ["decision": "approve", "revision": 1, "decisionId": ""],
        ["decision": "approve", "revision": 1, "decisionId": "has space"],
        ["decision": "approve", "revision": 1, "decisionId": "a", "via": "mail"],
        ["decision": "approve", "revision": 1, "decisionId": "a", "note": String(repeating: "가", count: 1400)],
        ["decision": "approve", "revision": "1", "decisionId": "a"],
    ] as [[String: any Sendable]])
    func 본문(_ input: [String: any Sendable]) async throws {
        let fixture = try HostFixture()
        let id = try fixture.host.publishReview(fixture.reviewRequest())
        let response = try await fixture.decide(id, input)
        #expect(try response.status == 400 && errorCode(response) == "bad_request")
    }

    @Test("상태를 바꾸는 요청 규칙과 없는 항목")
    func 요청규칙() async throws {
        let fixture = try HostFixture()
        let id = try fixture.host.publishReview(fixture.reviewRequest())
        let text = await fixture.request("POST", "/v1/reviews/" + id + "/decision", body: "{}", headers: [("content-type", "text/plain")])
        #expect(text.status == 415)
        let cross = try await fixture.decide(id, body("approve"), headers: [("sec-fetch-site", "cross-site")])
        #expect(try cross.status == 403 && errorCode(cross) == "origin_not_allowed")
        let get = await fixture.request("GET", "/v1/reviews/" + id + "/decision")
        #expect(get.status == 405)
        let missing = try await fixture.decide("rv_000000000000", body("approve"))
        #expect(try missing.status == 404 && errorCode(missing) == "review_not_found")
    }

    @Test("직접 연결 리스너도 기기 토큰으로 검토 경로를 받는다")
    func 직접연결() async throws {
        let fixture = try HostFixture(direct: true)
        let id = try fixture.host.publishReview(fixture.reviewRequest())
        let enrollment = try await fixture.enroll()
        let origin = HostOrigin.direct(remoteIP: "192.0.2.1")
        let headers = [("authorization", auth(enrollment))]
        #expect(await fixture.request("GET", "/v1/reviews", headers: headers, origin: origin).status == 200)
        #expect(await fixture.request("GET", "/v1/reviews/" + id + "/media/m1", headers: headers, origin: origin).status == 200)
        #expect(try await fixture.decide(id, body("hold"), origin: origin, headers: headers).status == 200)
        let none = await fixture.request("GET", "/v1/reviews", origin: origin)
        #expect(none.status == 403)
    }

    @Test("게시 검증: 경로, 해시, 한도, 주소, 미디어 종류")
    func 게시검증() throws {
        let fixture = try HostFixture()
        let good = try fixture.reviewRequest()
        var bad = good
        bad.item.media[0].sha256 = String(repeating: "0", count: 64)
        expectError("hash_mismatch") { try fixture.host.publishReview(bad) }
        let outside = try HostFixture()
        bad = good
        bad.mediaPaths["m1"] = try outside.reviewRequest().mediaPaths["m1"]
        expectError("path_outside_publish_dir") { try fixture.host.publishReview(bad) }
        let mutations: [(inout ReviewPublishRequest) -> Void] = [
            { $0.item.id = "../x" },
            { $0.item.title = "" },
            { $0.item.reviewUrl = "javascript:alert(1)" },
            { $0.item.reviewUrl = "file:///etc/passwd" },
            { $0.item.reviewUrl = "http://" },
            { $0.item.reviewUrl = nil; $0.item.media.removeAll() },
            { $0.item.itemId = "bad id" },
            { $0.item.revision = 0 },
            { $0.item.media[0].name = "draft.txt" },
            { $0.item.media[0].kind = .image },
            { $0.item.media[1].size = ReviewRules.maxThumbnailBytes + 1 },
            { $0.item.media[0].role = .thumbnail },
            { $0.item.media[0].label = String(repeating: "x", count: 65) },
            { $0.item.media[0].forMedia = "m1" },
            { $0.item.metadata = [ReviewMetadataEntry(key: "", value: "x")] },
            { $0.item.media[1].id = "m1" },
            { $0.item.media[0].size = ReviewRules.maxMediaBytes + 1 },
            { $0.item.project = ResourceProject(id: "bad id", name: "x") },
            { $0.mediaPaths.removeValue(forKey: "m1") },
        ]
        for mutate in mutations {
            var changed = good
            mutate(&changed)
            expectError("bad_request") { try fixture.host.publishReview(changed) }
        }
        let id = try fixture.host.publishReview(good)
        #expect(try fixture.host.publishReview(good) == id)
        #expect(fixture.host.reviewItems().count == 1)
    }

    @Test("같은 내용의 미디어는 다시 게시해도 복사하지 않고, 닫으면 사본이 지워진다")
    func 사본() throws {
        let fixture = try HostFixture()
        let request = try fixture.reviewRequest()
        let id = try fixture.host.publishReview(request)
        let first = fixture.host.locked { fixture.host.reviews[id]?.files["m1"]?.path }
        var again = request
        again.mediaPaths = [:]
        again.item.delivery = ReviewDelivery(state: .delivered, attempts: 1)
        try fixture.host.publishReview(again)
        let second = fixture.host.locked { fixture.host.reviews[id]?.files["m1"]?.path }
        #expect(first != nil && first == second)
        let path = try #require(second)
        fixture.host.close()
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test("JSON 입력 접점")
    func 제이슨() throws {
        let fixture = try HostFixture()
        let request = try fixture.reviewRequest()
        let id = try fixture.host.publishReview(json: JSONEncoder().encode(request))
        #expect(id == request.item.id)
        expectError("bad_request") { try fixture.host.publishReview(json: Data("{".utf8)) }
    }

    @Test("묶음: 동영상 둘, 썸네일 둘, 자막, 메타데이터. reviewUrl 없이도 된다")
    func 묶음() async throws {
        let fixture = try HostFixture()
        let (main, mainPath) = try fixture.writeMedia("main.mp4", "main-video", id: "main")
        let (shorts, shortsPath) = try fixture.writeMedia("shorts.mp4", "shorts-video", id: "shorts")
        let (a, aPath) = try fixture.writeMedia("a.jpg", "jpg-a", id: "t1", role: .thumbnail)
        let (b, bPath) = try fixture.writeMedia("b.png", "png-b", id: "t2", role: .thumbnail)
        var (sub, subPath) = try fixture.writeMedia("main.vtt", "WEBVTT\n\n00:01.000 --> 00:02.000\n안녕\n", id: "sub")
        sub.forMedia = "main"
        sub.label = "본편 자막"
        let now = hostTimestamp(fixture.clock.now())
        let item = ReviewItem(id: ReviewRules.makeID(sourceBot: "스위프티", itemId: "SE-0010"), itemId: "SE-0010", sourceBot: "스위프티",
                              title: "SE-0010", summary: "요약", metadata: [.init(key: "회차", value: "10")], createdAt: now, updatedAt: now,
                              media: [main, shorts, a, b, sub])
        let id = try fixture.host.publishReview(.init(item: item, mediaPaths: ["main": mainPath, "shorts": shortsPath, "t1": aPath, "t2": bPath, "sub": subPath]))
        let got = try decode(await fixture.request("/v1/reviews/" + id), as: ReviewItem.self)
        #expect(got.videos.count == 2 && got.images.count == 2 && got.subtitles.count == 1)
        #expect(got.metadata.first?.value == "10" && got.reviewUrl == nil)
        let vtt = await fixture.request("/v1/reviews/" + id + "/media/sub")
        #expect(header(vtt, "Content-Type") == "text/vtt; charset=utf-8")
        #expect(try String(decoding: responseData(vtt), as: UTF8.self).hasPrefix("WEBVTT"))
        var wrong = item
        wrong.media[4].forMedia = "t1"
        expectError("bad_request") { try fixture.host.publishReview(.init(item: wrong, mediaPaths: [:])) }
        var subtitleOnly = item
        subtitleOnly.media = [sub]
        subtitleOnly.media[0].forMedia = nil
        expectError("bad_request") { try fixture.host.publishReview(.init(item: subtitleOnly, mediaPaths: ["sub": subPath])) }
    }

    @Test("확장 미디어, 다중 리비전 보관, 초안 동기화, 검증 승인 차단 및 로컬 원자적 결정")
    func 검증확장() async throws {
        let fixture = try HostFixture()
        let (doc1, doc1Path) = try fixture.writeMedia("script.md", "v1\nline2\n", id: "doc")
        let (audio1, audio1Path) = try fixture.writeMedia("voice.m4a", "m4a-bytes", id: "aud")
        let (bundle1, bundle1Path) = try fixture.writeMedia("site.zip", "zip-bytes", id: "web")
        var web1 = bundle1
        web1.kind = .webBundle
        web1.entryPoint = "index.html"
        let (generic1, generic1Path) = try fixture.writeMedia("raw.bin", "bin-bytes", id: "bin")
        let now = hostTimestamp(fixture.clock.now())
        let id = ReviewRules.makeID(sourceBot: "스위프티", itemId: "EXT-1")

        let item1 = ReviewItem(
            id: id,
            itemId: "EXT-1",
            sourceBot: "스위프티",
            title: "확장 컨텐츠 v1",
            createdAt: now,
            updatedAt: now,
            media: [doc1, audio1, web1, generic1],
            checklist: [
                ReviewChecklistItem(id: "c1", title: "대본 확인", required: true, source: .bot),
                ReviewChecklistItem(id: "c2", title: "JSON", required: false, source: .system, autoStatus: .pass)
            ],
            optionGroups: [
                ReviewOptionGroup(id: "g1", title: "썸네일 선택", required: true, options: [
                    ReviewOption(id: "o1", label: "안 1"),
                    ReviewOption(id: "o2", label: "안 2")
                ])
            ]
        )
        try fixture.host.publishReview(ReviewPublishRequest(
            item: item1,
            mediaPaths: ["doc": doc1Path, "aud": audio1Path, "web": bundle1Path, "bin": generic1Path]
        ))
        _ = fixture.drain()

        // 초안 저장(PUT /v1/reviews/{id}/draft) + 버전 충돌(409 draft_conflict)
        let draftBody: [String: Any] = [
            "revision": 1,
            "baseVersion": 0,
            "note": "초안 메모",
            "checklist": [["id": "c1", "state": "passed"]],
            "annotations": [[
                "id": "ann1",
                "mediaId": "aud",
                "anchor": ["kind": "timecode", "seconds": 3.5],
                "body": "호흡 정리",
                "createdAt": now,
                "authorDevice": "시험 iPhone",
                "revision": 1
            ]],
            "selections": ["g1": ["o1"]]
        ]
        let draftResp = await fixture.request("PUT", "/v1/reviews/" + id + "/draft", body: try jsonText(draftBody))
        #expect(draftResp.status == 200)
        struct Envelope: Decodable { var review: ReviewItem }
        let drafted = try decode(draftResp, as: Envelope.self).review
        #expect(drafted.draft?.version == 1)
        #expect(drafted.draft?.annotations.count == 1)

        let draftEvents = fixture.drain().compactMap { if case .reviewDraftUpdated(let e) = $0 { e } else { nil } }
        #expect(draftEvents.count == 1 && draftEvents[0].draft.version == 1)

        let staleDraft = await fixture.request("PUT", "/v1/reviews/" + id + "/draft", body: try jsonText(draftBody))
        #expect(try staleDraft.status == 409 && errorCode(staleDraft) == "draft_conflict")

        // 잠금 화면 등 구조화 필드 없이 필수 항목을 어기는 승인(테스트용: 새 초안이 없는 v2로 검증)
        let (doc2, doc2Path) = try fixture.writeMedia("script.md", "v2\nline2\n", id: "doc")
        let rev1Snap = ReviewRevisionSnapshot(
            revision: 1,
            updatedAt: now,
            title: "확장 컨텐츠 v1",
            media: [doc1, audio1, web1, generic1],
            availableMediaIds: ["doc", "aud"]
        )
        let item2 = ReviewItem(
            id: id,
            itemId: "EXT-1",
            sourceBot: "스위프티",
            title: "확장 컨텐츠 v2",
            revision: 2,
            createdAt: now,
            updatedAt: now,
            media: [doc2, audio1],
            checklist: item1.checklist,
            optionGroups: item1.optionGroups,
            revisions: [rev1Snap]
        )
        try fixture.host.publishReview(ReviewPublishRequest(
            item: item2,
            mediaPaths: ["doc": doc2Path, "aud": audio1Path],
            revisionMediaPaths: ["1/doc": doc1Path, "1/aud": audio1Path]
        ))

        // 이전 리비전 미디어 서빙 확인
        let oldDocResp = await fixture.request("/v1/reviews/" + id + "/revisions/1/media/doc")
        #expect(oldDocResp.status == 200)
        #expect(try responseData(oldDocResp) == Data("v1\nline2\n".utf8))

        // 필수 체크·후보 미완료 상태에서 승인 시 409 verification_incomplete
        let blockedApprove = try await fixture.decide(id, body("approve", revision: 2, id: "DEC-BLK"))
        #expect(try blockedApprove.status == 409 && errorCode(blockedApprove) == "verification_incomplete")

        // Mac 로컬에서 원자적 결정(코멘트만으로 revise, 일반 note 비움)
        let localRevise = ReviewDecisionRequest(
            decision: .revise,
            note: "",
            revision: 2,
            decisionId: "DEC-MAC",
            via: .mac,
            annotations: [
                ReviewAnnotation(
                    id: "ann2",
                    mediaId: "doc",
                    anchor: .line(1),
                    body: "첫 줄 다듬기",
                    createdAt: now,
                    authorDevice: "Mac",
                    revision: 2
                )
            ]
        )
        let decidedByMac = try fixture.host.decideReviewLocally(id: id, request: localRevise, deviceName: "My Mac")
        #expect(decidedByMac.state == .revisionRequested)
        #expect(decidedByMac.decision?.via == .mac)
        #expect(decidedByMac.decision?.annotations?.count == 1)

        // Mac이 이미 닫은 수정본에 뒤늦게 온 iPhone 결정은 409 review_closed
        let latePhone = try await fixture.decide(id, body("hold", revision: 2, id: "DEC-PHONE"))
        #expect(try latePhone.status == 409 && errorCode(latePhone) == "review_closed")

        // delivery 상태만 갱신해도 decision·state 유지
        try fixture.host.updateReviewDelivery(id: id, delivery: ReviewDelivery(state: .delivered, attempts: 1))
        let afterDelivery = try decode(await fixture.request("/v1/reviews/" + id), as: ReviewItem.self)
        #expect(afterDelivery.state == .revisionRequested && afterDelivery.delivery?.state == .delivered)
    }
}
