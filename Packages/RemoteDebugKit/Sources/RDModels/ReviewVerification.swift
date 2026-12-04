import Foundation

// 컨텐츠 검증·검토 확장 모델(docs/protocol-addenda.md U.2, U.5, U.8, U.9):
// 체크리스트, 후보 선택(A/B), 고정 코멘트(주석), 첨부별 부분 판정, 동기화 초안, 리비전 이력, 통합 검증 규칙.

/// 체크리스트 항목을 만든 주체.
public enum ReviewCheckSource: String, Codable, Sendable, Hashable {
    case bot
    case user
    case system
}

/// 자동 검증 결과(RemoteDebug 자체 검사 또는 봇이 실어 보낸 상태).
public enum ReviewAutoCheckStatus: String, Codable, Sendable, Hashable {
    case pass
    case fail
    case warn
    case pending
}

/// 체크리스트 항목에 대한 검토자의 확인 상태.
public enum ReviewChecklistState: String, Codable, Sendable, Hashable {
    case unchecked
    case passed
    case failed
}

/// 검토 묶음에 실리는 체크리스트 항목 하나.
public struct ReviewChecklistItem: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var title: String
    public var detail: String?
    public var required: Bool
    public var source: ReviewCheckSource
    public var autoStatus: ReviewAutoCheckStatus?
    public var autoMessage: String?
    public var mediaId: String?

    public init(
        id: String,
        title: String,
        detail: String? = nil,
        required: Bool = false,
        source: ReviewCheckSource = .bot,
        autoStatus: ReviewAutoCheckStatus? = nil,
        autoMessage: String? = nil,
        mediaId: String? = nil
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.required = required
        self.source = source
        self.autoStatus = autoStatus
        self.autoMessage = autoMessage
        self.mediaId = mediaId
    }

    enum CodingKeys: String, CodingKey {
        case id, title, detail, required, source, autoStatus, autoMessage, mediaId
        case autoStatusSnake = "auto_status", autoMessageSnake = "auto_message", mediaIdSnake = "media_id"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        detail = try c.decodeIfPresent(String.self, forKey: .detail).flatMap { $0.isEmpty ? nil : $0 }
        required = try c.decodeIfPresent(Bool.self, forKey: .required) ?? false
        source = (try? c.decodeIfPresent(String.self, forKey: .source)).flatMap(ReviewCheckSource.init(rawValue:)) ?? .bot
        let rawAuto = try c.decodeIfPresent(String.self, forKey: .autoStatus)
            ?? c.decodeIfPresent(String.self, forKey: .autoStatusSnake)
        autoStatus = rawAuto.flatMap(ReviewAutoCheckStatus.init(rawValue:))
        autoMessage = (try c.decodeIfPresent(String.self, forKey: .autoMessage)
            ?? c.decodeIfPresent(String.self, forKey: .autoMessageSnake))
            .flatMap { $0.isEmpty ? nil : $0 }
        mediaId = (try c.decodeIfPresent(String.self, forKey: .mediaId)
            ?? c.decodeIfPresent(String.self, forKey: .mediaIdSnake))
            .flatMap { $0.isEmpty ? nil : $0 }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encodeIfPresent(detail, forKey: .detail)
        if required { try c.encode(true, forKey: .required) }
        try c.encode(source, forKey: .source)
        try c.encodeIfPresent(autoStatus, forKey: .autoStatus)
        try c.encodeIfPresent(autoMessage, forKey: .autoMessage)
        try c.encodeIfPresent(mediaId, forKey: .mediaId)
    }
}

/// 체크리스트 항목 하나의 확인 결과.
public struct ReviewChecklistResult: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var state: ReviewChecklistState
    public var note: String?

    public init(id: String, state: ReviewChecklistState, note: String? = nil) {
        self.id = id
        self.state = state
        self.note = note
    }

    enum CodingKeys: String, CodingKey { case id, state, note }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        state = (try? c.decodeIfPresent(String.self, forKey: .state)).flatMap(ReviewChecklistState.init(rawValue:)) ?? .unchecked
        note = try c.decodeIfPresent(String.self, forKey: .note).flatMap { $0.isEmpty ? nil : $0 }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(state, forKey: .state)
        try c.encodeIfPresent(note, forKey: .note)
    }
}

/// A/B 후보 선택지 하나.
public struct ReviewOption: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var label: String
    public var description: String?
    public var mediaId: String?

    public init(id: String, label: String, description: String? = nil, mediaId: String? = nil) {
        self.id = id
        self.label = label
        self.description = description
        self.mediaId = mediaId
    }

    enum CodingKeys: String, CodingKey {
        case id, label, description, mediaId
        case mediaIdSnake = "media_id"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = try c.decode(String.self, forKey: .label)
        description = try c.decodeIfPresent(String.self, forKey: .description).flatMap { $0.isEmpty ? nil : $0 }
        mediaId = (try c.decodeIfPresent(String.self, forKey: .mediaId)
            ?? c.decodeIfPresent(String.self, forKey: .mediaIdSnake))
            .flatMap { $0.isEmpty ? nil : $0 }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(label, forKey: .label)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encodeIfPresent(mediaId, forKey: .mediaId)
    }
}

/// 후보 선택 묶음(예: 썸네일 시안 A/B, 자막 스타일).
public struct ReviewOptionGroup: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var title: String
    public var required: Bool
    public var maxSelections: Int
    public var options: [ReviewOption]

    public init(id: String, title: String, required: Bool = false, maxSelections: Int = 1, options: [ReviewOption]) {
        self.id = id
        self.title = title
        self.required = required
        self.maxSelections = maxSelections
        self.options = options
    }

    enum CodingKeys: String, CodingKey {
        case id, title, required, maxSelections, options
        case maxSelectionsSnake = "max_selections"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        required = try c.decodeIfPresent(Bool.self, forKey: .required) ?? false
        maxSelections = try c.decodeIfPresent(Int.self, forKey: .maxSelections)
            ?? c.decodeIfPresent(Int.self, forKey: .maxSelectionsSnake)
            ?? 1
        options = try c.decode([ReviewOption].self, forKey: .options)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        if required { try c.encode(true, forKey: .required) }
        if maxSelections != 1 { try c.encode(maxSelections, forKey: .maxSelections) }
        try c.encode(options, forKey: .options)
    }
}

/// 고정 코멘트가 가리키는 위치 종류.
public enum ReviewAnchorKind: String, Codable, Sendable, Hashable {
    case general
    case media
    case timecode
    case line
    case page
    case point
}

/// 고정 코멘트 위치.
public struct ReviewAnchor: Codable, Sendable, Hashable {
    public var kind: ReviewAnchorKind
    public var seconds: Double?
    public var lineStart: Int?
    public var lineEnd: Int?
    public var page: Int?
    public var x: Double?
    public var y: Double?

    public init(
        kind: ReviewAnchorKind,
        seconds: Double? = nil,
        lineStart: Int? = nil,
        lineEnd: Int? = nil,
        page: Int? = nil,
        x: Double? = nil,
        y: Double? = nil
    ) {
        self.kind = kind
        self.seconds = seconds
        self.lineStart = lineStart
        self.lineEnd = lineEnd
        self.page = page
        self.x = x
        self.y = y
    }

    public static func general() -> ReviewAnchor { ReviewAnchor(kind: .general) }
    public static func media() -> ReviewAnchor { ReviewAnchor(kind: .media) }
    public static func timecode(_ seconds: Double) -> ReviewAnchor { ReviewAnchor(kind: .timecode, seconds: seconds) }
    public static func line(_ start: Int, end: Int? = nil) -> ReviewAnchor { ReviewAnchor(kind: .line, lineStart: start, lineEnd: end) }
    public static func page(_ page: Int) -> ReviewAnchor { ReviewAnchor(kind: .page, page: page) }
    public static func point(x: Double, y: Double) -> ReviewAnchor { ReviewAnchor(kind: .point, x: x, y: y) }
}

/// 타임코드·줄·쪽·이미지 좌표 또는 첨부에 붙는 세부 코멘트.
public struct ReviewAnnotation: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var mediaId: String?
    public var anchor: ReviewAnchor
    public var body: String
    public var createdAt: String
    public var authorDevice: String
    public var revision: Int
    public var resolved: Bool

    public init(
        id: String,
        mediaId: String? = nil,
        anchor: ReviewAnchor,
        body: String,
        createdAt: String,
        authorDevice: String,
        revision: Int,
        resolved: Bool = false
    ) {
        self.id = id
        self.mediaId = mediaId
        self.anchor = anchor
        self.body = body
        self.createdAt = createdAt
        self.authorDevice = authorDevice
        self.revision = revision
        self.resolved = resolved
    }

    enum CodingKeys: String, CodingKey { case id, mediaId, anchor, body, createdAt, authorDevice, revision, resolved }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        mediaId = try c.decodeIfPresent(String.self, forKey: .mediaId).flatMap { $0.isEmpty ? nil : $0 }
        anchor = try c.decode(ReviewAnchor.self, forKey: .anchor)
        body = try c.decode(String.self, forKey: .body)
        createdAt = try c.decode(String.self, forKey: .createdAt)
        authorDevice = try c.decode(String.self, forKey: .authorDevice)
        revision = try c.decode(Int.self, forKey: .revision)
        resolved = try c.decodeIfPresent(Bool.self, forKey: .resolved) ?? false
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(mediaId, forKey: .mediaId)
        try c.encode(anchor, forKey: .anchor)
        try c.encode(body, forKey: .body)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(authorDevice, forKey: .authorDevice)
        try c.encode(revision, forKey: .revision)
        if resolved { try c.encode(true, forKey: .resolved) }
    }
}

/// 첨부 하나에 대한 부분 판정.
public struct ReviewMediaDecision: Codable, Sendable, Hashable, Identifiable {
    public var id: String { mediaId }
    public var mediaId: String
    public var verdict: ReviewDecisionKind
    public var note: String?

    public init(mediaId: String, verdict: ReviewDecisionKind, note: String? = nil) {
        self.mediaId = mediaId
        self.verdict = verdict
        self.note = note
    }

    enum CodingKeys: String, CodingKey { case mediaId, verdict, note }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mediaId = try c.decode(String.self, forKey: .mediaId)
        verdict = try c.decode(ReviewDecisionKind.self, forKey: .verdict)
        note = try c.decodeIfPresent(String.self, forKey: .note).flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// 최종 결정 전 Mac·iPhone 사이에 동기화하는 작성 중 초안.
public struct ReviewDraft: Codable, Sendable, Hashable {
    public var revision: Int
    public var version: Int
    public var updatedAt: String
    public var updatedBy: String
    public var note: String
    public var checklist: [ReviewChecklistResult]
    public var annotations: [ReviewAnnotation]
    public var mediaDecisions: [ReviewMediaDecision]
    public var selections: [String: [String]]

    public init(
        revision: Int,
        version: Int,
        updatedAt: String,
        updatedBy: String,
        note: String = "",
        checklist: [ReviewChecklistResult] = [],
        annotations: [ReviewAnnotation] = [],
        mediaDecisions: [ReviewMediaDecision] = [],
        selections: [String: [String]] = [:]
    ) {
        self.revision = revision
        self.version = version
        self.updatedAt = updatedAt
        self.updatedBy = updatedBy
        self.note = note
        self.checklist = checklist
        self.annotations = annotations
        self.mediaDecisions = mediaDecisions
        self.selections = selections
    }

    enum CodingKeys: String, CodingKey {
        case revision, version, updatedAt, updatedBy, note, checklist, annotations, mediaDecisions, selections
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        revision = try c.decode(Int.self, forKey: .revision)
        version = try c.decode(Int.self, forKey: .version)
        updatedAt = try c.decode(String.self, forKey: .updatedAt)
        updatedBy = try c.decode(String.self, forKey: .updatedBy)
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        checklist = try c.decodeIfPresent([ReviewChecklistResult].self, forKey: .checklist) ?? []
        annotations = try c.decodeIfPresent([ReviewAnnotation].self, forKey: .annotations) ?? []
        mediaDecisions = try c.decodeIfPresent([ReviewMediaDecision].self, forKey: .mediaDecisions) ?? []
        selections = try c.decodeIfPresent([String: [String]].self, forKey: .selections) ?? [:]
    }

    public var isEmptyContent: Bool {
        note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && checklist.isEmpty
            && annotations.isEmpty
            && mediaDecisions.isEmpty
            && selections.isEmpty
    }
}

/// `PUT /v1/reviews/{id}/draft` 및 Mac 로컬 초안 저장 요청.
public struct ReviewDraftRequest: Codable, Sendable, Hashable {
    public var revision: Int
    public var baseVersion: Int
    public var note: String
    public var checklist: [ReviewChecklistResult]
    public var annotations: [ReviewAnnotation]
    public var mediaDecisions: [ReviewMediaDecision]
    public var selections: [String: [String]]

    public init(
        revision: Int,
        baseVersion: Int,
        note: String = "",
        checklist: [ReviewChecklistResult] = [],
        annotations: [ReviewAnnotation] = [],
        mediaDecisions: [ReviewMediaDecision] = [],
        selections: [String: [String]] = [:]
    ) {
        self.revision = revision
        self.baseVersion = baseVersion
        self.note = note
        self.checklist = checklist
        self.annotations = annotations
        self.mediaDecisions = mediaDecisions
        self.selections = selections
    }

    enum CodingKeys: String, CodingKey {
        case revision, baseVersion, note, checklist, annotations, mediaDecisions, selections
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        revision = try c.decode(Int.self, forKey: .revision)
        baseVersion = try c.decodeIfPresent(Int.self, forKey: .baseVersion) ?? 0
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        checklist = try c.decodeIfPresent([ReviewChecklistResult].self, forKey: .checklist) ?? []
        annotations = try c.decodeIfPresent([ReviewAnnotation].self, forKey: .annotations) ?? []
        mediaDecisions = try c.decodeIfPresent([ReviewMediaDecision].self, forKey: .mediaDecisions) ?? []
        selections = try c.decodeIfPresent([String: [String]].self, forKey: .selections) ?? [:]
    }
}

/// 이전 수정본의 경량 메타데이터(파일 본문은 `/revisions/{rev}/media/{mediaId}`로 필요할 때만 받는다).
public struct ReviewRevisionSnapshot: Codable, Sendable, Hashable, Identifiable {
    public var id: Int { revision }
    public var revision: Int
    public var updatedAt: String
    public var title: String
    public var summary: String?
    public var metadata: [ReviewMetadataEntry]
    public var media: [ReviewMedia]
    public var availableMediaIds: [String]
    public var decision: ReviewDecision?

    public init(
        revision: Int,
        updatedAt: String,
        title: String,
        summary: String? = nil,
        metadata: [ReviewMetadataEntry] = [],
        media: [ReviewMedia] = [],
        availableMediaIds: [String] = [],
        decision: ReviewDecision? = nil
    ) {
        self.revision = revision
        self.updatedAt = updatedAt
        self.title = title
        self.summary = summary
        self.metadata = metadata
        self.media = media
        self.availableMediaIds = availableMediaIds
        self.decision = decision
    }

    enum CodingKeys: String, CodingKey {
        case revision, updatedAt, title, summary, metadata, media, availableMediaIds, decision
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        revision = try c.decode(Int.self, forKey: .revision)
        updatedAt = try c.decode(String.self, forKey: .updatedAt)
        title = try c.decode(String.self, forKey: .title)
        summary = try c.decodeIfPresent(String.self, forKey: .summary).flatMap { $0.isEmpty ? nil : $0 }
        metadata = ((try? c.decodeIfPresent([Lenient<ReviewMetadataEntry>].self, forKey: .metadata)) ?? nil)?.compactMap(\.value) ?? []
        media = ((try? c.decodeIfPresent([Lenient<ReviewMedia>].self, forKey: .media)) ?? nil)?.compactMap(\.value) ?? []
        availableMediaIds = try c.decodeIfPresent([String].self, forKey: .availableMediaIds) ?? []
        decision = (try? c.decodeIfPresent(ReviewDecision.self, forKey: .decision)) ?? nil
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(revision, forKey: .revision)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(title, forKey: .title)
        try c.encodeIfPresent(summary, forKey: .summary)
        if !metadata.isEmpty { try c.encode(metadata, forKey: .metadata) }
        if !media.isEmpty { try c.encode(media, forKey: .media) }
        if !availableMediaIds.isEmpty { try c.encode(availableMediaIds, forKey: .availableMediaIds) }
        try c.encodeIfPresent(decision, forKey: .decision)
    }

    public var updatedAtDate: Date? { RDTimestamp.parse(updatedAt) }
    /// 상세 뷰어에 표시할 첨부 목록(자막과 목록 썸네일 제외; 썸네일만 단독으로 있을 때만 썸네일 포함).
    public var inspectableMedia: [ReviewMedia] { ReviewRules.inspectableMedia(from: media) }
}

// MARK: - 통합 검증 및 승인 차단 규칙(단일 진실 공급원)

extension ReviewRules {
    /// 상세 뷰어·전체 화면 갤러리에 표시할 첨부 목록(자막과 목록 썸네일 제외; 썸네일만 단독으로 있을 때만 포함).
    public static func inspectableMedia(from media: [ReviewMedia]) -> [ReviewMedia] {
        let primary = media.filter { $0.kind != .subtitle && $0.role != .thumbnail }
        return primary.isEmpty ? media.filter { $0.kind != .subtitle } : primary
    }
    /// 파일 이름이 안전한 단일 파일 이름인지 확인한다(경로 구분자·제어 문자 금지).
    public static func isValidMediaName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..", name.utf8.count <= 255 else { return false }
        return !name.unicodeScalars.contains {
            $0 == "/" || $0 == "\\" || CharacterSet.controlCharacters.contains($0)
        }
    }

    /// 웹 번들 시작 경로(`index.html`, `docs/index.html`)가 안전한 상대 경로인지 확인한다.
    public static func isValidEntryPoint(_ path: String) -> Bool {
        guard !path.isEmpty, path.utf8.count <= 255, !path.hasPrefix("/"), !path.contains("\\"), !hasControl(path) else {
            return false
        }
        let comps = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !comps.isEmpty, comps.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return false }
        let ext = (path as NSString).pathExtension.lowercased()
        return ext == "html" || ext == "htm"
    }

    /// `ReviewItem` 전체 규칙 검사(Mac `ReviewDesk`와 호스트 `RDHostLogic`이 함께 쓴다). 문제가 없으면 nil.
    public static func validateItem(_ item: ReviewItem) -> String? {
        guard isValidReviewID(item.id) else { return String(localized: "검토 id가 올바르지 않습니다.") }
        guard isValidTitle(item.title) else {
            return String(localized: "title은 1~\(String(maxTitleBytes))바이트이고 제어 문자가 없어야 합니다.")
        }
        if let summary = item.summary, !isValidSummary(summary) {
            return String(localized: "summary는 8KiB 이하여야 합니다.")
        }
        if let url = item.reviewUrl, !isValidReviewURL(url) {
            return String(localized: "reviewUrl은 8KiB 이하의 안전한 웹 주소나 앱 딥 링크여야 합니다.")
        }
        if let itemId = item.itemId, !isValidItemID(itemId) {
            return String(localized: "itemId는 영문자·숫자·.·_·:·- 128바이트 이하여야 합니다.")
        }
        if let bot = item.sourceBot, !isValidSourceBot(bot) {
            return String(localized: "sourceBot은 64바이트 이하여야 합니다.")
        }
        if let project = item.project, !project.isValid {
            return String(localized: "project는 id(영문자·숫자·_·- 64바이트 이하)와 name(255바이트 이하)이 있어야 합니다.")
        }
        guard item.revision >= 1 else { return String(localized: "revision은 1 이상이어야 합니다.") }
        guard isValidMetadata(item.metadata) else {
            return String(localized: "metadata는 \(String(maxMetadata))개까지, key는 64바이트, value는 1KiB 이하여야 합니다.")
        }
        guard item.media.count <= maxMedia else {
            return String(localized: "미디어는 \(String(maxMedia))개까지 붙일 수 있습니다.")
        }
        guard Set(item.media.map(\.id)).count == item.media.count else {
            return String(localized: "미디어 id가 겹칩니다.")
        }

        let playableIDs = Set(item.media.filter { $0.kind == .video || $0.kind == .audio }.map(\.id))
        let allMediaIDs = Set(item.media.map(\.id))
        var total: Int64 = 0
        for media in item.media {
            guard isValidMediaID(media.id), isValidMediaName(media.name) else {
                return String(localized: "미디어 id나 이름이 올바르지 않습니다.")
            }
            if let problem = validateMediaDescriptor(media, playableIDs: playableIDs) {
                return problem
            }
            total += media.size
        }
        guard total <= maxTotalMediaBytes else {
            return String(localized: "미디어는 모두 합쳐 8GiB 이하여야 합니다.")
        }
        if let problem = validateChecklistDefinitions(item.checklist, mediaIDs: allMediaIDs) { return problem }
        if let problem = validateOptionGroups(item.optionGroups, mediaIDs: allMediaIDs) { return problem }
        if item.revisions.count > maxRevisions {
            return String(localized: "보관하는 이전 수정본은 \(String(maxRevisions))개까지입니다.")
        }

        let hasInspectableMedia = item.media.contains(where: { $0.kind != .subtitle })
        guard item.reviewUrl != nil || hasInspectableMedia else {
            return String(localized: "reviewUrl이나 첨부 파일이 하나 이상 있어야 합니다(자막만 단독으로 둘 수 없습니다).")
        }
        return nil
    }

    private static func validateMediaDescriptor(_ media: ReviewMedia, playableIDs: Set<String>) -> String? {
        if media.kind == .webBundle {
            let ext = (media.name as NSString).pathExtension.lowercased()
            if let entry = media.entryPoint {
                guard ext == "zip", isValidEntryPoint(entry) else {
                    return String(localized: "웹 번들 폴더 아카이브는 .zip과 올바른 시작 HTML 경로가 필요합니다: \(media.name)")
                }
            } else {
                guard ext == "html" || ext == "htm" else {
                    return String(localized: "단일 웹 문서는 .html 또는 .htm이어야 합니다: \(media.name)")
                }
            }
        } else if media.entryPoint != nil {
            return String(localized: "entryPoint는 웹 번들에서만 쓸 수 있습니다.")
        } else {
            guard let expected = mediaType(forName: media.name, allowGeneric: true), expected.kind == media.kind else {
                return String(localized: "미디어 종류와 파일 확장자가 맞지 않습니다: \(media.name)")
            }
        }

        if let label = media.label, !isValidLabel(label) {
            return String(localized: "label은 64바이트 이하여야 합니다.")
        }
        guard media.size >= 0, media.size <= maxMediaBytes else {
            return String(localized: "첨부 파일 하나는 4GiB 이하여야 합니다: \(media.name)")
        }
        if media.role == .thumbnail {
            guard media.kind == .image else { return String(localized: "thumbnail은 이미지여야 합니다: \(media.name)") }
            guard media.size <= maxThumbnailBytes else { return String(localized: "thumbnail은 5MiB 이하여야 합니다: \(media.name)") }
        }
        if media.kind == .subtitle && media.size > maxSubtitleBytes {
            return String(localized: "자막은 2MiB 이하여야 합니다: \(media.name)")
        }
        if let target = media.forMedia {
            guard media.kind == .subtitle, playableIDs.contains(target) else {
                return String(localized: "forMedia는 자막이 붙는 동영상·오디오의 미디어 id여야 합니다: \(target)")
            }
        }
        return nil
    }

    private static func validateChecklistDefinitions(_ items: [ReviewChecklistItem], mediaIDs: Set<String>) -> String? {
        guard items.count <= maxChecklistItems else {
            return String(localized: "체크리스트는 \(String(maxChecklistItems))개까지 둘 수 있습니다.")
        }
        guard Set(items.map(\.id)).count == items.count else {
            return String(localized: "체크리스트 항목 id가 겹칩니다.")
        }
        for item in items {
            guard isValidMediaID(item.id) || isValidItemID(item.id) else {
                return String(localized: "체크리스트 항목 id가 올바르지 않습니다: \(item.id)")
            }
            guard !item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  item.title.utf8.count <= maxTitleBytes, !hasControl(item.title) else {
                return String(localized: "체크리스트 제목이 비었거나 너무 깁니다.")
            }
            if let detail = item.detail, detail.utf8.count > 1024 || hasControl(detail, allowNewlines: true) {
                return String(localized: "체크리스트 설명이 너무 깁니다.")
            }
            if let mediaId = item.mediaId, !mediaIDs.contains(mediaId) {
                return String(localized: "체크리스트가 가리키는 첨부 id가 없습니다: \(mediaId)")
            }
        }
        return nil
    }

    private static func validateOptionGroups(_ groups: [ReviewOptionGroup], mediaIDs: Set<String>) -> String? {
        guard groups.count <= maxOptionGroups else {
            return String(localized: "선택 그룹은 \(String(maxOptionGroups))개까지 둘 수 있습니다.")
        }
        guard Set(groups.map(\.id)).count == groups.count else {
            return String(localized: "선택 그룹 id가 겹칩니다.")
        }
        for group in groups {
            guard isValidItemID(group.id),
                  !group.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  group.title.utf8.count <= maxTitleBytes, !hasControl(group.title) else {
                return String(localized: "선택 그룹 id나 제목이 올바르지 않습니다.")
            }
            guard (2...maxOptionsPerGroup).contains(group.options.count) else {
                return String(localized: "선택 그룹에는 후보가 2~\(String(maxOptionsPerGroup))개 있어야 합니다: \(group.title)")
            }
            guard group.maxSelections >= 1 && group.maxSelections <= group.options.count else {
                return String(localized: "선택 가능 수가 올바르지 않습니다: \(group.title)")
            }
            guard Set(group.options.map(\.id)).count == group.options.count else {
                return String(localized: "후보 id가 겹칩니다: \(group.title)")
            }
            for option in group.options {
                guard isValidItemID(option.id),
                      !option.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      option.label.utf8.count <= maxTitleBytes, !hasControl(option.label) else {
                    return String(localized: "후보 이름이 올바르지 않습니다.")
                }
                if let desc = option.description, desc.utf8.count > 1024 || hasControl(desc, allowNewlines: true) {
                    return String(localized: "후보 설명이 너무 깁니다.")
                }
                if let mediaId = option.mediaId, !mediaIDs.contains(mediaId) {
                    return String(localized: "후보가 가리키는 첨부 id가 없습니다: \(mediaId)")
                }
            }
        }
        return nil
    }

    /// 구조화된 초안·결정 필드 검사. 문제가 없으면 nil.
    public static func validateStructuredFeedback(
        note: String,
        checklist: [ReviewChecklistResult],
        annotations: [ReviewAnnotation],
        mediaDecisions: [ReviewMediaDecision],
        selections: [String: [String]],
        for item: ReviewItem
    ) -> String? {
        guard isValidNote(note) else { return String(localized: "note는 4000바이트 이하여야 합니다.") }

        let checkIDs = Set(item.checklist.map(\.id))
        guard Set(checklist.map(\.id)).count == checklist.count else {
            return String(localized: "체크리스트 응답 id가 겹칩니다.")
        }
        for entry in checklist {
            guard checkIDs.contains(entry.id) else { return String(localized: "없는 체크리스트 항목입니다: \(entry.id)") }
            if let entryNote = entry.note, (entryNote.utf8.count > maxChecklistNoteBytes || hasControl(entryNote, allowNewlines: true)) {
                return String(localized: "체크리스트 메모가 너무 깁니다.")
            }
        }

        let mediaIDs = Set(item.media.map(\.id))
        guard annotations.count <= maxAnnotations else {
            return String(localized: "세부 코멘트는 \(String(maxAnnotations))개까지 남길 수 있습니다.")
        }
        guard Set(annotations.map(\.id)).count == annotations.count else {
            return String(localized: "세부 코멘트 id가 겹칩니다.")
        }
        for ann in annotations {
            guard isValidItemID(ann.id) else { return String(localized: "세부 코멘트 id가 올바르지 않습니다.") }
            if let mid = ann.mediaId, !mediaIDs.contains(mid) {
                return String(localized: "코멘트가 가리키는 첨부가 없습니다: \(mid)")
            }
            let body = ann.body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty, ann.body.utf8.count <= maxAnnotationBodyBytes, !hasControl(ann.body, allowNewlines: true) else {
                return String(localized: "세부 코멘트 내용은 1~\(String(maxAnnotationBodyBytes))바이트여야 합니다.")
            }
            if let anchorProblem = validateAnchor(ann.anchor, hasMediaID: ann.mediaId != nil) { return anchorProblem }
        }

        guard Set(mediaDecisions.map(\.mediaId)).count == mediaDecisions.count else {
            return String(localized: "첨부 판정이 겹칩니다.")
        }
        for md in mediaDecisions {
            guard mediaIDs.contains(md.mediaId) else { return String(localized: "없는 첨부입니다: \(md.mediaId)") }
            if let mdNote = md.note, (mdNote.utf8.count > maxMediaNoteBytes || hasControl(mdNote, allowNewlines: true)) {
                return String(localized: "첨부 판정 메모가 너무 깁니다.")
            }
        }

        let groupMap = Dictionary(uniqueKeysWithValues: item.optionGroups.map { ($0.id, $0) })
        for (groupID, chosen) in selections {
            guard let group = groupMap[groupID] else { return String(localized: "없는 선택 그룹입니다: \(groupID)") }
            guard Set(chosen).count == chosen.count else { return String(localized: "같은 후보를 중복 선택했습니다.") }
            guard chosen.count <= group.maxSelections else {
                return String(localized: "선택 가능 수를 넘었습니다: \(group.title)")
            }
            let validOptionIDs = Set(group.options.map(\.id))
            for optionID in chosen where !validOptionIDs.contains(optionID) {
                return String(localized: "없는 후보입니다: \(optionID)")
            }
        }
        return nil
    }

    private static func validateAnchor(_ anchor: ReviewAnchor, hasMediaID: Bool) -> String? {
        switch anchor.kind {
        case .general:
            return nil
        case .media:
            return hasMediaID ? nil : String(localized: "첨부 코멘트에는 mediaId가 필요합니다.")
        case .timecode:
            guard hasMediaID, let sec = anchor.seconds, sec.isFinite, sec >= 0 else {
                return String(localized: "타임코드 코멘트는 0 이상의 초와 첨부가 필요합니다.")
            }
            return nil
        case .line:
            guard hasMediaID, let start = anchor.lineStart, start >= 1 else {
                return String(localized: "줄 코멘트는 1 이상의 줄 번호와 첨부가 필요합니다.")
            }
            if let end = anchor.lineEnd, end < start {
                return String(localized: "끝 줄 번호는 시작 줄 이상이어야 합니다.")
            }
            return nil
        case .page:
            guard hasMediaID, let page = anchor.page, page >= 1 else {
                return String(localized: "쪽 코멘트는 1 이상의 쪽 번호와 첨부가 필요합니다.")
            }
            return nil
        case .point:
            guard hasMediaID, let x = anchor.x, let y = anchor.y,
                  x.isFinite, y.isFinite, (0.0...1.0).contains(x), (0.0...1.0).contains(y) else {
                return String(localized: "좌표 코멘트는 0~1 범위의 x, y와 첨부가 필요합니다.")
            }
            return nil
        }
    }

    public static func validateDraft(_ request: ReviewDraftRequest, for item: ReviewItem) -> String? {
        validateStructuredFeedback(
            note: request.note.trimmingCharacters(in: .whitespacesAndNewlines),
            checklist: request.checklist,
            annotations: request.annotations,
            mediaDecisions: request.mediaDecisions,
            selections: request.selections,
            for: item
        )
    }

    /// 요청에 구조화된 값이 없을 때(예: 잠금 화면 알림 승인) 현재 초안과 합친 유효 결과를 돌려준다.
    public static func resolvedFeedback(
        for request: ReviewDecisionRequest,
        item: ReviewItem
    ) -> (
        note: String,
        checklist: [ReviewChecklistResult],
        annotations: [ReviewAnnotation],
        mediaDecisions: [ReviewMediaDecision],
        selections: [String: [String]]
    ) {
        let draft = (item.draft?.revision == item.revision) ? item.draft : nil
        let note = request.note.trimmingCharacters(in: .whitespacesAndNewlines)
        let checklist = request.checklist ?? draft?.checklist ?? []
        let annotations = request.annotations ?? draft?.annotations ?? []
        let mediaDecisions = request.mediaDecisions ?? draft?.mediaDecisions ?? []
        let selections = request.selections ?? draft?.selections ?? [:]
        return (note, checklist, annotations, mediaDecisions, selections)
    }

    /// 전체 `승인`을 막는 사유 목록. 비어 있으면 승인할 수 있다.
    public static func approvalBlockers(
        for item: ReviewItem,
        checklist: [ReviewChecklistResult],
        mediaDecisions: [ReviewMediaDecision],
        selections: [String: [String]]
    ) -> [String] {
        var blockers: [String] = []
        let checkStates = Dictionary(uniqueKeysWithValues: checklist.map { ($0.id, $0.state) })
        for entry in item.checklist where entry.required {
            if checkStates[entry.id] != .passed {
                blockers.append(String(localized: "필수 체크 미완료: \(entry.title)"))
            }
        }
        for group in item.optionGroups where group.required {
            let chosen = selections[group.id] ?? []
            if chosen.isEmpty {
                blockers.append(String(localized: "필수 후보 미선택: \(group.title)"))
            }
        }
        let mediaByID = Dictionary(uniqueKeysWithValues: item.media.map { ($0.id, $0) })
        for md in mediaDecisions where md.verdict == .revise {
            let name = mediaByID[md.mediaId]?.displayName ?? md.mediaId
            blockers.append(String(localized: "수정 요청된 첨부가 있습니다: \(name)"))
        }
        return blockers
    }

    /// `수정 요청`을 제출할 수 있는지(일반 메모, 코멘트, 실패한 체크, 첨부별 수정 요청 중 하나 이상 존재).
    public static func canRevise(
        note: String,
        annotations: [ReviewAnnotation],
        checklist: [ReviewChecklistResult],
        mediaDecisions: [ReviewMediaDecision],
        item: ReviewItem
    ) -> Bool {
        if !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        if !annotations.isEmpty { return true }
        if checklist.contains(where: { $0.state == .failed }) { return true }
        if mediaDecisions.contains(where: { $0.verdict == .revise }) { return true }
        if item.checklist.contains(where: { $0.source == .system && $0.autoStatus == .fail }) { return true }
        return false
    }

    /// `POST /v1/reviews/{id}/decision` 및 Mac 로컬 결정의 최종 규칙 검사.
    public static func validateDecision(
        _ request: ReviewDecisionRequest,
        for item: ReviewItem
    ) -> (code: String, message: String)? {
        let resolved = resolvedFeedback(for: request, item: item)
        if let problem = validateStructuredFeedback(
            note: resolved.note,
            checklist: resolved.checklist,
            annotations: resolved.annotations,
            mediaDecisions: resolved.mediaDecisions,
            selections: resolved.selections,
            for: item
        ) {
            return ("bad_request", problem)
        }
        if !isValidDecisionID(request.decisionId) {
            return ("bad_request", String(localized: "decisionId는 영문자·숫자·- 64바이트 이하여야 합니다."))
        }
        switch request.decision {
        case .approve:
            let blockers = approvalBlockers(
                for: item,
                checklist: resolved.checklist,
                mediaDecisions: resolved.mediaDecisions,
                selections: resolved.selections
            )
            if !blockers.isEmpty {
                return ("verification_incomplete", blockers.joined(separator: "\n"))
            }
        case .revise:
            if !canRevise(
                note: resolved.note,
                annotations: resolved.annotations,
                checklist: resolved.checklist,
                mediaDecisions: resolved.mediaDecisions,
                item: item
            ) {
                return ("bad_request", String(localized: "수정 요청에는 메모, 세부 코멘트, 실패한 검증 또는 첨부 수정 표시가 필요합니다."))
            }
        case .hold:
            break
        }
        return nil
    }
}
