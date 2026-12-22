import Foundation
import RDModels
import Testing

@testable import PhoneClientKit

private let resourcePath = "/v1/resources/r_abc123"
private let reviewPath = "/v1/reviews/rv_111122223333/media/m_video"
private let revisionPath = "/v1/reviews/rv_111122223333/revisions/2/media/m_video"
private let sha = String(repeating: "ab", count: 32)

private extension Reply {
    static func partial(_ data: Data, first: Int64, total: Int64, eTag: String? = nil, contentType: String = "video/mp4") -> Reply {
        var reply = Reply.binary(data, contentType: contentType, status: 206)
        reply.headers["Content-Range"] = "bytes \(first)-\(first + Int64(data.count) - 1)/\(total)"
        if let eTag { reply.headers["ETag"] = eTag }
        return reply
    }
}

private func bytes(_ count: Int, seed: UInt8 = 0) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0) &+ seed })
}

private let descriptor = ResourceDescriptor(id: "r_abc123", name: "song.flac", size: 4096, sha256: sha, publishedAt: t0)
private let video = ReviewMedia(id: "m_video", kind: .video, role: .primary, name: "cut.mov", contentType: "video/quicktime", size: 4096, sha256: sha)

@Suite("스트리밍 형식 판정")
struct MediaStreamTypeTests {
    private static let table: [(String, String, String, Bool)] = [
        ("a.mp4", "video/mp4", "public.mpeg-4", false),
        ("a.m4v", "video/x-m4v", "com.apple.m4v-video", false),
        ("a.mov", "video/quicktime", "com.apple.quicktime-movie", false),
        ("a.mp3", "audio/mpeg", "public.mp3", true),
        ("a.m4a", "audio/mp4", "com.apple.m4a-audio", true),
        ("a.wav", "audio/wav", "com.microsoft.waveform-audio", true),
        ("a.aac", "audio/aac", "public.aac-audio", true),
        ("a.aiff", "audio/aiff", "public.aiff-audio", true),
        ("a.aif", "audio/aiff", "public.aiff-audio", true),
        ("a.caf", "audio/x-caf", "com.apple.coreaudio-format", true),
        ("a.flac", "audio/flac", "org.xiph.flac", true),
    ]

    @Test(arguments: table)
    func knownExtensions(_ row: (String, String, String, Bool)) {
        let (name, mime, uti, audio) = row
        #expect(MediaStreamType.isStreamable(fileName: name))
        #expect(MediaStreamType.isStreamableAudio(fileName: name) == audio)
        #expect(MediaStreamType.isStreamableVideo(fileName: name) == !audio)
        #expect(MediaStreamType.mimeType(forFileName: name) == mime)
        #expect(MediaStreamType.utiIdentifier(fileName: name, contentType: nil) == uti)
        // 확장자가 대문자여도 같다.
        #expect(MediaStreamType.utiIdentifier(fileName: name.uppercased(), contentType: "application/octet-stream") == uti)
    }

    @Test(arguments: ["doc.pdf", "bundle.zip", "notes.txt", "noextension", "movie.mkv"])
    func nonMedia(_ name: String) {
        #expect(!MediaStreamType.isStreamable(fileName: name))
        #expect(!MediaStreamType.isStreamableAudio(fileName: name))
        #expect(!MediaStreamType.isStreamableVideo(fileName: name))
        #expect(MediaStreamType.mimeType(forFileName: name) == nil)
    }

    @Test func utiFallsBackToMIMEThenData() {
        #expect(MediaStreamType.utiIdentifier(fileName: "x.bin", contentType: "video/mp4; codecs=avc1") == "public.mpeg-4")
        #expect(MediaStreamType.utiIdentifier(fileName: "x.bin", contentType: nil) == "public.data")
        #expect(MediaStreamType.utiIdentifier(fileName: "x.bin", contentType: "nonsense/unknown-type") == "public.data")
    }

    @Test func chunkRanges() {
        let kib: Int64 = 1024
        #expect(MediaStreamType.nextChunkRange(currentOffset: 0, endOffset: 10_000_000, isInitial: true) == 0..<(256 * kib))
        #expect(MediaStreamType.nextChunkRange(currentOffset: 256 * kib, endOffset: 10_000_000, isInitial: false) == (256 * kib)..<(1280 * kib))
        #expect(MediaStreamType.nextChunkRange(currentOffset: 256 * kib, endOffset: 10_000_000, isInitial: false, maxChunkSize: 256 * kib) == (256 * kib)..<(512 * kib))
        #expect(MediaStreamType.nextChunkRange(currentOffset: 256 * kib, endOffset: 10_000_000, isInitial: false, maxChunkSize: 512 * kib) == (256 * kib)..<(768 * kib))
        #expect(MediaStreamType.nextChunkRange(currentOffset: 256 * kib, endOffset: 10_000_000, isInitial: false, maxChunkSize: 1) == (256 * kib)..<(512 * kib))
        #expect(MediaStreamType.nextChunkRange(currentOffset: 100, endOffset: 150, isInitial: true) == 100..<150)
        #expect(MediaStreamType.nextChunkRange(currentOffset: 150, endOffset: 150, isInitial: false).isEmpty)
        #expect(MediaStreamType.nextChunkRange(currentOffset: 200, endOffset: 150, isInitial: false).isEmpty)
        #expect(MediaStreamType.nextChunkRange(currentOffset: Int64.max - 10, endOffset: Int64.max, isInitial: false) == (Int64.max - 10)..<Int64.max)
    }

    @Test func targetProperties() {
        let resource = MediaStreamTarget.resource(descriptor)
        #expect(resource.fileName == "song.flac")
        #expect(resource.expectedSize == 4096)
        #expect(resource.expectedSHA256 == sha)
        #expect(resource.contentType == "audio/flac")
        #expect(resource.isAudioOnly)

        let review = MediaStreamTarget.reviewMedia(reviewID: "rv_111122223333", revision: 2, media: video)
        #expect(review.contentType == "video/quicktime")
        #expect(!review.isAudioOnly)
        #expect(review.cacheKey != MediaStreamTarget.reviewMedia(reviewID: "rv_111122223333", revision: nil, media: video).cacheKey)
        #expect(review.cacheKey != resource.cacheKey)
        #expect(review.cacheKey == MediaStreamTarget.reviewMedia(reviewID: "rv_111122223333", revision: 2, media: video).cacheKey)
    }
}

@Suite("Range 받기")
struct HostAPIRangeTests {
    let transport = FakeTransport()
    var api: HostAPI {
        HostAPI(host: hostFQDN, transport: transport, client: ClientInfo(osVersion: "26.1", appVersion: "0.1.0"))!
    }

    @Test func partialContentParsesContentRange() async throws {
        let data = bytes(100)
        transport.on("GET", resourcePath, .partial(data, first: 1000, total: 4096, eTag: "\"\(sha)\""))
        let chunk = try await api.fetchResourceRange(id: "r_abc123", range: 1000..<1100, expectedSHA256: sha)
        #expect(chunk.data == data)
        #expect(chunk.startOffset == 1000)
        #expect(chunk.totalLength == 4096)
        #expect(chunk.contentType == "video/mp4")
        let request = try #require(transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "Range") == "bytes=1000-1099")
        #expect(request.value(forHTTPHeaderField: "If-Match") == "\"\(sha)\"")
        #expect(request.value(forHTTPHeaderField: "X-RD-Client") == "iOS/26.1")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.timeoutInterval == HostAPI.Timeouts.standard.streamChunk)
        #expect(request.timeoutInterval == 45)
    }

    @Test func twoByteProbe() async throws {
        transport.on("GET", reviewPath, .partial(bytes(2), first: 0, total: 4096))
        let chunk = try await api.fetchReviewMediaRange(reviewID: "rv_111122223333", revision: nil, mediaID: "m_video", range: 0..<2)
        #expect(chunk.data.count == 2 && chunk.totalLength == 4096)
        #expect(transport.requests.first?.value(forHTTPHeaderField: "Range") == "bytes=0-1")
        #expect(transport.requests.first?.value(forHTTPHeaderField: "If-Match") == nil)
    }

    @Test func revisionPathIsUsed() async throws {
        transport.on("GET", revisionPath, .partial(bytes(10), first: 0, total: 10))
        _ = try await api.fetchReviewMediaRange(reviewID: "rv_111122223333", revision: 2, mediaID: "m_video", range: 0..<10)
        #expect(transport.count("GET", revisionPath) == 1)
    }

    @Test func fullBodyIsSlicedTo200Range() async throws {
        let body = bytes(50)
        transport.on("GET", resourcePath, .binary(body, contentType: "audio/flac"))
        let chunk = try await api.fetchResourceRange(id: "r_abc123", range: 0..<20)
        #expect(chunk.data == body.subdata(in: 0..<20))
        #expect(chunk.startOffset == 0 && chunk.totalLength == 50)
        // 범위가 본문보다 길면 본문 끝까지만 돌려준다.
        let whole = try await api.fetchResourceRange(id: "r_abc123", range: 0..<100)
        #expect(whole.data == body && whole.totalLength == 50)
    }

    @Test func unsatisfiableRange() async throws {
        var reply = Reply.error("range_not_satisfiable", status: 416)
        reply.headers["Content-Range"] = "bytes */4096"
        transport.on("GET", resourcePath, reply)
        await #expect(throws: MediaStreamError.rangeNotSatisfiable(totalLength: 4096)) {
            try await api.fetchResourceRange(id: "r_abc123", range: 9000..<9100)
        }
        transport.set("GET", resourcePath, .error("range_not_satisfiable", status: 416))
        await #expect(throws: MediaStreamError.rangeNotSatisfiable(totalLength: nil)) {
            try await api.fetchResourceRange(id: "r_abc123", range: 9000..<9100)
        }
    }

    @Test func eTagMatchAcceptsWeakAndQuotedForms() async throws {
        for tag in ["\"\(sha)\"", "W/\"\(sha.uppercased())\"", sha] {
            transport.set("GET", resourcePath, .partial(bytes(4), first: 0, total: 4096, eTag: tag))
            let chunk = try await api.fetchResourceRange(id: "r_abc123", range: 0..<4, expectedSHA256: sha)
            #expect(chunk.eTag == tag)
        }
    }

    @Test func eTagMismatchIsRejected() async {
        transport.on("GET", resourcePath, .partial(bytes(4), first: 0, total: 4096, eTag: "\"deadbeef\""))
        await #expect(throws: MediaStreamError.eTagMismatch) {
            try await api.fetchResourceRange(id: "r_abc123", range: 0..<4, expectedSHA256: sha)
        }
    }

    @Test func ifMatchIsSentInsteadOfIfRange() async throws {
        transport.on("GET", resourcePath, .partial(bytes(4), first: 0, total: 4096))
        _ = try await api.fetchResourceRange(id: "r_abc123", range: 0..<4, expectedSHA256: sha)
        let request = try #require(transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "If-Match") == "\"\(sha)\"")
        #expect(request.value(forHTTPHeaderField: "If-Range") == nil)
    }

    @Test func preconditionFailedMapsToETagMismatch() async {
        transport.on("GET", resourcePath, Reply(status: 412, body: "", headers: ["X-RD-Protocol": "1"]))
        await #expect(throws: MediaStreamError.eTagMismatch) {
            try await api.fetchResourceRange(id: "r_abc123", range: 0..<4, expectedSHA256: sha)
        }
    }

    @Test func oversizedFullBodyIsRejected() async throws {
        let big = bytes(Int(MediaStreamType.chunkSize) * 2 + 1)
        transport.on("GET", resourcePath, .binary(big, contentType: "video/mp4"))
        // 처음부터 요청해도 상한을 넘으면 거절한다.
        await #expect(throws: MediaStreamError.invalidResponse) {
            try await api.fetchResourceRange(id: "r_abc123", range: 0..<1024)
        }
        // 작은 전체 본문이라도 중간부터 요청했는데 200이 오면 거절한다.
        transport.set("GET", resourcePath, .binary(bytes(50), contentType: "audio/flac"))
        await #expect(throws: MediaStreamError.invalidResponse) {
            try await api.fetchResourceRange(id: "r_abc123", range: 10..<20)
        }
    }

    @Test func malformedPartialResponsesAreRejected() async {
        var wrongStart = Reply.partial(bytes(4), first: 8, total: 4096)
        wrongStart.headers["Content-Range"] = "bytes 8-11/4096"
        var wrongLength = Reply.partial(bytes(4), first: 0, total: 4096)
        wrongLength.headers["Content-Range"] = "bytes 0-9/4096"
        var unknownTotal = Reply.partial(bytes(4), first: 0, total: 4096)
        unknownTotal.headers["Content-Range"] = "bytes 0-3/*"
        var missing = Reply.partial(bytes(4), first: 0, total: 4096)
        missing.headers["Content-Range"] = nil
        for reply in [wrongStart, wrongLength, unknownTotal, missing] {
            transport.set("GET", resourcePath, reply)
            await #expect(throws: MediaStreamError.invalidResponse) {
                try await api.fetchResourceRange(id: "r_abc123", range: 0..<4)
            }
        }
    }

    @Test func invalidRangesNeverHitTheNetwork() async {
        for range in [Int64(5)..<5, Int64(-1)..<4] {
            await #expect(throws: MediaStreamError.invalidRange) {
                try await api.fetchResourceRange(id: "r_abc123", range: range)
            }
        }
        #expect(transport.requests.isEmpty)
    }

    @Test func hostErrorsMapThroughHostAPIError() async {
        transport.on("GET", resourcePath, .error("resource_not_found", status: 404))
        await #expect(throws: HostAPIError(status: 404, code: "resource_not_found", message: "host says resource_not_found")) {
            try await api.fetchResourceRange(id: "r_abc123", range: 0..<4)
        }
        transport.set("GET", resourcePath, .error("not_paired", status: 403))
        await #expect(throws: HostAPIError(status: 403, code: "not_paired", message: "host says not_paired")) {
            try await api.fetchResourceRange(id: "r_abc123", range: 0..<4)
        }
    }

    @Test func missingProtocolHeaderIsRejected() async {
        var reply = Reply.partial(bytes(4), first: 0, total: 4096)
        reply.headers["X-RD-Protocol"] = nil
        transport.on("GET", resourcePath, reply)
        await #expect(throws: HostAPIError.protocolMismatch("missing X-RD-Protocol")) {
            try await api.fetchResourceRange(id: "r_abc123", range: 0..<4)
        }
    }

    @Test func badIdentifierIsRejected() async {
        await #expect(throws: HostAPIError.self) {
            try await api.fetchResourceRange(id: "../x", range: 0..<4)
        }
        #expect(transport.requests.isEmpty)
    }

    @Test func directLinkAttachesAuthorization() async throws {
        let direct = HostAPI(direct: DirectEndpoint(host: "192.168.0.10", port: 49152), authorization: "RD-Device d_1.T",
                             transport: transport, client: ClientInfo(osVersion: "26.1", appVersion: "0.1.0"))!
        transport.on("GET", resourcePath, .partial(bytes(4), first: 0, total: 4096))
        _ = try await direct.fetchResourceRange(id: "r_abc123", range: 0..<4)
        let request = try #require(transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "RD-Device d_1.T")
        #expect(request.url?.host == "192.168.0.10" && request.url?.port == 49152)
    }
}

@MainActor
@Suite("스트리밍 모델")
struct ClientModelStreamingTests {
    @Test func fetchRoutesDirectThenFallsBackToTailnet() async throws {
        let h = DirectHarness()
        let mac = h.serveMac()
        h.serveTailnet()
        await h.model.restore()
        let target = MediaStreamTarget.resource(descriptor)

        mac.on("GET", resourcePath, .partial(bytes(8), first: 0, total: 4096, eTag: sha))
        let direct = try await h.model.fetchMediaRange(target: target, range: 0..<8)
        #expect(direct.data.count == 8)
        let sent = try #require(mac.requests.last { $0.url?.path == resourcePath })
        #expect(sent.value(forHTTPHeaderField: "Authorization") == DirectHarness.authorization)
        #expect(h.tailnet.count("GET", resourcePath) == 0)

        mac.set("GET", resourcePath, .fail(.cannotConnectToHost))
        h.tailnet.on("GET", resourcePath, .partial(bytes(8, seed: 1), first: 8, total: 4096, eTag: sha))
        let fallback = try await h.model.fetchMediaRange(target: target, range: 8..<16)
        #expect(fallback.startOffset == 8 && fallback.data == bytes(8, seed: 1))
        #expect(h.tailnet.count("GET", resourcePath) == 1)
        #expect(h.tailnet.requests.last { $0.url?.path == resourcePath }?.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func reviewTargetUsesReviewMediaRoute() async throws {
        let h = Harness(tunnel: .connected, storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds()
        await h.model.restore()
        h.transport.on("GET", revisionPath, .partial(bytes(4), first: 0, total: 4096, eTag: sha))
        let target = MediaStreamTarget.reviewMedia(reviewID: "rv_111122223333", revision: 2, media: video)
        let chunk = try await h.model.fetchMediaRange(target: target, range: 0..<4)
        #expect(chunk.totalLength == 4096)
        let sent = h.transport.requests.last { $0.url?.path == revisionPath }
        #expect(sent?.value(forHTTPHeaderField: "If-Match") == "\"\(sha)\"")
    }

    @Test func cancelledFetchNeverStartsTheVPN() async {
        let h = Harness(tunnel: .off, storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds()
        await h.model.restore()
        let before = h.tunnel.autoStartCount
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await h.model.fetchMediaRange(target: .resource(descriptor), range: 0..<4)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(h.tunnel.autoStartCount == before)
    }

    @Test func fetchWithoutHostIsNotConnected() async {
        let h = Harness()
        await #expect(throws: MediaStreamError.notConnected) {
            try await h.model.fetchMediaRange(target: .resource(descriptor), range: 0..<4)
        }
    }

    @Test func fetchWithVPNOffAndNoDirectIsNotConnected() async {
        let h = Harness(tunnel: .off, storedHost: Harness.pairedHost)
        h.tunnel.autoStartConfiguration = .missing
        h.serveHostInfoAndBuilds()
        await h.model.restore()
        await #expect(throws: MediaStreamError.notConnected) {
            try await h.model.fetchMediaRange(target: .resource(descriptor), range: 0..<4)
        }
    }

    @Test func leaseKeepsVPNNeedUntilEndedAndEndIsIdempotent() {
        let h = Harness(tunnel: .connected, storedHost: Harness.pairedHost)
        #expect(!h.model.hasVPNNeed)
        let first = h.model.beginMediaStream()
        let second = h.model.beginMediaStream()
        #expect(first != second)
        #expect(h.model.hasVPNNeed)
        h.model.endMediaStream(first)
        #expect(h.model.hasVPNNeed)
        h.model.endMediaStream(first)
        #expect(h.model.hasVPNNeed)
        h.model.endMediaStream(second)
        #expect(!h.model.hasVPNNeed)
        h.model.endMediaStream(second)
        h.model.endMediaStream(UUID())
        #expect(!h.model.hasVPNNeed)
    }

    @Test func cachedReviewMediaURLIsNilUntilFileExists() throws {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("rd-stream-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cache) }
        let model = ClientModel(deviceName: "내 iPhone", client: ClientInfo(osVersion: "26.1", appVersion: "0.1.0"),
                                transport: FakeTransport(), store: InMemoryPairedHostStore(host: nil), opener: FakeOpener(),
                                tunnel: FakeTunnel(.off), clock: TestClock(), reviewCacheDirectory: cache,
                                iconStore: MemoryBuildIconStore())
        let item = ReviewItem(id: "rv_111122223333", title: "t", revision: 1, state: .pending, createdAt: "2026-12-01T00:00:00Z",
                              updatedAt: "2026-12-01T00:00:00Z", media: [video], checklist: [], optionGroups: [])
        #expect(model.cachedReviewMediaURL(for: item, media: video) == nil)
        let target = model.cachedReviewMediaURL(reviewID: item.id, media: video)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: target)
        #expect(model.cachedReviewMediaURL(for: item, media: video, revision: 2) == target)
    }
}
