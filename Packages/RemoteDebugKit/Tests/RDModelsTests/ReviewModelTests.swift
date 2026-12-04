import Foundation
import Testing
@testable import RDModels

/// docs/protocol-addenda.md U: 검토 항목, 답, 이벤트, 등록 내용의 JSON 모양.
@Suite struct ReviewModelTests {
    static let example = #"""
    {"id":"rv_3f9a1c2e7b10","itemId":"mv-2026-12-01-01","sourceBot":"스위프티","title":"12월 뮤직비디오 초안","summary":"후렴 2절",
     "reviewUrl":"https://example.com/review/abc","project":{"id":"0a1b2c3d4e5f","name":"SampleApp"},"revision":2,"state":"held",
     "createdAt":"2026-12-01T01:00:00Z","updatedAt":"2026-12-01T02:00:00Z",
     "media":[{"id":"m1","kind":"video","role":"primary","name":"draft.mp4","contentType":"video/mp4","size":48213312,"sha256":"aa"},
              {"id":"m2","kind":"image","role":"thumbnail","name":"thumb.jpg","contentType":"image/jpeg","size":81234,"sha256":"bb"}],
     "decision":{"decision":"hold","note":"","revision":2,"decidedAt":"2026-12-01T02:05:00Z","deviceId":"d_9c2e41b7","deviceName":"시험용 iPhone","via":"notification","decisionId":"A-1"},
     "history":[],"delivery":{"state":"delivered","attempts":1,"at":"2026-12-01T02:05:01Z"}}
    """#

    @Test func exampleRoundTrips() throws {
        let item = try RDJSON.decoder().decode(ReviewItem.self, from: Data(Self.example.utf8))
        #expect(item.state == .held)
        #expect(item.revision == 2)
        #expect(item.primaryMedia.map(\.id) == ["m1"])
        #expect(item.thumbnail?.id == "m2")
        #expect(item.decision?.via == .notification)
        #expect(item.hasDecision("A-1"))
        #expect(!item.hasDecision("B-2"))
        let back = try RDJSON.decoder().decode(ReviewItem.self, from: RDJSON.encoder().encode(item))
        #expect(back == item)
        let original = try JSONSerialization.jsonObject(with: Data(Self.example.utf8)) as? NSDictionary
        let encoded = try JSONSerialization.jsonObject(with: RDJSON.encoder().encode(item)) as? NSDictionary
        #expect(original == encoded)
    }

    @Test func minimalShapeAndUnknownValuesAreTolerated() throws {
        let json = #"{"id":"rv_1","title":"t","createdAt":"2026-12-01T01:00:00Z","state":"someday","extra":1,"#
            + #""media":[{"id":"m1","kind":"future_kind","role":"primary","name":"a","contentType":"x","size":1,"sha256":"c"}],"project":{"id":"bad id","name":"x"}}"#
        let item = try RDJSON.decoder().decode(ReviewItem.self, from: Data(json.utf8))
        #expect(item.state == .pending)
        #expect(item.revision == 1)
        #expect(item.updatedAt == item.createdAt)
        #expect(item.media.isEmpty)
        #expect(item.project == nil)
        #expect(item.decision == nil && item.history.isEmpty && item.delivery == nil)
    }

    @Test func inboxOrderPutsOpenItemsFirst() {
        func item(_ id: String, _ state: ReviewState, _ at: String) -> ReviewItem {
            ReviewItem(id: id, title: id, state: state, createdAt: at, updatedAt: at)
        }
        let list = [item("a", .approved, "2026-12-01T05:00:00Z"), item("b", .pending, "2026-12-01T01:00:00Z"),
                    item("c", .held, "2026-12-01T03:00:00Z")].sorted(by: ReviewItem.inboxOrder)
        #expect(list.map(\.id) == ["c", "b", "a"])
    }

    @Test func decidedEventIsACoreEvent() throws {
        let json = #"{"type":"review-decided","reviewId":"rv_3f9a1c2e7b10","revision":2,"decision":"approve","note":"","decisionId":"A-1","via":"app","decidedAt":"2026-12-01T02:05:00Z","deviceId":"d_1","deviceName":"폰","nodeName":"rd-phone-1"}"#
        let event = try RDJSON.decoder().decode(CoreEvent.self, from: Data(json.utf8))
        guard case .reviewDecided(let decided) = event else { Issue.record("검토 이벤트가 아님"); return }
        #expect(decided.decision == .approve && decided.revision == 2 && decided.deviceId == "d_1")
        #expect(event.type == "review-decided")
        let back = try RDJSON.decoder().decode(CoreEvent.self, from: RDJSON.encoder().encode(event))
        #expect(back == event)
        let unknown = try RDJSON.decoder().decode(CoreEvent.self, from: Data(#"{"type":"review-something"}"#.utf8))
        #expect(unknown == .unknown(type: "review-something"))
    }

    @Test func pushCategoryIncludesReview() {
        #expect(PushCategory.allCases.map(\.rawValue) == ["rd.build", "rd.link", "rd.file", "rd.review", "rd.review.inspect", "rd.pairing"])
    }

    @Test func specAcceptsCamelAndSnakeCase() throws {
        let snake = #"{"title":"t","review_url":"https://e.com","item_id":"x-1","source_bot":"bot","callback_url":"http://127.0.0.1:1/h","decision_file":"/tmp/d.json","media":[{"file_path":"/a.mp4"}]}"#
        let spec = try JSONDecoder().decode(ReviewSpec.self, from: Data(snake.utf8))
        #expect(spec.reviewUrl == "https://e.com" && spec.itemId == "x-1" && spec.sourceBot == "bot")
        #expect(spec.callbackUrl == "http://127.0.0.1:1/h" && spec.decisionFile == "/tmp/d.json")
        #expect(spec.media == [.init(path: "/a.mp4", role: .primary)])
        let camel = try JSONDecoder().decode(ReviewSpec.self, from: JSONEncoder().encode(spec))
        #expect(camel == spec)
    }

    @Test func rules() {
        #expect(ReviewRules.makeID(sourceBot: "스위프티", itemId: "a") == ReviewRules.makeID(sourceBot: "스위프티", itemId: "a"))
        #expect(ReviewRules.makeID(sourceBot: "스위프티", itemId: "a") != ReviewRules.makeID(sourceBot: "러니", itemId: "a"))
        #expect(ReviewRules.isValidReviewID(ReviewRules.makeID(sourceBot: "b", itemId: "a")))
        #expect(!ReviewRules.isValidReviewID("rv_../x"))
        #expect(ReviewRules.isValidReviewURL("https://example.com/x"))
        #expect(ReviewRules.isHTTPSReviewURL("https://example.com/x"))
        #expect(ReviewRules.isValidReviewURL("http://127.0.0.1:8080/preview"))
        #expect(!ReviewRules.isHTTPSReviewURL("http://127.0.0.1:8080/preview"))
        #expect(ReviewRules.isWebReviewURL("http://127.0.0.1:8080/preview"))
        #expect(ReviewRules.isValidReviewURL("oozoofrog://debug/open?tab=home#top"))
        #expect(!ReviewRules.isWebReviewURL("oozoofrog://debug/open?tab=home#top"))
        #expect(!ReviewRules.isValidReviewURL("http://"))
        #expect(!ReviewRules.isValidReviewURL("javascript:alert(1)"))
        #expect(!ReviewRules.isValidReviewURL("data:text/html,hi"))
        #expect(!ReviewRules.isValidReviewURL("file:///etc/passwd"))
        #expect(!ReviewRules.isValidReviewURL("rd-bundle://bundle/index.html"))
        #expect(ReviewRules.isLoopbackCallback("http://127.0.0.1:47123/hook"))
        #expect(ReviewRules.isLoopbackCallback("https://localhost/hook"))
        #expect(ReviewRules.isLoopbackCallback("http://[::1]:8080/hook"))
        #expect(!ReviewRules.isLoopbackCallback("https://example.com/hook"))
        #expect(!ReviewRules.isLoopbackCallback("http://user:pw@127.0.0.1/hook"))
        #expect(!ReviewRules.isLoopbackCallback("file:///tmp/x"))
        #expect(ReviewRules.isValidItemID("mv-2026:01_a.b"))
        #expect(!ReviewRules.isValidItemID("has space"))
        #expect(ReviewRules.isValidNote("줄\n바꿈"))
        #expect(!ReviewRules.isValidNote(String(repeating: "a", count: 4001)))
        #expect(ReviewRules.mediaType(forName: "a.MP4")?.kind == .video)
        #expect(ReviewRules.mediaType(forName: "a.jpeg")?.contentType == "image/jpeg")
        #expect(ReviewRules.mediaType(forName: "a.txt")?.kind == .document)
        #expect(ReviewRules.mediaType(forName: "a.mp3")?.kind == .audio)
        #expect(ReviewRules.mediaType(forName: "a.html")?.kind == .webBundle)
        #expect(ReviewRules.mediaType(forName: "a.zip")?.kind == .file)
        #expect(ReviewRules.mediaType(forName: "a.bin", allowGeneric: false) == nil)
        #expect(ReviewRules.mediaType(forName: "a.bin")?.kind == .file)
        #expect(!ReviewRules.isValidTitle(" "))
        #expect(!ReviewRules.isValidTitle("a\u{7}b"))
    }
}

/// 검토 묶음(동영상 여러 개, 썸네일 여러 개, 자막, 메타데이터)과 WebVTT 읽기.
@Suite struct ReviewBundleTests {
    @Test func bundleFieldsRoundTrip() throws {
        let json = #"""
        {"id":"rv_aaaaaaaaaaaa","title":"SE-0010","createdAt":"2026-12-01T01:00:00Z","metadata":[["회차","10"],{"key":"길이","value":"3:12"}],
         "media":[{"id":"main","kind":"video","role":"primary","name":"main.mp4","contentType":"video/mp4","size":1,"sha256":"a","label":"본편 16:9"},
                  {"id":"shorts","kind":"video","role":"primary","name":"shorts.mp4","contentType":"video/mp4","size":1,"sha256":"b","label":"쇼츠 9:16"},
                  {"id":"t1","kind":"image","role":"thumbnail","name":"a.jpg","contentType":"image/jpeg","size":1,"sha256":"c","label":"썸네일 A"},
                  {"id":"t2","kind":"image","role":"thumbnail","name":"b.jpg","contentType":"image/jpeg","size":1,"sha256":"d","label":"썸네일 B"},
                  {"id":"sub","kind":"subtitle","role":"primary","name":"main.vtt","contentType":"text/vtt; charset=utf-8","size":1,"sha256":"e","label":"본편 자막","forMedia":"main"}]}
        """#
        let item = try JSONDecoder().decode(ReviewItem.self, from: Data(json.utf8))
        #expect(item.metadata == [.init(key: "회차", value: "10"), .init(key: "길이", value: "3:12")])
        #expect(item.videos.map(\.displayName) == ["본편 16:9", "쇼츠 9:16"])
        #expect(item.images.count == 2 && item.thumbnail?.id == "t1")
        #expect(item.subtitles(for: item.videos[0]).map(\.id) == ["sub"])
        #expect(item.subtitles(for: item.videos[1]).isEmpty)
        let back = try JSONDecoder().decode(ReviewItem.self, from: JSONEncoder().encode(item))
        #expect(back == item)
        #expect(ReviewRules.mediaType(forName: "x.VTT")?.contentType == "text/vtt; charset=utf-8")
        #expect(ReviewRules.isValidMetadata(item.metadata))
        #expect(!ReviewRules.isValidMetadata([.init(key: "", value: "x")]))
    }

    @Test func specMediaFields() throws {
        let spec = try JSONDecoder().decode(ReviewSpec.self, from: Data(#"""
        {"title":"t","metadata":[["회차","10"]],"media":[{"path":"/a.mp4","id":"main","label":"본편"},{"file_path":"/a.vtt","for_media":"main"}]}
        """#.utf8))
        #expect(spec.metadata == [.init(key: "회차", value: "10")])
        #expect(spec.media[0].id == "main" && spec.media[0].label == "본편")
        #expect(spec.media[1].forMedia == "main")
    }

    @Test func webVTTParsesCuesAndSkipsBlocks() throws {
        let text = "\u{FEFF}WEBVTT - 본편\r\n\r\nNOTE 메모\r\n무시\r\n\r\nSTYLE\r\n::cue {}\r\n\r\n1\r\n00:00:01.000 --> 00:00:02.500 align:start\r\n<v 화자>안녕 &amp; <i>반가워</i>\r\n둘째 줄\r\n\r\n00:03.000 --> 00:04.000\r\n<00:03.500>짧은 형식\r\n\r\n잘못된 --> 블록\r\n"
        let cues = try WebVTT.parse(text)
        #expect(cues.count == 2)
        #expect(cues[0].start == 1 && cues[0].end == 2.5 && cues[0].text == "안녕 & 반가워\n둘째 줄")
        #expect(cues[1].start == 3 && cues[1].text == "짧은 형식")
        #expect(WebVTT.active(cues, at: 1.2).map(\.id) == [0])
        #expect(WebVTT.active(cues, at: 2.5).isEmpty)
        #expect(throws: WebVTT.ParseError.missingHeader) { try WebVTT.parse("1\n00:01.000 --> 00:02.000\nx") }
        #expect(WebVTT.format(62.5) == "01:02.500")
        #expect(WebVTT.format(3725.0004) == "1:02:05.000")
        #expect(WebVTT.seconds("00:61.000") == nil)
    }
}
