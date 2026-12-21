import AVFoundation
import Foundation
import PhoneClientKit
import Synchronization
import Testing
import UIKit
@testable import RemoteDebug

/// 파일 하나를 흉내 내는 가짜 Mac. 받은 범위를 기록한다.
private final class FakeHost: Sendable {
    let bytes: Data
    /// 0이면 `bytes.count`.
    let reportedTotal: Int64
    /// 요청보다 이만큼 앞에서 시작하는 조각을 돌려준다(범위 정렬을 흉내).
    let leadingSlack: Int64
    private let log = Mutex<[Range<Int64>]>([])

    init(size: Int, reportedTotal: Int64 = 0, leadingSlack: Int64 = 0) {
        bytes = Data((0..<size).map { UInt8(truncatingIfNeeded: $0) })
        self.reportedTotal = reportedTotal
        self.leadingSlack = leadingSlack
    }

    var ranges: [Range<Int64>] { log.withLock { $0 } }

    func fetch(_ range: Range<Int64>) throws -> MediaStreamChunk {
        log.withLock { $0.append(range) }
        let total = reportedTotal > 0 ? reportedTotal : Int64(bytes.count)
        let lower = max(0, range.lowerBound - leadingSlack)
        let upper = min(range.upperBound, Int64(bytes.count))
        return MediaStreamChunk(data: bytes.subdata(in: Int(lower)..<Int(upper)), startOffset: lower, totalLength: total)
    }
}

private final class Sink: Sendable {
    private let store = Mutex<Data>(Data())
    var data: Data { store.withLock { $0 } }
    func append(_ data: Data) { store.withLock { $0.append(data) } }
}

@Suite("MediaStreamLoader")
struct MediaStreamLoaderTests {
    @Test("스트림 URL은 rd-stream 체계이고 원래 확장자를 남긴다")
    func streamURLKeepsExtension() throws {
        let id = UUID()
        let url = MediaStreamLoader.streamURL(fileName: "Demo Clip.MOV", id: id)
        #expect(url.scheme == "rd-stream")
        #expect(url.host() == "media")
        #expect(url.pathExtension == "mov")
        #expect(url.lastPathComponent == id.uuidString.lowercased() + ".mov")
        #expect(MediaStreamLoader.streamURL(fileName: "noext", id: id).pathExtension.isEmpty)
    }

    @Test("요청 끝: 끝까지 요청은 전체 길이, 범위 요청은 전체 길이를 넘지 않는다")
    func dataPlanEndOffset() {
        let toEnd = MediaStreamLoader.DataPlan(requestedOffset: 100, requestedLength: 2, currentOffset: 100, toEnd: true)
        #expect(toEnd.endOffset(totalLength: 5000) == 5000)
        let bounded = MediaStreamLoader.DataPlan(requestedOffset: 0, requestedLength: 2, currentOffset: 0, toEnd: false)
        #expect(bounded.endOffset(totalLength: 5000) == 2)
        let beyond = MediaStreamLoader.DataPlan(requestedOffset: 4000, requestedLength: 4000, currentOffset: 4500, toEnd: false)
        #expect(beyond.endOffset(totalLength: 5000) == 5000)
        let past = MediaStreamLoader.DataPlan(requestedOffset: 0, requestedLength: 10, currentOffset: 20, toEnd: false)
        #expect(past.endOffset(totalLength: 5000) == 20)
    }

    @Test("첫 조각은 256KiB, 이후 1MiB로 끝까지 받고 바이트가 원본과 같다")
    func pumpChunksWholeFile() async throws {
        let size = 2_500_000
        let host = FakeHost(size: size)
        let sink = Sink()
        let delivered = try await MediaStreamLoader.pump(from: 0, to: Int64(size), fetch: { try host.fetch($0) }) { data in
            sink.append(data)
            return true
        }
        #expect(delivered == Int64(size))
        #expect(sink.data == host.bytes)
        let kib: Int64 = 1024
        #expect(host.ranges == [0..<256 * kib, 256 * kib..<1280 * kib, 1280 * kib..<2304 * kib, 2304 * kib..<Int64(size)])
    }

    @Test("다음 조각을 현재 조각 전달 전에 미리 받아 지연 시간을 겹친다")
    func pumpPrefetchesNextChunkWhileDelivering() async throws {
        let kib: Int64 = 1024
        let size = Int(1500 * kib)
        let host = FakeHost(size: size)
        let startedSecond = Mutex(false)
        let sink = Sink()
        let delivered = try await MediaStreamLoader.pump(from: 0, to: Int64(size), fetch: { range in
            if range.lowerBound == 256 * kib {
                startedSecond.withLock { $0 = true }
            }
            return try host.fetch(range)
        }) { data in
            if sink.data.isEmpty {
                let deadline = ContinuousClock.now + .milliseconds(500)
                while !startedSecond.withLock({ $0 }), ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                #expect(startedSecond.withLock { $0 })
            }
            sink.append(data)
            return true
        }
        #expect(delivered == Int64(size))
        #expect(sink.data == host.bytes)
    }

    @Test("중간에서 시작하는 범위 요청은 그 위치부터 요청한 끝까지만 받는다")
    func pumpSeekRange() async throws {
        let host = FakeHost(size: 2_000_000)
        let sink = Sink()
        try await MediaStreamLoader.pump(from: 1_000_000, to: 1_000_010, fetch: { try host.fetch($0) }) { data in
            sink.append(data)
            return true
        }
        #expect(host.ranges == [1_000_000..<1_000_010])
        #expect(sink.data == host.bytes.subdata(in: 1_000_000..<1_000_010))
    }

    @Test("받는 쪽이 취소되면 다음 조각 전달 전에 멈추고 선읽기를 취소한다")
    func pumpStopsWhenDeliverRejects() async throws {
        let host = FakeHost(size: 2_000_000)
        let delivered = try await MediaStreamLoader.pump(from: 0, to: 2_000_000, fetch: { try host.fetch($0) }) { _ in false }
        #expect(delivered == 0)
        #expect(host.ranges.count <= 2)
    }

    @Test("Mac의 파일이 더 짧으면 알려 준 전체 길이에서 멈춘다")
    func pumpClampsToReportedTotal() async throws {
        let host = FakeHost(size: 300_000, reportedTotal: 300_000)
        let sink = Sink()
        let delivered = try await MediaStreamLoader.pump(from: 0, to: 10_000_000, fetch: { try host.fetch($0) }) { data in
            sink.append(data)
            return true
        }
        #expect(delivered == 300_000)
        #expect(host.ranges.count == 2)
        #expect(sink.data == host.bytes)
    }

    @Test("요청보다 앞에서 시작한 조각은 요청 위치부터 잘라 넘긴다")
    func pumpSlicesLeadingBytes() async throws {
        let host = FakeHost(size: 1000, leadingSlack: 10)
        let sink = Sink()
        try await MediaStreamLoader.pump(from: 100, to: 200, fetch: { try host.fetch($0) }) { data in
            sink.append(data)
            return true
        }
        #expect(sink.data == host.bytes.subdata(in: 100..<200))
    }

    @Test("요청 위치보다 뒤에서 시작한 조각은 오류다")
    func pumpRejectsGap() async throws {
        await #expect(throws: MediaStreamLoaderError.unexpectedChunk(expected: 0, received: 5)) {
            try await MediaStreamLoader.pump(from: 0, to: 100, fetch: { _ in
                MediaStreamChunk(data: Data(count: 10), startOffset: 5, totalLength: 100)
            }) { _ in true }
        }
    }

    @Test("작업이 취소되면 받기를 멈춘다")
    func pumpHonorsCancellation() async throws {
        let host = FakeHost(size: 2_000_000)
        let task = Task {
            try await MediaStreamLoader.pump(from: 0, to: 2_000_000, fetch: { range in
                try await Task.sleep(for: .seconds(5))
                return try host.fetch(range)
            }) { _ in true }
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test("타임아웃이 나면 조각 크기를 256KiB로 낮춰 재시도해 끝까지 받는다")
    func pumpRetriesTimeoutWithSmallerChunks() async throws {
        let kib: Int64 = 1024
        let size = Int(1400 * kib)
        let host = FakeHost(size: size)
        let seen = Mutex<[Range<Int64>]>([])
        let failedOnce = Mutex(false)
        let sink = Sink()
        let delivered = try await MediaStreamLoader.pump(
            from: 0,
            to: Int64(size),
            retryDelay: .zero,
            fetch: { range in
                seen.withLock { $0.append(range) }
                if range.lowerBound == 256 * kib, range.count == Int(MediaStreamType.chunkSize) {
                    let shouldFail = failedOnce.withLock { value -> Bool in
                        if value { return false }
                        value = true
                        return true
                    }
                    if shouldFail {
                        throw HostAPIError(status: 0, code: HostAPIError.timedOutCode, message: "simulated cellular congestion")
                    }
                }
                return try host.fetch(range)
            }
        ) { data in
            sink.append(data)
            return true
        }
        #expect(delivered == Int64(size))
        #expect(sink.data == host.bytes)
        let ranges = seen.withLock { $0 }
        // 두 번째 조각(256KiB..<1280KiB)이 타임아웃된 뒤 256KiB..<512KiB로 줄여서 재시도한다.
        #expect(ranges.contains(256 * kib..<1280 * kib))
        #expect(ranges.contains(256 * kib..<512 * kib))
    }

    @Test("재시도 대상이 아닌 오류(ETag 불일치 등)는 곧바로 던진다")
    func pumpDoesNotRetryNonTransientErrors() async throws {
        let attempts = Mutex(0)
        await #expect(throws: MediaStreamError.eTagMismatch) {
            try await MediaStreamLoader.pump(from: 0, to: 100, retryDelay: .zero, fetch: { _ in
                attempts.withLock { $0 += 1 }
                throw MediaStreamError.eTagMismatch
            }) { _ in true }
        }
        #expect(attempts.withLock { $0 } == 1)
    }

    // MARK: VPN 임대

    @Test("임대: 아무것도 받거나 재생하지 않으면 잡지 않는다")
    @MainActor
    func leaseIdleHoldsNothing() {
        let book = LeaseBook()
        let lease = book.makeLease()
        #expect(!lease.isHeld)
        #expect(book.begins == 0)
    }

    @Test("임대: 받는 동안만 잡고 다 받으면 놓는다")
    @MainActor
    func leaseFollowsLoading() {
        let book = LeaseBook()
        let lease = book.makeLease()
        lease.setLoading(true, generation: 1)
        #expect(lease.isHeld)
        lease.setLoading(false, generation: 2)
        #expect(!lease.isHeld)
        #expect(book.begins == 1)
        #expect(book.ends == 1)
    }

    @Test("임대: 늦게 도착한 받기 알림은 버린다")
    @MainActor
    func leaseIgnoresStaleLoading() {
        let book = LeaseBook()
        let lease = book.makeLease()
        lease.setLoading(false, generation: 2)
        lease.setLoading(true, generation: 1)
        #expect(!lease.isHeld)
        #expect(book.begins == 0)
    }

    @Test("임대: 재생하는 동안만 잡고 멈추면 바로 놓는다")
    @MainActor
    func leaseFollowsPlaying() {
        let book = LeaseBook()
        let lease = book.makeLease()
        lease.setPlaying(true)
        lease.setLoading(true, generation: 1)
        lease.setLoading(false, generation: 2)
        #expect(lease.isHeld)
        #expect(book.begins == 1)
        lease.setPlaying(false)
        #expect(!lease.isHeld)
        #expect(book.ends == 1)
    }

    @Test("임대: invalidate 뒤에는 놓고 다시 잡지 않는다")
    @MainActor
    func leaseInvalidateIsFinal() {
        let book = LeaseBook()
        let lease = book.makeLease()
        lease.setPlaying(true)
        lease.invalidate()
        #expect(!lease.isHeld)
        lease.setLoading(true, generation: 1)
        lease.setPlaying(true)
        #expect(!lease.isHeld)
        #expect(book.begins == 1)
        #expect(book.ends == 1)
    }

    @Test("임대: 잡은 채 사라지면 놓는다")
    @MainActor
    func leaseDeinitReleases() {
        let book = LeaseBook()
        do {
            let lease = book.makeLease()
            lease.setPlaying(true)
            #expect(lease.isHeld)
        }
        #expect(book.begins == 1)
        #expect(book.ends == 1)
    }

    // MARK: MediaPlayback

    @Test("재생: 스트림을 붙이기만 하면(재생 전) 임대를 잡지 않는다")
    @MainActor
    func playbackIdleStreamHoldsNoLease() {
        let book = LeaseBook()
        let playback = MediaPlayback()
        playback.stream(makeLoader(lease: book.makeLease()))
        #expect(playback.player != nil)
        #expect(playback.source == .streaming)
        #expect(playback.streamLoader?.lease?.isHeld == false)
        playback.stop()
        #expect(playback.player == nil)
        #expect(book.begins == book.ends)
    }

    @Test("재생: stop은 재생 중 잡은 임대를 놓는다")
    @MainActor
    func playbackStopReleasesLease() throws {
        let book = LeaseBook()
        let playback = MediaPlayback()
        playback.stream(makeLoader(lease: book.makeLease()))
        let lease = try #require(playback.streamLoader?.lease)
        lease.setPlaying(true)
        #expect(lease.isHeld)
        playback.stop()
        #expect(!lease.isHeld)
        #expect(book.begins == 1)
        #expect(book.ends == 1)
    }

    @Test("재생: 새 스트림으로 바꾸면 이전 임대를 놓는다")
    @MainActor
    func playbackReplaceReleasesPreviousLease() throws {
        let book = LeaseBook()
        let playback = MediaPlayback()
        playback.stream(makeLoader(lease: book.makeLease()))
        let first = try #require(playback.streamLoader?.lease)
        first.setPlaying(true)
        playback.stream(makeLoader(lease: book.makeLease()))
        #expect(!first.isHeld)
        #expect(playback.streamLoader?.lease?.isHeld == false)
        playback.stop()
        #expect(book.begins == book.ends)
    }

    @Test("재생: stop 없이 사라져도(전체 화면 중 상위 화면 제거) 임대를 놓는다")
    @MainActor
    func playbackDeinitReleasesLease() {
        let book = LeaseBook()
        do {
            let playback = MediaPlayback()
            playback.stream(makeLoader(lease: book.makeLease()))
            playback.streamLoader?.lease?.setPlaying(true)
            #expect(book.begins == 1)
        }
        #expect(book.ends == book.begins)
    }

    @Test("재생: 스트림이 실패하면 받은 오류 문구를 보이고 임대를 놓는다")
    @MainActor
    func playbackFailureShowsStreamErrorAndReleasesLease() async throws {
        let book = LeaseBook()
        let playback = MediaPlayback()
        let loader = MediaStreamLoader(
            fileName: "clip.mp4",
            expectedSize: 1_000_000,
            contentType: "video/mp4",
            isAudioOnly: false,
            lease: book.makeLease(),
            fetch: { _ in throw MediaStreamError.notConnected }
        )
        playback.stream(loader)
        let deadline = ContinuousClock.now + .seconds(10)
        while playback.failure == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(playback.failure == MediaStreamError.notConnected.errorDescription)
        #expect(playback.streamLoader == nil)
        // 늦게 도착한 받기 알림까지 처리한 뒤 확인한다.
        try await Task.sleep(for: .milliseconds(200))
        #expect(loader.lease?.isHeld == false)
        #expect(book.begins == book.ends)
        playback.stop()
    }

    @Test("재생: 무한 반복(isLooping)은 사용자 토글만 콜백을 호출하고 stop 뒤에도 유지된다")
    @MainActor
    func playbackLoopStatePersistsAndNotifiesOnUserToggle() {
        let book = LeaseBook()
        let playback = MediaPlayback()
        var toggled: [Bool] = []
        playback.onUserToggleLoop = { toggled.append($0) }

        #expect(!playback.isLooping)
        playback.setLooping(true)
        #expect(playback.isLooping)
        #expect(toggled.isEmpty)

        playback.stream(makeLoader(lease: book.makeLease()))
        #expect(playback.isLooping)
        playback.toggleLoop()
        #expect(!playback.isLooping)
        #expect(toggled == [false])

        playback.toggleLoop()
        #expect(playback.isLooping)
        #expect(toggled == [false, true])

        if let item = playback.player?.currentItem {
            playback.seek(to: 5)
            #expect(playback.current == 5)
            NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: item)
            #expect(playback.current == 0)
        }

        playback.stop()
        #expect(playback.isLooping)
    }

    @Test("펌프+캐시: 루프와 되감기에서 이미 받은 구간을 다시 요청하지 않는다")
    func pumpWithByteCacheAvoidsRefetchOnLoopAndSeek() async throws {
        let size = 400_000
        let host = FakeHost(size: size)
        let cache = MediaStreamByteCache(maxBytes: 1_024 * 1_024)
        let firstSink = Sink()
        let firstDelivered = try await MediaStreamLoader.pump(
            from: 0,
            to: Int64(size),
            cache: cache,
            fetch: { try host.fetch($0) }
        ) { data in
            firstSink.append(data)
            return true
        }
        #expect(firstDelivered == Int64(size))
        #expect(firstSink.data == host.bytes)
        let initialFetches = host.ranges.count
        #expect(initialFetches == 2)

        // 무한 반복(0부터 다시 재생) 및 구간 탐색은 네트워크를 전혀 타지 않는다.
        let loopSink = Sink()
        let loopDelivered = try await MediaStreamLoader.pump(
            from: 0,
            to: Int64(size),
            cache: cache,
            fetch: { try host.fetch($0) }
        ) { data in
            loopSink.append(data)
            return true
        }
        #expect(loopDelivered == Int64(size))
        #expect(loopSink.data == host.bytes)
        #expect(host.ranges.count == initialFetches)

        let seekSink = Sink()
        let seekDelivered = try await MediaStreamLoader.pump(
            from: 100_000,
            to: 300_000,
            cache: cache,
            fetch: { try host.fetch($0) }
        ) { data in
            seekSink.append(data)
            return true
        }
        #expect(seekDelivered == 200_000)
        #expect(seekSink.data == host.bytes.subdata(in: 100_000..<300_000))
        #expect(host.ranges.count == initialFetches)
    }

    @Test("캐시: 로더 invalidate는 인메모리 바이트 캐시를 즉시 비운다")
    func invalidateClearsByteCache() {
        let loader = MediaStreamLoader(
            fileName: "clip.mp4",
            expectedSize: 1000,
            contentType: "video/mp4",
            isAudioOnly: false,
            lease: nil,
            fetch: { _ in throw CancellationError() }
        )
        loader.byteCache.store(start: 0, data: Data(repeating: 0xAA, count: 128))
        #expect(loader.byteCache.byteCount == 128)
        loader.invalidate()
        #expect(loader.byteCache.byteCount == 0)
    }

    @Test("재생: ensureStream/ensureLocal은 같은 대상에서 AVPlayer·로더·임대를 유지한다")
    @MainActor
    func playbackEnsurePreservesSameTargetIdentity() throws {
        let book = LeaseBook()
        let playback = MediaPlayback()
        var makeCount = 0

        playback.ensureStream(targetKey: "stream-1") {
            makeCount += 1
            return makeLoader(lease: book.makeLease())
        }
        let firstPlayer = try #require(playback.player)
        let firstLoader = try #require(playback.streamLoader)
        let firstLease = try #require(firstLoader.lease)
        firstLease.setPlaying(true)

        playback.ensureStream(targetKey: "stream-1") {
            makeCount += 1
            return makeLoader(lease: book.makeLease())
        }
        #expect(makeCount == 1)
        #expect(playback.player === firstPlayer)
        #expect(playback.streamLoader === firstLoader)
        #expect(firstLease.isHeld)
        #expect(book.begins == 1)
        #expect(book.ends == 0)

        playback.ensureStream(targetKey: "stream-1", force: true) {
            makeCount += 1
            return makeLoader(lease: book.makeLease())
        }
        #expect(makeCount == 2)
        #expect(playback.player !== firstPlayer)
        #expect(!firstLease.isHeld)
        #expect(book.ends == 1)
        playback.stop()

        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("ensure-\(UUID().uuidString).mp4")
        FileManager.default.createFile(atPath: tempURL.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: tempURL) }

        playback.ensureLocal(tempURL, targetKey: "local-1")
        let localPlayer = try #require(playback.player)
        playback.ensureLocal(tempURL, targetKey: "local-1")
        #expect(playback.player === localPlayer)
        playback.stop()
    }

    @Test("재생: switchToLocal은 같은 AVPlayer를 유지한 채 항목만 교체하고 임대를 놓는다")
    @MainActor
    func playbackSwitchToLocalKeepsPlayerAndReleasesStreamLease() throws {
        let book = LeaseBook()
        let playback = MediaPlayback()
        playback.stream(makeLoader(lease: book.makeLease()), targetKey: "stream-1")
        let originalPlayer = try #require(playback.player)
        let lease = try #require(playback.streamLoader?.lease)
        lease.setPlaying(true)
        playback.seek(to: 3.5, precise: true)
        #expect(lease.isHeld)

        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("switch-\(UUID().uuidString).mp4")
        FileManager.default.createFile(atPath: tempURL.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: tempURL) }

        playback.switchToLocal(tempURL, targetKey: "local-1")
        #expect(playback.player === originalPlayer)
        #expect(playback.source == .local)
        #expect(playback.targetKey == "local-1")
        #expect(playback.streamLoader == nil)
        #expect(!lease.isHeld)
        #expect(book.begins == 1)
        #expect(book.ends == 1)
        #expect(playback.current == 3.5)
        playback.stop()
    }

    @Test("재생: 준비 전 seek는 위치를 예약하고 stop 시 초기화한다")
    @MainActor
    func playbackSeekBeforeReadyQueuesAndClearsCleanly() {
        let book = LeaseBook()
        let playback = MediaPlayback()
        playback.stream(makeLoader(lease: book.makeLease()), targetKey: "k")
        playback.seek(to: 4.2, precise: true)
        #expect(playback.current == 4.2)
        playback.stop()
        #expect(playback.current == 0)
        #expect(playback.targetKey == nil)
        #expect(playback.player == nil)
    }

    @Test("오류 문구: AVFoundation 일반 오류 안의 실제 원인을 꺼낸다")
    func underlyingErrorMessage() {
        let root = NSError(domain: MediaStreamLoaderTests.testDomain, code: 1, userInfo: [NSLocalizedDescriptionKey: "실제 원인"])
        let os = NSError(domain: NSOSStatusErrorDomain, code: -12345, userInfo: [NSUnderlyingErrorKey: root])
        let av = NSError(domain: AVFoundationErrorDomain, code: -11800, userInfo: [NSUnderlyingErrorKey: os])
        #expect(MediaPlayback.message(for: av) == "실제 원인")
    }

    private static let testDomain = "MediaStreamLoaderTests"

    private func makeLoader(lease: MediaStreamLease?) -> MediaStreamLoader {
        MediaStreamLoader(
            fileName: "clip.mp4",
            expectedSize: 1000,
            contentType: "video/mp4",
            isAudioOnly: false,
            lease: lease,
            fetch: { _ in try await Task.sleep(for: .seconds(60)); throw CancellationError() }
        )
    }
}

// MARK: - 바이트 캐시

@Suite("MediaStreamByteCache")
struct MediaStreamByteCacheTests {
    @Test("저장한 구간의 부분·앞부분 읽기가 정확하다")
    func hitAndSlice() {
        let cache = MediaStreamByteCache(maxBytes: 1024)
        let bytes = Data((0..<20).map { UInt8($0) })
        cache.store(start: 10, data: bytes.subdata(in: 10..<20))
        #expect(cache.byteCount == 10)
        #expect(cache.readPrefix(from: 12, upTo: 18) == Data(12..<18))
        #expect(cache.readPrefix(from: 15, upTo: 25) == Data(15..<20))
        #expect(cache.readPrefix(from: 0, upTo: 10) == nil)
    }

    @Test("겹치는 구간 저장 시 바이트 합계와 nextCachedStart가 정확하다")
    func overlappingMergeAndNextCachedStart() {
        let cache = MediaStreamByteCache(maxBytes: 1024)
        cache.store(start: 0, data: Data(0..<10))
        cache.store(start: 5, data: Data(105..<115))
        #expect(cache.byteCount == 15)
        #expect(cache.readPrefix(from: 0, upTo: 5) == Data(0..<5))
        #expect(cache.readPrefix(from: 5, upTo: 15) == Data(105..<115))

        let gapCache = MediaStreamByteCache(maxBytes: 1024)
        gapCache.store(start: 0, data: Data(repeating: 1, count: 5))
        gapCache.store(start: 10, data: Data(repeating: 2, count: 5))
        #expect(gapCache.nextCachedStart(after: 6) == 10)
        #expect(gapCache.nextCachedStart(after: 12) == nil)
    }

    @Test("상한 초과 시 가장 오래 쓰지 않은 구간부터 LRU 제거한다")
    func lruEvictionRespectsMaxBytes() {
        let cache = MediaStreamByteCache(maxBytes: 10)
        cache.store(start: 0, data: Data(repeating: 0x01, count: 4))
        cache.store(start: 4, data: Data(repeating: 0x02, count: 4))
        #expect(cache.byteCount == 8)

        // 앞 구간(A)을 다시 읽어 최근 사용 시각을 갱신한다.
        #expect(cache.readPrefix(from: 0, upTo: 4) == Data(repeating: 0x01, count: 4))

        // 새 구간(C)을 넣으면 12바이트 → 상한 10바이트 초과로 B(4..<8)가 먼저 비워진다.
        cache.store(start: 8, data: Data(repeating: 0x03, count: 4))
        #expect(cache.byteCount == 8)
        #expect(cache.readPrefix(from: 0, upTo: 4) == Data(repeating: 0x01, count: 4))
        #expect(cache.readPrefix(from: 4, upTo: 8) == nil)
        #expect(cache.readPrefix(from: 8, upTo: 12) == Data(repeating: 0x03, count: 4))
    }

    @Test("clear는 모든 캐시와 바이트 합계를 지운다")
    func clearResetsBytes() {
        let cache = MediaStreamByteCache(maxBytes: 1024)
        cache.store(start: 0, data: Data(repeating: 9, count: 16))
        #expect(cache.byteCount == 16)
        cache.clear()
        #expect(cache.byteCount == 0)
        #expect(cache.readPrefix(from: 0, upTo: 16) == nil)
    }
}

// MARK: - 검토 재생 저장소

@MainActor
@Suite("ReviewPlaybackStore")
struct ReviewPlaybackStoreTests {
    private func makeTestLoader(lease: MediaStreamLease?) -> MediaStreamLoader {
        MediaStreamLoader(
            fileName: "clip.mp4",
            expectedSize: 1000,
            contentType: "video/mp4",
            isAudioOnly: false,
            lease: lease,
            fetch: { _ in try await Task.sleep(for: .seconds(60)); throw CancellationError() }
        )
    }

    @Test("단독 → 전체 화면 → 단독 왕복 시 AVPlayer·로더·임대를 그대로 유지한다")
    func singleFullscreenRoundTripPreservesIdentitiesAndLease() throws {
        let book = LeaseBook()
        let store = ReviewPlaybackStore()
        store.syncContext(reviewID: "rv_1", revision: 1)
        let s1 = store.session(for: "m1")

        store.prepare(session: s1, targetKey: "k1", localURL: nil, looping: true, onToggleLoop: { _ in }) {
            makeTestLoader(lease: book.makeLease())
        }
        let lease = try #require(s1.playback.streamLoader?.lease)
        lease.setPlaying(true)
        let p1 = try #require(s1.playback.player)
        let l1 = try #require(s1.playback.streamLoader)

        store.enterFullScreen(mediaID: "m1")
        #expect(store.mode == .fullScreen(activeMediaID: "m1", returnMode: .single))
        store.prepare(session: s1, targetKey: "k1", localURL: nil, looping: true, onToggleLoop: { _ in }) {
            makeTestLoader(lease: book.makeLease())
        }
        #expect(s1.playback.player === p1)
        #expect(s1.playback.streamLoader === l1)
        #expect(lease.isHeld)

        store.exitFullScreen(activeMediaID: "m1")
        #expect(store.mode == .single(mediaID: "m1"))
        store.prepare(session: s1, targetKey: "k1", localURL: nil, looping: true, onToggleLoop: { _ in }) {
            makeTestLoader(lease: book.makeLease())
        }
        #expect(s1.playback.player === p1)
        #expect(s1.playback.streamLoader === l1)
        #expect(book.begins == 1)
        #expect(book.ends == 0)

        store.stopAll()
        #expect(book.begins == book.ends)
    }

    @Test("전체 화면 스와이프 시 이전 항목을 파괴하지 않고 일시 정지·복귀 유지한다")
    func fullScreenSwipePausesWithoutStopping() throws {
        let book = LeaseBook()
        let store = ReviewPlaybackStore()
        let s1 = store.session(for: "m1")
        store.prepare(session: s1, targetKey: "k1", localURL: nil, looping: false, onToggleLoop: { _ in }) {
            makeTestLoader(lease: book.makeLease())
        }
        let p1 = try #require(s1.playback.player)
        store.enterFullScreen(mediaID: "m1")

        store.selectFullScreenMedia("m2")
        #expect(store.liveSessionIDs.contains("m1"))
        #expect(s1.playback.player === p1)
        let s2 = store.session(for: "m2")
        store.prepare(session: s2, targetKey: "k2", localURL: nil, looping: false, onToggleLoop: { _ in }) {
            makeTestLoader(lease: book.makeLease())
        }
        #expect(!s2.playback.isMuted)

        store.selectFullScreenMedia("m1")
        #expect(s1.playback.player === p1)
        #expect(!s1.playback.isMuted)
        store.stopAll()
        #expect(book.begins == book.ends)
    }

    @Test("비교 → 전체 화면 → 스와이프 → 비교 복귀 시 모든 플레이어를 유지하고 소리를 이어 간다")
    func compareFullscreenCompareRoundTripAndSoloAudio() throws {
        let book = LeaseBook()
        let store = ReviewPlaybackStore()
        store.setInlineCompare(visibleIDs: ["a", "b", "c"])
        let sa = store.session(for: "a")
        let sb = store.session(for: "b")
        let sc = store.session(for: "c")
        store.prepare(session: sa, targetKey: "ka", localURL: nil, looping: true, onToggleLoop: { _ in }) { makeTestLoader(lease: book.makeLease()) }
        store.prepare(session: sb, targetKey: "kb", localURL: nil, looping: true, onToggleLoop: { _ in }) { makeTestLoader(lease: book.makeLease()) }
        store.prepare(session: sc, targetKey: "kc", localURL: nil, looping: true, onToggleLoop: { _ in }) { makeTestLoader(lease: book.makeLease()) }
        let pa = try #require(sa.playback.player)
        let pb = try #require(sb.playback.player)
        let pc = try #require(sc.playback.player)

        #expect(store.activeAudioMediaID == "a")
        #expect(!sa.playback.isMuted && sb.playback.isMuted && sc.playback.isMuted)

        store.enterFullScreen(mediaID: "b")
        #expect(store.mode == .fullScreen(activeMediaID: "b", returnMode: .compare(visibleIDs: ["a", "b", "c"])))
        #expect(!sb.playback.isMuted)

        store.selectFullScreenMedia("c")
        #expect(!sc.playback.isMuted)

        store.exitFullScreen(activeMediaID: "c")
        #expect(store.mode == .compare(visibleIDs: ["a", "b", "c"]))
        #expect(store.activeAudioMediaID == "c")
        #expect(sa.playback.isMuted && sb.playback.isMuted && !sc.playback.isMuted)
        #expect(sa.playback.player === pa && sb.playback.player === pb && sc.playback.player === pc)

        store.stopAll()
        #expect(book.begins == book.ends)
    }

    @Test("세션 상한을 넘기면 보호 대상 외 가장 오래된 세션을 LRU 정리하고 임대를 놓는다")
    func lruEvictionProtectsActiveAndReleasesLease() throws {
        let book = LeaseBook()
        let store = ReviewPlaybackStore(maxLiveSessions: 2)

        store.setInlineSingle(mediaID: "a")
        let sa = store.session(for: "a")
        store.prepare(session: sa, targetKey: "ka", localURL: nil, looping: false, onToggleLoop: { _ in }) {
            makeTestLoader(lease: book.makeLease())
        }
        let leaseA = try #require(sa.playback.streamLoader?.lease)
        leaseA.setPlaying(true)

        store.setInlineSingle(mediaID: "b")
        let sb = store.session(for: "b")
        store.prepare(session: sb, targetKey: "kb", localURL: nil, looping: false, onToggleLoop: { _ in }) {
            makeTestLoader(lease: book.makeLease())
        }

        store.setInlineSingle(mediaID: "c")
        let sc = store.session(for: "c")
        store.prepare(session: sc, targetKey: "kc", localURL: nil, looping: false, onToggleLoop: { _ in }) {
            makeTestLoader(lease: book.makeLease())
        }

        #expect(store.liveSessionIDs == Set(["b", "c"]))
        #expect(!leaseA.isHeld)
        #expect(sa.playback.player == nil)
        #expect(!sc.playback.isMuted)

        store.stopAll()
        #expect(book.begins == book.ends)
    }

    @Test("컨텍스트 전환과 전체 정리는 잡은 모든 임대를 놓는다")
    func syncContextAndStopAllReleaseAllLeases() throws {
        let book = LeaseBook()
        let store = ReviewPlaybackStore()
        store.syncContext(reviewID: "rv_1", revision: 1)

        let sa = store.session(for: "a")
        let sb = store.session(for: "b")
        store.prepare(session: sa, targetKey: "ka", localURL: nil, looping: false, onToggleLoop: { _ in }) { makeTestLoader(lease: book.makeLease()) }
        store.prepare(session: sb, targetKey: "kb", localURL: nil, looping: false, onToggleLoop: { _ in }) { makeTestLoader(lease: book.makeLease()) }
        sa.playback.streamLoader?.lease?.setPlaying(true)
        sb.playback.streamLoader?.lease?.setPlaying(true)

        // 첫 동일 컨텍스트 재호출은 유지
        store.syncContext(reviewID: "rv_1", revision: 1)
        #expect(store.liveSessionIDs == Set(["a", "b"]))

        // 다른 수정본으로 바뀌면 모두 정리
        store.syncContext(reviewID: "rv_1", revision: 2)
        #expect(store.liveSessionIDs.isEmpty)
        #expect(book.begins == 2)
        #expect(book.ends == 2)
    }
}

/// 가짜 `ClientModel` 임대 장부.
@MainActor
private final class LeaseBook {
    private(set) var begins = 0
    private(set) var ends = 0
    private var held: Set<UUID> = []

    func makeLease() -> MediaStreamLease {
        MediaStreamLease(
            begin: { [self] in
                begins += 1
                let id = UUID()
                held.insert(id)
                return id
            },
            end: { [self] id in
                if held.remove(id) != nil { ends += 1 }
            }
        )
    }
}

// MARK: - 전체 화면 방향

/// 창 장면 대신 요청을 기록한다.
@MainActor
private final class OrientationRecorder {
    var isLandscape = false
    private(set) var requests: [UIInterfaceOrientationMask] = []
    private(set) var refreshes = 0

    var hooks: VideoOrientationLock.Hooks {
        VideoOrientationLock.Hooks(
            isLandscape: { [self] in isLandscape },
            requestOrientations: { [self] mask in requests.append(mask) },
            supportedOrientationsChanged: { [self] in refreshes += 1 }
        )
    }
}

@MainActor
@Suite("VideoOrientationLock")
struct VideoOrientationLockTests {
    @Test("처음에는 세로만 허용하고 아무것도 요청하지 않는다")
    func defaultsToPortrait() {
        let recorder = OrientationRecorder()
        let lock = VideoOrientationLock(hooks: recorder.hooks)
        #expect(lock.supportedMask == .portrait)
        #expect(lock.activeTokens.isEmpty)
        #expect(recorder.requests.isEmpty)
        #expect(recorder.refreshes == 0)
    }

    @Test("전체 화면을 열면 표를 주고 가로도 허용하며 지금 방향은 그대로 둔다")
    func beginAllowsLandscape() {
        let recorder = OrientationRecorder()
        let lock = VideoOrientationLock(hooks: recorder.hooks)
        let token = lock.beginFullscreen()
        #expect(lock.activeTokens == [token])
        #expect(lock.supportedMask == .allButUpsideDown)
        #expect(recorder.refreshes == 1)
        #expect(recorder.requests.isEmpty)
    }

    @Test("화면 회전: 세로면 가로로, 가로면 세로로 요청하고 허용 방향은 그대로다")
    func toggleRequestsOppositeOrientation() {
        let recorder = OrientationRecorder()
        let lock = VideoOrientationLock(hooks: recorder.hooks)
        _ = lock.beginFullscreen()
        lock.toggleOrientation()
        recorder.isLandscape = true
        lock.toggleOrientation()
        #expect(recorder.requests == [.landscapeRight, .portrait])
        #expect(lock.supportedMask == .allButUpsideDown)
    }

    @Test("화면 회전: 전체 화면이 아니면 아무것도 요청하지 않는다")
    func toggleOutsideFullscreenDoesNothing() {
        let recorder = OrientationRecorder()
        let lock = VideoOrientationLock(hooks: recorder.hooks)
        lock.toggleOrientation()
        #expect(recorder.requests.isEmpty)
        #expect(lock.supportedMask == .portrait)
    }

    @Test("전체 화면을 닫으면 세로만 허용하고 세로로 돌려 달라고 요청한다")
    func endRestoresPortrait() {
        let recorder = OrientationRecorder()
        let lock = VideoOrientationLock(hooks: recorder.hooks)
        let token = lock.beginFullscreen()
        recorder.isLandscape = true
        lock.endFullscreen(token)
        #expect(lock.supportedMask == .portrait)
        #expect(lock.activeTokens.isEmpty)
        #expect(recorder.refreshes == 2)
        #expect(recorder.requests == [.portrait])
    }

    @Test("겹쳐 연 전체 화면은 마지막 표가 돌아와야 세로로 돌아간다")
    func nestedFullscreen() {
        let recorder = OrientationRecorder()
        let lock = VideoOrientationLock(hooks: recorder.hooks)
        let first = lock.beginFullscreen()
        let second = lock.beginFullscreen()
        #expect(first != second)
        lock.endFullscreen(first)
        #expect(lock.activeTokens == [second])
        #expect(lock.supportedMask == .allButUpsideDown)
        #expect(recorder.requests.isEmpty)
        lock.endFullscreen(second)
        #expect(lock.activeTokens.isEmpty)
        #expect(lock.supportedMask == .portrait)
        #expect(recorder.requests == [.portrait])
    }

    @Test("같은 표를 두 번 돌려줘도 다른 전체 화면의 가로 허용은 그대로다")
    func endingSameTokenTwiceKeepsOtherPresentation() {
        let recorder = OrientationRecorder()
        let lock = VideoOrientationLock(hooks: recorder.hooks)
        let first = lock.beginFullscreen()
        let second = lock.beginFullscreen()
        // 닫기 단추와 onDisappear가 같은 표를 모두 돌려주는 경우.
        lock.endFullscreen(first)
        lock.endFullscreen(first)
        #expect(lock.activeTokens == [second])
        #expect(lock.supportedMask == .allButUpsideDown)
        #expect(recorder.requests.isEmpty)
        lock.endFullscreen(second)
        lock.endFullscreen(second)
        #expect(lock.supportedMask == .portrait)
        #expect(recorder.requests == [.portrait])
        #expect(recorder.refreshes == 3)
    }

    @Test("받지 않은 표를 돌려줘도 아무것도 바뀌지 않는다")
    func unknownTokenIsIgnored() {
        let recorder = OrientationRecorder()
        let lock = VideoOrientationLock(hooks: recorder.hooks)
        lock.endFullscreen(UUID())
        #expect(lock.supportedMask == .portrait)
        #expect(recorder.requests.isEmpty)
        #expect(recorder.refreshes == 0)
        let token = lock.beginFullscreen()
        lock.endFullscreen(UUID())
        #expect(lock.activeTokens == [token])
        #expect(lock.supportedMask == .allButUpsideDown)
    }

    @Test("iPad: 전체 화면 전·중·후 모두 네 방향을 허용하고 닫을 때 세로를 요청하지 않는다")
    func padKeepsAllOrientations() {
        let recorder = OrientationRecorder()
        let lock = VideoOrientationLock(hooks: recorder.hooks, isPad: true)
        #expect(lock.isPad)
        #expect(lock.supportedMask == .all)
        let token = lock.beginFullscreen()
        #expect(lock.activeTokens == [token])
        #expect(lock.supportedMask == .all)
        recorder.isLandscape = true
        lock.endFullscreen(token)
        #expect(lock.activeTokens.isEmpty)
        #expect(lock.supportedMask == .all)
        #expect(recorder.requests.isEmpty)
        #expect(recorder.refreshes == 0)
    }

    @Test("iPad: 화면 회전 단추를 눌러도 방향을 요청하거나 좁히지 않는다")
    func padToggleDoesNothing() {
        let recorder = OrientationRecorder()
        let lock = VideoOrientationLock(hooks: recorder.hooks, isPad: true)
        let first = lock.beginFullscreen()
        let second = lock.beginFullscreen()
        lock.toggleOrientation()
        recorder.isLandscape = true
        lock.toggleOrientation()
        lock.endFullscreen(first)
        lock.endFullscreen(second)
        #expect(lock.supportedMask == .all)
        #expect(recorder.requests.isEmpty)
        #expect(recorder.refreshes == 0)
    }

    @Test("iPhone 기본값: isPad를 넘기지 않으면 세로 잠금 동작을 그대로 쓴다")
    func defaultIsPhoneBehavior() {
        let lock = VideoOrientationLock(hooks: OrientationRecorder().hooks)
        #expect(!lock.isPad)
        #expect(lock.supportedMask == .portrait)
    }
}

// MARK: - 동영상 조작부 표시

/// 자동 숨김 대기 시간을 기록하고 바로 돌아온다.
private final class SleepLog: Sendable {
    private let store = Mutex<[Duration]>([])
    var delays: [Duration] { store.withLock { $0 } }

    var immediate: @Sendable (Duration) async throws -> Void {
        { [self] delay in store.withLock { $0.append(delay) } }
    }
}

/// 취소될 때까지 기다리는 대기.
private let waitsUntilCancelled: @Sendable (Duration) async throws -> Void = { _ in
    try await Task.sleep(for: .seconds(3600))
}

@MainActor
@Suite("VideoOverlayHUDState")
struct VideoOverlayHUDStateTests {
    @Test("처음에는 보이고, 위치를 옮기는 중이 아니며, 3.5초 뒤 숨김을 예약하지 않았다")
    func initialState() {
        let hud = VideoOverlayHUDState()
        #expect(hud.isVisible)
        #expect(!hud.isScrubbing)
        #expect(hud.autoHideDelay == .seconds(3.5))
        #expect(hud.autoHideTask == nil)
    }

    @Test("재생 중이면 autoHideDelay만큼 기다린 뒤 숨긴다")
    func autoHidesWhilePlaying() async {
        let log = SleepLog()
        let hud = VideoOverlayHUDState(sleep: log.immediate)
        hud.updatePlayback(isPlaying: true, isBlocked: false)
        let task = hud.autoHideTask
        #expect(task != nil)
        await task?.value
        #expect(!hud.isVisible)
        #expect(hud.autoHideTask == nil)
        #expect(log.delays == [.seconds(3.5)])
    }

    @Test("멈춰 있으면 숨기지 않고, 숨어 있다가 멈추면 다시 보인다")
    func staysVisibleWhilePaused() async {
        let hud = VideoOverlayHUDState(sleep: SleepLog().immediate)
        hud.updatePlayback(isPlaying: false, isBlocked: false)
        #expect(hud.isVisible)
        #expect(hud.autoHideTask == nil)

        hud.updatePlayback(isPlaying: true, isBlocked: false)
        await hud.autoHideTask?.value
        #expect(!hud.isVisible)
        hud.updatePlayback(isPlaying: false, isBlocked: false)
        #expect(hud.isVisible)
        #expect(hud.autoHideTask == nil)
    }

    @Test("불러오는 중·오류·VoiceOver처럼 막혀 있으면 재생 중이어도 숨기지 않는다")
    func staysVisibleWhileBlocked() {
        let hud = VideoOverlayHUDState(sleep: waitsUntilCancelled)
        hud.updatePlayback(isPlaying: true, isBlocked: false)
        let pending = hud.autoHideTask
        hud.updatePlayback(isPlaying: true, isBlocked: true)
        #expect(hud.isVisible)
        #expect(hud.autoHideTask == nil)
        #expect(pending?.isCancelled == true)
        hud.userInteracted(isPlaying: true, isBlocked: true)
        #expect(hud.autoHideTask == nil)
    }

    @Test("위치를 옮기는 동안 숨기지 않고, 끝나면 다시 센다")
    func staysVisibleWhileScrubbing() {
        let hud = VideoOverlayHUDState(sleep: waitsUntilCancelled)
        hud.updatePlayback(isPlaying: true, isBlocked: false)
        let pending = hud.autoHideTask
        hud.beginScrubbing()
        #expect(hud.isScrubbing)
        #expect(hud.isVisible)
        #expect(hud.autoHideTask == nil)
        #expect(pending?.isCancelled == true)
        hud.userInteracted(isPlaying: true, isBlocked: false)
        #expect(hud.autoHideTask == nil)
        hud.endScrubbing(isPlaying: true, isBlocked: false)
        #expect(!hud.isScrubbing)
        #expect(hud.autoHideTask != nil)
        hud.cancel()
    }

    @Test("재생 중에 한 번 누르면 숨기고, 다시 누르면 보이며 숨김을 다시 예약한다")
    func toggleHidesAndShows() {
        let hud = VideoOverlayHUDState(sleep: waitsUntilCancelled)
        hud.updatePlayback(isPlaying: true, isBlocked: false)
        hud.toggle(isPlaying: true, isBlocked: false)
        #expect(!hud.isVisible)
        #expect(hud.autoHideTask == nil)
        hud.toggle(isPlaying: true, isBlocked: false)
        #expect(hud.isVisible)
        #expect(hud.autoHideTask != nil)
        hud.cancel()
    }

    @Test("멈춰 있을 때 처음 누르기는 숨기지 않는다")
    func firstToggleWhilePausedKeepsVisible() {
        let hud = VideoOverlayHUDState(sleep: waitsUntilCancelled)
        hud.toggle(isPlaying: false, isBlocked: false)
        #expect(hud.isVisible)
        #expect(hud.autoHideTask == nil)
        hud.toggle(isPlaying: false, isBlocked: false)
        #expect(hud.isVisible)
    }

    @Test("불러오는 중·오류·VoiceOver일 때 처음 누르기는 숨기지 않는다")
    func firstToggleWhileBlockedKeepsVisible() {
        let hud = VideoOverlayHUDState(sleep: waitsUntilCancelled)
        hud.toggle(isPlaying: true, isBlocked: true)
        #expect(hud.isVisible)
        #expect(hud.autoHideTask == nil)
        hud.toggle(isPlaying: false, isBlocked: true)
        #expect(hud.isVisible)
    }

    @Test("위치를 옮기는 중에 처음 누르기는 숨기지 않고 숨김도 예약하지 않는다")
    func firstToggleWhileScrubbingKeepsVisible() {
        let hud = VideoOverlayHUDState(sleep: waitsUntilCancelled)
        hud.beginScrubbing()
        hud.toggle(isPlaying: true, isBlocked: false)
        #expect(hud.isVisible)
        #expect(hud.autoHideTask == nil)
    }

    @Test("숨어 있다가 멈춘 채 누르면 다시 보이고 예약한 숨김을 취소한다")
    func toggleWhilePausedShowsAndCancelsTimer() async {
        let hud = VideoOverlayHUDState(sleep: SleepLog().immediate)
        hud.updatePlayback(isPlaying: true, isBlocked: false)
        await hud.autoHideTask?.value
        #expect(!hud.isVisible)
        hud.toggle(isPlaying: false, isBlocked: false)
        #expect(hud.isVisible)
        #expect(hud.autoHideTask == nil)
    }

    @Test("조작부를 만지면 숨김 시간을 처음부터 다시 센다")
    func interactionResetsTimer() async {
        let hud = VideoOverlayHUDState(sleep: waitsUntilCancelled)
        hud.userInteracted(isPlaying: true, isBlocked: false)
        let first = hud.autoHideTask
        hud.userInteracted(isPlaying: true, isBlocked: false)
        let second = hud.autoHideTask
        #expect(first?.isCancelled == true)
        #expect(second != nil)
        #expect(second?.isCancelled == false)
        await first?.value
        #expect(hud.isVisible)
        hud.cancel()
        #expect(second?.isCancelled == true)
        #expect(hud.autoHideTask == nil)
        await second?.value
        #expect(hud.isVisible)
    }

    @Test("사라지면 예약한 숨김을 취소한다")
    func deinitCancelsTimer() {
        var hud: VideoOverlayHUDState? = VideoOverlayHUDState(sleep: waitsUntilCancelled)
        hud?.updatePlayback(isPlaying: true, isBlocked: false)
        let pending = hud?.autoHideTask
        #expect(pending != nil)
        hud = nil
        #expect(pending?.isCancelled == true)
    }
}
