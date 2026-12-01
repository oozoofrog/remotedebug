import CryptoKit
import Foundation
import RDModels

// 새 빌드·파일 알림(docs/protocol-addenda.md P): 기기 토큰 등록 기록, 등록 판단, 알림을 눌렀을 때 갈 곳.

/// 마지막으로 Mac에 등록하는 데 성공한 값. 지금 토큰이 등록한 것과 같은지 비교만 하므로 토큰 대신 SHA-256을 둔다.
public struct PushRecord: Codable, Hashable, Sendable {
    public var hostId: String
    /// 기기 토큰의 SHA-256(소문자 16진수).
    public var tokenHash: String
    public var bundleId: String

    public init(hostId: String, token: String, bundleId: String) {
        self.hostId = hostId
        self.tokenHash = Self.hash(token)
        self.bundleId = bundleId
    }

    /// 이 기록이 `token`을 등록한 것인가.
    public func matches(token: String) -> Bool {
        tokenHash == Self.hash(token)
    }

    static func hash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// 알림 스위치와 등록 기록을 둔다. RemoteDebug 앱 전용이다(업데이트 앱과 함께 쓰는 공용 설정에 두지 않는다).
@MainActor
public protocol PushSettingsStoring: AnyObject {
    var enabled: Bool { get set }
    var record: PushRecord? { get set }
    /// 이 Mac(hostId)에 등록을 보낸 적이 있어, 스위치를 끄면 Mac이 지웠다고 확인할 때까지 지우기를 보내야 한다.
    /// 등록 응답을 잃어 `record`가 없어도 Mac에는 토큰이 있을 수 있다.
    var pendingRemoval: String? { get set }
}

/// `UserDefaults`에 둔다. 기기 토큰은 저장하지 않는다(기록에는 SHA-256만 둔다).
/// 예전 형식(토큰을 그대로 둔 기록)은 읽지 않는다. 다음 연결에서 다시 등록한다.
@MainActor
public final class UserDefaultsPushSettingsStore: PushSettingsStoring {
    public static let enabledKey = "RemoteDebug.push.enabled"
    public static let recordKey = "RemoteDebug.push.record"
    public static let pendingRemovalKey = "RemoteDebug.push.pendingRemoval"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var enabled: Bool {
        get { defaults.bool(forKey: Self.enabledKey) }
        set { defaults.set(newValue, forKey: Self.enabledKey) }
    }

    public var record: PushRecord? {
        get { defaults.data(forKey: Self.recordKey).flatMap { try? JSONDecoder().decode(PushRecord.self, from: $0) } }
        set {
            if let newValue, let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: Self.recordKey)
            } else {
                defaults.removeObject(forKey: Self.recordKey)
            }
        }
    }

    public var pendingRemoval: String? {
        get { defaults.string(forKey: Self.pendingRemovalKey) }
        set {
            if let newValue { defaults.set(newValue, forKey: Self.pendingRemovalKey) } else { defaults.removeObject(forKey: Self.pendingRemovalKey) }
        }
    }
}

@MainActor
public final class InMemoryPushSettingsStore: PushSettingsStoring {
    public var enabled: Bool
    public var record: PushRecord?
    public var pendingRemoval: String?

    public init(enabled: Bool = false, record: PushRecord? = nil, pendingRemoval: String? = nil) {
        self.enabled = enabled
        self.record = record
        self.pendingRemoval = pendingRemoval ?? record?.hostId
    }
}

/// `ClientModel`에 알림 등록을 켤 때 넘긴다. 넘기지 않으면(업데이트 앱) 등록하지 않는다.
public struct PushSetup {
    public var store: any PushSettingsStoring
    /// APNs 주제(이 앱의 번들 ID).
    public var bundleId: String

    public init(store: any PushSettingsStoring, bundleId: String) {
        self.store = store
        self.bundleId = bundleId
    }
}

/// 설정 화면에 보이는 등록 상태.
public enum PushStatus: Equatable, Sendable {
    /// 스위치가 꺼져 있다.
    case off
    /// 지금 Mac에 이 토큰이 등록돼 있다.
    case registered
    /// 아직 등록하지 못했다. 다음에 Mac에 연결되면 등록한다.
    case pending
    /// Mac 앱이 알림 등록을 모른다(이전 버전).
    case unsupported

    public var label: String {
        switch self {
        case .off: String(localized: "꺼짐")
        case .registered: String(localized: "Mac에 등록됨")
        case .pending: String(localized: "연결되면 등록")
        case .unsupported: String(localized: "이 Mac은 알림을 지원하지 않음")
        }
    }
}

/// 지금 Mac에 등록하거나 지워야 하는지 정한다. 부작용이 없다.
public enum PushRegistrationPolicy {
    public enum Action: Equatable, Sendable {
        case none
        /// 이 값으로 등록한다.
        case register(PushRecord)
        /// 지금 Mac에서 지운다(스위치를 껐다).
        case remove
        /// 기록만 지운다(다른 Mac의 기록이거나 이 Mac이 알림을 모른다).
        case forget
    }

    /// - `enabled`: 알림 스위치.
    /// - `token`: 이번 실행에서 iOS에게 받은 기기 토큰. 아직 없으면 `nil`.
    /// - `hostId`: 페어링한 Mac. 없으면 아무것도 하지 않는다.
    /// - `record`: 마지막으로 등록에 성공한 값.
    /// - `pendingRemoval`: 등록을 보낸 적이 있어(결과를 모를 수 있다) 끄면 지워야 하는 Mac.
    /// - `confirmedThisRun`: 이번 앱 실행에서 지금 값으로 등록을 확인했는가.
    /// - `unsupported`: 이번 실행에서 이 Mac이 `404 not_found`를 주었다.
    public static func action(
        enabled: Bool, token: String?, bundleId: String, hostId: String?,
        record: PushRecord?, pendingRemoval: String? = nil, confirmedThisRun: Bool, unsupported: Bool
    ) -> Action {
        guard let hostId else { return .none }
        guard enabled else {
            // 기록과 지울 표시가 서로 다른 Mac을 가리킬 수 있다(Mac을 바꾼 뒤 등록 응답을 잃었다). 어느 쪽이든 지금 Mac이면 지운다.
            guard record != nil || pendingRemoval != nil else { return .none }
            let onThisHost = record?.hostId == hostId || pendingRemoval == hostId
            return onThisHost && !unsupported ? .remove : .forget
        }
        guard !unsupported, let token, !token.isEmpty, !bundleId.isEmpty else { return .none }
        let wanted = PushRecord(hostId: hostId, token: token, bundleId: bundleId)
        return record != wanted || !confirmedThisRun ? .register(wanted) : .none
    }
}

/// 알림을 눌렀을 때 갈 탭. 페이로드의 `rd.kind`로 정한다(docs/protocol-addenda.md P).
public enum PushTarget: Equatable, Sendable {
    case builds
    case files
    /// 검토 탭(addenda U.7).
    case reviews
    /// 탭을 바꾸지 않는다(시험 알림, 모르는 종류, `rd` 없음).
    case unchanged

    public init(kind: String?) {
        switch kind {
        case "build": self = .builds
        case "resource": self = .files
        case "review": self = .reviews
        default: self = .unchanged
        }
    }

    /// 알림의 `userInfo`에서 읽는다. 모양이 틀려도 `.unchanged`.
    public init(userInfo: [AnyHashable: Any]) {
        let rd = userInfo["rd"] as? [AnyHashable: Any]
        self.init(kind: rd?["kind"] as? String)
    }
}

/// 알림에 다는 동작 버튼의 식별자. 분류(`PushCategory`)마다 앱이 등록한다.
public enum PushActionID: String, Sendable, CaseIterable {
    /// 빌드를 바로 설치한다.
    case install = "rd.install"
    /// 링크를 바로 연다.
    case openLink = "rd.open"
    /// 파일을 바로 받는다.
    case download = "rd.download"
    /// 목록으로만 간다(알림 본문을 누른 것과 같다).
    case show = "rd.show"
    /// 검토 항목을 연다(앱을 앞으로).
    case reviewOpen = "rd.review.open"
    /// 검토를 승인한다(잠금을 푼 뒤 백그라운드에서).
    case reviewApprove = "rd.review.approve"
    /// 검토를 보류한다(잠금을 푼 뒤 백그라운드에서).
    case reviewHold = "rd.review.hold"
}

/// 알림이나 그 동작 버튼을 눌러 할 일.
public struct PushOpen: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case show, install, openLink, download
        /// 검토 상세를 연다.
        case reviewOpen
        /// 백그라운드에서 승인·보류를 보낸다(addenda U.7).
        case approve, hold

        /// 앱을 열지 않고 백그라운드에서 처리하는 동작.
        public var isBackgroundDecision: Bool { self == .approve || self == .hold }
    }

    public var target: PushTarget
    public var action: Action
    /// 빌드 id, 리소스 id 또는 검토 id(`rd.id`).
    public var id: String?
    /// 검토 알림의 수정본 번호(`rd.rev`). 없으면 nil.
    public var revision: Int?

    public init(target: PushTarget, action: Action = .show, id: String? = nil, revision: Int? = nil) {
        self.target = target
        self.action = action
        self.id = id
        self.revision = revision
    }

    /// 알림의 `userInfo`와 누른 동작으로 정한다. 종류와 맞지 않는 동작, `id` 없는 알림, 모르는 동작은 목록으로만 간다.
    public init(userInfo: [AnyHashable: Any], actionIdentifier: String) {
        let rd = userInfo["rd"] as? [AnyHashable: Any]
        target = PushTarget(kind: rd?["kind"] as? String)
        id = (rd?["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        revision = (rd?["rev"] as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0.intValue }.flatMap { $0 >= 1 ? $0 : nil }
        let tapped = actionIdentifier == "com.apple.UNNotificationDefaultActionIdentifier"
        switch (PushActionID(rawValue: actionIdentifier), target) {
        case (.install, .builds) where id != nil: action = .install
        case (.openLink, .files) where id != nil: action = .openLink
        case (.download, .files) where id != nil: action = .download
        case (.reviewOpen, .reviews) where id != nil: action = .reviewOpen
        case (.reviewApprove, .reviews) where id != nil: action = .approve
        case (.reviewHold, .reviews) where id != nil: action = .hold
        // 검토 알림 본문을 누르면 그 항목을 연다.
        case (nil, .reviews) where id != nil && tapped: action = .reviewOpen
        default: action = .show
        }
    }
}

/// 목록을 새로 받은 뒤 화면이 이어서 할 일.
public enum PushFollowUp: Equatable, Sendable {
    case none
    case install(BuildDescriptor)
    case openLink(URL)
    case download(ResourceDescriptor)
    /// 검토 상세를 연다(검토 id).
    case openReview(String)
}

extension String {
    /// 진단 로그에 남기는 토큰 앞부분(8자).
    var pushTokenPrefix: String { String(prefix(8)) + "…" }
}
