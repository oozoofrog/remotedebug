@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import RDModels
import Synchronization
import UniformTypeIdentifiers

/// Mac 호스트가 검토 동영상 자산 요청에 돌려주는 상태.
public enum ReviewStreamAssetStatus: Sendable, Equatable {
    case ready(path: String, contentType: String)
    case preparing
    case unavailable
}

/// SHA-256 단위로 검토 동영상의 바이트 범위 CMAF HLS(ABR) 계단을 생성·보관하는 캐시 저장소.
///
/// - 저장 구조: `<directory>/<sha256>/master.m3u8`, `v_<tier>.m3u8`, `v_<tier>.mp4`, `ready.json`.
/// - 완료 마커(`ready.json`)가 생기기 전까지는 임시 폴더에 쓰고 원자적 이동으로 교체한다.
/// - 동시 인코딩은 1개로 제한해 Mac CPU·GPU를 과도하게 점유하지 않는다.
public final class ReviewStreamStore: Sendable {
    public typealias Transcoder = @Sendable (_ sourceURL: URL, _ outputDirectory: URL) async throws -> [ReviewStreamVariant]

    public struct ReadyManifest: Codable, Sendable, Equatable {
        public var sha256: String
        public var variants: [ReviewStreamVariant]
        public var createdAt: Date

        public init(sha256: String, variants: [ReviewStreamVariant], createdAt: Date = Date()) {
            self.sha256 = sha256
            self.variants = variants
            self.createdAt = createdAt
        }
    }

    private struct Job {
        var sha256: String
        var sourcePath: String
        var highPriority: Bool
    }

    private struct State {
        var pending: [Job] = []
        var activeSHA256: String?
        var unavailable: Set<String> = []
        var worker: Task<Void, Never>?
    }

    private static let registry = Mutex<[String: ReviewStreamStore]>([:])

    /// 같은 `publishDir`을 쓰는 `ReviewDesk`와 `SwiftailHostCore`가 동일한 인코딩 대기열을 공유한다.
    public static func shared(forPublishDirectory publishDirectory: String) -> ReviewStreamStore {
        let dir = URL(fileURLWithPath: publishDirectory)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .appendingPathComponent("ReviewStreams", isDirectory: true)
        return shared(forStreamsDirectory: dir)
    }

    public static func shared(forStreamsDirectory directory: URL) -> ReviewStreamStore {
        let key = directory.standardizedFileURL.resolvingSymlinksInPath().path
        return registry.withLock { map in
            if let existing = map[key] { return existing }
            let created = ReviewStreamStore(directory: directory)
            map[key] = created
            return created
        }
    }

    public let directory: URL
    private let transcoder: Transcoder
    private let state = Mutex<State>(State())

    public init(
        directory: URL,
        transcoder: @escaping Transcoder = { source, outDir in
            try await ReviewVideoTranscoder.generateLadder(sourceURL: source, outputDirectory: outDir)
        }
    ) {
        self.directory = directory.standardizedFileURL
        self.transcoder = transcoder
    }

    /// 호스트 요청 처리기에서 동기 호출한다.
    /// 준비됐으면 파일 경로를, 아직 인코딩 중이거나 시작 가능하면 백그라운드 작업을 예약하고 `.preparing`을 돌려준다.
    public func lookup(sha256 rawSHA: String, asset: String, sourcePath: String) -> ReviewStreamAssetStatus {
        guard let contentType = ReviewStreamAsset.contentType(for: asset) else {
            return .unavailable
        }
        let sha256 = normalizeSHA(rawSHA)
        guard !sha256.isEmpty else { return .unavailable }

        let folder = streamFolder(for: sha256)
        let readyMarker = folder.appendingPathComponent("ready.json")
        let fm = FileManager.default
        if fm.fileExists(atPath: readyMarker.path) {
            let assetURL = folder.appendingPathComponent(asset)
            if fm.fileExists(atPath: assetURL.path) {
                return .ready(path: assetURL.path, contentType: contentType)
            }
            return .unavailable
        }
        if fm.fileExists(atPath: folder.appendingPathComponent("unavailable.marker").path) {
            return .unavailable
        }

        let isMarkedUnavailable = state.withLock { $0.unavailable.contains(sha256) }
        if isMarkedUnavailable {
            return .unavailable
        }

        enqueue(sha256: sha256, sourcePath: sourcePath, highPriority: true)
        return .preparing
    }

    /// 백그라운드에서 ABR 계단을 생성하도록 예약한다. 이미 완료됐거나 대기 중이면 중복 실행하지 않는다.
    public func enqueue(sha256 rawSHA: String, sourcePath: String, highPriority: Bool = false) {
        let sha256 = normalizeSHA(rawSHA)
        guard !sha256.isEmpty, !sourcePath.isEmpty else { return }
        let fm = FileManager.default
        let folder = streamFolder(for: sha256)
        if fm.fileExists(atPath: folder.appendingPathComponent("ready.json").path)
            || fm.fileExists(atPath: folder.appendingPathComponent("unavailable.marker").path) {
            return
        }

        let shouldStartWorker: Bool = state.withLock { st in
            if st.unavailable.contains(sha256) { return false }
            if st.activeSHA256 == sha256 { return false }
            if let existingIndex = st.pending.firstIndex(where: { $0.sha256 == sha256 }) {
                if highPriority && !st.pending[existingIndex].highPriority {
                    var job = st.pending.remove(at: existingIndex)
                    job.highPriority = true
                    job.sourcePath = sourcePath
                    st.pending.insert(job, at: 0)
                }
                return false
            }
            let job = Job(sha256: sha256, sourcePath: sourcePath, highPriority: highPriority)
            if highPriority {
                st.pending.insert(job, at: 0)
            } else {
                st.pending.append(job)
            }
            return st.worker == nil
        }

        if shouldStartWorker {
            let task = Task.detached(priority: highPriority ? .userInitiated : .utility) { [weak self] () -> Void in
                await self?.drainQueue()
            }
            state.withLock { $0.worker = task }
        }
    }

    /// 더 이상 어떤 검토 항목도 참조하지 않는 스트림 캐시 폴더를 정리한다.
    public func prune(retainingSHA256 retained: Set<String>) {
        let keep = Set(retained.map(normalizeSHA))
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        let active = state.withLock { $0.activeSHA256 }
        for entry in entries {
            let name = entry.lastPathComponent
            if name.hasPrefix(".tmp-") || name == active || keep.contains(name) { continue }
            try? fm.removeItem(at: entry)
        }
        state.withLock { st in
            st.unavailable = st.unavailable.intersection(keep)
        }
    }

    /// 대기 중인 모든 인코딩이 끝날 때까지 기다린다(테스트용).
    public func waitUntilIdle() async {
        while true {
            let worker = state.withLock { $0.worker }
            guard let worker else { return }
            await worker.value
        }
    }

    public func streamFolder(for rawSHA: String) -> URL {
        directory.appendingPathComponent(normalizeSHA(rawSHA), isDirectory: true)
    }

    private func drainQueue() async {
        while true {
            let next: Job? = state.withLock { st in
                guard !st.pending.isEmpty else {
                    st.activeSHA256 = nil
                    st.worker = nil
                    return nil
                }
                let job = st.pending.removeFirst()
                st.activeSHA256 = job.sha256
                return job
            }
            guard let job = next else { return }
            await process(job)
        }
    }

    private func process(_ job: Job) async {
        let fm = FileManager.default
        let targetFolder = streamFolder(for: job.sha256)
        if fm.fileExists(atPath: targetFolder.appendingPathComponent("ready.json").path) {
            return
        }
        guard fm.fileExists(atPath: job.sourcePath) else {
            _ = state.withLock { $0.unavailable.insert(job.sha256) }
            return
        }

        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return
        }

        let staging = directory.appendingPathComponent(".tmp-\(job.sha256)-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }

        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            let variants = try await transcoder(URL(fileURLWithPath: job.sourcePath), staging)
            guard variants.count >= 2 else {
                markUnavailable(sha256: job.sha256, folder: targetFolder)
                return
            }
            let masterText = ReviewStreamPlaylist.renderMasterPlaylist(variants: variants)
            try Data(masterText.utf8).write(to: staging.appendingPathComponent(ReviewStreamAsset.masterPlaylistName), options: .atomic)
            let manifest = ReadyManifest(sha256: job.sha256, variants: variants)
            let manifestData = try RDJSON.encoder(pretty: true).encode(manifest)
            try manifestData.write(to: staging.appendingPathComponent("ready.json"), options: .atomic)

            try? fm.removeItem(at: targetFolder)
            try fm.moveItem(at: staging, to: targetFolder)
        } catch {
            markUnavailable(sha256: job.sha256, folder: targetFolder)
        }
    }

    private func markUnavailable(sha256: String, folder: URL) {
        _ = state.withLock { $0.unavailable.insert(sha256) }
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try? Data().write(to: folder.appendingPathComponent("unavailable.marker"), options: .atomic)
    }

    private func normalizeSHA(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lower.count >= 16, lower.allSatisfy({ $0.isHexDigit }) else { return "" }
        return lower
    }
}

/// Apple Silicon 하드웨어 VideoToolbox(`AVAssetWriter` + `.mpeg4AppleHLS`)로 바이트 범위 CMAF fMP4 계단을 생성한다.
public enum ReviewVideoTranscoder {
    public enum TranscodeError: Error, LocalizedError, Sendable {
        case missingVideoTrack
        case invalidDimensions
        case readerFailed(String)
        case writerFailed(String)
        case emptyOutput

        public var errorDescription: String? {
            switch self {
            case .missingVideoTrack: "비디오 트랙을 찾지 못했습니다."
            case .invalidDimensions: "비디오 해상도를 확인하지 못했습니다."
            case .readerFailed(let msg): "원본 동영상을 읽지 못했습니다: \(msg)"
            case .writerFailed(let msg): "적응형 스트림을 인코딩하지 못했습니다: \(msg)"
            case .emptyOutput: "인코딩된 세그먼트가 비어 있습니다."
            }
        }
    }

    /// 원본 동영상에서 필요한 ABR 변형들을 `outputDirectory`에 생성하고 변형 메타데이터 목록을 돌려준다.
    /// ABR이 불필요한 짧은/저비트레이트 영상은 빈 배열을 돌려준다.
    public static func generateLadder(sourceURL: URL, outputDirectory: URL) async throws -> [ReviewStreamVariant] {
        let asset = AVURLAsset(url: sourceURL)
        let durationCM = try await asset.load(.duration)
        let durationSeconds = CMTimeGetSeconds(durationCM)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else {
            throw TranscodeError.missingVideoTrack
        }
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let hasAudio = !audioTracks.isEmpty

        let (naturalSize, preferredTransform, estimatedDataRate, nominalFrameRate) = try await videoTrack.load(
            .naturalSize,
            .preferredTransform,
            .estimatedDataRate,
            .nominalFrameRate
        )
        let displayRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let displayWidth = Int(abs(displayRect.width).rounded())
        let displayHeight = Int(abs(displayRect.height).rounded())
        guard displayWidth > 0, displayHeight > 0 else {
            throw TranscodeError.invalidDimensions
        }

        // 트랙 estimatedDataRate와 파일 크기 기반 비트레이트 중 큰 쪽을 써서 실제 전송 부하를 반영한다.
        let fileBytes = (try? FileManager.default.attributesOfItem(atPath: sourceURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        let fileBitrate = durationSeconds > 0 ? Int((Double(fileBytes) * 8.0) / durationSeconds) : 0
        let trackBitrate = estimatedDataRate.isFinite && estimatedDataRate > 0 ? Int(estimatedDataRate) : 0
        let sourceBitrate = max(fileBitrate, trackBitrate)

        let planned = ReviewStreamLadder.plan(
            width: displayWidth,
            height: displayHeight,
            durationSeconds: durationSeconds,
            sourceBitrateBps: sourceBitrate,
            hasAudio: hasAudio
        )
        guard planned.count >= 2 else {
            return []
        }

        let fps = (nominalFrameRate.isFinite && nominalFrameRate >= 10 && nominalFrameRate <= 120)
            ? Double(min(nominalFrameRate, 60))
            : 30.0

        var variants: [ReviewStreamVariant] = []
        for tier in planned {
            try Task.checkCancellation()
            let variant = try await transcodeTier(
                asset: asset,
                videoTrack: videoTrack,
                audioTracks: audioTracks,
                naturalSize: naturalSize,
                preferredTransform: preferredTransform,
                duration: durationCM,
                fps: fps,
                tier: tier,
                outputDirectory: outputDirectory
            )
            variants.append(variant)
        }
        return variants
    }

    private static func transcodeTier(
        asset: AVURLAsset,
        videoTrack: AVAssetTrack,
        audioTracks: [AVAssetTrack],
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        duration: CMTime,
        fps: Double,
        tier: ReviewStreamPlannedTier,
        outputDirectory: URL
    ) async throws -> ReviewStreamVariant {
        let mediaURL = outputDirectory.appendingPathComponent(tier.id.mediaName)
        let playlistURL = outputDirectory.appendingPathComponent(tier.id.playlistName)

        let collector = try SegmentCollector(outputURL: mediaURL)
        defer { collector.close() }

        let reader = try AVAssetReader(asset: asset)

        let composition = makeVideoComposition(
            track: videoTrack,
            naturalSize: naturalSize,
            preferredTransform: preferredTransform,
            duration: duration,
            targetSize: CGSize(width: tier.width, height: tier.height),
            fps: fps
        )
        let videoOutput = AVAssetReaderVideoCompositionOutput(
            videoTracks: [videoTrack],
            videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ]
        )
        videoOutput.videoComposition = composition
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else {
            throw TranscodeError.readerFailed("비디오 리더 출력을 추가하지 못했습니다.")
        }
        reader.add(videoOutput)

        var audioOutput: AVAssetReaderAudioMixOutput?
        if tier.hasAudio, !audioTracks.isEmpty {
            let output = AVAssetReaderAudioMixOutput(
                audioTracks: audioTracks,
                audioSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                    AVSampleRateKey: 48_000,
                    AVNumberOfChannelsKey: 2,
                ]
            )
            output.alwaysCopiesSampleData = false
            if reader.canAdd(output) {
                reader.add(output)
                audioOutput = output
            }
        }

        let writer = AVAssetWriter(contentType: .mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(
            seconds: ReviewStreamLadder.segmentDurationSeconds,
            preferredTimescale: 600
        )
        writer.initialSegmentStartTime = .zero
        writer.delegate = collector

        let videoProfileLevel = tier.id == .low
            ? AVVideoProfileLevelH264Main31
            : AVVideoProfileLevelH264MainAutoLevel
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: tier.width,
            AVVideoHeightKey: tier.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: tier.videoBitrate,
                AVVideoMaxKeyFrameIntervalDurationKey: ReviewStreamLadder.segmentDurationSeconds,
                AVVideoProfileLevelKey: videoProfileLevel,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoAllowFrameReorderingKey: true,
            ] as [String: Any],
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else {
            throw TranscodeError.writerFailed("비디오 인코더 입력을 추가하지 못했습니다.")
        }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if audioOutput != nil {
            let input = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48_000,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: max(48_000, tier.audioBitrate),
                ]
            )
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            } else {
                audioOutput = nil
            }
        }

        guard reader.startReading() else {
            throw TranscodeError.readerFailed(reader.error?.localizedDescription ?? "startReading 실패")
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw TranscodeError.writerFailed(writer.error?.localizedDescription ?? "startWriting 실패")
        }
        writer.startSession(atSourceTime: .zero)

        let videoQueue = DispatchQueue(label: "com.oozoofrog.remotedebug.transcode.video.\(tier.id.rawValue)")
        let audioQueue = DispatchQueue(label: "com.oozoofrog.remotedebug.transcode.audio.\(tier.id.rawValue)")
        let videoPump = SamplePumpPair(output: videoOutput, input: videoInput)
        let audioPump = audioOutput.flatMap { out in audioInput.map { SamplePumpPair(output: out, input: $0) } }

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await Self.pumpSamples(pair: videoPump, queue: videoQueue)
            }
            if let audioPump {
                group.addTask {
                    try await Self.pumpSamples(pair: audioPump, queue: audioQueue)
                }
            }
            try await group.waitForAll()
        }

        if reader.status == .failed {
            writer.cancelWriting()
            throw TranscodeError.readerFailed(reader.error?.localizedDescription ?? "읽기 실패")
        }

        await writer.finishWriting()
        collector.close()

        if let writeError = collector.writeError {
            throw TranscodeError.writerFailed(writeError.localizedDescription)
        }
        guard writer.status == .completed else {
            throw TranscodeError.writerFailed(writer.error?.localizedDescription ?? "finishWriting 실패(\(writer.status.rawValue))")
        }

        let summary = collector.summary
        guard summary.initLength > 0, !summary.segments.isEmpty else {
            throw TranscodeError.emptyOutput
        }

        let playlistText = ReviewStreamPlaylist.renderMediaPlaylist(
            mediaName: tier.id.mediaName,
            initLength: summary.initLength,
            segments: summary.segments
        )
        try Data(playlistText.utf8).write(to: playlistURL, options: .atomic)

        let totalDuration = max(0.5, summary.segments.reduce(0) { $0 + $1.duration })
        let totalMediaBytes = summary.segments.reduce(Int64(0)) { $0 + $1.length }
        let averageBitrate = max(128_000, Int((Double(totalMediaBytes) * 8.0) / totalDuration))
        let peakBitrate = max(averageBitrate, summary.peakSegmentBitrate)
        let videoCodec = tier.id == .low ? "avc1.4d401f" : "avc1.4d4028"
        let codecs = audioInput != nil ? "\(videoCodec),mp4a.40.2" : videoCodec

        return ReviewStreamVariant(
            id: tier.id,
            label: tier.label,
            width: tier.width,
            height: tier.height,
            bandwidth: peakBitrate,
            averageBandwidth: averageBitrate,
            codecs: codecs,
            frameRate: fps,
            playlistName: tier.id.playlistName,
            mediaName: tier.id.mediaName,
            byteSize: summary.totalBytes
        )
    }

    private static func makeVideoComposition(
        track: AVAssetTrack,
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        duration: CMTime,
        targetSize: CGSize,
        fps: Double
    ) -> AVVideoComposition {
        let displayRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let normalized = preferredTransform.concatenating(
            CGAffineTransform(translationX: -displayRect.origin.x, y: -displayRect.origin.y)
        )
        let scaleX = targetSize.width / max(1, displayRect.width)
        let scaleY = targetSize.height / max(1, displayRect.height)
        let finalTransform = normalized.concatenating(CGAffineTransform(scaleX: scaleX, y: scaleY))

        var layerConfig = AVVideoCompositionLayerInstruction.Configuration(assetTrack: track)
        layerConfig.setTransform(finalTransform, at: .zero)

        var instructionConfig = AVVideoCompositionInstruction.Configuration()
        instructionConfig.timeRange = CMTimeRange(start: .zero, duration: duration)
        instructionConfig.layerInstructions = [AVVideoCompositionLayerInstruction(configuration: layerConfig)]

        var compositionConfig = AVVideoComposition.Configuration()
        compositionConfig.renderSize = targetSize
        compositionConfig.frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(15, Int(fps.rounded()))))
        compositionConfig.instructions = [AVVideoCompositionInstruction(configuration: instructionConfig)]
        return AVVideoComposition(configuration: compositionConfig)
    }

    private struct SamplePumpPair: @unchecked Sendable {
        let output: AVAssetReaderOutput
        let input: AVAssetWriterInput
    }

    private static func pumpSamples(
        pair: SamplePumpPair,
        queue: DispatchQueue
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let finished = Mutex(false)
            pair.input.requestMediaDataWhenReady(on: queue) {
                while pair.input.isReadyForMoreMediaData {
                    if Task.isCancelled {
                        pair.input.markAsFinished()
                        if finished.withLock({ let was = $0; $0 = true; return !was }) {
                            continuation.resume(throwing: CancellationError())
                        }
                        return
                    }
                    if let sample = pair.output.copyNextSampleBuffer() {
                        if !pair.input.append(sample) {
                            pair.input.markAsFinished()
                            if finished.withLock({ let was = $0; $0 = true; return !was }) {
                                continuation.resume()
                            }
                            return
                        }
                    } else {
                        pair.input.markAsFinished()
                        if finished.withLock({ let was = $0; $0 = true; return !was }) {
                            continuation.resume()
                        }
                        return
                    }
                }
            }
        }
    }

    private final class SegmentCollector: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
        struct Summary: Sendable {
            var initLength: Int64
            var segments: [ReviewStreamPlaylist.ByteRangeSegment]
            var totalBytes: Int64
            var peakSegmentBitrate: Int
        }

        private struct Inner {
            var handle: FileHandle?
            var offset: Int64 = 0
            var initLength: Int64 = 0
            var segments: [ReviewStreamPlaylist.ByteRangeSegment] = []
            var peakSegmentBitrate: Int = 0
            var writeError: (any Error)?
        }

        private let state: Mutex<Inner>

        init(outputURL: URL) throws {
            FileManager.default.createFile(atPath: outputURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: outputURL)
            self.state = Mutex(Inner(handle: handle))
            super.init()
        }

        var writeError: (any Error)? { state.withLock { $0.writeError } }

        var summary: Summary {
            state.withLock { st in
                Summary(
                    initLength: st.initLength,
                    segments: st.segments,
                    totalBytes: st.offset,
                    peakSegmentBitrate: st.peakSegmentBitrate
                )
            }
        }

        func close() {
            state.withLock { st in
                try? st.handle?.close()
                st.handle = nil
            }
        }

        func assetWriter(
            _ writer: AVAssetWriter,
            didOutputSegmentData segmentData: Data,
            segmentType: AVAssetSegmentType,
            segmentReport: AVAssetSegmentReport?
        ) {
            state.withLock { st in
                guard st.writeError == nil, let handle = st.handle, !segmentData.isEmpty else { return }
                let startOffset = st.offset
                let length = Int64(segmentData.count)
                do {
                    try handle.write(contentsOf: segmentData)
                    st.offset += length
                } catch {
                    st.writeError = error
                    return
                }

                switch segmentType {
                case .initialization:
                    st.initLength = length
                case .separable:
                    let reportedDuration = segmentReport?.trackReports
                        .first(where: { $0.mediaType == .video })?.duration.seconds
                        ?? segmentReport?.trackReports.first?.duration.seconds
                        ?? ReviewStreamLadder.segmentDurationSeconds
                    let duration = (reportedDuration.isFinite && reportedDuration > 0.05)
                        ? reportedDuration
                        : ReviewStreamLadder.segmentDurationSeconds
                    st.segments.append(.init(offset: startOffset, length: length, duration: duration))
                    let segBitrate = Int((Double(length) * 8.0) / duration)
                    if segBitrate > st.peakSegmentBitrate {
                        st.peakSegmentBitrate = segBitrate
                    }
                @unknown default:
                    break
                }
            }
        }
    }
}
