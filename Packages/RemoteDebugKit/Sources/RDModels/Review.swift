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

/// 검토 화면의 진행 방식. 생략하면 항목 구성(단일 후보 선택 여부 등)에 따라 자동으로 고른다.
public enum ReviewMode: String, Codable, Sendable, Hashable {
    case standard
    case choice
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

/// 답을 보낸 곳: 앱 화면, 알림의 동작 버튼, 또는 Mac 앱.
public enum ReviewDecisionVia: String, Codable, Sendable, Hashable {
    case app
    case notification
    case mac

    public init(from decoder: any Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = ReviewDecisionVia(rawValue: raw) ?? .app
    }
}

public enum ReviewMediaKind: String, Codable, Sendable, Hashable {
    case video
    case image
    /// WebVTT 자막(`.vtt`).
    case subtitle
    case audio
    case document
    /// 단일 `.html`/`.htm` 또는 정적 웹 번들(`.zip` + `entryPoint`).
    case webBundle
    /// 그 밖의 일반 첨부 파일.
    case file
}

/// 동영상·이미지의 가로×세로 픽셀 크기.
public struct ReviewMediaDimensions: Codable, Sendable, Hashable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

public enum ReviewMediaRole: String, Codable, Sendable, Hashable {
    /// 상세 화면에 보이는 본문.
    case primary
    /// 목록 줄의 작은 그림.
    case thumbnail
}

/// 검토 항목에 붙은 동영상·이미지·자막·오디오·문서·웹 번들·첨부 하나.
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
    /// 자막이 붙는 동영상·오디오의 미디어 id. 없으면 모든 재생 미디어에 쓴다.
    public var forMedia: String?
    /// 폴더에서 묶은 웹 번들(`.zip`)의 시작 HTML 경로(예: `index.html`). 단일 HTML 파일이면 nil.
    public var entryPoint: String?
    /// 동영상·오디오 길이(초).
    public var durationSeconds: Double?
    /// 동영상·이미지 픽셀 크기.
    public var dimensions: ReviewMediaDimensions?
    /// PDF 쪽 수.
    public var pageCount: Int?
    /// 텍스트·문서 줄 수.
    public var lineCount: Int?

    public init(
        id: String,
        kind: ReviewMediaKind,
        role: ReviewMediaRole,
        name: String,
        contentType: String,
        size: Int64,
        sha256: String,
        label: String? = nil,
        forMedia: String? = nil,
        entryPoint: String? = nil,
        durationSeconds: Double? = nil,
        dimensions: ReviewMediaDimensions? = nil,
        pageCount: Int? = nil,
        lineCount: Int? = nil
    ) {
        self.id = id
        self.kind = kind
        self.role = role
        self.name = name
        self.contentType = contentType
        self.size = size
        self.sha256 = sha256
        self.label = label
        self.forMedia = forMedia
        self.entryPoint = entryPoint
        self.durationSeconds = durationSeconds
        self.dimensions = dimensions
        self.pageCount = pageCount
        self.lineCount = lineCount
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, role, name, contentType, size, sha256, label, forMedia
        case entryPoint, durationSeconds, dimensions, pageCount, lineCount
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(ReviewMediaKind.self, forKey: .kind)
        role = try c.decode(ReviewMediaRole.self, forKey: .role)
        name = try c.decode(String.self, forKey: .name)
        contentType = try c.decode(String.self, forKey: .contentType)
        size = try c.decode(Int64.self, forKey: .size)
        sha256 = try c.decode(String.self, forKey: .sha256)
        label = try c.decodeIfPresent(String.self, forKey: .label).flatMap { $0.isEmpty ? nil : $0 }
        forMedia = try c.decodeIfPresent(String.self, forKey: .forMedia).flatMap { $0.isEmpty ? nil : $0 }
        entryPoint = try c.decodeIfPresent(String.self, forKey: .entryPoint).flatMap { $0.isEmpty ? nil : $0 }
        durationSeconds = try c.decodeIfPresent(Double.self, forKey: .durationSeconds)
        dimensions = try c.decodeIfPresent(ReviewMediaDimensions.self, forKey: .dimensions)
        pageCount = try c.decodeIfPresent(Int.self, forKey: .pageCount)
        lineCount = try c.decodeIfPresent(Int.self, forKey: .lineCount)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        try c.encode(role, forKey: .role)
        try c.encode(name, forKey: .name)
        try c.encode(contentType, forKey: .contentType)
        try c.encode(size, forKey: .size)
        try c.encode(sha256, forKey: .sha256)
        try c.encodeIfPresent(label, forKey: .label)
        try c.encodeIfPresent(forMedia, forKey: .forMedia)
        try c.encodeIfPresent(entryPoint, forKey: .entryPoint)
        try c.encodeIfPresent(durationSeconds, forKey: .durationSeconds)
        try c.encodeIfPresent(dimensions, forKey: .dimensions)
        try c.encodeIfPresent(pageCount, forKey: .pageCount)
        try c.encodeIfPresent(lineCount, forKey: .lineCount)
    }

    /// 화면에 보일 이름.
    public var displayName: String { label ?? name }
    public var fileExtension: String { (name as NSString).pathExtension.lowercased() }
    public var isPDF: Bool { kind == .document && fileExtension == "pdf" }
    public var isMarkdown: Bool { kind == .document && (fileExtension == "md" || fileExtension == "markdown") }
    public var isJSON: Bool { kind == .document && fileExtension == "json" }
    public var isHTMLSingleFile: Bool { kind == .webBundle && entryPoint == nil }
    /// 이전 리비전과 줄 단위 diff 비교를 지원하는 작은 텍스트/자막/단일 HTML 문서인가(2MiB 이하).
    public var isTextDiffable: Bool {
        guard size <= ReviewRules.maxSubtitleBytes else { return false }
        return kind == .subtitle || (kind == .document && !isPDF) || isHTMLSingleFile
    }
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
    public var checklist: [ReviewChecklistResult]?
    public var annotations: [ReviewAnnotation]?
    public var mediaDecisions: [ReviewMediaDecision]?
    public var selections: [String: [String]]?

    public init(
        decision: ReviewDecisionKind,
        note: String,
        revision: Int,
        decidedAt: String,
        deviceId: String,
        deviceName: String,
        via: ReviewDecisionVia,
        decisionId: String,
        checklist: [ReviewChecklistResult]? = nil,
        annotations: [ReviewAnnotation]? = nil,
        mediaDecisions: [ReviewMediaDecision]? = nil,
        selections: [String: [String]]? = nil
    ) {
        self.decision = decision
        self.note = note
        self.revision = revision
        self.decidedAt = decidedAt
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.via = via
        self.decisionId = decisionId
        self.checklist = checklist
        self.annotations = annotations
        self.mediaDecisions = mediaDecisions
        self.selections = selections
    }

    enum CodingKeys: String, CodingKey {
        case decision, note, revision, decidedAt, deviceId, deviceName, via, decisionId
        case checklist, annotations, mediaDecisions, selections
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        decision = try c.decode(ReviewDecisionKind.self, forKey: .decision)
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        revision = try c.decode(Int.self, forKey: .revision)
        decidedAt = try c.decode(String.self, forKey: .decidedAt)
        deviceId = try c.decode(String.self, forKey: .deviceId)
        deviceName = try c.decode(String.self, forKey: .deviceName)
        via = try c.decodeIfPresent(ReviewDecisionVia.self, forKey: .via) ?? .app
        decisionId = try c.decode(String.self, forKey: .decisionId)
        checklist = try c.decodeIfPresent([ReviewChecklistResult].self, forKey: .checklist)
        annotations = try c.decodeIfPresent([ReviewAnnotation].self, forKey: .annotations)
        mediaDecisions = try c.decodeIfPresent([ReviewMediaDecision].self, forKey: .mediaDecisions)
        selections = try c.decodeIfPresent([String: [String]].self, forKey: .selections)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(decision, forKey: .decision)
        try c.encode(note, forKey: .note)
        try c.encode(revision, forKey: .revision)
        try c.encode(decidedAt, forKey: .decidedAt)
        try c.encode(deviceId, forKey: .deviceId)
        try c.encode(deviceName, forKey: .deviceName)
        try c.encode(via, forKey: .via)
        try c.encode(decisionId, forKey: .decisionId)
        try c.encodeIfPresent(checklist, forKey: .checklist)
        try c.encodeIfPresent(annotations, forKey: .annotations)
        try c.encodeIfPresent(mediaDecisions, forKey: .mediaDecisions)
        try c.encodeIfPresent(selections, forKey: .selections)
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
    public var mode: ReviewMode?
    public var checklist: [ReviewChecklistItem]
    public var optionGroups: [ReviewOptionGroup]
    public var draft: ReviewDraft?
    public var revisions: [ReviewRevisionSnapshot]

    public init(
        id: String,
        itemId: String? = nil,
        sourceBot: String? = nil,
        title: String,
        summary: String? = nil,
        reviewUrl: String? = nil,
        metadata: [ReviewMetadataEntry] = [],
        project: ResourceProject? = nil,
        revision: Int = 1,
        state: ReviewState = .pending,
        createdAt: String,
        updatedAt: String,
        media: [ReviewMedia] = [],
        decision: ReviewDecision? = nil,
        history: [ReviewDecision] = [],
        delivery: ReviewDelivery? = nil,
        checklist: [ReviewChecklistItem] = [],
        optionGroups: [ReviewOptionGroup] = [],
        draft: ReviewDraft? = nil,
        revisions: [ReviewRevisionSnapshot] = [],
        mode: ReviewMode? = nil
    ) {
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
        self.mode = mode
        self.checklist = checklist
        self.optionGroups = optionGroups
        self.draft = draft
        self.revisions = revisions
    }

    enum CodingKeys: String, CodingKey {
        case id, itemId, sourceBot, title, summary, reviewUrl, metadata, project, revision, state, createdAt, updatedAt, media, decision, history, delivery
        case mode, checklist, optionGroups, draft, revisions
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
        mode = (try? c.decodeIfPresent(String.self, forKey: .mode)).flatMap(ReviewMode.init(rawValue:))
        checklist = ((try? c.decodeIfPresent([Lenient<ReviewChecklistItem>].self, forKey: .checklist)) ?? nil)?.compactMap(\.value) ?? []
        optionGroups = ((try? c.decodeIfPresent([Lenient<ReviewOptionGroup>].self, forKey: .optionGroups)) ?? nil)?.compactMap(\.value) ?? []
        draft = (try? c.decodeIfPresent(ReviewDraft.self, forKey: .draft)) ?? nil
        revisions = ((try? c.decodeIfPresent([Lenient<ReviewRevisionSnapshot>].self, forKey: .revisions)) ?? nil)?.compactMap(\.value) ?? []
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
        try c.encodeIfPresent(mode, forKey: .mode)
        if !checklist.isEmpty { try c.encode(checklist, forKey: .checklist) }
        if !optionGroups.isEmpty { try c.encode(optionGroups, forKey: .optionGroups) }
        try c.encodeIfPresent(draft, forKey: .draft)
        if !revisions.isEmpty { try c.encode(revisions, forKey: .revisions) }
    }

    public var createdAtDate: Date? { RDTimestamp.parse(createdAt) }
    public var updatedAtDate: Date? { RDTimestamp.parse(updatedAt) }
    public var primaryMedia: [ReviewMedia] { media.filter { $0.role == .primary } }
    /// 상세 뷰어에 표시할 첨부 목록(자막과 목록 썸네일 제외; 썸네일만 단독으로 있을 때만 썸네일 포함).
    public var inspectableMedia: [ReviewMedia] { ReviewRules.inspectableMedia(from: media) }
    /// 첫 썸네일(목록 줄에 쓴다).
    public var thumbnail: ReviewMedia? { media.first { $0.role == .thumbnail } }
    public var videos: [ReviewMedia] { media.filter { $0.kind == .video } }
    public var audios: [ReviewMedia] { media.filter { $0.kind == .audio } }
    /// 썸네일과 본문 이미지.
    public var images: [ReviewMedia] { media.filter { $0.kind == .image } }
    public var subtitles: [ReviewMedia] { media.filter { $0.kind == .subtitle } }
    public var documents: [ReviewMedia] { media.filter { $0.kind == .document } }
    public var webBundles: [ReviewMedia] { media.filter { $0.kind == .webBundle } }
    public var genericFiles: [ReviewMedia] { media.filter { $0.kind == .file } }

    /// 사람/봇이 확인하는 체크리스트(`source == .system` 제외).
    public var humanChecklist: [ReviewChecklistItem] { checklist.filter { $0.source != .system } }
    /// Mac 호스트가 스테이징 시 자동 점검한 항목(`source == .system`).
    public var systemChecklist: [ReviewChecklistItem] { checklist.filter { $0.source == .system } }
    /// 주의가 필요한 시스템 자동 점검 항목(`.fail` 또는 `.warn`).
    public var systemCheckIssues: [ReviewChecklistItem] {
        systemChecklist.filter { $0.autoStatus == .fail || $0.autoStatus == .warn }
    }
    /// 단일 선택 후보 그룹(그룹이 하나이고 최대 1개 선택인 경우).
    public var primaryChoiceGroup: ReviewOptionGroup? {
        (optionGroups.count == 1 && optionGroups[0].maxSelections == 1) ? optionGroups[0] : nil
    }
    /// 화면에 적용할 검토 방식. `mode == .standard`가 아니면, 단일 선택 후보 그룹 + 필수 사람 체크리스트 없음일 때 자동으로 `.choice`.
    public var effectiveMode: ReviewMode {
        if mode == .standard { return .standard }
        if primaryChoiceGroup != nil, mode == .choice || (mode == nil && !humanChecklist.contains(where: \.required)) {
            return .choice
        }
        return .standard
    }
    /// 후보 선택지에 `mediaId`로 연결된 첨부 id 집합.
    public var optionBoundMediaIDs: Set<String> {
        Set(optionGroups.flatMap(\.options).compactMap(\.mediaId))
    }
    /// 후보 그룹의 선택지에 직접 매핑되지 않은 참고용 첨부(예: 3종 비교 영상·컨택트 시트).
    public func referenceMedia(for group: ReviewOptionGroup, in list: [ReviewMedia]? = nil) -> [ReviewMedia] {
        let bound = Set(group.options.compactMap(\.mediaId))
        return (list ?? inspectableMedia).filter { !bound.contains($0.id) }
    }
    /// 지정 첨부와 연결된 후보 선택지.
    public func option(forMediaID mediaID: String, in group: ReviewOptionGroup) -> ReviewOption? {
        group.options.first { $0.mediaId == mediaID }
    }
    /// 선택 결과 맵(`groupID -> [optionID]`)을 읽기 좋은 후보 이름으로 바꾼 목록.
    public func selectedOptionLabels(from selections: [String: [String]]) -> [String] {
        var labels: [String] = []
        for group in optionGroups {
            guard let chosen = selections[group.id], !chosen.isEmpty else { continue }
            let byID = Dictionary(uniqueKeysWithValues: group.options.map { ($0.id, $0.label) })
            for id in chosen {
                labels.append(byID[id] ?? id)
            }
        }
        return labels
    }

    /// 필수 검증 또는 필수 후보 선택이 있어 잠금 화면 원탭 승인을 빼고 앱에서 확인하도록 안내해야 하는지.
    public var requiresInAppReview: Bool {
        checklist.contains(where: \.required) || optionGroups.contains(where: \.required)
    }

    /// 이 동영상·오디오에 쓸 자막: 그 미디어를 가리키는 것, 없으면 어느 미디어도 가리키지 않는 것.
    public func subtitles(for playable: ReviewMedia) -> [ReviewMedia] {
        let exact = subtitles.filter { $0.forMedia == playable.id }
        return exact.isEmpty ? subtitles.filter { $0.forMedia == nil } : exact
    }

    public func revisionSnapshot(_ rev: Int) -> ReviewRevisionSnapshot? {
        revisions.first { $0.revision == rev }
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
    public var checklist: [ReviewChecklistResult]?
    public var annotations: [ReviewAnnotation]?
    public var mediaDecisions: [ReviewMediaDecision]?
    public var selections: [String: [String]]?

    public init(
        reviewId: String,
        revision: Int,
        decision: ReviewDecisionKind,
        note: String,
        decisionId: String,
        via: ReviewDecisionVia,
        decidedAt: String,
        deviceId: String,
        deviceName: String,
        nodeName: String,
        checklist: [ReviewChecklistResult]? = nil,
        annotations: [ReviewAnnotation]? = nil,
        mediaDecisions: [ReviewMediaDecision]? = nil,
        selections: [String: [String]]? = nil
    ) {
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
        self.checklist = checklist
        self.annotations = annotations
        self.mediaDecisions = mediaDecisions
        self.selections = selections
    }

    enum CodingKeys: String, CodingKey {
        case reviewId, revision, decision, note, decisionId, via, decidedAt, deviceId, deviceName, nodeName
        case checklist, annotations, mediaDecisions, selections
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        reviewId = try c.decode(String.self, forKey: .reviewId)
        revision = try c.decode(Int.self, forKey: .revision)
        decision = try c.decode(ReviewDecisionKind.self, forKey: .decision)
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        decisionId = try c.decode(String.self, forKey: .decisionId)
        via = try c.decodeIfPresent(ReviewDecisionVia.self, forKey: .via) ?? .app
        decidedAt = try c.decode(String.self, forKey: .decidedAt)
        deviceId = try c.decode(String.self, forKey: .deviceId)
        deviceName = try c.decode(String.self, forKey: .deviceName)
        nodeName = try c.decode(String.self, forKey: .nodeName)
        checklist = try c.decodeIfPresent([ReviewChecklistResult].self, forKey: .checklist)
        annotations = try c.decodeIfPresent([ReviewAnnotation].self, forKey: .annotations)
        mediaDecisions = try c.decodeIfPresent([ReviewMediaDecision].self, forKey: .mediaDecisions)
        selections = try c.decodeIfPresent([String: [String]].self, forKey: .selections)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(reviewId, forKey: .reviewId)
        try c.encode(revision, forKey: .revision)
        try c.encode(decision, forKey: .decision)
        try c.encode(note, forKey: .note)
        try c.encode(decisionId, forKey: .decisionId)
        try c.encode(via, forKey: .via)
        try c.encode(decidedAt, forKey: .decidedAt)
        try c.encode(deviceId, forKey: .deviceId)
        try c.encode(deviceName, forKey: .deviceName)
        try c.encode(nodeName, forKey: .nodeName)
        try c.encodeIfPresent(checklist, forKey: .checklist)
        try c.encodeIfPresent(annotations, forKey: .annotations)
        try c.encodeIfPresent(mediaDecisions, forKey: .mediaDecisions)
        try c.encodeIfPresent(selections, forKey: .selections)
    }

    public var record: ReviewDecision {
        ReviewDecision(
            decision: decision,
            note: note,
            revision: revision,
            decidedAt: decidedAt,
            deviceId: deviceId,
            deviceName: deviceName,
            via: via,
            decisionId: decisionId,
            checklist: checklist,
            annotations: annotations,
            mediaDecisions: mediaDecisions,
            selections: selections
        )
    }
}

/// 호스트가 낸 `review-draft-updated` 이벤트(addenda U.6).
public struct ReviewDraftUpdatedEvent: Codable, Sendable, Hashable {
    public var reviewId: String
    public var draft: ReviewDraft
    public var deviceId: String
    public var deviceName: String
    public var nodeName: String

    public init(reviewId: String, draft: ReviewDraft, deviceId: String, deviceName: String, nodeName: String) {
        self.reviewId = reviewId
        self.draft = draft
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.nodeName = nodeName
    }

    enum CodingKeys: String, CodingKey {
        case reviewId, draft, deviceId, deviceName, nodeName
    }
}

/// Mac 앱이 호스트 로직에 넘기는 게시 요청. `mediaPaths`는 미디어 id → `publishDir` 안의 사본 경로다.
/// `revisionMediaPaths`는 `"<revision>/<mediaId>"` → 이전 수정본 사본 경로다.
public struct ReviewPublishRequest: Codable, Sendable, Hashable {
    public var item: ReviewItem
    public var mediaPaths: [String: String]
    public var revisionMediaPaths: [String: String]

    public init(item: ReviewItem, mediaPaths: [String: String] = [:], revisionMediaPaths: [String: String] = [:]) {
        self.item = item
        self.mediaPaths = mediaPaths
        self.revisionMediaPaths = revisionMediaPaths
    }

    enum CodingKeys: String, CodingKey { case item, mediaPaths, revisionMediaPaths }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        item = try c.decode(ReviewItem.self, forKey: .item)
        mediaPaths = try c.decodeIfPresent([String: String].self, forKey: .mediaPaths) ?? [:]
        revisionMediaPaths = try c.decodeIfPresent([String: String].self, forKey: .revisionMediaPaths) ?? [:]
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(item, forKey: .item)
        try c.encode(mediaPaths, forKey: .mediaPaths)
        if !revisionMediaPaths.isEmpty { try c.encode(revisionMediaPaths, forKey: .revisionMediaPaths) }
    }
}

/// iPhone이 보내는 답(`POST /v1/reviews/{id}/decision`의 본문).
public struct ReviewDecisionRequest: Codable, Sendable, Hashable {
    public var decision: ReviewDecisionKind
    public var note: String
    public var revision: Int
    public var decisionId: String
    public var via: ReviewDecisionVia
    public var checklist: [ReviewChecklistResult]?
    public var annotations: [ReviewAnnotation]?
    public var mediaDecisions: [ReviewMediaDecision]?
    public var selections: [String: [String]]?

    public init(
        decision: ReviewDecisionKind,
        note: String = "",
        revision: Int,
        decisionId: String,
        via: ReviewDecisionVia,
        checklist: [ReviewChecklistResult]? = nil,
        annotations: [ReviewAnnotation]? = nil,
        mediaDecisions: [ReviewMediaDecision]? = nil,
        selections: [String: [String]]? = nil
    ) {
        self.decision = decision
        self.note = note
        self.revision = revision
        self.decisionId = decisionId
        self.via = via
        self.checklist = checklist
        self.annotations = annotations
        self.mediaDecisions = mediaDecisions
        self.selections = selections
    }

    enum CodingKeys: String, CodingKey {
        case decision, note, revision, decisionId, via
        case checklist, annotations, mediaDecisions, selections
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        decision = try c.decode(ReviewDecisionKind.self, forKey: .decision)
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        revision = try c.decode(Int.self, forKey: .revision)
        decisionId = try c.decode(String.self, forKey: .decisionId)
        if let rawVia = try c.decodeIfPresent(String.self, forKey: .via), !rawVia.isEmpty {
            guard let parsed = ReviewDecisionVia(rawValue: rawVia) else {
                throw DecodingError.dataCorruptedError(forKey: .via, in: c, debugDescription: "Invalid via")
            }
            via = parsed
        } else {
            via = .app
        }
        checklist = try c.decodeIfPresent([ReviewChecklistResult].self, forKey: .checklist)
        annotations = try c.decodeIfPresent([ReviewAnnotation].self, forKey: .annotations)
        mediaDecisions = try c.decodeIfPresent([ReviewMediaDecision].self, forKey: .mediaDecisions)
        selections = try c.decodeIfPresent([String: [String]].self, forKey: .selections)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(decision, forKey: .decision)
        try c.encode(note, forKey: .note)
        try c.encode(revision, forKey: .revision)
        try c.encode(decisionId, forKey: .decisionId)
        try c.encode(via, forKey: .via)
        try c.encodeIfPresent(checklist, forKey: .checklist)
        try c.encodeIfPresent(annotations, forKey: .annotations)
        try c.encodeIfPresent(mediaDecisions, forKey: .mediaDecisions)
        try c.encodeIfPresent(selections, forKey: .selections)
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
        /// 자막이 붙는 동영상·오디오의 `id`(선택).
        public var forMedia: String?
        /// 원본 파일 경로에 확장자가 없을 때(예: 보낸 파일 승격) 실제 파일 이름으로 쓸 값(선택).
        public var displayName: String?
        /// 폴더 웹 번들의 시작 HTML 경로(선택).
        public var entryPoint: String?

        public init(
            path: String,
            role: ReviewMediaRole = .primary,
            label: String? = nil,
            id: String? = nil,
            forMedia: String? = nil,
            displayName: String? = nil,
            entryPoint: String? = nil
        ) {
            self.path = path
            self.role = role
            self.label = label
            self.id = id
            self.forMedia = forMedia
            self.displayName = displayName
            self.entryPoint = entryPoint
        }

        enum CodingKeys: String, CodingKey {
            case path, filePath = "file_path", role, label, id
            case forMedia, forMediaSnake = "for_media"
            case displayName, displayNameSnake = "display_name"
            case entryPoint, entryPointSnake = "entry_point"
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            path = try c.decodeIfPresent(String.self, forKey: .path) ?? c.decode(String.self, forKey: .filePath)
            role = try c.decodeIfPresent(ReviewMediaRole.self, forKey: .role) ?? .primary
            label = try c.decodeIfPresent(String.self, forKey: .label).flatMap { $0.isEmpty ? nil : $0 }
            id = try c.decodeIfPresent(String.self, forKey: .id).flatMap { $0.isEmpty ? nil : $0 }
            forMedia = try (c.decodeIfPresent(String.self, forKey: .forMedia) ?? c.decodeIfPresent(String.self, forKey: .forMediaSnake))
                .flatMap { $0.isEmpty ? nil : $0 }
            displayName = try (c.decodeIfPresent(String.self, forKey: .displayName) ?? c.decodeIfPresent(String.self, forKey: .displayNameSnake))
                .flatMap { $0.isEmpty ? nil : $0 }
            entryPoint = try (c.decodeIfPresent(String.self, forKey: .entryPoint) ?? c.decodeIfPresent(String.self, forKey: .entryPointSnake))
                .flatMap { $0.isEmpty ? nil : $0 }
        }

        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(path, forKey: .path)
            try c.encode(role, forKey: .role)
            try c.encodeIfPresent(label, forKey: .label)
            try c.encodeIfPresent(id, forKey: .id)
            try c.encodeIfPresent(forMedia, forKey: .forMedia)
            try c.encodeIfPresent(displayName, forKey: .displayName)
            try c.encodeIfPresent(entryPoint, forKey: .entryPoint)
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
    public var notify: ReviewNotifySpec?
    public var mode: ReviewMode?
    public var checklist: [ReviewChecklistItem]
    public var optionGroups: [ReviewOptionGroup]

    public init(
        title: String,
        summary: String? = nil,
        reviewUrl: String? = nil,
        metadata: [ReviewMetadataEntry] = [],
        media: [Media] = [],
        itemId: String? = nil,
        sourceBot: String? = nil,
        project: String? = nil,
        callbackUrl: String? = nil,
        callbackToken: String? = nil,
        decisionFile: String? = nil,
        notify: ReviewNotifySpec? = nil,
        checklist: [ReviewChecklistItem] = [],
        optionGroups: [ReviewOptionGroup] = [],
        mode: ReviewMode? = nil
    ) {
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
        self.notify = notify
        self.mode = mode
        self.checklist = checklist
        self.optionGroups = optionGroups
    }

    /// camelCase와 MCP의 snake_case를 모두 받는다.
    enum CodingKeys: String, CodingKey {
        case title, summary, reviewUrl, metadata, media, itemId, sourceBot, project, callbackUrl, callbackToken, decisionFile, notify
        case mode, checklist, optionGroups, optionGroupsSnake = "option_groups"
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
        notify = try c.decodeIfPresent(ReviewNotifySpec.self, forKey: .notify)
        mode = (try? c.decodeIfPresent(String.self, forKey: .mode)).flatMap(ReviewMode.init(rawValue:))
        checklist = try c.decodeIfPresent([ReviewChecklistItem].self, forKey: .checklist) ?? []
        optionGroups = try c.decodeIfPresent([ReviewOptionGroup].self, forKey: .optionGroups)
            ?? c.decodeIfPresent([ReviewOptionGroup].self, forKey: .optionGroupsSnake)
            ?? []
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
        try c.encodeIfPresent(notify, forKey: .notify)
        try c.encodeIfPresent(mode, forKey: .mode)
        if !checklist.isEmpty { try c.encode(checklist, forKey: .checklist) }
        if !optionGroups.isEmpty { try c.encode(optionGroups, forKey: .optionGroups) }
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
    public static let maxMediaBytes: Int64 = 4 << 30
    public static let maxTotalMediaBytes: Int64 = 8 << 30
    public static let maxThumbnailBytes: Int64 = 5 << 20
    public static let maxSubtitleBytes: Int64 = 2 << 20
    public static let maxLabelBytes = 64
    public static let maxMetadata = 32
    public static let maxMetadataKeyBytes = 64
    public static let maxMetadataValueBytes = 1024
    public static let maxReviews = 200
    public static let maxDecisionIDBytes = 64
    public static let maxChecklistItems = 64
    public static let maxOptionGroups = 16
    public static let maxOptionsPerGroup = 16
    public static let maxAnnotations = 200
    public static let maxAnnotationBodyBytes = 2000
    public static let maxRevisions = 5
    public static let maxChecklistNoteBytes = 1000
    public static let maxMediaNoteBytes = 1000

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

    /// 보안상 검토 링크로 허용하지 않는 위험·내부 스킴.
    public static let blockedReviewURLSchemes: Set<String> = [
        "javascript", "data", "file", "blob", "vbscript", "about", "rd-bundle",
    ]

    /// 검토 링크 유효성: `https://`, `http://`(호스트 필수), 또는 안전한 앱 딥 링크 스킴(`앱스킴://…`)을 허용한다(8KiB 이하).
    /// 위험 스킴(`javascript:`, `data:`, `file:` 등)과 제어 문자는 거부한다.
    public static func isValidReviewURL(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == text, text.utf8.count <= maxURLBytes, !hasControl(text),
              let url = URL(string: text), let rawScheme = url.scheme, !rawScheme.isEmpty, rawScheme.count <= 32
        else { return false }
        let scheme = rawScheme.lowercased()
        guard let first = scheme.unicodeScalars.first, first.isASCII, CharacterSet.letters.contains(first),
              scheme.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "+.-".unicodeScalars.contains($0)) }),
              !blockedReviewURLSchemes.contains(scheme)
        else { return false }
        if scheme == "http" || scheme == "https" {
            return url.host?.isEmpty == false
        }
        // 커스텀 앱 딥 링크는 스킴 뒤 본문(호스트·경로·쿼리 중 하나 이상)이 있어야 한다.
        return url.host?.isEmpty == false || !url.path.isEmpty || url.query?.isEmpty == false || url.fragment?.isEmpty == false
    }

    /// 인앱 임시 웹 보기(`WKWebView`)를 열어도 되는 `https://` 주소인가.
    public static func isHTTPSReviewURL(_ text: String) -> Bool {
        guard isValidReviewURL(text), let scheme = URL(string: text)?.scheme?.lowercased() else { return false }
        return scheme == "https"
    }

    /// Safari로 열 웹 주소(`http://` 또는 `https://`)인가.
    public static func isWebReviewURL(_ text: String) -> Bool {
        guard isValidReviewURL(text), let scheme = URL(string: text)?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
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

    /// 확장자로 정한 미디어 종류와 Content-Type. `allowGeneric`이 true면 모르는 확장자나 일반 `.zip`은 `.file`로 돌려준다.
    public static func mediaType(forName name: String, allowGeneric: Bool = true) -> (kind: ReviewMediaKind, contentType: String)? {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "mp4": return (.video, "video/mp4")
        case "m4v": return (.video, "video/x-m4v")
        case "mov": return (.video, "video/quicktime")
        case "png": return (.image, "image/png")
        case "jpg", "jpeg": return (.image, "image/jpeg")
        case "heic": return (.image, "image/heic")
        case "gif": return (.image, "image/gif")
        case "webp": return (.image, "image/webp")
        case "vtt": return (.subtitle, "text/vtt; charset=utf-8")
        case "mp3": return (.audio, "audio/mpeg")
        case "m4a": return (.audio, "audio/mp4")
        case "wav": return (.audio, "audio/wav")
        case "aac": return (.audio, "audio/aac")
        case "aiff", "aif": return (.audio, "audio/aiff")
        case "caf": return (.audio, "audio/x-caf")
        case "flac": return (.audio, "audio/flac")
        case "pdf": return (.document, "application/pdf")
        case "md", "markdown": return (.document, "text/markdown; charset=utf-8")
        case "json": return (.document, "application/json; charset=utf-8")
        case "txt", "log", "csv", "tsv", "yaml", "yml", "xml", "toml", "ini", "plist",
             "swift", "ts", "tsx", "js", "jsx", "py", "rb", "go", "rs", "c", "h", "cpp", "java", "kt", "sh", "css", "sql":
            return (.document, "text/plain; charset=utf-8")
        case "html", "htm": return (.webBundle, "text/html; charset=utf-8")
        case "zip": return allowGeneric ? (.file, "application/zip") : nil
        default: return allowGeneric ? (.file, ReviewWebIsolation.mimeType(forPathExtension: ext)) : nil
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
