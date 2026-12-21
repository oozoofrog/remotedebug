import Foundation
import RDModels

/// 속도 측정 설정(워밍업, RTT 샘플 수, 다운로드·업로드 크기).
public struct SpeedTestConfiguration: Equatable, Sendable {
    public var latencyWarmupCount: Int
    public var latencySampleCount: Int
    public var downloadBytes: Int
    public var uploadBytes: Int
    public var timeoutSeconds: TimeInterval

    public init(
        latencyWarmupCount: Int = 1,
        latencySampleCount: Int = 3,
        downloadBytes: Int = 2 << 20,
        uploadBytes: Int = 1 << 20,
        timeoutSeconds: TimeInterval = 30
    ) {
        self.latencyWarmupCount = max(0, latencyWarmupCount)
        self.latencySampleCount = max(1, latencySampleCount)
        self.downloadBytes = max(1, downloadBytes)
        self.uploadBytes = max(1, uploadBytes)
        self.timeoutSeconds = max(1, timeoutSeconds)
    }

    public static let standard = SpeedTestConfiguration()
}

/// 속도 측정이 실제로 지나간 경로. 측정 결과에 함께 기록해 LAN 우회와 VPN 릴레이를 혼동하지 않게 한다.
public enum SpeedTestRoute: Equatable, Sendable {
    case vpn(PeerPath?)
    case officialTailscale
    case direct(DirectLinkKind)

    public var displayLabel: String {
        switch self {
        case .vpn(let path):
            if let path {
                return String(localized: "VPN · \(path.detailLabel)")
            }
            return String(localized: "VPN")
        case .officialTailscale:
            return String(localized: "공식 Tailscale")
        case .direct(.cable):
            return String(localized: "직접 연결(USB 케이블)")
        case .direct(.network):
            return String(localized: "직접 연결(같은 네트워크)")
        }
    }
}

/// 왕복 지연(RTT) 통계(밀리초). 중앙값과 최소~최대 범위를 함께 보관한다.
public struct SpeedTestLatency: Equatable, Sendable {
    public var medianMs: Double
    public var minMs: Double
    public var maxMs: Double
    public var samples: Int

    public init(medianMs: Double, minMs: Double, maxMs: Double, samples: Int) {
        self.medianMs = medianMs
        self.minMs = minMs
        self.maxMs = maxMs
        self.samples = samples
    }

    public init(samplesMs: [Double]) {
        let sorted = samplesMs.sorted()
        guard !sorted.isEmpty else {
            self.init(medianMs: 0, minMs: 0, maxMs: 0, samples: 0)
            return
        }
        let mid = sorted.count / 2
        let median = sorted.count.isMultiple(of: 2)
            ? (sorted[mid - 1] + sorted[mid]) / 2
            : sorted[mid]
        self.init(medianMs: median, minMs: sorted[0], maxMs: sorted[sorted.count - 1], samples: sorted.count)
    }
}

/// 단방향 전송 측정 결과(실제 전송 바이트와 소요 시간).
public struct SpeedTestTransfer: Equatable, Sendable {
    public var bytes: Int64
    public var durationSeconds: Double

    public init(bytes: Int64, durationSeconds: Double) {
        self.bytes = max(0, bytes)
        self.durationSeconds = max(0.000_001, durationSeconds)
    }

    public var bytesPerSecond: Double { Double(bytes) / durationSeconds }
    public var mebibytesPerSecond: Double { bytesPerSecond / 1_048_576 }
    public var megabitsPerSecond: Double { (bytesPerSecond * 8) / 1_000_000 }
}

/// 완료된 속도 측정 결과.
public struct SpeedTestResult: Equatable, Sendable {
    public var measuredAt: Date
    public var route: SpeedTestRoute
    public var latency: SpeedTestLatency
    public var download: SpeedTestTransfer
    public var upload: SpeedTestTransfer

    public init(
        measuredAt: Date,
        route: SpeedTestRoute,
        latency: SpeedTestLatency,
        download: SpeedTestTransfer,
        upload: SpeedTestTransfer
    ) {
        self.measuredAt = measuredAt
        self.route = route
        self.latency = latency
        self.download = download
        self.upload = upload
    }

    public var logSummary: String {
        String(
            format: "경로=%@, RTT=%.1fms(%.1f~%.1fms, %d회), 다운로드=%.2fMbps(%.2fMiB/s), 업로드=%.2fMbps(%.2fMiB/s)",
            route.displayLabel,
            latency.medianMs, latency.minMs, latency.maxMs, latency.samples,
            download.megabitsPerSecond, download.mebibytesPerSecond,
            upload.megabitsPerSecond, upload.mebibytesPerSecond
        )
    }
}

/// 설정 화면이 구독하는 속도 측정 진행 상태.
public enum SpeedTestPhase: Equatable, Sendable {
    case idle
    case measuringLatency
    case measuringDownload
    case measuringUpload
    case completed(SpeedTestResult)
    case failed(String)

    public var isRunning: Bool {
        switch self {
        case .measuringLatency, .measuringDownload, .measuringUpload: true
        case .idle, .completed, .failed: false
        }
    }
}

/// 비압축성 업로드 본문 생성기(XorShift64).
public enum SpeedTestPayload {
    public static func bytes(count: Int) -> Data {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var state: UInt64 = 0xD1B5_4A32_D192_ED03
            var offset = 0
            while offset < count {
                state ^= state << 13
                state ^= state >> 7
                state ^= state << 17
                var word = state.littleEndian
                let n = min(8, count - offset)
                withUnsafeBytes(of: &word) { src in
                    for i in 0..<n { base[offset + i] = src[i] }
                }
                offset += n
            }
        }
        return data
    }
}
