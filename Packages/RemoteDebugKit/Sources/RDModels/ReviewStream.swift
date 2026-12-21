import Foundation

/// 검토 동영상 적응형 비트레이트(ABR) 스트리밍의 화질 단계.
public enum ReviewStreamTierID: String, Codable, Sendable, Hashable, CaseIterable {
    case low
    case medium
    case high
    case source

    /// 단변(짧은 축) 최대 픽셀 목표. `source`는 원본 크기를 유지한다(최대 1080p 단변).
    public var targetShortEdge: Int {
        switch self {
        case .low: 360
        case .medium: 480
        case .high: 720
        case .source: 1080
        }
    }

    /// 목표 비디오 비트레이트(bps).
    public var targetVideoBitrate: Int {
        switch self {
        case .low: 500_000
        case .medium: 1_100_000
        case .high: 2_400_000
        case .source: 5_500_000
        }
    }

    /// 목표 오디오 비트레이트(bps).
    public var targetAudioBitrate: Int {
        switch self {
        case .low: 64_000
        case .medium: 96_000
        case .high: 128_000
        case .source: 128_000
        }
    }

    public var playlistName: String { "v_\(rawValue).m3u8" }
    public var mediaName: String { "v_\(rawValue).mp4" }

    /// 낮은 대역폭부터 높은 대역폭 순서.
    public var sortRank: Int {
        switch self {
        case .low: 0
        case .medium: 1
        case .high: 2
        case .source: 3
        }
    }
}

/// `/v1/reviews/{id}/media/{mediaId}/stream/{asset}`에서 허용하는 파일 이름과 MIME 형식.
public enum ReviewStreamAsset {
    public static let masterPlaylistName = "master.m3u8"
    public static let m3u8ContentType = "application/vnd.apple.mpegurl"
    public static let mp4ContentType = "video/mp4"

    /// 허용된 자산 이름이면 대응하는 `Content-Type`을 돌려주고, 아니면 `nil`.
    public static func contentType(for asset: String) -> String? {
        if asset == masterPlaylistName {
            return m3u8ContentType
        }
        for tier in ReviewStreamTierID.allCases {
            if asset == tier.playlistName { return m3u8ContentType }
            if asset == tier.mediaName { return mp4ContentType }
        }
        return nil
    }

    public static func isValid(_ asset: String) -> Bool {
        contentType(for: asset) != nil
    }
}

/// HLS 마스터 재생목록에 실리는 단일 변형(해상도·비트레이트 단계) 설명.
public struct ReviewStreamVariant: Codable, Sendable, Hashable, Identifiable {
    public var id: ReviewStreamTierID
    /// 짧은 해상도 표기(예: `360p`, `480p`, `720p`, `1080p`).
    public var label: String
    public var width: Int
    public var height: Int
    /// 최대 대역폭(bps, `BANDWIDTH`).
    public var bandwidth: Int
    /// 평균 대역폭(bps, `AVERAGE-BANDWIDTH`).
    public var averageBandwidth: Int
    public var codecs: String
    public var frameRate: Double?
    public var playlistName: String
    public var mediaName: String
    public var byteSize: Int64

    public init(
        id: ReviewStreamTierID,
        label: String,
        width: Int,
        height: Int,
        bandwidth: Int,
        averageBandwidth: Int,
        codecs: String,
        frameRate: Double? = nil,
        playlistName: String? = nil,
        mediaName: String? = nil,
        byteSize: Int64 = 0
    ) {
        self.id = id
        self.label = label
        self.width = width
        self.height = height
        self.bandwidth = bandwidth
        self.averageBandwidth = averageBandwidth
        self.codecs = codecs
        self.frameRate = frameRate
        self.playlistName = playlistName ?? id.playlistName
        self.mediaName = mediaName ?? id.mediaName
        self.byteSize = byteSize
    }

    /// 표시용 짧은 비트레이트 문자열(예: `2.4 Mbps`, `580 kbps`).
    public var formattedBandwidth: String {
        Self.formatBitrate(Double(averageBandwidth > 0 ? averageBandwidth : bandwidth))
    }

    public static func formatBitrate(_ bps: Double) -> String {
        guard bps.isFinite, bps > 0 else { return "0 kbps" }
        if bps >= 1_000_000 {
            return String(format: "%.1f Mbps", bps / 1_000_000)
        }
        return "\(Int((bps / 1_000).rounded())) kbps"
    }
}

/// Mac에서 인코딩할 변형 계획 하나.
public struct ReviewStreamPlannedTier: Sendable, Equatable {
    public var id: ReviewStreamTierID
    public var label: String
    public var width: Int
    public var height: Int
    public var videoBitrate: Int
    public var audioBitrate: Int
    public var hasAudio: Bool

    public init(
        id: ReviewStreamTierID,
        label: String,
        width: Int,
        height: Int,
        videoBitrate: Int,
        audioBitrate: Int,
        hasAudio: Bool
    ) {
        self.id = id
        self.label = label
        self.width = width
        self.height = height
        self.videoBitrate = videoBitrate
        self.audioBitrate = audioBitrate
        self.hasAudio = hasAudio
    }

    public var estimatedTotalBitrate: Int {
        videoBitrate + (hasAudio ? audioBitrate : 0)
    }
}

/// 원본 동영상의 크기·길이·비트레이트로 ABR 계단을 결정하는 순수 규칙.
public enum ReviewStreamLadder {
    /// 너무 짧은 영상(4초 미만)은 단일 원본 파일로 바로 재생하는 편이 빠르다.
    public static let minimumDurationSeconds: Double = 4.0
    /// 이미 저대역폭(750 kbps 이하)인 영상은 추가 저화질 변형이 필요 없다.
    public static let minimumSourceBitrateBps: Int = 750_000
    /// 인접 단계 간 최소 비트레이트 배율(중복 인코딩 방지).
    public static let minimumBitrateRatio: Double = 1.35
    /// 기본 세그먼트 길이(초). 2초 단위 키프레임으로 통신 변화에 빠르게 반응한다.
    public static let segmentDurationSeconds: Double = 2.0

    /// 원본 동영상 특성으로 생성할 ABR 변형 목록을 만든다(저화질 → 고화질 순).
    /// 적응형 스트리밍이 불필요하면 빈 배열을 돌려준다.
    public static func plan(
        width: Int,
        height: Int,
        durationSeconds: Double,
        sourceBitrateBps: Int,
        hasAudio: Bool
    ) -> [ReviewStreamPlannedTier] {
        guard width > 0, height > 0,
              durationSeconds.isFinite, durationSeconds >= minimumDurationSeconds,
              sourceBitrateBps >= minimumSourceBitrateBps else {
            return []
        }

        let sourceShortEdge = min(width, height)
        var candidates: [ReviewStreamPlannedTier] = []

        for tier in [ReviewStreamTierID.low, .medium, .high] {
            guard sourceShortEdge >= tier.targetShortEdge else { continue }
            let scaled = scaledEvenDimensions(width: width, height: height, maxShortEdge: tier.targetShortEdge)
            let bitrate = min(tier.targetVideoBitrate, max(320_000, Int(Double(sourceBitrateBps) * 0.85)))
            candidates.append(ReviewStreamPlannedTier(
                id: tier,
                label: "\(min(scaled.width, scaled.height))p",
                width: scaled.width,
                height: scaled.height,
                videoBitrate: bitrate,
                audioBitrate: hasAudio ? tier.targetAudioBitrate : 0,
                hasAudio: hasAudio
            ))
        }

        // 최상위(원본 해상도, 4K 이상은 1080p 단변 상한 또는 원본 유지) 단계.
        let topShortEdge = min(sourceShortEdge, ReviewStreamTierID.source.targetShortEdge)
        let topDims = scaledEvenDimensions(width: width, height: height, maxShortEdge: topShortEdge)
        let maxTopBitrate = topShortEdge >= 1080 ? 6_000_000 : 3_200_000
        let topVideoBitrate = min(max(sourceBitrateBps - (hasAudio ? 128_000 : 0), 800_000), maxTopBitrate)
        let topTier = ReviewStreamPlannedTier(
            id: .source,
            label: "\(min(topDims.width, topDims.height))p",
            width: topDims.width,
            height: topDims.height,
            videoBitrate: topVideoBitrate,
            audioBitrate: hasAudio ? ReviewStreamTierID.source.targetAudioBitrate : 0,
            hasAudio: hasAudio
        )

        // 최상위 단계와 비트레이트가 너무 가까운 하위 단계를 제거해 계단을 깔끔하게 유지한다.
        var filtered: [ReviewStreamPlannedTier] = []
        for candidate in candidates {
            let tooCloseToTop = Double(topTier.estimatedTotalBitrate) / Double(max(1, candidate.estimatedTotalBitrate)) < minimumBitrateRatio
            if tooCloseToTop { continue }
            if let prev = filtered.last {
                let ratio = Double(candidate.estimatedTotalBitrate) / Double(max(1, prev.estimatedTotalBitrate))
                if ratio < minimumBitrateRatio { continue }
            }
            filtered.append(candidate)
        }
        filtered.append(topTier)

        // 2개 이상 단계가 있어야 ABR 전환 의미가 있다.
        guard filtered.count >= 2 else { return [] }
        return filtered
    }

    /// 가로·세로 비율을 유지하며 단변을 `maxShortEdge` 이하 짝수 픽셀로 축소한다(확대 금지).
    public static func scaledEvenDimensions(width: Int, height: Int, maxShortEdge: Int) -> (width: Int, height: Int) {
        let shortEdge = min(width, height)
        guard shortEdge > maxShortEdge, maxShortEdge >= 2 else {
            return (evenPixel(width), evenPixel(height))
        }
        let scale = Double(maxShortEdge) / Double(shortEdge)
        let w = evenPixel(Double(width) * scale)
        let h = evenPixel(Double(height) * scale)
        return (w, h)
    }

    private static func evenPixel(_ value: Int) -> Int {
        evenPixel(Double(value))
    }

    private static func evenPixel(_ value: Double) -> Int {
        max(2, Int((value / 2.0).rounded()) * 2)
    }
}

/// 바이트 범위 기반 CMAF fMP4 HLS 재생목록 생성·파싱(RFC 8216 v7).
public enum ReviewStreamPlaylist {
    public struct ByteRangeSegment: Codable, Sendable, Equatable {
        public var offset: Int64
        public var length: Int64
        public var duration: Double

        public init(offset: Int64, length: Int64, duration: Double) {
            self.offset = offset
            self.length = length
            self.duration = duration
        }
    }

    /// 마스터 재생목록(`master.m3u8`) 생성. 변형은 대역폭 오름차순으로 정렬한다.
    public static func renderMasterPlaylist(variants: [ReviewStreamVariant]) -> String {
        let sorted = variants.sorted {
            if $0.bandwidth != $1.bandwidth { return $0.bandwidth < $1.bandwidth }
            return $0.id.sortRank < $1.id.sortRank
        }
        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-INDEPENDENT-SEGMENTS",
        ]
        for variant in sorted {
            var attrs: [String] = [
                "BANDWIDTH=\(max(1, variant.bandwidth))",
                "AVERAGE-BANDWIDTH=\(max(1, variant.averageBandwidth))",
                "RESOLUTION=\(variant.width)x\(variant.height)",
                "CODECS=\"\(variant.codecs)\"",
            ]
            if let fps = variant.frameRate, fps.isFinite, fps > 0 {
                attrs.append(String(format: "FRAME-RATE=%.3f", fps))
            }
            lines.append("#EXT-X-STREAM-INF:" + attrs.joined(separator: ","))
            lines.append(variant.playlistName)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// 바이트 범위 CMAF fMP4 변형 재생목록(`v_<tier>.m3u8`) 생성.
    public static func renderMediaPlaylist(
        mediaName: String,
        initLength: Int64,
        segments: [ByteRangeSegment]
    ) -> String {
        let maxDuration = segments.map(\.duration).max() ?? ReviewStreamLadder.segmentDurationSeconds
        let targetDuration = max(1, Int(ceil(maxDuration)))
        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-TARGETDURATION:\(targetDuration)",
            "#EXT-X-PLAYLIST-TYPE:VOD",
            "#EXT-X-INDEPENDENT-SEGMENTS",
            "#EXT-X-MAP:URI=\"\(mediaName)\",BYTERANGE=\"\(initLength)@0\"",
        ]
        for seg in segments {
            let clampedDuration = max(0.001, seg.duration)
            lines.append(String(format: "#EXTINF:%.3f,", clampedDuration))
            lines.append("#EXT-X-BYTERANGE:\(seg.length)@\(seg.offset)")
            lines.append(mediaName)
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n") + "\n"
    }

    /// 마스터 재생목록에서 변형 목록을 읽어낸다(iOS 화질 선택 메뉴·상태 배지용).
    public static func parseMasterPlaylist(_ text: String) -> [ReviewStreamVariant] {
        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }

        var variants: [ReviewStreamVariant] = []
        var pendingAttrs: [String: String]?

        for line in lines {
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                let body = String(line.dropFirst("#EXT-X-STREAM-INF:".count))
                pendingAttrs = parseAttributeList(body)
                continue
            }
            if line.hasPrefix("#") { continue }
            guard let attrs = pendingAttrs else { continue }
            pendingAttrs = nil

            let uri = line
            guard let tier = ReviewStreamTierID.allCases.first(where: { $0.playlistName == uri }) else { continue }
            let bandwidth = Int(attrs["BANDWIDTH"] ?? "") ?? 0
            let averageBandwidth = Int(attrs["AVERAGE-BANDWIDTH"] ?? "") ?? bandwidth
            guard bandwidth > 0 else { continue }

            var width = 0
            var height = 0
            if let res = attrs["RESOLUTION"] {
                let parts = res.lowercased().split(separator: "x")
                if parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) {
                    width = w
                    height = h
                }
            }
            let shortEdge = min(width, height)
            let label = shortEdge > 0 ? "\(shortEdge)p" : "\(tier.targetShortEdge)p"
            let codecs = attrs["CODECS"] ?? "avc1.64001f"
            let frameRate = attrs["FRAME-RATE"].flatMap(Double.init)

            variants.append(ReviewStreamVariant(
                id: tier,
                label: label,
                width: width,
                height: height,
                bandwidth: bandwidth,
                averageBandwidth: averageBandwidth,
                codecs: codecs,
                frameRate: frameRate,
                playlistName: uri,
                mediaName: tier.mediaName
            ))
        }
        return variants.sorted {
            if $0.bandwidth != $1.bandwidth { return $0.bandwidth < $1.bandwidth }
            return $0.id.sortRank < $1.id.sortRank
        }
    }

    private static func parseAttributeList(_ input: String) -> [String: String] {
        var result: [String: String] = [:]
        var index = input.startIndex
        while index < input.endIndex {
            while index < input.endIndex && (input[index] == "," || input[index].isWhitespace) {
                index = input.index(after: index)
            }
            guard index < input.endIndex else { break }
            let keyStart = index
            while index < input.endIndex && input[index] != "=" && input[index] != "," {
                index = input.index(after: index)
            }
            let key = String(input[keyStart..<index]).trimmingCharacters(in: .whitespaces).uppercased()
            guard index < input.endIndex, input[index] == "=" else { continue }
            index = input.index(after: index)
            guard index < input.endIndex else { break }

            let value: String
            if input[index] == "\"" {
                index = input.index(after: index)
                let valStart = index
                while index < input.endIndex && input[index] != "\"" {
                    index = input.index(after: index)
                }
                value = String(input[valStart..<index])
                if index < input.endIndex { index = input.index(after: index) }
            } else {
                let valStart = index
                while index < input.endIndex && input[index] != "," {
                    index = input.index(after: index)
                }
                value = String(input[valStart..<index]).trimmingCharacters(in: .whitespaces)
            }
            if !key.isEmpty {
                result[key] = value
            }
        }
        return result
    }
}
