import CryptoKit
import Foundation

// 검토 요청(docs/protocol-addenda.md U). 봇이 Mac에 등록한 초안을 페어링한 iPhone이 승인·수정 요청·보류로 답한다.
// 시각은 프로토콜 형식(`RDTimestamp`)의 문자열로 둔다. 화면은 `…Date` 값을 쓴다.

/// 검토 요청 기능(Mac 사이드바 **검토**, iPhone **검토** 탭). 끄면 화면에서 빠진다(경로와 명령은 그대로다).
public enum ReviewFeature {
    public static let isEnabled = true
}

/// 검토 항목의 상태.
public enum ReviewState: String, Codable, Sendable, Hashable, CaseIterable {
    case pending
    case held
    case approved
    case revisionRequested
    case withdrawn

    /// 아직 답을 받을 수 있는 상태(대기, 보류).
    public var isOpen: Bool { self == .pending || self == .held }
}

/// iPhone이 보내는 답.
public enum ReviewDecisionKind: String, Codable, Sendable, Hashable, CaseIterable {
    case approve
    case revise
    case hold

    /// 이 답을 받은 뒤의 상태.
    public var resultingState: ReviewState {
        switch self {
        case .approve: .approved
        case .revise: .revisionRequested
        case .hold: .held
        }
    }
}

/// 답을 보낸 곳: 앱 화면 또는 알림의 동작 버튼.
public enum ReviewDecisionVia: String, Codable, Sendable, Hashable {
    case app
    case notification
}

public enum ReviewMediaKind: String, Codable, Sendable, Hashable {
    case video
    case image
    /// WebVTT 자막(`.vtt`).
    case subtitle
}

public enum ReviewMediaRole: String, Codable, Sendable, Hashable {
    /// 상세 화면에 보이는 본문.
    case primary
    /// 목록 줄의 작은 그림.
    case thumbnail
}

/// 검토 항목에 붙은 동영상·이미지·자막 하나.
public struct ReviewMedia: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var kind: ReviewMediaKind
    public var role: ReviewMediaRole
    public var name: String
    public var contentType: String
    public var size: Int64
    public var sha256: String
    /// 화면에 보일 이름(예: "본편 16:9", "썸네일 A"). 없으면 파일 이름을 쓴다.
    public var label: String?
    /// 자막이 붙는 동영상의 미디어 id. 없으면 모든 동영상에 쓴다.
    public var forMedia: String?

    public init(id: String, kind: ReviewMediaKind, role: ReviewMediaRole, name: String, contentType: String, size: Int64, sha256: String,
                label: String? = nil, forMedia: String? = nil) {
        self.id = id
        self.kind = kind
        self.role = role
        self.name = name
        self.contentType = contentType
        self.size = size
        self.sha256 = sha256
        self.label = label
        self.forMedia = forMedia
    }

    /// 화면에 보일 이름.
    public var displayName: String { label ?? name }
}

/// 검토 항목의 메타데이터 한 줄(예: 회차, 길이, 발행 예정일).
public struct ReviewMetadataEntry: Codable, Sendable, Hashable {
    public var key: String
    public var value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }

    /// `{"key","value"}`와 `["키","값"]`을 모두 받는다.
    public init(from decoder: any Decoder) throws {
        if var array = try? decoder.unkeyedContainer() {
            key = try array.decode(String.self)
            value = try array.decode(String.self)
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        value = try c.decode(String.self, forKey: .value)
    }

    enum CodingKeys: String, CodingKey { case key, value }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(key, forKey: .key)
        try c.encode(value, forKey: .value)
    }
}

/// 기록된 답 하나.
public struct ReviewDecision: Codable, Sendable, Hashable {
    public var decision: ReviewDecisionKind
    public var note: String
    public var revision: Int
    public var decidedAt: String
    public var deviceId: String
    public var deviceName: String
    public var via: ReviewDecisionVia
    public var decisionId: String

    public init(decision: ReviewDecisionKind, note: String, revision: Int, decidedAt: String, deviceId: String, deviceName: String,
                via: ReviewDecisionVia, decisionId: String) {
        self.decision = decision
        self.note = note
        self.revision = revision
        self.decidedAt = decidedAt
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.via = via
        self.decisionId = decisionId
    }

    public var decidedAtDate: Date? { RDTimestamp.parse(decidedAt) }
}

/// 봇에 답을 전달한 상태(Mac의 웹훅). `none`은 받을 곳이 없다는 뜻이다.
public enum ReviewDeliveryState: String, Codable, Sendable, Hashable {
    case none
    case pending
    case delivered
    case failed
}

public struct ReviewDelivery: Codable, Sendable, Hashable {
    public var state: ReviewDeliveryState
    public var attempts: Int
    public var at: String?
    public var lastError: String?

    public init(state: ReviewDeliveryState, attempts: Int = 0, at: String? = nil, lastError: String? = nil) {
        self.state = state
        self.attempts = attempts
        self.at = at
        self.lastError = lastError
    }
}

/// 검토 항목(addenda U.2). iPhone에는 받을 곳(웹훅 주소, 결정 파일, 원본 경로)을 보내지 않는다.
public struct ReviewItem: Codable, Sendable, Hashable, Identifiable {
    public static let maxHistory = 20

    public var id: String
    public var itemId: String?
    public var sourceBot: String?
    public var title: String
    public var summary: String?
    public var reviewUrl: String?
    public var metadata: [ReviewMetadataEntry]
    public var project: ResourceProject?
    public var revision: Int
    public var state: ReviewState
    public var createdAt: String
    public var updatedAt: String
    public var media: [ReviewMedia]
    public var decision: ReviewDecision?
    public var history: [ReviewDecision]
    public var delivery: ReviewDelivery?

    public init(id: String, itemId: String? = nil, sourceBot: String? = nil, title: String, summary: String? = nil, reviewUrl: String? = nil,
                metadata: [ReviewMetadataEntry] = [], project: ResourceProject? = nil, revision: Int = 1, state: ReviewState = .pending, createdAt: String, updatedAt: String,
                media: [ReviewMedia] = [], decision: ReviewDecision? = nil, history: [ReviewDecision] = [], delivery: ReviewDelivery? = nil) {
        self.id = id
        self.itemId = itemId
        self.sourceBot = sourceBot
        self.title = title
        self.summary = summary
        self.reviewUrl = reviewUrl
        self.metadata = metadata
        self.project = project
        self.revision = revision
        self.state = state
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.media = media
        self.decision = decision
        self.history = history
        self.delivery = delivery
    }

    enum CodingKeys: String, CodingKey {
        case id, itemId, sourceBot, title, summary, reviewUrl, metadata, project, revision, state, createdAt, updatedAt, media, decision, history, delivery
    }

    /// 새 Mac이 더한 값이 있어도 목록 전체를 버리지 않는다: 모르는 상태는 대기로, 모르는 종류의 미디어는 빼고 읽는다.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        itemId = try c.decodeIfPresent(String.self, forKey: .itemId).flatMap { $0.isEmpty ? nil : $0 }
        sourceBot = try c.decodeIfPresent(String.self, forKey: .sourceBot).flatMap { $0.isEmpty ? nil : $0 }
        title = try c.decode(String.self, forKey: .title)
        summary = try c.decodeIfPresent(String.self, forKey: .summary).flatMap { $0.isEmpty ? nil : $0 }
        reviewUrl = try c.decodeIfPresent(String.self, forKey: .reviewUrl).flatMap { $0.isEmpty ? nil : $0 }
        metadata = ((try? c.decodeIfPresent([Lenient<ReviewMetadataEntry>].self, forKey: .metadata)) ?? nil)?.compactMap(\.value) ?? []
        project = (try? c.decodeIfPresent(ResourceProject.self, forKey: .project)).flatMap { $0 }.flatMap { $0.isValid ? $0 : nil }
        revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 1
        state = (try c.decodeIfPresent(String.self, forKey: .state)).flatMap(ReviewState.init(rawValue:)) ?? .pending
        createdAt = try c.decode(String.self, forKey: .createdAt)
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? createdAt
        media = ((try? c.decodeIfPresent([Lenient<ReviewMedia>].self, forKey: .media)) ?? nil)?.compactMap(\.value) ?? []
        decision = (try? c.decodeIfPresent(ReviewDecision.self, forKey: .decision)) ?? nil
        history = ((try? c.decodeIfPresent([Lenient<ReviewDecision>].self, forKey: .history)) ?? nil)?.compactMap(\.value) ?? []
        delivery = (try? c.decodeIfPresent(ReviewDelivery.self, forKey: .delivery)) ?? nil
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(itemId, forKey: .itemId)
        try c.encodeIfPresent(sourceBot, forKey: .sourceBot)
        try c.encode(title, forKey: .title)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(reviewUrl, forKey: .reviewUrl)
        if !metadata.isEmpty { try c.encode(metadata, forKey: .metadata) }
        try c.encodeIfPresent(project, forKey: .project)
        try c.encode(revision, forKey: .revision)
        try c.encode(state, forKey: .state)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(media, forKey: .media)
        try c.encodeIfPresent(decision, forKey: .decision)
        try c.encode(history, forKey: .history)
        try c.encodeIfPresent(delivery, forKey: .delivery)
    }

    public var createdAtDate: Date? { RDTimestamp.parse(createdAt) }
    public var updatedAtDate: Date? { RDTimestamp.parse(updatedAt) }
    public var primaryMedia: [ReviewMedia] { media.filter { $0.role == .primary } }
    /// 첫 썸네일(목록 줄에 쓴다).
    public var thumbnail: ReviewMedia? { media.first { $0.role == .thumbnail } }
    public var videos: [ReviewMedia] { media.filter { $0.kind == .video } }
    /// 썸네일과 본문 이미지.
    public var images: [ReviewMedia] { media.filter { $0.kind == .image } }
    public var subtitles: [ReviewMedia] { media.filter { $0.kind == .subtitle } }

    /// 이 동영상에 쓸 자막: 그 동영상을 가리키는 것, 없으면 어느 동영상도 가리키지 않는 것.
    public func subtitles(for video: ReviewMedia) -> [ReviewMedia] {
        let exact = subtitles.filter { $0.forMedia == video.id }
        return exact.isEmpty ? subtitles.filter { $0.forMedia == nil } : exact
    }

    /// 이 결정 id를 이미 받았는지(지금 답이나 앞선 답).
    public func hasDecision(_ decisionId: String) -> Bool {
        decision?.decisionId == decisionId || history.contains { $0.decisionId == decisionId }
    }

    /// 목록 순서: 열린 것(대기, 보류)을 먼저, 그 안에서는 최근에 바뀐 것부터. 같으면 id 순.
    public static func inboxOrder(_ a: ReviewItem, _ b: ReviewItem) -> Bool {
        if a.state.isOpen != b.state.isOpen { return a.state.isOpen }
        let ad = a.updatedAtDate ?? .distantPast, bd = b.updatedAtDate ?? .distantPast
        return ad == bd ? a.id < b.id : ad > bd
    }
}

/// 배열 안의 모양이 틀린 원소 하나 때문에 배열 전체를 버리지 않는다.
struct Lenient<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: any Decoder) throws { value = try? T(from: decoder) }
}

/// 호스트가 낸 `review-decided` 이벤트(addenda U.6).
public struct ReviewDecidedEvent: Codable, Sendable, Hashable {
    public var reviewId: String
    public var revision: Int
    public var decision: ReviewDecisionKind
    public var note: String
    public var decisionId: String
    public var via: ReviewDecisionVia
    public var decidedAt: String
    public var deviceId: String
    public var deviceName: String
    public var nodeName: String

    public init(reviewId: String, revision: Int, decision: ReviewDecisionKind, note: String, decisionId: String, via: ReviewDecisionVia,
                decidedAt: String, deviceId: String, deviceName: String, nodeName: String) {
        self.reviewId = reviewId
        self.revision = revision
        self.decision = decision
        self.note = note
        self.decisionId = decisionId
        self.via = via
        self.decidedAt = decidedAt
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.nodeName = nodeName
    }

    public var record: ReviewDecision {
        ReviewDecision(decision: decision, note: note, revision: revision, decidedAt: decidedAt, deviceId: deviceId, deviceName: deviceName,
                       via: via, decisionId: decisionId)
    }
}

/// Mac 앱이 호스트 로직에 넘기는 게시 요청. `mediaPaths`는 미디어 id → `publishDir` 안의 사본 경로다.
public struct ReviewPublishRequest: Codable, Sendable, Hashable {
    public var item: ReviewItem
    public var mediaPaths: [String: String]

    public init(item: ReviewItem, mediaPaths: [String: String] = [:]) {
        self.item = item
        self.mediaPaths = mediaPaths
    }
}

/// iPhone이 보내는 답(`POST /v1/reviews/{id}/decision`의 본문).
public struct ReviewDecisionRequest: Codable, Sendable, Hashable {
    public var decision: ReviewDecisionKind
    public var note: String
    public var revision: Int
    public var decisionId: String
    public var via: ReviewDecisionVia

    public init(decision: ReviewDecisionKind, note: String = "", revision: Int, decisionId: String, via: ReviewDecisionVia) {
        self.decision = decision
        self.note = note
        self.revision = revision
        self.decisionId = decisionId
        self.via = via
    }
}

/// 봇이 `rd review`나 MCP로 넘기는 등록 내용(addenda U.8). 받을 곳과 원본 경로는 Mac에만 남는다.
public struct ReviewSpec: Codable, Sendable, Hashable {
    public struct Media: Codable, Sendable, Hashable {
        public var path: String
        public var role: ReviewMediaRole
        /// 화면에 보일 이름(선택).
        public var label: String?
        /// 미디어 id(선택). 비우면 Mac이 m1, m2 … 순서로 정한다. 자막의 `forMedia`가 이 값을 가리킨다.
        public var id: String?
        /// 자막이 붙는 동영상의 `id`(선택).
        public var forMedia: String?

        public init(path: String, role: ReviewMediaRole = .primary, label: String? = nil, id: String? = nil, forMedia: String? = nil) {
            self.path = path
            self.role = role
            self.label = label
            self.id = id
            self.forMedia = forMedia
        }

        enum CodingKeys: String, CodingKey { case path, filePath = "file_path", role, label, id, forMedia, forMediaSnake = "for_media" }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            path = try c.decodeIfPresent(String.self, forKey: .path) ?? c.decode(String.self, forKey: .filePath)
            role = try c.decodeIfPresent(ReviewMediaRole.self, forKey: .role) ?? .primary
            label = try c.decodeIfPresent(String.self, forKey: .label).flatMap { $0.isEmpty ? nil : $0 }
            id = try c.decodeIfPresent(String.self, forKey: .id).flatMap { $0.isEmpty ? nil : $0 }
            forMedia = try (c.decodeIfPresent(String.self, forKey: .forMedia) ?? c.decodeIfPresent(String.self, forKey: .forMediaSnake))
                .flatMap { $0.isEmpty ? nil : $0 }
        }

        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(path, forKey: .path)
            try c.encode(role, forKey: .role)
            try c.encodeIfPresent(label, forKey: .label)
            try c.encodeIfPresent(id, forKey: .id)
            try c.encodeIfPresent(forMedia, forKey: .forMedia)
        }
    }

    public var title: String
    public var summary: String?
    public var reviewUrl: String?
    public var metadata: [ReviewMetadataEntry]
    public var media: [Media]
    public var itemId: String?
    public var sourceBot: String?
    public var project: String?
    public var callbackUrl: String?
    public var callbackToken: String?
    public var decisionFile: String?

    public init(title: String, summary: String? = nil, reviewUrl: String? = nil, metadata: [ReviewMetadataEntry] = [], media: [Media] = [], itemId: String? = nil,
                sourceBot: String? = nil, project: String? = nil, callbackUrl: String? = nil, callbackToken: String? = nil,
                decisionFile: String? = nil) {
        self.title = title
        self.summary = summary
        self.reviewUrl = reviewUrl
        self.metadata = metadata
        self.media = media
        self.itemId = itemId
        self.sourceBot = sourceBot
        self.project = project
        self.callbackUrl = callbackUrl
        self.callbackToken = callbackToken
        self.decisionFile = decisionFile
    }

    /// camelCase와 MCP의 snake_case를 모두 받는다.
    enum CodingKeys: String, CodingKey {
        case title, summary, reviewUrl, metadata, media, itemId, sourceBot, project, callbackUrl, callbackToken, decisionFile
        case reviewUrlSnake = "review_url", itemIdSnake = "item_id", sourceBotSnake = "source_bot"
        case callbackUrlSnake = "callback_url", callbackTokenSnake = "callback_token", decisionFileSnake = "decision_file"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func text(_ a: CodingKeys, _ b: CodingKeys? = nil) throws -> String? {
            let value = try c.decodeIfPresent(String.self, forKey: a) ?? (b.map { try c.decodeIfPresent(String.self, forKey: $0) } ?? nil)
            return value.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        }
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        summary = try text(.summary)
        reviewUrl = try text(.reviewUrl, .reviewUrlSnake)
        metadata = try c.decodeIfPresent([ReviewMetadataEntry].self, forKey: .metadata) ?? []
        media = try c.decodeIfPresent([Media].self, forKey: .media) ?? []
        itemId = try text(.itemId, .itemIdSnake)
        sourceBot = try text(.sourceBot, .sourceBotSnake)
        project = try text(.project)
        callbackUrl = try text(.callbackUrl, .callbackUrlSnake)
        callbackToken = try text(.callbackToken, .callbackTokenSnake)
        decisionFile = try text(.decisionFile, .decisionFileSnake)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(title, forKey: .title)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(reviewUrl, forKey: .reviewUrl)
        if !metadata.isEmpty { try c.encode(metadata, forKey: .metadata) }
        try c.encode(media, forKey: .media)
        try c.encodeIfPresent(itemId, forKey: .itemId)
        try c.encodeIfPresent(sourceBot, forKey: .sourceBot)
        try c.encodeIfPresent(project, forKey: .project)
        try c.encodeIfPresent(callbackUrl, forKey: .callbackUrl)
        try c.encodeIfPresent(callbackToken, forKey: .callbackToken)
        try c.encodeIfPresent(decisionFile, forKey: .decisionFile)
    }
}

/// 호스트 로직과 Mac 앱이 함께 쓰는 검토 규칙(addenda U.2, U.5).
public enum ReviewRules {
    public static let maxTitleBytes = 200
    public static let maxSummaryBytes = 8 << 10
    public static let maxURLBytes = 8 << 10
    public static let maxItemIDBytes = 128
    public static let maxSourceBotBytes = 64
    public static let maxNoteBytes = 4000
    public static let maxMedia = 16
    public static let maxMediaBytes: Int64 = 2 << 30
    public static let maxTotalMediaBytes: Int64 = 6 << 30
    public static let maxThumbnailBytes: Int64 = 5 << 20
    public static let maxSubtitleBytes: Int64 = 2 << 20
    public static let maxLabelBytes = 64
    public static let maxMetadata = 32
    public static let maxMetadataKeyBytes = 64
    public static let maxMetadataValueBytes = 1024
    public static let maxReviews = 200
    public static let maxDecisionIDBytes = 64

    static func hasControl(_ text: String, allowNewlines: Bool = false) -> Bool {
        text.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0) && !(allowNewlines && ($0 == "\n" || $0 == "\t"))
        }
    }

    public static func isValidTitle(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf8.count <= maxTitleBytes && !hasControl(text)
    }

    public static func isValidSummary(_ text: String) -> Bool {
        text.utf8.count <= maxSummaryBytes && !hasControl(text, allowNewlines: true)
    }

    public static func isValidItemID(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= maxItemIDBytes && text.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || ".-_:".unicodeScalars.contains($0))
        }
    }

    public static func isValidSourceBot(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= maxSourceBotBytes && !hasControl(text)
    }

    /// 상세 화면의 웹 보기는 https만 연다.
    public static func isValidReviewURL(_ text: String) -> Bool {
        guard text.utf8.count <= maxURLBytes, !hasControl(text), let url = URL(string: text),
              url.scheme?.lowercased() == "https", url.host?.isEmpty == false else { return false }
        return true
    }

    public static func isValidLabel(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= maxLabelBytes && !hasControl(text)
    }

    public static func isValidMetadata(_ entries: [ReviewMetadataEntry]) -> Bool {
        entries.count <= maxMetadata && entries.allSatisfy {
            !$0.key.isEmpty && $0.key.utf8.count <= maxMetadataKeyBytes && !hasControl($0.key)
                && $0.value.utf8.count <= maxMetadataValueBytes && !hasControl($0.value, allowNewlines: true)
        }
    }

    public static func isValidNote(_ text: String) -> Bool {
        text.utf8.count <= maxNoteBytes && !hasControl(text, allowNewlines: true)
    }

    public static func isValidDecisionID(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= maxDecisionIDBytes && text.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-")
        }
    }

    public static func isValidMediaID(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 32 && text.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-")
        }
    }

    /// 검토 id: 같은 봇의 같은 `itemId`는 같은 id다. `"rv_"` + `sha256("rd-review\n" + sourceBot + "\n" + itemId)`의 앞 12자리 16진수.
    public static func makeID(sourceBot: String, itemId: String) -> String {
        let digest = SHA256.hash(data: Data(("rd-review\n" + sourceBot + "\n" + itemId).utf8))
        return "rv_" + digest.map { String(format: "%02x", $0) }.joined().prefix(12)
    }

    public static func isValidReviewID(_ text: String) -> Bool {
        text.hasPrefix("rv_") && text.utf8.count > 3 && text.utf8.count <= 32 && text.dropFirst(3).allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    /// 확장자로 정한 미디어 종류와 Content-Type. 받지 않는 확장자면 nil.
    public static func mediaType(forName name: String) -> (kind: ReviewMediaKind, contentType: String)? {
        switch (name as NSString).pathExtension.lowercased() {
        case "mp4": (.video, "video/mp4")
        case "m4v": (.video, "video/x-m4v")
        case "mov": (.video, "video/quicktime")
        case "png": (.image, "image/png")
        case "jpg", "jpeg": (.image, "image/jpeg")
        case "heic": (.image, "image/heic")
        case "gif": (.image, "image/gif")
        case "webp": (.image, "image/webp")
        case "vtt": (.subtitle, "text/vtt; charset=utf-8")
        default: nil
        }
    }

    /// 웹훅은 이 Mac의 주소(루프백)만 받는다.
    public static func isLoopbackCallback(_ text: String) -> Bool {
        guard text.utf8.count <= maxURLBytes, !hasControl(text), let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              components.user == nil, components.password == nil,
              let host = components.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }
}
