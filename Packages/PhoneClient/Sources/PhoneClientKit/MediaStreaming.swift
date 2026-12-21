import Foundation
import RDModels
import UniformTypeIdentifiers

/// 스트리밍으로 재생할 대상. 검토 미디어 또는 Mac이 보낸 파일 하나.
public enum MediaStreamTarget: Sendable, Hashable {
    case reviewMedia(reviewID: String, revision: Int?, media: ReviewMedia)
    case resource(ResourceDescriptor)

    public var fileName: String {
        switch self {
        case .reviewMedia(_, _, let media): media.name
        case .resource(let descriptor): descriptor.name
        }
    }

    public var expectedSize: Int64 {
        switch self {
        case .reviewMedia(_, _, let media): media.size
        case .resource(let descriptor): descriptor.size
        }
    }

    public var expectedSHA256: String {
        switch self {
        case .reviewMedia(_, _, let media): media.sha256
        case .resource(let descriptor): descriptor.sha256
        }
    }

    public var contentType: String? {
        switch self {
        case .reviewMedia(_, _, let media): media.contentType
        case .resource(let descriptor): MediaStreamType.mimeType(forFileName: descriptor.name)
        }
    }

    public var isAudioOnly: Bool {
        if MediaStreamType.isStreamableAudio(fileName: fileName) { return true }
        if MediaStreamType.isStreamableVideo(fileName: fileName) { return false }
        return contentType?.lowercased().hasPrefix("audio/") ?? false
    }

    /// 대상마다 다르고 같은 대상이면 같은 키. 수정본이나 내용(SHA-256)이 다르면 키도 다르다.
    public var cacheKey: String {
        switch self {
        case .reviewMedia(let reviewID, let revision, let media):
            "review.\(reviewID).\(media.id).r\(revision.map(String.init) ?? "latest").\(media.sha256.lowercased().prefix(16))"
        case .resource(let descriptor):
            "resource.\(descriptor.id).\(descriptor.sha256.lowercased().prefix(16))"
        }
    }
}

/// Range 요청 하나로 받은 바이트 조각.
public struct MediaStreamChunk: Sendable, Hashable {
    public var data: Data
    /// 파일 안에서 `data`가 시작하는 위치.
    public var startOffset: Int64
    /// 파일 전체 길이.
    public var totalLength: Int64
    public var contentType: String?
    public var eTag: String?

    public init(data: Data, startOffset: Int64, totalLength: Int64, contentType: String? = nil, eTag: String? = nil) {
        self.data = data
        self.startOffset = startOffset
        self.totalLength = totalLength
        self.contentType = contentType
        self.eTag = eTag
    }
}

/// 검토 동영상의 적응형(ABR) HLS 자산(`/stream/{asset}`) 응답.
public enum ReviewStreamFetchResult: Sendable, Equatable {
    case data(Data, contentType: String, startOffset: Int64, totalLength: Int64, statusCode: Int)
    case preparing(retryAfterSeconds: TimeInterval)
    case unavailable
}

public enum MediaStreamError: Error, LocalizedError, Sendable, Equatable {
    /// 요청한 범위가 비었거나 음수다.
    case invalidRange
    /// 호스트가 416으로 거절했다. `totalLength`는 `Content-Range: bytes */<total>`에서 읽은 값.
    case rangeNotSatisfiable(totalLength: Int64?)
    /// 응답의 ETag가 목록의 SHA-256과 다르다(Mac의 파일이 바뀌었다).
    case eTagMismatch
    case invalidResponse
    case notConnected

    public var errorDescription: String? {
        switch self {
        case .invalidRange: String(localized: "요청한 재생 범위가 올바르지 않습니다.")
        case .rangeNotSatisfiable: String(localized: "Mac의 파일이 요청한 범위보다 짧습니다. 목록을 새로고침하세요.")
        case .eTagMismatch: String(localized: "Mac의 파일이 바뀌었습니다. 목록을 새로고침한 뒤 다시 재생하세요.")
        case .invalidResponse: String(localized: "Mac이 재생 데이터를 올바르게 보내지 않았습니다.")
        case .notConnected: String(localized: "Mac에 연결되지 않았습니다. VPN을 켜거나 같은 Wi-Fi에서 다시 시도하세요.")
        }
    }
}

/// 스트리밍 재생 가능 여부, MIME·UTI 판정, 조각 크기 계산.
public enum MediaStreamType {
    private struct Format { var mime: String; var uti: String; var isAudio: Bool }

    /// UTI는 시스템 선언에 기대지 않고 잘 알려진 식별자를 직접 적는다.
    /// FLAC·CAF 등은 확장자 추정이 비면 `AVAssetResourceLoadingContentInformationRequest`가 조용히 실패한다.
    private static let formats: [String: Format] = [
        "mp4": Format(mime: "video/mp4", uti: "public.mpeg-4", isAudio: false),
        "m4v": Format(mime: "video/x-m4v", uti: "com.apple.m4v-video", isAudio: false),
        "mov": Format(mime: "video/quicktime", uti: "com.apple.quicktime-movie", isAudio: false),
        "mp3": Format(mime: "audio/mpeg", uti: "public.mp3", isAudio: true),
        "m4a": Format(mime: "audio/mp4", uti: "com.apple.m4a-audio", isAudio: true),
        "wav": Format(mime: "audio/wav", uti: "com.microsoft.waveform-audio", isAudio: true),
        "aac": Format(mime: "audio/aac", uti: "public.aac-audio", isAudio: true),
        "aiff": Format(mime: "audio/aiff", uti: "public.aiff-audio", isAudio: true),
        "aif": Format(mime: "audio/aiff", uti: "public.aiff-audio", isAudio: true),
        "caf": Format(mime: "audio/x-caf", uti: "com.apple.coreaudio-format", isAudio: true),
        "flac": Format(mime: "audio/flac", uti: "org.xiph.flac", isAudio: true),
    ]

    private static func format(_ fileName: String) -> Format? {
        formats[(fileName as NSString).pathExtension.lowercased()]
    }

    public static func isStreamableAudio(fileName: String) -> Bool { format(fileName)?.isAudio == true }
    public static func isStreamableVideo(fileName: String) -> Bool { format(fileName)?.isAudio == false }
    public static func isStreamable(fileName: String) -> Bool { format(fileName) != nil }

    public static func mimeType(forFileName fileName: String) -> String? { format(fileName)?.mime }

    /// 파일 확장자가 우선이고, 모르면 `contentType`(MIME)으로 찾고, 그래도 모르면 `public.data`.
    public static func utiIdentifier(fileName: String, contentType: String?) -> String {
        if let known = format(fileName) { return known.uti }
        if let contentType {
            let mime = contentType.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? contentType
            if let type = UTType(mimeType: mime), !type.isDynamic { return type.identifier }
        }
        return UTType.data.identifier
    }

    public static let initialChunkSize: Int64 = 256 * 1024
    public static let chunkSize: Int64 = 1024 * 1024

    /// 다음에 받을 범위. 끝이 정해지지 않은 AVPlayer 요청도 한 번에 한 조각만 받아 파일 전체를 메모리에 올리지 않는다.
    /// `currentOffset`이 `endOffset` 이상이면 빈 범위를 돌려준다.
    public static func nextChunkRange(
        currentOffset: Int64,
        endOffset: Int64,
        isInitial: Bool,
        maxChunkSize: Int64 = chunkSize
    ) -> Range<Int64> {
        let start = max(0, currentOffset)
        guard start < endOffset else { return endOffset..<endOffset }
        let steady = max(initialChunkSize, min(maxChunkSize, chunkSize))
        let size = isInitial ? initialChunkSize : steady
        let (sum, overflow) = start.addingReportingOverflow(size)
        return start..<(overflow ? endOffset : min(sum, endOffset))
    }
}
