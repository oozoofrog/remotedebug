import AVFoundation
import Foundation
import Network
import Observation
import PhoneClientKit
import RDModels
import Synchronization

/// Mac의 오디오·동영상을 범위 요청으로 받아 `AVPlayer`에 곧바로 흘려 넣는다.
///
/// - URL은 `rd-stream://media/<id>.<ext>`이다. 원래 확장자를 남겨 AVFoundation이 형식을 짐작하게 한다.
/// - 모든 `AVAssetResourceLoadingRequest`는 `queue`(직렬)에서만 만진다. 받기 `Task`는 요청 자체가 아니라
///   `ObjectIdentifier` 키만 들고 있다가 `queue`로 돌아와 요청을 찾아 응답한다.
/// - VPN 스트림 임대는 로더가 살아 있는 동안이 아니라 실제로 받는 동안(`MediaStreamLease.setLoading`)과
///   재생하는 동안(`MediaStreamLease.setPlaying`)에만 잡는다.
final class MediaStreamLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    typealias Fetch = @Sendable (Range<Int64>) async throws -> MediaStreamChunk
    /// 받는 중인 요청이 생기거나(true) 모두 끝났을 때(false). `generation`은 알릴 때마다 1씩 는다.
    typealias Activity = @Sendable (_ busy: Bool, _ generation: Int) -> Void

    static let scheme = "rd-stream"

    let url: URL
    let isAudioOnly: Bool
    /// 이 스트림의 VPN 임대. 테스트처럼 임대가 필요 없으면 nil.
    let lease: MediaStreamLease?
    /// 루프·탐색·전환 시 동일 바이트 재요청을 막는 인메모리 캐시.
    let byteCache: MediaStreamByteCache

    private let fileName: String
    private let expectedSize: Int64
    private let contentType: String?
    private let fetch: Fetch
    private let activity: Activity
    private let lastError = Mutex<String?>(nil)
    private let queue = DispatchQueue(label: "com.oozoofrog.remotedebug.media-stream", qos: .userInitiated)

    // `queue`에서만 읽고 쓴다.
    private var entries: [ObjectIdentifier: Entry] = [:]
    private var info: ContentInfo?
    private var invalidated = false
    private var reportedBusy = false
    private var activityGeneration = 0

    private struct Entry {
        let request: AVAssetResourceLoadingRequest
        var task: Task<Void, Never>?
    }

    struct ContentInfo: Sendable, Equatable {
        var length: Int64
        var uti: String
    }

    /// `queue`에서 요청을 읽어 만든 값. 받기 `Task`로 넘겨도 안전하다.
    struct DataPlan: Sendable, Equatable {
        var requestedOffset: Int64
        var requestedLength: Int
        var currentOffset: Int64
        var toEnd: Bool

        /// 이 요청이 끝나는 위치(포함하지 않음). 전체 길이를 넘지 않는다.
        func endOffset(totalLength: Int64) -> Int64 {
            let end = toEnd ? totalLength : requestedOffset + Int64(requestedLength)
            return max(currentOffset, min(end, totalLength))
        }
    }

    /// `activity`를 주지 않으면 받는 상태를 `lease`에 알린다.
    init(
        fileName: String,
        expectedSize: Int64,
        contentType: String?,
        isAudioOnly: Bool,
        lease: MediaStreamLease?,
        maxCacheBytes: Int = MediaStreamByteCache.defaultMaxBytes,
        fetch: @escaping Fetch,
        activity: Activity? = nil
    ) {
        self.fileName = fileName
        self.expectedSize = expectedSize
        self.contentType = contentType
        self.isAudioOnly = isAudioOnly
        self.lease = lease
        self.byteCache = MediaStreamByteCache(maxBytes: maxCacheBytes)
        self.fetch = fetch
        self.activity = activity ?? { busy, generation in
            Task { @MainActor in lease?.setLoading(busy, generation: generation) }
        }
        self.url = Self.streamURL(fileName: fileName)
        super.init()
    }

    /// `ClientModel`의 VPN 스트림 임대와 범위 받기에 연결한 로더를 만든다. 만들 때는 임대를 잡지 않는다.
    @MainActor
    static func make(model: ClientModel, target: MediaStreamTarget) -> MediaStreamLoader {
        MediaStreamLoader(
            fileName: target.fileName,
            expectedSize: target.expectedSize,
            contentType: target.contentType,
            isAudioOnly: target.isAudioOnly,
            lease: MediaStreamLease(begin: { model.beginMediaStream() }, end: { model.endMediaStream($0) }),
            fetch: { range in try await model.fetchMediaRange(target: target, range: range) }
        )
    }

    static func streamURL(fileName: String, id: UUID = UUID()) -> URL {
        let ext = (fileName as NSString).pathExtension.lowercased()
        var components = URLComponents()
        components.scheme = scheme
        components.host = "media"
        components.path = "/" + id.uuidString.lowercased() + (ext.isEmpty ? "" : "." + ext)
        // URLComponents는 위 값으로 늘 URL을 만든다(확장자는 파일 이름에서 온 영숫자다).
        return components.url ?? URL(string: "\(scheme)://media/\(id.uuidString.lowercased())")!
    }

    /// 이 로더를 붙인 재생 항목. 로더는 대리자를 약하게 잡히므로 호출한 쪽이 로더를 붙들고 있어야 한다.
    func makePlayerItem() -> AVPlayerItem {
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return AVPlayerItem(asset: asset)
    }

    /// 진행 중인 받기를 모두 멈추고 캐시·VPN 스트림 임대를 놓는다. 여러 번 불러도 된다.
    func invalidate() {
        byteCache.clear()
        queue.async { [self] in
            invalidated = true
            let pending = entries
            entries = [:]
            for entry in pending.values {
                entry.task?.cancel()
                if !entry.request.isFinished, !entry.request.isCancelled {
                    entry.request.finishLoading(with: CancellationError())
                }
            }
            reportActivity()
        }
        Task { @MainActor [lease] in lease?.invalidate() }
    }

    /// 마지막으로 실패한 받기의 안내 문구(취소 제외). AVFoundation의 일반 오류 대신 보인다.
    var lastErrorMessage: String? { lastError.withLock { $0 } }

    /// 받는 중인 요청이 0↔1 이상으로 바뀔 때만 알린다. 세대 번호로 늦게 도착한 알림을 버린다.
    private func reportActivity() {
        dispatchPrecondition(condition: .onQueue(queue))
        let busy = !entries.isEmpty
        guard busy != reportedBusy else { return }
        reportedBusy = busy
        activityGeneration += 1
        activity(busy, activityGeneration)
    }

    // MARK: AVAssetResourceLoaderDelegate (queue)

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard loadingRequest.request.url?.scheme == Self.scheme else { return false }
        // false를 돌려주면 AVFoundation이 rd-stream URL을 NSURLConnection으로 열려다 -1002를 남긴다.
        guard !invalidated else {
            loadingRequest.finishLoading(with: CancellationError())
            return true
        }

        let needsInfo = loadingRequest.contentInformationRequest != nil
        if needsInfo, let info {
            fill(loadingRequest, with: info)
        }
        let plan = loadingRequest.dataRequest.map {
            DataPlan(
                requestedOffset: $0.requestedOffset,
                requestedLength: $0.requestedLength,
                currentOffset: $0.currentOffset,
                toEnd: $0.requestsAllDataToEndOfResource
            )
        }
        if (!needsInfo || info != nil) && plan == nil {
            loadingRequest.finishLoading()
            return true
        }

        let key = ObjectIdentifier(loadingRequest)
        entries[key] = Entry(request: loadingRequest)
        let fillInfo = needsInfo && info == nil
        entries[key]?.task = Task { [weak self] in
            await self?.serve(key, fillInfo: fillInfo, plan: plan)
        }
        reportActivity()
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        dispatchPrecondition(condition: .onQueue(queue))
        entries.removeValue(forKey: ObjectIdentifier(loadingRequest))?.task?.cancel()
        reportActivity()
    }

    // MARK: 받기 (Task)

    private func serve(_ key: ObjectIdentifier, fillInfo: Bool, plan: DataPlan?) async {
        do {
            let info = try await resolveInfo()
            if fillInfo {
                guard await onQueue({ self.withRequest(key) { self.fill($0, with: info) } }) else { return }
            }
            if let plan {
                try await Self.pump(
                    from: plan.currentOffset,
                    to: plan.endOffset(totalLength: info.length),
                    cache: byteCache,
                    fetch: fetch,
                    deliver: { [self] data in
                        await onQueue { self.withRequest(key) { $0.dataRequest?.respond(with: data) } }
                    }
                )
            }
            await onQueue { self.complete(key, error: nil) }
        } catch {
            if !(error is CancellationError) {
                lastError.withLock { $0 = error.localizedDescription }
            }
            await onQueue { self.complete(key, error: error) }
        }
    }

    /// 크기와 형식. 크기를 미리 알면 네트워크를 쓰지 않고, 모르면 앞 2바이트를 받아 확인한다.
    private func resolveInfo() async throws -> ContentInfo {
        if let cached = await onQueue({ self.info }) { return cached }
        let resolved: ContentInfo
        if expectedSize > 0 {
            resolved = ContentInfo(length: expectedSize, uti: uti(for: contentType))
        } else {
            let probe = try await fetch(0..<2)
            byteCache.store(start: probe.startOffset, data: probe.data)
            resolved = ContentInfo(length: probe.totalLength, uti: uti(for: probe.contentType ?? contentType))
        }
        await onQueue { if self.info == nil { self.info = resolved } }
        return resolved
    }

    private func uti(for contentType: String?) -> String {
        MediaStreamType.utiIdentifier(fileName: fileName, contentType: contentType)
    }

    /// `start`부터 `end`까지 `MediaStreamType.nextChunkRange`로 나눠 받으며 조각마다 바로 넘긴다.
    /// `cache`가 있으면 이미 받은 구간은 네트워크 요청 없이 바로 넘긴다.
    /// 일시적 타임아웃·연결 끊김이 나면 조각 크기를 256KiB로 낮춰 제한 횟수만큼 재시도한다.
    /// `deliver`가 `false`를 돌려주면(요청이 취소됨) 멈춘다. 돌려준 값은 넘긴 바이트 수다.
    @discardableResult
    static func pump(
        from start: Int64,
        to end: Int64,
        cache: MediaStreamByteCache? = nil,
        maxRetriesPerChunk: Int = 2,
        retryDelay: Duration = .milliseconds(250),
        fetch: @escaping Fetch,
        deliver: @Sendable (Data) async -> Bool
    ) async throws -> Int64 {
        var offset = start
        var end = end
        var isInitial = true
        var adaptiveChunkSize = MediaStreamType.chunkSize
        var allowPrefetch = true
        var prefetched: (range: Range<Int64>, task: Task<MediaStreamChunk, any Error>)?
        defer { prefetched?.task.cancel() }

        func plannedRange(from currentOffset: Int64, end currentEnd: Int64, isInitial initial: Bool, maxChunk: Int64) -> Range<Int64> {
            var range = MediaStreamType.nextChunkRange(
                currentOffset: currentOffset,
                endOffset: currentEnd,
                isInitial: initial,
                maxChunkSize: maxChunk
            )
            if let nextCached = cache?.nextCachedStart(after: currentOffset), nextCached > currentOffset, nextCached < range.upperBound {
                range = currentOffset..<nextCached
            }
            return range
        }

        while offset < end {
            try Task.checkCancellation()
            if let cached = cache?.readPrefix(from: offset, upTo: end), !cached.isEmpty {
                guard await deliver(cached) else { return offset - start }
                offset += Int64(cached.count)
                isInitial = false
                continue
            }

            var attempt = 0
            let chunk: MediaStreamChunk
            let elapsed: Duration
            while true {
                let range = plannedRange(from: offset, end: end, isInitial: isInitial, maxChunk: adaptiveChunkSize)
                guard !range.isEmpty, range.lowerBound == offset else {
                    throw MediaStreamLoaderError.invalidRange
                }
                let started = ContinuousClock.now
                do {
                    if attempt == 0, let current = prefetched, current.range == range {
                        prefetched = nil
                        chunk = try await current.task.value
                    } else {
                        prefetched?.task.cancel()
                        prefetched = nil
                        chunk = try await fetch(range)
                    }
                    elapsed = started.duration(to: ContinuousClock.now)
                    break
                } catch {
                    prefetched?.task.cancel()
                    prefetched = nil
                    guard attempt < maxRetriesPerChunk, !Task.isCancelled, Self.isRetryableStreamError(error) else {
                        throw error
                    }
                    attempt += 1
                    adaptiveChunkSize = MediaStreamType.initialChunkSize
                    allowPrefetch = false
                    if retryDelay > .zero {
                        try await Task.sleep(for: retryDelay)
                    }
                }
            }

            try Task.checkCancellation()
            if elapsed >= .seconds(4) {
                adaptiveChunkSize = MediaStreamType.initialChunkSize
                allowPrefetch = false
            } else if elapsed >= .seconds(2) {
                adaptiveChunkSize = max(MediaStreamType.initialChunkSize, MediaStreamType.chunkSize / 2)
                allowPrefetch = false
            } else if attempt == 0 {
                adaptiveChunkSize = MediaStreamType.chunkSize
                allowPrefetch = true
            }

            cache?.store(start: chunk.startOffset, data: chunk.data)
            if chunk.totalLength > 0 { end = min(end, chunk.totalLength) }
            let chunkEnd = chunk.startOffset + Int64(chunk.data.count)
            guard chunk.startOffset <= offset, chunkEnd > offset else {
                throw MediaStreamLoaderError.unexpectedChunk(expected: offset, received: chunk.startOffset)
            }
            let from = Int(offset - chunk.startOffset)
            let to = Int(min(chunkEnd, end) - chunk.startOffset)
            let slice = chunk.data.subdata(in: from..<to)
            let nextOffset = offset + Int64(slice.count)
            if allowPrefetch, nextOffset < end, cache?.readPrefix(from: nextOffset, upTo: end) == nil {
                let nextRange = plannedRange(from: nextOffset, end: end, isInitial: false, maxChunk: adaptiveChunkSize)
                if !nextRange.isEmpty, nextRange.lowerBound == nextOffset, prefetched?.range != nextRange {
                    prefetched?.task.cancel()
                    prefetched = (nextRange, Task { try await fetch(nextRange) })
                }
            }
            guard await deliver(slice) else { return offset - start }
            offset = nextOffset
            isInitial = false
        }
        return offset - start
    }

    static func isRetryableStreamError(_ error: any Error) -> Bool {
        if let api = error as? HostAPIError {
            return api.code == HostAPIError.timedOutCode || api.code == HostAPIError.connectionFailedCode
        }
        if let url = error as? URLError {
            return url.code == .timedOut || url.code == .networkConnectionLost
        }
        return false
    }

    // MARK: queue

    private func onQueue<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: body()) }
        }
    }

    /// 요청이 아직 살아 있으면 `body`를 부르고 `true`.
    private func withRequest(_ key: ObjectIdentifier, _ body: (AVAssetResourceLoadingRequest) -> Void) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let request = entries[key]?.request, !request.isCancelled, !request.isFinished else { return false }
        body(request)
        return true
    }

    private func fill(_ request: AVAssetResourceLoadingRequest, with info: ContentInfo) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let content = request.contentInformationRequest else { return }
        content.contentType = info.uti
        content.contentLength = info.length
        content.isByteRangeAccessSupported = true
    }

    private func complete(_ key: ObjectIdentifier, error: (any Error)?) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let entry = entries.removeValue(forKey: key) else { return }
        reportActivity()
        let request = entry.request
        guard !request.isFinished, !request.isCancelled else { return }
        if let error { request.finishLoading(with: error) } else { request.finishLoading() }
    }
}

/// 스트리밍 범위 바이트를 상한 안에서 LRU로 보관해 루프·되감기 시 중복 전송을 막는다.
final class MediaStreamByteCache: Sendable {
    static let defaultMaxBytes = 8 * 1024 * 1024

    private struct Segment {
        var start: Int64
        var data: Data
        var tick: UInt64
        var end: Int64 { start + Int64(data.count) }
    }

    private struct State {
        var segments: [Segment] = []
        var totalBytes: Int = 0
        var tick: UInt64 = 0
    }

    let maxBytes: Int
    private let state = Mutex<State>(State())

    init(maxBytes: Int = defaultMaxBytes) {
        self.maxBytes = max(0, maxBytes)
    }

    var byteCount: Int {
        state.withLock { $0.totalBytes }
    }

    /// `offset`부터 연속으로 캐시된 앞부분만 꺼낸다. 없으면 nil.
    func readPrefix(from offset: Int64, upTo end: Int64) -> Data? {
        guard offset < end else { return nil }
        return state.withLock { st in
            for idx in st.segments.indices {
                let seg = st.segments[idx]
                if seg.start <= offset && offset < seg.end {
                    st.tick += 1
                    st.segments[idx].tick = st.tick
                    let localStart = Int(offset - seg.start)
                    let localEnd = Int(min(seg.end, end) - seg.start)
                    return seg.data.subdata(in: localStart..<localEnd)
                }
            }
            return nil
        }
    }

    /// `offset` 뒤에서 가장 가까운 캐시 구간의 시작 위치.
    func nextCachedStart(after offset: Int64) -> Int64? {
        state.withLock { st in
            st.segments.lazy.map(\.start).filter { $0 > offset }.min()
        }
    }

    func store(start: Int64, data: Data) {
        let count = data.count
        guard count > 0, count <= maxBytes else { return }
        let newStart = start
        let newEnd = start + Int64(count)
        state.withLock { st in
            var rebuilt: [Segment] = []
            rebuilt.reserveCapacity(st.segments.count + 2)
            var total = 0
            for seg in st.segments {
                if seg.end <= newStart || seg.start >= newEnd {
                    rebuilt.append(seg)
                    total += seg.data.count
                    continue
                }
                if seg.start < newStart {
                    let leftCount = Int(newStart - seg.start)
                    let leftData = seg.data.subdata(in: 0..<leftCount)
                    rebuilt.append(Segment(start: seg.start, data: leftData, tick: seg.tick))
                    total += leftData.count
                }
                if seg.end > newEnd {
                    let skip = Int(newEnd - seg.start)
                    let rightData = seg.data.subdata(in: skip..<seg.data.count)
                    rebuilt.append(Segment(start: newEnd, data: rightData, tick: seg.tick))
                    total += rightData.count
                }
            }
            st.tick += 1
            rebuilt.append(Segment(start: newStart, data: data, tick: st.tick))
            total += count
            rebuilt.sort { $0.start < $1.start }

            while total > maxBytes, !rebuilt.isEmpty {
                guard let oldestIdx = rebuilt.indices.min(by: { rebuilt[$0].tick < rebuilt[$1].tick }) else { break }
                total -= rebuilt[oldestIdx].data.count
                rebuilt.remove(at: oldestIdx)
            }
            st.segments = rebuilt
            st.totalBytes = total
        }
    }

    func clear() {
        state.withLock { st in
            st.segments.removeAll()
            st.totalBytes = 0
        }
    }
}

enum MediaStreamLoaderError: LocalizedError, Equatable {
    case invalidRange
    case unexpectedChunk(expected: Int64, received: Int64)

    var errorDescription: String? {
        switch self {
        case .invalidRange: String(localized: "재생할 범위를 정하지 못했습니다.")
        case .unexpectedChunk: String(localized: "재생 데이터를 불러오지 못했습니다. 다시 시도하세요.")
        }
    }
}

// MARK: - VPN 스트림 임대

/// 받는 중이거나 재생 중일 때만 `ClientModel`의 VPN 스트림 임대를 잡는다.
/// 멈춤·끝남·실패·정리 뒤에는 바로 놓아 자동으로 켠 VPN이 쉬는 시간 뒤에 꺼지게 한다.
@MainActor
final class MediaStreamLease {
    private let begin: @MainActor () -> UUID
    private let end: @MainActor (UUID) -> Void
    private var held: UUID?
    private var isLoading = false
    private var isPlaying = false
    private var isInvalidated = false
    private var loadingGeneration = 0

    init(begin: @escaping @MainActor () -> UUID, end: @escaping @MainActor (UUID) -> Void) {
        self.begin = begin
        self.end = end
    }

    isolated deinit {
        if let held { end(held) }
    }

    var isHeld: Bool { held != nil }

    /// 로더가 알린 받기 상태. 늦게 도착한(세대가 낮은) 알림은 버린다.
    func setLoading(_ busy: Bool, generation: Int) {
        guard generation > loadingGeneration else { return }
        loadingGeneration = generation
        isLoading = busy
        update()
    }

    func setPlaying(_ playing: Bool) {
        isPlaying = playing
        update()
    }

    /// 임대를 놓고 다시 잡지 않는다.
    func invalidate() {
        isInvalidated = true
        update()
    }

    private func update() {
        let wanted = !isInvalidated && (isLoading || isPlaying)
        if wanted, held == nil {
            held = begin()
        } else if !wanted, let id = held {
            held = nil
            end(id)
        }
    }
}

// MARK: - 오디오 세션

/// 무음 스위치가 켜져 있어도 소리가 나고, 화면이 잠겨도 오디오가 이어지게 한다.
///
/// `AVAudioSession` 호출은 프로세스 간 통신이라 메인 스레드를 멈출 수 있다. 모두 전용 직렬 큐에서 한다.
/// 세션은 `AVPlayer`가 재생을 시작할 때 스스로 켠다. 실제로 재생한 것이 모두 끝나고 잠시 뒤에만 끈다.
/// 미디어를 바꿀 때(끝남 → 바로 시작) 껐다 켜며 다른 앱의 소리를 잠깐 되살렸다 끊지 않기 위해서다.
final class MediaAudioSession: @unchecked Sendable {
    static let shared = MediaAudioSession()

    private let queue = DispatchQueue(label: "com.oozoofrog.remotedebug.audiosession", qos: .userInitiated)
    private let deactivationDelay: DispatchTimeInterval
    // `queue`에서만 읽고 쓴다.
    private var isConfigured = false
    private var activePlaybacks = 0
    private var idleGeneration = 0

    init(deactivationDelay: DispatchTimeInterval = .seconds(1)) {
        self.deactivationDelay = deactivationDelay
    }

    /// `.playback` 범주를 한 번만 정한다. 세션을 켜지 않으므로 다른 앱의 소리를 끊지 않는다.
    func prepare() {
        queue.async { self.configureIfNeeded() }
    }

    /// 재생을 실제로 시작했을 때 한 번 부른다.
    func beginPlayback() {
        queue.async {
            self.configureIfNeeded()
            self.activePlaybacks += 1
            self.idleGeneration += 1
        }
    }

    /// `beginPlayback`을 부른 재생이 끝났을 때 한 번 부른다.
    func endPlayback() {
        queue.async {
            self.activePlaybacks = max(0, self.activePlaybacks - 1)
            guard self.activePlaybacks == 0 else { return }
            self.idleGeneration += 1
            let generation = self.idleGeneration
            self.queue.asyncAfter(deadline: .now() + self.deactivationDelay) {
                guard self.activePlaybacks == 0, self.idleGeneration == generation else { return }
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }

    private func configureIfNeeded() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isConfigured else { return }
        isConfigured = (try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)) != nil
    }
}

// MARK: - 재생 상태

/// 로컬 파일 또는 스트림을 재생하는 `AVPlayer`와 화면에 보일 시간·상태를 함께 둔다.
@MainActor
@Observable
final class MediaPlayback {
    enum Source: Equatable {
        case local
        case streaming
    }

    private struct PendingSeek {
        var seconds: TimeInterval
        var precise: Bool
        var resumePlaying: Bool
    }

    private(set) var player: AVPlayer?
    private(set) var source: Source?
    private(set) var targetKey: String?
    private(set) var current: TimeInterval = 0
    private(set) var duration: TimeInterval?
    private(set) var isPlaying = false
    private(set) var isBuffering = false
    private(set) var isLooping = false
    private(set) var isMuted = false
    private(set) var failure: String?
    /// 검토 동영상 적응형(ABR) 스트리밍 상태. 적응형 스트림이 아니면 nil.
    private(set) var adaptiveState: StreamAdaptiveState?

    struct AdaptiveReviewContext {
        let model: ClientModel
        let reviewID: String
        let revision: Int?
        let media: ReviewMedia
    }

    @ObservationIgnored var onUserToggleLoop: ((Bool) -> Void)?
    @ObservationIgnored private var loader: MediaStreamLoader?
    @ObservationIgnored private var adaptiveContext: AdaptiveReviewContext?
    @ObservationIgnored private var adaptiveLease: MediaStreamLease?
    @ObservationIgnored private var adaptiveProxyToken: String?
    @ObservationIgnored private var adaptiveMasterData: Data?
    @ObservationIgnored private var adaptiveEstimator: StreamBandwidthEstimator?
    @ObservationIgnored private var adaptiveProbeTask: Task<Void, Never>?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var isPathExpensive = false
    @ObservationIgnored private var isPathConstrained = false
    @ObservationIgnored private var accessLogObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var stallObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: (any NSObjectProtocol)?
    /// 플레이어 수준 KVO(`timeControlStatus`). 항목 교체 시 유지된다.
    @ObservationIgnored private var playerObservations: [NSKeyValueObservation] = []
    /// 항목 수준 KVO(`status`). 항목 교체 시 먼저 뗀다.
    @ObservationIgnored private var itemObservations: [NSKeyValueObservation] = []
    @ObservationIgnored private var isItemReady = false
    @ObservationIgnored private var pendingSeek: PendingSeek?
    /// 이 재생이 오디오 세션을 쓰기 시작했는가(`MediaAudioSession.beginPlayback`).
    @ObservationIgnored private var usesAudioSession = false

    init() {}

    /// 화면이 `stop()`을 부르지 못하고 사라져도(전체 화면 중 상위 화면 제거 등) 재생을 멈추고 스트림 임대를 놓는다.
    isolated deinit {
        releaseResources()
    }

    /// 지금 들고 있는 스트림 로더(테스트용).
    var streamLoader: MediaStreamLoader? { loader }

    func playLocal(_ url: URL, targetKey: String? = nil) {
        install(AVPlayer(url: url), source: .local, loader: nil, targetKey: targetKey)
    }

    func stream(_ loader: MediaStreamLoader, targetKey: String? = nil) {
        install(AVPlayer(playerItem: loader.makePlayerItem()), source: .streaming, loader: loader, targetKey: targetKey)
    }

    /// 이미 같은 로컬 대상으로 준비돼 있으면 기존 플레이어를 그대로 유지한다.
    func ensureLocal(_ url: URL, targetKey: String, force: Bool = false) {
        if !force, self.targetKey == targetKey, source == .local, player != nil, failure == nil {
            return
        }
        playLocal(url, targetKey: targetKey)
    }

    /// 이미 같은 스트림 대상으로 준비돼 있으면 기존 로더·플레이어·버퍼를 그대로 유지한다.
    func ensureStream(targetKey: String, force: Bool = false, makeLoader: () -> MediaStreamLoader) {
        if !force, self.targetKey == targetKey, source == .streaming, player != nil, failure == nil {
            return
        }
        stream(makeLoader(), targetKey: targetKey)
    }

    /// 검토 동영상을 통신 상태 대응 적응형(ABR) HLS로 준비한다.
    /// Mac이 인코딩 중(`202`)이거나 미지원(`404`)이면 즉시 원본 스트림으로 시작해 첫 프레임 지연을 없애고,
    /// `202`인 경우 백그라운드 준비 완료 시 현재 재생 위치에서 끊김 없이 ABR로 승격한다.
    func ensureAdaptiveReviewStream(
        context: AdaptiveReviewContext,
        targetKey: String,
        force: Bool = false,
        makeFallbackLoader: @escaping () -> MediaStreamLoader
    ) {
        if !force, self.targetKey == targetKey, source == .streaming, player != nil, failure == nil {
            return
        }
        if !force, self.targetKey == targetKey, source == .streaming, adaptiveProbeTask != nil {
            return
        }
        stop()
        self.targetKey = targetKey
        self.source = .streaming
        self.adaptiveContext = context
        startPathMonitoring()

        adaptiveProbeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.adaptiveProbeTask = nil }
            do {
                let first = try await context.model.fetchReviewStreamAsset(
                    reviewID: context.reviewID,
                    revision: context.revision,
                    media: context.media,
                    asset: ReviewStreamAsset.masterPlaylistName
                )
                guard !Task.isCancelled, self.targetKey == targetKey, self.source == .streaming else { return }
                switch first {
                case .data(let masterData, _, _, _, _):
                    let variants = ReviewStreamPlaylist.parseMasterPlaylist(String(decoding: masterData, as: UTF8.self))
                    if variants.count >= 2 {
                        try await self.startAdaptiveHLS(
                            context: context,
                            targetKey: targetKey,
                            masterData: masterData,
                            variants: variants,
                            selection: .auto,
                            preserveCurrentPosition: false
                        )
                        return
                    }
                    let fallback = makeFallbackLoader()
                    self.install(AVPlayer(playerItem: fallback.makePlayerItem()), source: .streaming, loader: fallback, targetKey: targetKey)
                case .preparing(let retryAfter):
                    let fallback = makeFallbackLoader()
                    self.install(AVPlayer(playerItem: fallback.makePlayerItem()), source: .streaming, loader: fallback, targetKey: targetKey, keepAdaptiveContext: true)
                    self.adaptiveEstimator = StreamBandwidthEstimator(
                        variants: [],
                        selection: .auto,
                        hint: context.model.currentStreamNetworkHint(isExpensive: self.isPathExpensive, isConstrained: self.isPathConstrained),
                        isPreparingAdaptive: true
                    )
                    self.adaptiveState = self.adaptiveEstimator?.snapshot
                    await self.pollAndUpgradeAdaptiveHLS(
                        context: context,
                        targetKey: targetKey,
                        initialDelaySeconds: retryAfter
                    )
                case .unavailable:
                    let fallback = makeFallbackLoader()
                    self.install(AVPlayer(playerItem: fallback.makePlayerItem()), source: .streaming, loader: fallback, targetKey: targetKey)
                }
            } catch {
                guard !Task.isCancelled, self.targetKey == targetKey, self.source == .streaming else { return }
                let fallback = makeFallbackLoader()
                self.install(AVPlayer(playerItem: fallback.makePlayerItem()), source: .streaming, loader: fallback, targetKey: targetKey)
            }
        }
    }

    /// 사용자가 화질 선택(자동 / 특정 해상도 / 원본 파일 그대로)을 바꿨을 때 적용한다.
    func selectStreamQuality(_ selection: StreamQualitySelection) {
        guard source == .streaming, let context = adaptiveContext else { return }
        if selection == .original {
            adaptiveProbeTask?.cancel()
            adaptiveProbeTask = nil
            if var est = adaptiveEstimator {
                _ = est.setSelection(.original)
                adaptiveEstimator = est
                adaptiveState = est.snapshot
            }
            if adaptiveProxyToken != nil {
                let target = MediaStreamTarget.reviewMedia(reviewID: context.reviewID, revision: context.revision, media: context.media)
                let fallback = MediaStreamLoader.make(model: context.model, target: target)
                swapCurrentItemPreservingPosition(
                    nextItem: fallback.makePlayerItem(),
                    nextLoader: fallback,
                    keepAdaptiveProxy: false
                )
            }
            return
        }

        // 자동 또는 특정 단계 선택. 이미 HLS 재생 중이면 즉시 preferredPeakBitRate·해상도만 바꾼다.
        if adaptiveProxyToken != nil, var est = adaptiveEstimator {
            let applied = est.setSelection(selection)
            adaptiveEstimator = est
            adaptiveState = est.snapshot
            if let item = player?.currentItem {
                item.preferredPeakBitRate = applied.peakBitRate
                item.preferredMaximumResolution = applied.maxResolution
            }
            return
        }

        // 원본으로 보고 있다가 자동/단계로 돌아오면 캐시된 master.m3u8로 끊김 없이 HLS로 전환한다.
        guard let masterData = adaptiveMasterData,
              let targetKey,
              let variants = adaptiveEstimator?.variants,
              variants.count >= 2 else { return }
        adaptiveProbeTask?.cancel()
        adaptiveProbeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.adaptiveProbeTask = nil }
            try? await self.startAdaptiveHLS(
                context: context,
                targetKey: targetKey,
                masterData: masterData,
                variants: variants,
                selection: selection,
                preserveCurrentPosition: true
            )
        }
    }

    /// 스트리밍하던 것을 저장한 파일로 바꾼다. 같은 `AVPlayer`에서 항목만 교체해 깜빡임 없이 위치·상태를 이어 가고 스트림 임대를 놓는다.
    func switchToLocal(_ url: URL, targetKey: String? = nil) {
        guard source == .streaming, let player else { return }
        let rawSeconds = player.currentTime().seconds
        let savedSeconds = (rawSeconds.isFinite && rawSeconds > 0) ? rawSeconds : (pendingSeek?.seconds ?? (current > 0 ? current : 0))
        let wasPlaying = player.timeControlStatus != .paused || (pendingSeek?.resumePlaying == true)

        detachItemObservers()
        (player.currentItem?.asset as? AVURLAsset)?.cancelLoading()
        releaseStream()
        stopPathMonitoring()
        adaptiveContext = nil
        adaptiveMasterData = nil
        adaptiveEstimator = nil
        adaptiveState = nil

        // 탐색이 끝나기 전에 0초 프레임이 잠깐 재생되지 않도록 준비될 때까지 멈춰 둔다.
        if savedSeconds > 0, wasPlaying {
            player.pause()
        }

        let nextItem = AVPlayerItem(url: url)
        source = .local
        if let targetKey { self.targetKey = targetKey }
        failure = nil
        isBuffering = false
        isItemReady = false
        if savedSeconds > 0 {
            current = savedSeconds
            pendingSeek = PendingSeek(seconds: savedSeconds, precise: true, resumePlaying: wasPlaying)
        } else {
            pendingSeek = nil
        }

        attachItemObservers(nextItem, for: player)
        player.replaceCurrentItem(with: nextItem)
        if savedSeconds <= 0, wasPlaying {
            player.play()
        }
    }

    func togglePlay() {
        guard let player else { return }
        if let pending = pendingSeek, !isItemReady {
            pendingSeek?.resumePlaying = !pending.resumePlaying
            return
        }
        if player.timeControlStatus == .paused {
            if let duration, current >= duration - 0.05 { seek(to: 0) }
            player.play()
        } else {
            player.pause()
        }
    }

    func play() {
        guard let player else { return }
        if pendingSeek != nil, !isItemReady {
            pendingSeek?.resumePlaying = true
            return
        }
        if let duration, current >= duration - 0.05 { seek(to: 0, precise: true) }
        player.play()
    }

    func pause() {
        if pendingSeek != nil, !isItemReady {
            pendingSeek?.resumePlaying = false
        }
        player?.pause()
    }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        player?.isMuted = muted
    }

    func setLooping(_ enabled: Bool) {
        isLooping = enabled
    }

    func toggleLoop() {
        isLooping.toggle()
        onUserToggleLoop?(isLooping)
        if isLooping, let player, let duration, current >= duration - 0.05, !isPlaying {
            seek(to: 0, precise: true)
            player.play()
        }
    }

    func seek(to seconds: TimeInterval, precise: Bool = false) {
        guard let player, seconds.isFinite else { return }
        let clamped = max(0, seconds)
        current = clamped
        if isItemReady {
            pendingSeek = nil
            let time = CMTime(seconds: clamped, preferredTimescale: 600)
            if precise {
                player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
            } else {
                player.seek(to: time)
            }
        } else {
            let resume = pendingSeek?.resumePlaying ?? (player.timeControlStatus != .paused)
            pendingSeek = PendingSeek(seconds: clamped, precise: precise, resumePlaying: resume)
        }
    }

    /// 재생을 멈추고 스트림 임대를 놓는다.
    func stop() {
        releaseResources()
        player = nil
        source = nil
        targetKey = nil
        current = 0
        duration = nil
        isPlaying = false
        isBuffering = false
        isItemReady = false
        pendingSeek = nil
        failure = nil
        adaptiveState = nil
    }

    /// 관찰을 끊고, 재생을 멈추고, 스트림 로더(받기 작업과 VPN 임대)를 놓는다. 관찰되는 값은 바꾸지 않는다.
    private func releaseResources() {
        detachItemObservers()
        playerObservations.forEach { $0.invalidate() }
        playerObservations = []
        if let timeObserver, let player { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        releaseStream()
        stopPathMonitoring()
        adaptiveContext = nil
        adaptiveMasterData = nil
        adaptiveEstimator = nil
        if usesAudioSession {
            usesAudioSession = false
            MediaAudioSession.shared.endPlayback()
        }
        guard let player else { return }
        player.pause()
        (player.currentItem?.asset as? AVURLAsset)?.cancelLoading()
        player.replaceCurrentItem(with: nil)
    }

    private func detachItemObservers() {
        itemObservations.forEach { $0.invalidate() }
        itemObservations = []
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        if let accessLogObserver {
            NotificationCenter.default.removeObserver(accessLogObserver)
            self.accessLogObserver = nil
        }
        if let stallObserver {
            NotificationCenter.default.removeObserver(stallObserver)
            self.stallObserver = nil
        }
    }

    private func releaseStream(keepAdaptiveProxy: Bool = false) {
        adaptiveProbeTask?.cancel()
        adaptiveProbeTask = nil
        loader?.lease?.invalidate()
        loader?.invalidate()
        loader = nil
        if !keepAdaptiveProxy {
            if let token = adaptiveProxyToken {
                adaptiveProxyToken = nil
                ReviewHLSProxyServer.shared.unregisterSession(token: token)
            }
            adaptiveLease?.invalidate()
            adaptiveLease = nil
        }
    }

    private func install(_ next: AVPlayer, source: Source, loader: MediaStreamLoader?, targetKey: String?, keepAdaptiveContext: Bool = false) {
        let savedContext = keepAdaptiveContext ? adaptiveContext : nil
        let savedMaster = keepAdaptiveContext ? adaptiveMasterData : nil
        let savedEstimator = keepAdaptiveContext ? adaptiveEstimator : nil
        let savedProxyToken = keepAdaptiveContext ? adaptiveProxyToken : nil
        let savedAdaptiveLease = keepAdaptiveContext ? adaptiveLease : nil
        let keepProxy = keepAdaptiveContext && savedProxyToken != nil

        detachItemObservers()
        playerObservations.forEach { $0.invalidate() }
        playerObservations = []
        if let timeObserver, let existingPlayer = player { existingPlayer.removeTimeObserver(timeObserver) }
        timeObserver = nil
        releaseStream(keepAdaptiveProxy: keepProxy)
        if !keepAdaptiveContext {
            stopPathMonitoring()
            adaptiveState = nil
        }
        if let existingPlayer = player {
            existingPlayer.pause()
            (existingPlayer.currentItem?.asset as? AVURLAsset)?.cancelLoading()
            existingPlayer.replaceCurrentItem(with: nil)
        }
        adaptiveContext = savedContext
        adaptiveMasterData = savedMaster
        adaptiveEstimator = savedEstimator
        adaptiveProxyToken = savedProxyToken
        adaptiveLease = savedAdaptiveLease

        MediaAudioSession.shared.prepare()
        next.automaticallyWaitsToMinimizeStalling = true
        next.isMuted = isMuted
        player = next
        self.source = source
        self.loader = loader
        self.targetKey = targetKey
        self.failure = nil
        self.isItemReady = false
        self.pendingSeek = nil
        timeObserver = next.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.pendingSeek == nil, time.seconds.isFinite else { return }
                self.current = time.seconds
            }
        }
        let token = ObjectIdentifier(next)
        playerObservations.append(next.observe(\.timeControlStatus, options: [.initial, .new]) { @Sendable [weak self] player, _ in
            let status = player.timeControlStatus
            Task { @MainActor [weak self] in
                guard let self, self.player.map(ObjectIdentifier.init) == token else { return }
                self.timeControlStatusChanged(status)
            }
        })
        if let item = next.currentItem {
            attachItemObservers(item, for: next)
        }
    }

    private func pollAndUpgradeAdaptiveHLS(
        context: AdaptiveReviewContext,
        targetKey: String,
        initialDelaySeconds: TimeInterval
    ) async {
        var delay = initialDelaySeconds
        for _ in 0..<6 {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled,
                  self.targetKey == targetKey,
                  self.source == .streaming,
                  self.adaptiveEstimator?.selection != .original else { return }
            do {
                let result = try await context.model.fetchReviewStreamAsset(
                    reviewID: context.reviewID,
                    revision: context.revision,
                    media: context.media,
                    asset: ReviewStreamAsset.masterPlaylistName
                )
                guard !Task.isCancelled, self.targetKey == targetKey, self.source == .streaming else { return }
                switch result {
                case .data(let masterData, _, _, _, _):
                    let variants = ReviewStreamPlaylist.parseMasterPlaylist(String(decoding: masterData, as: UTF8.self))
                    guard variants.count >= 2 else {
                        adaptiveEstimator?.setPreparingAdaptive(false)
                        adaptiveState = nil
                        return
                    }
                    try await startAdaptiveHLS(
                        context: context,
                        targetKey: targetKey,
                        masterData: masterData,
                        variants: variants,
                        selection: .auto,
                        preserveCurrentPosition: true
                    )
                    return
                case .preparing(let nextRetry):
                    delay = max(1.5, min(nextRetry, 5.0))
                case .unavailable:
                    adaptiveEstimator?.setPreparingAdaptive(false)
                    adaptiveState = nil
                    return
                }
            } catch {
                return
            }
        }
        if self.targetKey == targetKey, self.adaptiveEstimator?.variants.isEmpty == true {
            adaptiveEstimator?.setPreparingAdaptive(false)
            adaptiveState = nil
        }
    }

    private func startAdaptiveHLS(
        context: AdaptiveReviewContext,
        targetKey: String,
        masterData: Data,
        variants: [ReviewStreamVariant],
        selection: StreamQualitySelection,
        preserveCurrentPosition: Bool
    ) async throws {
        let lease = MediaStreamLease(
            begin: { [weak model = context.model] in model?.beginMediaStream() ?? UUID() },
            end: { [weak model = context.model] id in model?.endMediaStream(id) }
        )
        let registered = try await ReviewHLSProxyServer.shared.registerSession(
            initialMasterData: masterData,
            fetcher: { [weak model = context.model] asset, range in
                guard let model else { throw MediaStreamError.notConnected }
                return try await model.fetchReviewStreamAsset(
                    reviewID: context.reviewID,
                    revision: context.revision,
                    media: context.media,
                    asset: asset,
                    range: range
                )
            },
            onActivity: { busy, generation in
                Task { @MainActor in lease.setLoading(busy, generation: generation) }
            },
            onTransfer: { [weak self] bytes, duration in
                Task { @MainActor [weak self] in
                    self?.handleAdaptiveTransfer(bytes: bytes, durationSeconds: duration)
                }
            },
            onRetryableError: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleAdaptiveStall()
                }
            }
        )
        guard !Task.isCancelled, self.targetKey == targetKey, self.source == .streaming else {
            ReviewHLSProxyServer.shared.unregisterSession(token: registered.token)
            lease.invalidate()
            return
        }

        if let oldToken = adaptiveProxyToken {
            ReviewHLSProxyServer.shared.unregisterSession(token: oldToken)
        }
        adaptiveLease?.invalidate()
        adaptiveProxyToken = registered.token
        adaptiveLease = lease
        adaptiveMasterData = masterData

        let hint = context.model.currentStreamNetworkHint(
            isExpensive: isPathExpensive,
            isConstrained: isPathConstrained
        )
        let estimator = StreamBandwidthEstimator(
            variants: variants,
            selection: selection,
            hint: hint,
            isPreparingAdaptive: false
        )
        adaptiveEstimator = estimator
        adaptiveState = estimator.snapshot

        let item = AVPlayerItem(url: registered.masterURL)
        item.preferredPeakBitRate = estimator.targetPeakBitRateBps
        item.preferredMaximumResolution = estimator.targetMaxResolution

        if preserveCurrentPosition, player != nil {
            swapCurrentItemPreservingPosition(nextItem: item, nextLoader: nil, keepAdaptiveProxy: true)
        } else {
            install(AVPlayer(playerItem: item), source: .streaming, loader: nil, targetKey: targetKey, keepAdaptiveContext: true)
        }
    }

    private func swapCurrentItemPreservingPosition(
        nextItem: AVPlayerItem,
        nextLoader: MediaStreamLoader?,
        keepAdaptiveProxy: Bool
    ) {
        guard let player else { return }
        let rawSeconds = player.currentTime().seconds
        let savedSeconds = (rawSeconds.isFinite && rawSeconds > 0) ? rawSeconds : (pendingSeek?.seconds ?? (current > 0 ? current : 0))
        let wasPlaying = player.timeControlStatus != .paused || (pendingSeek?.resumePlaying == true)

        detachItemObservers()
        (player.currentItem?.asset as? AVURLAsset)?.cancelLoading()
        releaseStream(keepAdaptiveProxy: keepAdaptiveProxy)
        loader = nextLoader

        if savedSeconds > 0, wasPlaying {
            player.pause()
        }
        failure = nil
        isBuffering = false
        isItemReady = false
        if savedSeconds > 0 {
            current = savedSeconds
            pendingSeek = PendingSeek(seconds: savedSeconds, precise: true, resumePlaying: wasPlaying)
        } else {
            pendingSeek = nil
        }

        attachItemObservers(nextItem, for: player)
        player.replaceCurrentItem(with: nextItem)
        if savedSeconds <= 0, wasPlaying {
            player.play()
        }
    }

    private func startPathMonitoring() {
        stopPathMonitoring()
        let monitor = NWPathMonitor()
        let queue = DispatchQueue(label: "com.oozoofrog.remotedebug.stream-path")
        monitor.pathUpdateHandler = { [weak self] path in
            let expensive = path.isExpensive
            let constrained = path.isConstrained
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isPathExpensive = expensive
                self.isPathConstrained = constrained
                guard let context = self.adaptiveContext, var est = self.adaptiveEstimator else { return }
                let hint = context.model.currentStreamNetworkHint(isExpensive: expensive, isConstrained: constrained)
                let newPeak = est.updateNetworkHint(hint)
                self.adaptiveEstimator = est
                self.adaptiveState = est.snapshot
                if self.adaptiveProxyToken != nil, let item = self.player?.currentItem {
                    item.preferredPeakBitRate = newPeak
                }
            }
        }
        monitor.start(queue: queue)
        pathMonitor = monitor
    }

    private func stopPathMonitoring() {
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private func handleAdaptiveTransfer(bytes: Int64, durationSeconds: Double) {
        guard var est = adaptiveEstimator else { return }
        let newPeak = est.recordTransfer(bytes: bytes, durationSeconds: durationSeconds)
        adaptiveEstimator = est
        adaptiveState = est.snapshot
        if adaptiveProxyToken != nil, let item = player?.currentItem {
            item.preferredPeakBitRate = newPeak
        }
    }

    private func handleAdaptiveStall() {
        guard var est = adaptiveEstimator else { return }
        let newPeak = est.recordStall()
        adaptiveEstimator = est
        adaptiveState = est.snapshot
        if adaptiveProxyToken != nil, let item = player?.currentItem {
            item.preferredPeakBitRate = newPeak
        }
    }

    private func handleAccessLogUpdate(for item: AVPlayerItem) {
        guard var est = adaptiveEstimator else { return }
        let last = item.accessLog()?.events.last
        let indicated = last?.indicatedBitrate ?? 0
        let observed = last?.observedBitrate ?? 0
        est.recordAccessLog(
            indicatedBitrate: indicated,
            observedBitrate: observed,
            presentationSize: item.presentationSize
        )
        adaptiveEstimator = est
        adaptiveState = est.snapshot
        if adaptiveProxyToken != nil, est.selection == .auto {
            item.preferredPeakBitRate = est.targetPeakBitRateBps
        }
    }

    private func attachItemObservers(_ item: AVPlayerItem, for targetPlayer: AVPlayer) {
        let playerToken = ObjectIdentifier(targetPlayer)
        let itemToken = ObjectIdentifier(item)
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self,
                      self.player.map(ObjectIdentifier.init) == playerToken,
                      self.player?.currentItem.map(ObjectIdentifier.init) == itemToken,
                      self.isLooping,
                      self.failure == nil,
                      let player = self.player else { return }
                self.pendingSeek = nil
                self.current = 0
                player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                    guard finished else { return }
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.player.map(ObjectIdentifier.init) == playerToken,
                              self.player?.currentItem.map(ObjectIdentifier.init) == itemToken,
                              self.isLooping,
                              self.failure == nil else { return }
                        self.player?.play()
                    }
                }
            }
        }
        accessLogObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemNewAccessLogEntry,
            object: item,
            queue: .main
        ) { [weak self, weak item] _ in
            MainActor.assumeIsolated {
                guard let self, let item,
                      self.player.map(ObjectIdentifier.init) == playerToken,
                      self.player?.currentItem.map(ObjectIdentifier.init) == itemToken else { return }
                self.handleAccessLogUpdate(for: item)
            }
        }
        stallObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self,
                      self.player.map(ObjectIdentifier.init) == playerToken,
                      self.player?.currentItem.map(ObjectIdentifier.init) == itemToken else { return }
                self.handleAdaptiveStall()
            }
        }
        itemObservations.append(item.observe(\.presentationSize, options: [.new]) { @Sendable [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.player.map(ObjectIdentifier.init) == playerToken,
                      self.player?.currentItem.map(ObjectIdentifier.init) == itemToken else { return }
                self.handleAccessLogUpdate(for: item)
            }
        })
        itemObservations.append(item.observe(\.status, options: [.initial, .new]) { @Sendable [weak self] item, _ in
            let status = item.status
            let seconds = item.duration.seconds
            let message = item.error.map(Self.message(for:))
            Task { @MainActor [weak self] in
                guard let self,
                      self.player.map(ObjectIdentifier.init) == playerToken,
                      self.player?.currentItem.map(ObjectIdentifier.init) == itemToken else { return }
                switch status {
                case .readyToPlay:
                    self.isItemReady = true
                    self.duration = seconds.isFinite && seconds > 0 ? seconds : nil
                    if let pending = self.pendingSeek {
                        self.pendingSeek = nil
                        let seekTime = CMTime(seconds: pending.seconds, preferredTimescale: 600)
                        let completion: @Sendable (Bool) -> Void = { [weak self] finished in
                            guard finished else { return }
                            Task { @MainActor [weak self] in
                                guard let self,
                                      self.player.map(ObjectIdentifier.init) == playerToken,
                                      self.player?.currentItem.map(ObjectIdentifier.init) == itemToken,
                                      self.failure == nil else { return }
                                if pending.resumePlaying { self.player?.play() }
                            }
                        }
                        if pending.precise {
                            targetPlayer.seek(to: seekTime, toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: completion)
                        } else {
                            targetPlayer.seek(to: seekTime, completionHandler: completion)
                        }
                    }
                case .failed:
                    self.pendingSeek = nil
                    self.failure = self.loader?.lastErrorMessage ?? message ?? String(localized: "재생하지 못했습니다.")
                    self.releaseStream()
                default:
                    break
                }
            }
        })
    }

    private func timeControlStatusChanged(_ status: AVPlayer.TimeControlStatus) {
        isPlaying = status != .paused
        isBuffering = status == .waitingToPlayAtSpecifiedRate
        loader?.lease?.setPlaying(status != .paused)
        adaptiveLease?.setPlaying(status != .paused)
        if status == .playing, !usesAudioSession {
            usesAudioSession = true
            MediaAudioSession.shared.beginPlayback()
        }
    }

    /// AVFoundation의 일반 오류(-11800 등) 안쪽에 있는 실제 원인의 안내 문구.
    nonisolated static func message(for error: any Error) -> String {
        var current = error as NSError
        var best = current.localizedDescription
        while let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError {
            if underlying.domain != NSOSStatusErrorDomain { best = underlying.localizedDescription }
            current = underlying
        }
        return best
    }
}

// MARK: - 검토 미디어 세션 저장소

/// 검토 화면과 전체 화면·비교 무대가 공유하는 미디어 재생 소유권.
/// 전체 화면 진입·해제·후보 전환 동안 `AVPlayer`와 스트림 로더를 파괴하지 않고 유지한다.
@MainActor
@Observable
final class ReviewPlaybackStore {
    enum ReturnMode: Equatable {
        case single
        case compare(visibleIDs: [String])
    }

    enum Mode: Equatable {
        case single(mediaID: String?)
        case compare(visibleIDs: [String])
        case fullScreen(activeMediaID: String, returnMode: ReturnMode)
    }

    @MainActor
    @Observable
    final class Session {
        let mediaID: String
        let playback = MediaPlayback()
        var cues: [WebVTT.Cue] = []
        var subtitleError: String?
        var showsCaptions = true
        @ObservationIgnored var subtitlesKey: String?
        @ObservationIgnored var lastUsedTick: UInt64 = 0

        init(mediaID: String) {
            self.mediaID = mediaID
        }
    }

    private(set) var mode: Mode = .single(mediaID: nil)
    private(set) var activeAudioMediaID: String?
    private(set) var pendingAutoplayMediaID: String?
    let maxLiveSessions: Int

    @ObservationIgnored private var sessions: [String: Session] = [:]
    @ObservationIgnored private var contextKey: String?
    @ObservationIgnored private var tick: UInt64 = 0
    @ObservationIgnored private var previousActiveMediaID: String?

    init(maxLiveSessions: Int = 4) {
        self.maxLiveSessions = max(1, maxLiveSessions)
    }

    isolated deinit {
        stopAll()
    }

    var liveSessionIDs: Set<String> { Set(sessions.keys) }

    func existingSession(for mediaID: String) -> Session? {
        sessions[mediaID]
    }

    func session(for mediaID: String) -> Session {
        tick &+= 1
        if let existing = sessions[mediaID] {
            existing.lastUsedTick = tick
            return existing
        }
        let created = Session(mediaID: mediaID)
        created.lastUsedTick = tick
        sessions[mediaID] = created
        return created
    }

    func syncContext(reviewID: String, revision: Int) {
        let key = "\(reviewID)-\(revision)"
        guard contextKey != key else { return }
        let hadPrevious = contextKey != nil
        contextKey = key
        if hadPrevious {
            stopAll()
            mode = .single(mediaID: nil)
        }
    }

    func prepare(
        session: Session,
        targetKey: String,
        localURL: URL?,
        looping: Bool,
        onToggleLoop: @escaping (Bool) -> Void,
        force: Bool = false,
        adaptiveVideo: MediaPlayback.AdaptiveReviewContext? = nil,
        makeStreamLoader: @escaping () -> MediaStreamLoader
    ) {
        session.playback.setLooping(looping)
        session.playback.onUserToggleLoop = onToggleLoop
        if let localURL {
            session.playback.ensureLocal(localURL, targetKey: targetKey, force: force)
        } else if let adaptiveVideo, adaptiveVideo.media.kind == .video {
            session.playback.ensureAdaptiveReviewStream(
                context: adaptiveVideo,
                targetKey: targetKey,
                force: force,
                makeFallbackLoader: makeStreamLoader
            )
        } else {
            session.playback.ensureStream(targetKey: targetKey, force: force, makeLoader: makeStreamLoader)
        }
        applyMutePolicy(to: session)
        touch(session.mediaID)
        evictIfNeeded()
    }

    func consumeAutoplayIfPending(for mediaID: String) -> Bool {
        guard pendingAutoplayMediaID == mediaID else { return false }
        pendingAutoplayMediaID = nil
        return true
    }

    func handleSavedURL(_ url: URL, for mediaID: String, targetKey: String) {
        guard let session = sessions[mediaID], session.playback.source == .streaming else { return }
        session.playback.switchToLocal(url, targetKey: targetKey)
    }

    func setInlineSingle(mediaID: String?) {
        let previousID: String? = switch mode {
        case .single(let id): id
        case .compare: activeAudioMediaID
        case .fullScreen(let active, _): active
        }
        if let previousID, previousID != mediaID,
           let mediaID, sessions[previousID]?.playback.isPlaying == true {
            pendingAutoplayMediaID = mediaID
        } else if previousID != mediaID {
            pendingAutoplayMediaID = nil
        }
        previousActiveMediaID = previousID

        for (id, session) in sessions where id != mediaID {
            session.playback.pause()
        }
        mode = .single(mediaID: mediaID)
        if let mediaID {
            if let session = sessions[mediaID] {
                session.playback.setMuted(false)
                if pendingAutoplayMediaID == mediaID, session.playback.player != nil {
                    pendingAutoplayMediaID = nil
                    session.playback.play()
                }
            }
            touch(mediaID)
        }
        evictIfNeeded()
    }

    func setInlineCompare(visibleIDs: [String]) {
        let visibleSet = Set(visibleIDs)
        for (id, session) in sessions where !visibleSet.contains(id) {
            session.playback.pause()
        }
        mode = .compare(visibleIDs: visibleIDs)
        if activeAudioMediaID == nil || !visibleSet.contains(activeAudioMediaID ?? "") {
            activeAudioMediaID = visibleIDs.first
        }
        for id in visibleIDs {
            if let session = sessions[id] {
                session.playback.setMuted(id != activeAudioMediaID)
                touch(id)
            }
        }
        evictIfNeeded()
    }

    func enterFullScreen(mediaID: String) {
        if case .fullScreen(let active, _) = mode, active == mediaID {
            return
        }
        let returnMode: ReturnMode = switch mode {
        case .compare(let visibleIDs): .compare(visibleIDs: visibleIDs)
        case .fullScreen(_, let existing): existing
        case .single: .single
        }
        for (id, session) in sessions where id != mediaID {
            session.playback.pause()
        }
        if let session = sessions[mediaID] {
            session.playback.setMuted(false)
        }
        touch(mediaID)
        mode = .fullScreen(activeMediaID: mediaID, returnMode: returnMode)
        evictIfNeeded()
    }

    func selectFullScreenMedia(_ mediaID: String) {
        guard case .fullScreen(let currentID, let returnMode) = mode, currentID != mediaID else { return }
        let wasPlaying = sessions[currentID]?.playback.isPlaying == true
        previousActiveMediaID = currentID
        sessions[currentID]?.playback.pause()
        mode = .fullScreen(activeMediaID: mediaID, returnMode: returnMode)
        touch(mediaID)
        if let target = sessions[mediaID] {
            target.playback.setMuted(false)
            if wasPlaying, target.playback.player != nil {
                pendingAutoplayMediaID = nil
                target.playback.play()
            } else {
                pendingAutoplayMediaID = wasPlaying ? mediaID : nil
            }
        } else {
            pendingAutoplayMediaID = wasPlaying ? mediaID : nil
        }
        evictIfNeeded()
    }

    func exitFullScreen(activeMediaID: String) {
        guard case .fullScreen(_, let returnMode) = mode else { return }
        pendingAutoplayMediaID = nil
        switch returnMode {
        case .single:
            mode = .single(mediaID: activeMediaID)
            for (id, session) in sessions where id != activeMediaID {
                session.playback.pause()
            }
            sessions[activeMediaID]?.playback.setMuted(false)
            touch(activeMediaID)
        case .compare(let visibleIDs):
            let visibleSet = Set(visibleIDs)
            mode = .compare(visibleIDs: visibleIDs)
            for (id, session) in sessions where !visibleSet.contains(id) {
                session.playback.pause()
            }
            if visibleSet.contains(activeMediaID) {
                activeAudioMediaID = activeMediaID
            } else if activeAudioMediaID == nil || !visibleSet.contains(activeAudioMediaID ?? "") {
                activeAudioMediaID = visibleIDs.first
            }
            for id in visibleIDs {
                sessions[id]?.playback.setMuted(id != activeAudioMediaID)
                touch(id)
            }
        }
        evictIfNeeded()
    }

    // MARK: 비교 무대 재생 제어

    func playback(for mediaID: String) -> MediaPlayback {
        session(for: mediaID).playback
    }

    func activePlaybacks(for mediaIDs: [String]) -> [MediaPlayback] {
        mediaIDs.compactMap { sessions[$0]?.playback }
    }

    func anyPlaying(for mediaIDs: [String]) -> Bool {
        activePlaybacks(for: mediaIDs).contains(where: \.isPlaying)
    }

    func setActiveAudio(_ mediaID: String?) {
        activeAudioMediaID = mediaID
        if case .compare = mode {
            for (id, session) in sessions {
                session.playback.setMuted(id != mediaID)
            }
        }
    }

    func toggleAudio(for mediaID: String) {
        if activeAudioMediaID == mediaID {
            setActiveAudio(nil)
        } else {
            setActiveAudio(mediaID)
        }
    }

    func togglePlayAll(for mediaIDs: [String]) {
        let targets = activePlaybacks(for: mediaIDs)
        guard !targets.isEmpty else { return }
        if targets.contains(where: \.isPlaying) {
            for pb in targets { pb.pause() }
        } else {
            if activeAudioMediaID == nil, let first = mediaIDs.first {
                setActiveAudio(first)
            }
            for id in mediaIDs {
                guard let pb = sessions[id]?.playback else { continue }
                pb.setMuted(id != activeAudioMediaID)
                pb.play()
            }
        }
    }

    func restartAll(for mediaIDs: [String]) {
        for mediaID in mediaIDs {
            guard let pb = sessions[mediaID]?.playback else { continue }
            pb.seek(to: 0, precise: true)
            pb.setMuted(mediaID != activeAudioMediaID)
            pb.play()
        }
    }

    func setLoopAll(_ enabled: Bool) {
        for session in sessions.values {
            session.playback.setLooping(enabled)
        }
    }

    func stopAll() {
        for session in sessions.values {
            session.playback.stop()
        }
        sessions.removeAll()
        activeAudioMediaID = nil
        pendingAutoplayMediaID = nil
        previousActiveMediaID = nil
    }

    private func touch(_ mediaID: String) {
        tick &+= 1
        sessions[mediaID]?.lastUsedTick = tick
    }

    private func applyMutePolicy(to session: Session) {
        switch mode {
        case .single(let active):
            if let active {
                session.playback.setMuted(session.mediaID != active)
            } else {
                session.playback.setMuted(false)
            }
        case .compare:
            session.playback.setMuted(session.mediaID != activeAudioMediaID)
        case .fullScreen(let active, _):
            session.playback.setMuted(session.mediaID != active)
        }
    }

    private func protectedSessionIDs() -> Set<String> {
        var ids: Set<String> = []
        switch mode {
        case .single(let active):
            if let active { ids.insert(active) }
        case .compare(let visibleIDs):
            ids.formUnion(visibleIDs)
        case .fullScreen(let active, let returnMode):
            ids.insert(active)
            if case .compare(let visibleIDs) = returnMode {
                ids.formUnion(visibleIDs)
            }
            if let prev = previousActiveMediaID {
                ids.insert(prev)
            }
        }
        return ids
    }

    private func evictIfNeeded() {
        guard sessions.count > maxLiveSessions else { return }
        let protected = protectedSessionIDs()
        while sessions.count > maxLiveSessions {
            let candidates = sessions.values.filter { !protected.contains($0.mediaID) }
            guard let victim = candidates.min(by: { $0.lastUsedTick < $1.lastUsedTick }) else { break }
            victim.playback.stop()
            sessions.removeValue(forKey: victim.mediaID)
        }
    }
}
