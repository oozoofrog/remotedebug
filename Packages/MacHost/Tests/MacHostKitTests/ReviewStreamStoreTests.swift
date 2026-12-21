@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import MacHostKit
import RDModels
import Testing

@Suite("ReviewStreamStore")
struct ReviewStreamStoreTests {
    @Test("실제 동영상에서 바이트 범위 CMAF HLS 계단을 생성하고 마스터·변형 재생목록을 검증한다")
    func realHardwareTranscodeLadder() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rd-stream-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let sourceURL = root.appendingPathComponent("sample.mp4")
        try await makeSyntheticVideo(at: sourceURL, width: 1280, height: 720, durationSeconds: 5, bitrate: 3_500_000)

        // 직접 트랜스코더를 호출해 실제 에러가 있으면 바로 드러낸다.
        let directOut = root.appendingPathComponent("DirectOut", isDirectory: true)
        try FileManager.default.createDirectory(at: directOut, withIntermediateDirectories: true)
        let directVariants = try await ReviewVideoTranscoder.generateLadder(sourceURL: sourceURL, outputDirectory: directOut)
        #expect(directVariants.count >= 2)

        let streamsDir = root.appendingPathComponent("ReviewStreams", isDirectory: true)
        let store = ReviewStreamStore(directory: streamsDir)
        let sha = String(repeating: "a", count: 64)

        // 첫 조회는 백그라운드 인코딩을 예약하고 .preparing을 돌려준다.
        let initial = store.lookup(sha256: sha, asset: "master.m3u8", sourcePath: sourceURL.path)
        #expect(initial == .preparing)

        await store.waitUntilIdle()

        // 완료 후 master.m3u8과 각 변형 m3u8·mp4가 준비된다.
        let masterLookup = store.lookup(sha256: sha, asset: "master.m3u8", sourcePath: sourceURL.path)
        guard case .ready(let masterPath, let masterType) = masterLookup else {
            Issue.record("Expected ready master.m3u8, got \(masterLookup)")
            return
        }
        #expect(masterType == ReviewStreamAsset.m3u8ContentType)

        let masterText = try String(contentsOfFile: masterPath, encoding: .utf8)
        let variants = ReviewStreamPlaylist.parseMasterPlaylist(masterText)
        #expect(variants.count >= 2)
        #expect(variants.first?.id == .low)

        for variant in variants {
            let playlistLookup = store.lookup(sha256: sha, asset: variant.playlistName, sourcePath: sourceURL.path)
            guard case .ready(let pPath, let pType) = playlistLookup else {
                Issue.record("Expected ready playlist \(variant.playlistName)")
                return
            }
            #expect(pType == ReviewStreamAsset.m3u8ContentType)
            let pText = try String(contentsOfFile: pPath, encoding: .utf8)
            #expect(pText.contains("#EXT-X-MAP:URI=\"\(variant.mediaName)\",BYTERANGE="))
            #expect(pText.contains("#EXT-X-BYTERANGE:"))
            #expect(pText.contains("#EXT-X-ENDLIST"))

            let mp4Lookup = store.lookup(sha256: sha, asset: variant.mediaName, sourcePath: sourceURL.path)
            guard case .ready(let mPath, let mType) = mp4Lookup else {
                Issue.record("Expected ready media \(variant.mediaName)")
                return
            }
            #expect(mType == ReviewStreamAsset.mp4ContentType)
            let attrs = try FileManager.default.attributesOfItem(atPath: mPath)
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            #expect(size > 10_000)
        }

        // 허용되지 않은 자산 이름은 거부한다.
        #expect(store.lookup(sha256: sha, asset: "../secret.mp4", sourcePath: sourceURL.path) == .unavailable)

        // 참조되지 않는 SHA는 정리한다.
        store.prune(retainingSHA256: [])
        #expect(!FileManager.default.fileExists(atPath: store.streamFolder(for: sha).path))
    }

    @Test("짧거나 저비트레이트인 영상은 unavailable로 표시되어 원본 스트리밍으로 폴백한다")
    func shortVideoMarksUnavailable() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rd-stream-short-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let sourceURL = root.appendingPathComponent("short.mp4")
        try await makeSyntheticVideo(at: sourceURL, width: 640, height: 360, durationSeconds: 2, bitrate: 1_500_000)

        let store = ReviewStreamStore(directory: root.appendingPathComponent("Streams", isDirectory: true))
        let sha = String(repeating: "b", count: 64)
        #expect(store.lookup(sha256: sha, asset: "master.m3u8", sourcePath: sourceURL.path) == .preparing)
        await store.waitUntilIdle()
        #expect(store.lookup(sha256: sha, asset: "master.m3u8", sourcePath: sourceURL.path) == .unavailable)
    }

    /// 2초 단위 키프레임이 있는 합성 H.264 MP4를 생성한다(테스트용).
    private func makeSyntheticVideo(
        at url: URL,
        width: Int,
        height: Int,
        durationSeconds: Int,
        bitrate: Int
    ) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoMaxKeyFrameIntervalKey: 30,
            ] as [String: Any],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        let fps = 15
        let totalFrames = durationSeconds * fps
        for frame in 0..<totalFrames {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(2))
            }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
            guard let pixelBuffer = buffer else { continue }
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
                let ptr = base.assumingMemoryBound(to: UInt8.self)
                // 프레임마다 높은 엔트로피의 8x8 블록을 그려 실제 압축 비트레이트를 확보한다.
                var seed: UInt32 = UInt32(frame &+ 1) &* 2_654_435_761
                for y in stride(from: 0, to: height, by: 8) {
                    let row = ptr + y * bytesPerRow
                    for x in stride(from: 0, to: width, by: 8) {
                        seed = seed &* 1_664_525 &+ 1_013_904_223
                        let r = UInt8((seed >> 24) & 0xFF)
                        let g = UInt8((seed >> 16) & 0xFF)
                        let b = UInt8((seed >> 8) & 0xFF)
                        for dy in 0..<min(8, height - y) {
                            let p = row + dy * bytesPerRow + x * 4
                            for dx in 0..<min(8, width - x) {
                                p[dx * 4] = b
                                p[dx * 4 + 1] = g
                                p[dx * 4 + 2] = r
                                p[dx * 4 + 3] = 255
                            }
                        }
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            let pts = CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps))
            adaptor.append(pixelBuffer, withPresentationTime: pts)
        }
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)
    }
}
