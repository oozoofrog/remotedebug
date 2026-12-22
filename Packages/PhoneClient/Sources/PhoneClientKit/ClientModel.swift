import Foundation
import Observation
import RDModels
import RDPackaging

public enum PairDecisionOutcome: Sendable, Equatable {
    case decided
    case ignored
    case failed(String)
}

/// 설치 전송 진행(`InstallState.transferring`).
public struct InstallProgress: Equatable, Sendable {
    /// Mac이 지금까지 보낸 서로 다른 IPA 바이트 수(`size`를 넘지 않는다, docs/protocol-addenda.md C.2).
    public var bytesServed: Int64
    /// IPA 크기(바이트). 모르면 0.
    public var size: Int64

    public init(bytesServed: Int64, size: Int64) {
        self.bytesServed = bytesServed
        self.size = size
    }

    /// 0...1 진행률. 크기를 모르면 `nil`.
    public var fraction: Double? {
        guard size > 0 else { return nil }
        return min(1, max(0, Double(bytesServed) / Double(size)))
    }
}

/// 빌드 하나의 설치 진행 상태.
public enum InstallState: Equatable, Sendable {
    /// 설치 세션을 만드는 중(Mac이 IPA를 다시 확인하느라 최대 1분쯤 걸릴 수 있다).
    case preparing
    /// 설치 창을 열었고 iOS 설치기가 받기 시작하기 전.
    case waitingForInstaller
    /// iOS 설치기가 매니페스트·IPA를 받는 중.
    case transferring(bytesServed: Int64, size: Int64)
    /// Mac이 USB 케이블로 이 iPhone에 설치하는 중(docs/protocol-addenda.md R).
    case installingOverCable
    /// Mac이 USB 케이블로 설치를 마쳤다. 앱은 이미 홈 화면에 있다.
    case installedOverCable
    /// Mac이 IPA를 끝까지 보냈다. iOS가 실제로 설치를 마쳤는지는 알 수 없다(홈 화면에서 진행된다).
    case completed
    /// 설치 세션이 만료되었다. 다시 설치하면 새 세션을 연다.
    case expired
    case failed(message: String)

    /// 앱이 실행되지 않을 때 보여 줄 개발자 모드 안내.
    public static let developerModeHint =
        String(localized: "앱이 실행되지 않으면 설정 > 개인정보 보호 및 보안 > 개발자 모드가 켜져 있는지 확인하세요.")
    public static let completedMessage =
        String(localized: "Mac이 빌드를 모두 보냈습니다. 설치 진행은 홈 화면의 앱 아이콘에서 확인하세요. \(developerModeHint)")
    public static let expiredMessage = String(localized: "설치 세션이 만료되었습니다. 다시 설치하세요.")
    public static let installedOverCableMessage =
        String(localized: "Mac이 USB 케이블로 설치를 마쳤습니다. 홈 화면에서 앱을 여세요. \(developerModeHint)")

    public var isInProgress: Bool {
        switch self {
        case .preparing, .waitingForInstaller, .transferring, .installingOverCable: true
        case .completed, .installedOverCable, .expired, .failed: false
        }
    }

    /// 전송 중일 때의 진행. 그 밖에는 `nil`.
    public var progress: InstallProgress? {
        guard case let .transferring(served, size) = self else { return nil }
        return InstallProgress(bytesServed: served, size: size)
    }

    /// 0...1 진행률. 전송 중이 아니거나 크기를 모르면 `nil`.
    public var fraction: Double? { progress?.fraction }

    /// 개발자 모드 안내를 함께 보여 줄 상태인지(`completed`).
    public var showsDeveloperModeHint: Bool { self == .completed || self == .installedOverCable }

    /// 화면에 보여 줄 안내(완료·만료·실패일 때).
    public var message: String? {
        switch self {
        case .completed: Self.completedMessage
        case .installedOverCable: Self.installedOverCableMessage
        case .expired: Self.expiredMessage
        case .failed(let message): message
        default: nil
        }
    }
}

/// iPhone 앱의 상태와 동작. UI는 이 값을 그리고 의도 메서드만 부른다.
///
/// 화면 상태와 읽을 값:
/// - 페어링 안 됨: `phase == .unpaired`.
/// - Mac에 연결하는 중(짝 맺기와 마무리): `phase == .requestingPairing`.
/// - Mac 승인 대기: `phase == .waitingApproval(deviceName:)`. Mac 화면의 숫자와 견줄 `confirmationCode`,
///   남은 시간은 `pairingExpiresAt`. 취소는 `cancelPairing()`.
/// - VPN이 켜지면 이어 할 페어링: `queuedPairing`(취소는 `cancelPairing()`).
/// - 시작하기 전에 사용자에게 물을 페어링(열린 링크, 다른 Mac으로 바꿈): `pendingConfirmation`
///   (`confirmPending()` / `dismissPending()`).
/// - VPN: `tunnel`(`.off`, `.connecting`, `.disconnecting`, `.needsLogin(authURL:)`, `.failed`, `.connected`). 동작이 VPN 때문에 멈췄으면 `needsTunnel`.
/// - 빌드 목록: `builds`. 한 번이라도 받았으면 `buildsLoadedAt`이 있다(받았는데 비어 있으면 게시된 빌드가 없는 것).
///   새로고침 중이면 `isRefreshing`, 마지막 새로고침이 실패했으면 `refreshError`.
/// - 설치: `installs[buildID]`(`InstallState`). 전송 진행은 `installProgress(for:)`, 끝난 상태 지우기는 `clearInstall(_:)`.
///   설치기를 기다리는 동안 설치 창 다시 열기는 `reopenInstaller(_:)`, 그만두기는 `cancelInstall(_:)`.
/// - 마지막 실패 안내: `lastError`(지우기는 `clearError()`).
/// Mac이 보낸 파일 하나를 받는 상태.
public enum FileDownloadState: Equatable, Sendable {
    case downloading
    case failed(String)
}

/// 받는 중인 파일의 진행.
public struct FileTransferProgress: Equatable, Sendable {
    public var received: Int64
    public var total: Int64
    /// 받기 시작한 시각(속도·남은 시간 계산).
    public var startedAt: Date?

    public init(received: Int64, total: Int64, startedAt: Date? = nil) {
        self.received = received
        self.total = total
        self.startedAt = startedAt
    }

    /// 초당 바이트. 시작한 지 1초가 안 됐으면 nil.
    public func bytesPerSecond(now: Date) -> Double? {
        guard let startedAt, now.timeIntervalSince(startedAt) >= 1, received > 0 else { return nil }
        return Double(received) / now.timeIntervalSince(startedAt)
    }

    /// 남은 시간(초).
    public func remainingSeconds(now: Date) -> Double? {
        guard let speed = bytesPerSecond(now: now), speed > 0 else { return nil }
        return Double(max(0, total - received)) / speed
    }

    public var fraction: Double { total > 0 ? min(1, Double(received) / Double(total)) : 0 }
}

/// 파일 받기의 시작·진행·끝. 앱은 이것으로 라이브 액티비티(Dynamic Island)를 갱신한다.
public struct FileTransferUpdate: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case receiving
        case received
        case failed(String)
        case cancelled
    }

    public var resourceID: String
    public var name: String
    public var progress: FileTransferProgress
    public var phase: Phase
}

/// 진행 알림을 1% 단위로 줄인다(전송 중에는 수천 번 불린다).
final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastStep = -1

    func shouldReport(_ received: Int64, _ total: Int64) -> Bool {
        let step = total > 0 ? Int(Double(received) / Double(total) * 100) : 0
        return lock.withLock {
            guard step != lastStep else { return false }
            lastStep = step
            return true
        }
    }
}

/// 시스템 백그라운드 세션에서 받는 중인 전송을 멈춘다. `key`는 받기를 시작할 때 준 값(파일 id)이다.
public protocol FileTransferCancelling: Sendable {
    func cancel(key: String)
}

extension FileDownloader: FileTransferCancelling {}

@MainActor
@Observable
public final class ClientModel {
    public enum Phase: Equatable, Sendable {
        case unpaired
        case requestingPairing
        /// Mac에서 승인을 기다린다. `deviceName`은 Mac에 표시되는 이 iPhone의 이름.
        case waitingApproval(deviceName: String)
        case paired
    }

    public struct Timing: Sendable {
        /// 짝을 맺은 직후 Mac 정보(`GET /v1/info`)를 받지 못했을 때 다시 묻는 간격(최대 3번 묻는다).
        public var pairingInfoRetryInterval: Duration
        /// 승인 대기 화면에 보이는 남은 시간(Mac의 승인 제한과 같게 둔다).
        public var pairingTimeout: TimeInterval
        public var sessionPollInterval: Duration
        public var sessionTimeout: TimeInterval
        /// 호스트 요청의 제한 시간.
        public var requestTimeouts: HostAPI.Timeouts
        /// 자동으로 켠 VPN이 연결되기를 기다리는 시간과 확인 간격.
        public var autoStartTimeout: TimeInterval
        public var autoStartPollInterval: Duration
        /// 자동으로 켠 VPN을 쓸 일이 없어진 뒤 끄기까지의 시간과 확인 간격.
        public var autoOffDelay: TimeInterval
        public var autoOffCheckInterval: Duration

        public init(
            pairingInfoRetryInterval: Duration = .seconds(1),
            pairingTimeout: TimeInterval = 120,
            sessionPollInterval: Duration = .seconds(1),
            sessionTimeout: TimeInterval = 600,
            requestTimeouts: HostAPI.Timeouts = .standard,
            autoStartTimeout: TimeInterval = 15,
            autoStartPollInterval: Duration = .milliseconds(250),
            autoOffDelay: TimeInterval = 30,
            autoOffCheckInterval: Duration = .seconds(1)
        ) {
            self.pairingInfoRetryInterval = pairingInfoRetryInterval
            self.pairingTimeout = pairingTimeout
            self.sessionPollInterval = sessionPollInterval
            self.sessionTimeout = sessionTimeout
            self.requestTimeouts = requestTimeouts
            self.autoStartTimeout = autoStartTimeout
            self.autoStartPollInterval = autoStartPollInterval
            self.autoOffDelay = autoOffDelay
            self.autoOffCheckInterval = autoOffCheckInterval
        }

        public static let standard = Timing()
    }

    // MARK: 상태

    public private(set) var phase: Phase = .unpaired
    public private(set) var host: PairedHost?
    /// 승인 대기의 마감 시각. 승인 대기가 아니면 `nil`.
    public private(set) var pairingExpiresAt: Date?
    /// 승인 대기 중 Mac 화면의 숫자와 견줄 확인 숫자(6자리). 승인 대기가 아니면 `nil`. 로그·저장에 남기지 않는다.
    public private(set) var confirmationCode: String?
    /// VPN이 연결되면 이어 할 페어링. VPN이 꺼진 채 링크를 열었을 때 생긴다.
    public private(set) var queuedPairing: PairingProposal?
    /// 사용자가 확인해야 시작하는 페어링: 앱 밖에서 열린 링크, 이미 페어링한 Mac이나 진행 중인 페어링과 다른 Mac.
    public private(set) var pendingConfirmation: PairingConfirmation?
    public private(set) var builds: [BuildDescriptor] = []
    /// Mac에 연결된 프로젝트 목록(`GET /v1/projects`).
    public private(set) var remoteProjects: [RemoteProjectSummary] = []
    /// 빌드 목록을 마지막으로 받은 시각. 아직 받지 못했으면 `nil`.
    public private(set) var buildsLoadedAt: Date?
    /// 마지막 새로고침의 실패 안내. 성공하면 `nil`.
    public private(set) var refreshError: String?
    /// 마지막 새로고침 실패의 오류 코드(`HostAPIError.code`). 성공하거나 코드가 없으면 `nil`.
    public private(set) var refreshErrorCode: String?
    /// 빌드 id → 설치 상태.
    public private(set) var installs: [String: InstallState] = [:]
    public private(set) var tunnel: TunnelState
    /// 마지막 실패 안내(한국어).
    public private(set) var lastError: String?
    public private(set) var isRefreshing = false
    /// 이 iPhone과 같은 Tailscale 계정으로 로그인한 RemoteDebug Mac(docs/protocol-addenda.md W). 이 앱의 VPN이 연결돼 있을 때만 안다.
    /// 페어링 없이 `connect(accountHost:)`로 연결한다.
    public private(set) var accountHosts: [AccountHost] = []
    /// 계정으로 연결하는 중인 Mac의 주소. 아니면 `nil`.
    public private(set) var accountJoiningHost: String?
    public private(set) var pendingPairRequests: [PendingPairingRequest] = []
    /// 이 기기가 페어링한 Mac에서 다른 기기의 페어링을 대리 승인·초대할 수 있는가(docs/protocol-addenda.md V.2).
    /// 페어링한 기기는 모두 할 수 있으므로 Mac이 거절하기 전에는 `true`다. 페어링한 Mac이 없으면 `false`.
    public var canApprovePairing: Bool { host != nil && !pairingApprovalRefused }
    /// 지금 Mac이 대리 승인을 거절했다: 빌드 87 이하 Mac의 기기별 스위치가 꺼져 있거나(`canApprove: false`, 403),
    /// 대리 승인을 모르는 Mac이다(404). Mac이 바뀌면 다시 `false`로 돌아간다.
    private var pairingApprovalRefused = false
    public private(set) var decidingPairRequestID: String?
    public private(set) var isLoadingPairRequests: Bool = false
    public private(set) var pairRequestsError: String?
    /// Mac이 보낸 파일 목록(docs/protocol-addenda.md H). Mac 앱이 이 기능을 모르면 빈 목록.
    public private(set) var resources: [ResourceDescriptor] = []
    /// `resources`를 Mac에서 받은 시각. 저장해 둔 목록을 보이는 중이면 그 목록을 받았던 시각이고, 받은 적이 없으면 `nil`.
    public private(set) var resourcesLoadedAt: Date?
    /// `resources`가 이번 실행에서 받은 것이 아니라 저장해 둔 목록이다(아직 Mac에 닿지 못했다).
    public private(set) var resourcesFromCache = false
    /// 파일 탭에 보일 실패 안내(목록 받기, 지우기, 알림으로 연 항목 찾기). 다음에 성공하거나 사용자가 닫으면 `nil`.
    public private(set) var filesError: String?
    /// Mac의 에이전트 요청 상태(docs/protocol-addenda.md K). 아직 받지 못했으면 `nil`.
    public private(set) var agentBoard: AgentBoard?
    /// 에이전트 상태를 받지 못했거나 요청을 보내지 못한 이유.
    public private(set) var agentError: String?
    /// 검토 요청(docs/protocol-addenda.md U). 열린 것(대기, 보류)부터.
    public private(set) var reviews: [ReviewItem] = []
    /// 페어링한 Mac이 `GET /v1/reviews`에 200으로 답한 적이 있다. 이때만 검토 탭을 보인다.
    public private(set) var reviewsSupported = false
    /// 검토 목록을 받지 못한 이유.
    public private(set) var reviewError: String?
    /// Mac에 닿지 못해 이 iPhone에 둔 답.
    public private(set) var pendingReviewDecisions: [PendingReviewDecision] = []
    /// 다시 보낸 답을 Mac이 받지 않은 이유(검토 id → 안내).
    public private(set) var reviewOutboxFailures: [String: String] = [:]
    /// Mac과 동기화 대기 중인 작성 중 초안.
    public private(set) var pendingReviewDrafts: [PendingReviewDraft] = []
    /// 대기 중 초안 동기화 실패 안내(검토 id → 안내).
    public private(set) var reviewDraftFailures: [String: String] = [:]
    /// 검토 미디어 받기(`ReviewMediaState.key`).
    public private(set) var reviewMedia: [String: ReviewMediaState] = [:]
    /// 이 iPhone에 받아 둔 파일.
    public private(set) var receivedFiles: [ReceivedFile] = []
    /// 받는 중이거나 받지 못한 파일(`ResourceDescriptor.id` 기준).
    public private(set) var fileDownloads: [String: FileDownloadState] = [:]
    /// 받는 중인 파일의 진행(1% 단위로 갱신).
    public private(set) var fileProgress: [String: FileTransferProgress] = [:]
    /// 파일 받기의 시작·진행·끝을 알린다. 앱이 라이브 액티비티를 갱신한다.
    @ObservationIgnored public var onFileTransfer: (@MainActor (FileTransferUpdate) -> Void)?
    /// 마지막 동작이 VPN이 연결되지 않아 멈췄다. VPN이 연결되면 멈춘 페어링·새로고침을 이어 간다.
    public private(set) var needsTunnel = false
    /// Mac이 필요한 동작 때문에 앱이 VPN을 켜고 연결을 기다리는 중이다. 화면은 "VPN 켜는 중…"을 보여 준다.
    public private(set) var isAutoStartingVPN = false
    /// 지금 VPN은 앱이 자동으로 켠 것이다. 쓸 일이 없어지면 `Timing.autoOffDelay` 뒤에 끈다.
    /// 사용자가 켜거나 끈 VPN, 다른 앱의 VPN에는 `false`다.
    public private(set) var vpnAutoStarted = false
    /// Mac에 VPN 없이 직접 연결해 쓰고 있으면 그 길(같은 네트워크, USB 케이블). docs/protocol-addenda.md O, R.
    public private(set) var directLink: DirectLinkKind?
    /// 같은 네트워크나 USB 케이블로 Mac에 VPN 없이 직접 연결해 쓰고 있다.
    public var isDirectConnected: Bool { directLink != nil }
    /// 진단 로그. 화면과 앱(시작·VPN)도 여기에 남긴다.
    public let logBook: DeviceLogBook
    public let crashBook: CrashBook
    public private(set) var isSendingCrashes = false
    public private(set) var crashSendError: String?
    /// 로그를 보내는 중.
    public private(set) var isSendingLogs = false
    /// 마지막으로 로그를 모두 보낸 시각.
    public private(set) var logsSentAt: Date?
    /// 마지막 로그 보내기의 실패 안내. 성공하면 `nil`.
    public private(set) var logSendError: String?
    /// 페어링 링크에 Tailscale 키가 있을 때 그 키로 VPN을 켜는 동작. 앱이 연결한다(키를 저장하지 않는다).
    @ObservationIgnored public var connectWithAuthKey: (@MainActor (String) async -> Void)?
    /// 새 빌드·파일 알림 스위치. 알림을 쓰지 않는 앱(`push` 없이 만든 모델)은 항상 `false`.
    public private(set) var pushEnabled = false
    /// 이번 실행에서 iOS에게 받은 기기 토큰(소문자 16진수). 아직 받지 못했으면 `nil`.
    public private(set) var pushToken: String?
    /// 마지막으로 Mac에 등록하는 데 성공한 값(저장소와 같다).
    public private(set) var pushRecord: PushRecord?
    /// 이번 실행에서 알림 등록을 모른다고 답한 Mac(`404 not_found`). 다음 실행 전까지 다시 시도하지 않는다.
    private var pushUnsupportedHosts: Set<String> = []

    // MARK: 의존성

    public let deviceName: String
    private let client: ClientInfo
    private let transport: any HTTPTransport
    private let store: any PairedHostStoring
    private let opener: any URLOpening
    private let tunnelController: any TunnelControlling
    private let clock: any PollingClock
    private let policy: HostPolicy
    /// 페어링 링크의 연결 도메인 주소(Info.plist `RDPairLinkBase`). nil이면 사용자 지정 스킴 링크만 받는다.
    private let pairingLinkBase: PairingLinkBase?
    private let pairingService: any PairingService
    private let timing: Timing
    private let receivedStore: ReceivedFileStore
    private let resourceSnapshots: any ResourceSnapshotStoring
    private let iconStore: any BuildIconStoring
    /// 시스템 백그라운드 세션의 전송을 멈추는 곳.
    private let downloader: any FileTransferCancelling
    private let reviewOutbox: any ReviewOutboxStoring
    private let reviewDrafts: any ReviewDraftStoring
    /// 검토 미디어를 받아 두는 폴더(Caches/Reviews).
    private let reviewCacheDirectory: URL
    @ObservationIgnored private var isFlushingReviews = false
    @ObservationIgnored private var isFlushingReviewDrafts = false
    @ObservationIgnored private var reviewOperations: [String: Task<Void, Never>] = [:]
    /// `loadSavedHost()`로 Mac만 불러 두었고 아직 목록을 받지 않았다.
    @ObservationIgnored private var savedHostNeedsRefresh = false
    /// 같은 네트워크 직접 연결. 없으면 모든 요청이 VPN(tailnet) 경로로 간다.
    private let direct: DirectRoute?
    /// 새 빌드·파일 알림. 없으면 기기 토큰을 등록하지 않는다(업데이트 앱).
    private let push: PushSetup?

    // MARK: 내부 상태

    /// `installURL`이 없으면 USB 케이블 설치의 세션이다(iOS 설치 창을 열지 않는다).
    private struct ActiveSession {
        var sessionID: String
        var installURL: URL?
        var deadline: Date
        var usesOfficialTailscale: Bool = false
        var cable: Bool { installURL == nil }
    }
    private struct Running { var token: UUID; var task: Task<Void, Never> }
    private struct VPNNotConnected: Error {}
    private struct PairingRun { var token: UUID; var proposal: PairingProposal; var task: Task<Void, Never> }

    @ObservationIgnored private var refreshQueued = false
    @ObservationIgnored private var pairing: PairingRun?
    /// 페어링이 기다리는 VPN을 준비하는 작업(인증 키로 켜기, 자동으로 켜기). 페어링을 그만두면 함께 취소한다.
    @ObservationIgnored private var pairingPrep: Task<Void, Never>?
    /// 진행 중인 계정 연결(addenda W)의 표. `cancelPairing()`이 지우면 그 시도의 결과는 버린다.
    @ObservationIgnored private var accountJoinToken: UUID?
    /// 사용자가 "이 Mac 잊기"를 누른 뒤에는 같은 세션에서 자동으로 다시 붙지 않는다.
    @ObservationIgnored private var autoAccountJoinSuppressed = false
    /// 자동 연결을 이미 한 번 시도한 같은 계정 Mac 주소(반복 시도 방지).
    @ObservationIgnored private var autoAccountJoinAttempted: Set<String> = []
    @ObservationIgnored private var autoAccountJoinTask: Task<Void, Never>?
    /// 확인 숫자를 받을 수 있는 짝 맺기의 토큰. 짝 맺기가 끝나면 비운다(늦게 온 숫자를 버리는 데 쓴다).
    @ObservationIgnored private var approvalToken: UUID?
    /// 마지막으로 승인된 제안의 지문. 같은 QR이 다시 들어오면(1회용이라 다시 보내면 거절된다) 무시한다.
    @ObservationIgnored private var lastApprovedFingerprint: Data?
    @ObservationIgnored private var installTasks: [String: Running] = [:]
    @ObservationIgnored private var downloadTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeSessions: [String: ActiveSession] = [:]
    @ObservationIgnored private var resumeTask: Task<Void, Never>?
    @ObservationIgnored private var tunnelObserver: Task<Void, Never>?
    /// 현재 진행 중인 목록 받기 작업(중복 실행 합치기와 백그라운드 전환 시 취소용).
    @ObservationIgnored private var activeRefresh: (token: UUID, generation: Int, task: Task<HostAPI?, Never>)?
    /// 목록에 해시만 온 아이콘을 받는 작업. 새 목록이 오면 바꾸고, 호스트가 바뀌면 취소한다.
    @ObservationIgnored private var iconFetch: Running?
    /// 목록 받기 뒤의 동기화까지 포함한 전체 `refresh()` 실행 수(`hasVPNNeed`용).
    @ObservationIgnored private var refreshWorkInFlight = 0
    /// 앱이 백그라운드에 있다(`stopPolling`과 `resumePolling` 사이). 이때 끝난 새로고침 실패는 화면에 올리지 않는다.
    @ObservationIgnored private var isBackgrounded = false
    /// 백그라운드로 간 횟수. 새로고침 도중에 다녀왔는지 가린다.
    @ObservationIgnored private var backgroundCount = 0
    /// 호스트가 바뀔 때(복원·다른 호스트 승인·잊기)마다 늘어난다. 기다리는 동안 값이 바뀐 작업은 결과를 쓰지 않는다.
    @ObservationIgnored private var hostGeneration = 0
    @ObservationIgnored private var pairRequestRefreshGeneration = 0
    @ObservationIgnored private var pairRequestRefreshesInFlight = 0
    @ObservationIgnored private var autoStartTask: Task<Bool, Never>?
    @ObservationIgnored private var idle = AutoVPNIdle()
    /// 재생 중인 스트림의 임대. 하나라도 있으면 자동으로 켠 VPN을 끄지 않는다.
    @ObservationIgnored private var activeMediaStreams: Set<UUID> = []
    /// 공식 Tailscale 직접 전송이 일시 실패했을 때 내장 Swiftail로 우회하는 대기 시각.
    @ObservationIgnored private var officialTailscaleUnavailableUntil: Date?
    @ObservationIgnored private var idleTask: Task<Void, Never>?
    @ObservationIgnored private var idleToken: UUID?
    /// 목록 응답(`ETag` + 본문)의 메모리 캐시. 직접 경로와 tailnet 경로가 공유한다.
    @ObservationIgnored private let listCache = ConditionalResponseCache()
    /// 설정 화면의 VPN/릴레이 속도 측정 상태.
    public private(set) var speedTestPhase: SpeedTestPhase = .idle
    @ObservationIgnored private var speedTestTask: Task<SpeedTestResult?, Never>?
    /// 직접 경로로 받는 중인 파일. VPN이 필요한 일로 세지 않는다.
    @ObservationIgnored private var directDownloads: Set<String> = []
    /// 이번 실행에서 Mac에 등록을 확인한 값.
    @ObservationIgnored private var pushConfirmed: PushRecord?
    @ObservationIgnored private var isSyncingPush = false
    /// Mac을 잊는 중이다. 이 사이에는 등록을 새로 보내지 않는다.
    @ObservationIgnored private var isForgettingPush = false
    @ObservationIgnored private var pushSyncWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        deviceName: String,
        client: ClientInfo,
        transport: any HTTPTransport = URLSessionTransport(),
        store: any PairedHostStoring,
        opener: any URLOpening,
        tunnel: any TunnelControlling,
        clock: any PollingClock = SystemPollingClock(),
        hostPolicy: HostPolicy = .tailnetOnly,
        pairingService: any PairingService = UnavailablePairingService(),
        pairingLinkBase: PairingLinkBase? = nil,
        timing: Timing = .standard,
        logBook: DeviceLogBook? = nil,
        crashBook: CrashBook? = nil,
        receivedFiles: ReceivedFileStore? = nil,
        direct: DirectRoute? = nil,
        push: PushSetup? = nil,
        reviewOutbox: (any ReviewOutboxStoring)? = nil,
        reviewDrafts: (any ReviewDraftStoring)? = nil,
        reviewCacheDirectory: URL? = nil,
        resourceSnapshots: (any ResourceSnapshotStoring)? = nil,
        downloader: any FileTransferCancelling = FileDownloader.shared,
        iconStore: any BuildIconStoring = DiskBuildIconStore.shared
    ) {
        self.iconStore = iconStore
        self.resourceSnapshots = resourceSnapshots ?? MemoryResourceSnapshotStore()
        self.downloader = downloader
        let outbox = reviewOutbox ?? MemoryReviewOutboxStore()
        self.reviewOutbox = outbox
        self.pendingReviewDecisions = outbox.load()
        let draftStore = reviewDrafts ?? MemoryReviewDraftStore()
        self.reviewDrafts = draftStore
        self.pendingReviewDrafts = draftStore.load()
        self.reviewCacheDirectory = reviewCacheDirectory
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Reviews", isDirectory: true)
        self.push = push
        self.pushEnabled = push?.store.enabled ?? false
        self.pushRecord = push?.store.record
        self.deviceName = deviceName
        self.client = client
        self.transport = transport
        self.store = store
        self.opener = opener
        self.tunnelController = tunnel
        self.clock = clock
        self.policy = hostPolicy
        self.pairingService = pairingService
        self.pairingLinkBase = pairingLinkBase
        self.timing = timing
        self.direct = direct
        self.logBook = logBook ?? DeviceLogBook()
        self.crashBook = crashBook ?? CrashBook()
        #if os(iOS)
        self.receivedStore = receivedFiles ?? .standard()
        #else
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("rd-received-\(UUID().uuidString)", isDirectory: true)
        self.receivedStore = receivedFiles ?? ReceivedFileStore(directory: temp, indexURL: temp.appendingPathComponent(".index.json"))
        #endif
        self.receivedFiles = self.receivedStore.list()
        self.tunnel = tunnel.currentState()

        let updates = tunnel.stateUpdates()
        tunnelObserver = Task { [weak self] in
            for await state in updates {
                guard let self else { return }
                self.tunnelDidChange(state)
            }
        }
    }

    isolated deinit {
        tunnelObserver?.cancel()
        resumeTask?.cancel()
        autoStartTask?.cancel()
        idleTask?.cancel()
        iconFetch?.task.cancel()
        pairing?.task.cancel()
        pairingPrep?.cancel()
        for running in installTasks.values { running.task.cancel() }
        for task in downloadTasks.values { task.cancel() }
    }

    public func clearError() {
        lastError = nil
    }

    public func clearFilesError() {
        filesError = nil
    }

    // MARK: 복원

    /// 저장된 호스트를 불러오고 빌드 목록을 받는다. 앱이 시작할 때 부른다.
    /// VPN 구성은 건드리지 않는다(`prepare`는 사용자가 VPN을 켤 때만 부른다). VPN이 꺼져 있으면 켜질 때 받는다.
    public func restore() async {
        tunnel = tunnelController.currentState()
        if host != nil && savedHostNeedsRefresh {
            // 알림 동작 버튼이 백그라운드에서 Mac만 먼저 불러 두었다.
            savedHostNeedsRefresh = false
            await refresh()
            return
        }
        guard host == nil, let saved = store.load() else { return }
        guard let fqdn = policy.validatedHost(saved.fqdn), fqdn == saved.fqdn else {
            store.clear()
            return
        }
        hostGeneration &+= 1
        let generation = hostGeneration
        host = saved
        hydrateResources(for: saved)
        log(.info, "pairing", "저장된 Mac 불러옴: \(saved.hostName) (\(saved.fqdn))")
        if phase == .unpaired { phase = .paired }
        guard generation == hostGeneration else { return }
        await refresh()
    }

    // MARK: 페어링

    /// 앱이 받은 URL을 처리한다. 페어링 링크(`remotedebug://pair#…`, 연결 도메인 주소가 있으면 그 https 링크)가 아니면 `false`.
    /// 링크는 어디서든 올 수 있으므로 시작하기 전에 Mac 주소를 보이고 사용자에게 묻는다(`pendingConfirmation`).
    /// 읽지 못한 링크와 다른 https 주소에 실린 제안은 `lastError`에 안내를 남긴다.
    @discardableResult
    public func handle(url: URL) -> Bool {
        let text = url.absoluteString
        let isPairingAddress = PairingInput.isPairingAddress(text, linkBase: pairingLinkBase)
        guard isPairingAddress || PairingInput.isHTTPSAddress(text) else { return false }
        do throws(PairingOfferIssue) {
            request(try PairingInput.read(text, with: pairingService, policy: policy, linkBase: pairingLinkBase), source: .openedLink)
        } catch {
            // 페어링과 상관없는 https 주소는 이 앱이 다루지 않는다.
            if !isPairingAddress, error == .notAnOffer { return false }
            lastError = error.userMessage
        }
        return true
    }

    /// 앱 안의 카메라로 읽은 QR 글자로 페어링한다. 앱 안에서 읽은 글자는 OS의 링크 배달을 거치지 않으므로 묻지 않고
    /// 시작한다(다른 Mac으로 바뀌는 경우만 `handle(url:)`처럼 묻는다).
    /// 페어링 QR이 아니면 안내 문구를 돌려주고 아무것도 시작하지 않는다.
    public func pair(scanned text: String) -> String? {
        do throws(PairingOfferIssue) {
            request(try PairingInput.read(text, with: pairingService, policy: policy, linkBase: pairingLinkBase), source: .scanned)
            return nil
        } catch {
            return error.userMessage
        }
    }

    /// `pendingConfirmation`의 제안으로 페어링을 시작한다. 진행 중이던 페어링은 그만둔다.
    /// 지금 페어링한 Mac은 새 Mac이 승인할 때까지 그대로 남는다.
    public func confirmPending() {
        guard let pending = pendingConfirmation else { return }
        pendingConfirmation = nil
        startPairing(pending.proposal)
    }

    /// `pendingConfirmation`을 버린다. 아무 상태도 바꾸지 않는다.
    public func dismissPending() {
        pendingConfirmation = nil
    }

    /// 진행 중이거나 VPN을 기다리는 페어링을 그만둔다. 페어링한 Mac과 VPN은 그대로 둔다.
    public func cancelPairing() {
        pairing?.task.cancel()
        pairing = nil
        pairingPrep?.cancel()
        pairingPrep = nil
        accountJoinToken = nil
        approvalToken = nil
        pairingExpiresAt = nil
        confirmationCode = nil
        queuedPairing = nil
        if phase == .requestingPairing || isWaitingApproval { phase = settledPhase }
    }

    private enum PairingSource { case openedLink, scanned }

    private func request(_ proposal: PairingProposal, source: PairingSource) {
        // 제안이 다른 정책으로 읽혔을 수 있으므로 이 모델의 정책으로 다시 확인한다.
        guard let validHost = policy.validatedHost(proposal.host), validHost == proposal.host else {
            lastError = PairingOfferIssue.hostNotAllowed.userMessage
            return
        }
        // 같은 링크가 다시 들어왔다(QR을 다시 찍음, URL 중복 전달). 1회용 제안을 다시 보내지 않는다.
        if proposal == inFlightProposal { return }
        if proposal.fingerprint == lastApprovedFingerprint, host?.fqdn == proposal.host { return }
        if let reason = confirmationReason(for: proposal, source: source) {
            pendingConfirmation = PairingConfirmation(proposal: proposal, reason: reason)
            return
        }
        pendingConfirmation = nil
        startPairing(proposal)
    }

    private func confirmationReason(for proposal: PairingProposal, source: PairingSource) -> PairingConfirmation.Reason? {
        if source == .openedLink { return .openedLink }
        if let host, host.fqdn != proposal.host { return .replacement }
        if let other = inFlightProposal, other != proposal { return .replacement }
        return nil
    }

    /// 진행 중이거나 VPN을 기다리는 페어링의 Mac 주소.
    public var pairingHost: String? { inFlightProposal?.host }

    /// 진행 중(연결·승인 대기)이거나 VPN을 기다리는 페어링의 제안.
    private var inFlightProposal: PairingProposal? {
        pairing?.proposal ?? queuedPairing
    }

    private func startPairing(_ proposal: PairingProposal) {
        cancelPairing()
        lastError = nil
        log(.info, "pairing", "페어링 시작: \(proposal.host)")
        tunnel = tunnelController.currentState()
        guard ownTunnelConnected else {
            // 이 앱의 터널이 연결되면 이어 간다. 바깥 VPN(공식 Tailscale 앱 등)이 연결돼 있어도 같다.
            needsTunnel = true
            queuedPairing = proposal
            lastError = Self.pairingTunnelMessage(for: tunnel)
            // 제안에 Tailscale 키가 있으면 로그인 없이 이 앱의 VPN을 켠다.
            if let key = proposal.authKey, let connect = connectWithAuthKey {
                log(.info, "vpn", "페어링 제안의 Tailscale 키로 VPN 켜는 중")
                lastError = nil
                pairingPrep = Task { await connect(key) }
            } else {
                pairingPrep = autoStartForQueuedWork()
            }
            return
        }
        needsTunnel = false
        idle.noteNeed()
        let token = UUID()
        pairing = PairingRun(token: token, proposal: proposal, task: Task { [weak self] in
            await self?.runPairing(proposal, token: token)
        })
    }

    /// 앱용 페어링이 지나갈 수 있는 터널이 연결돼 있다: 이 앱의 터널만이다.
    /// 짝 맺기는 이 기기의 tailnet 주소를 터널 확장에게서 받아 연결의 이쪽 끝과 견준다. 짝 앱이 VPN을 쥐고 있으면
    /// 같은 노드여도 이 앱은 그 확장에게 주소를 물을 수 없다. 바깥 tailnet VPN(공식 Tailscale 앱 등)은 다른 노드다.
    private var ownTunnelConnected: Bool {
        guard tunnelController.currentState() == .connected else { return false }
        switch tunnelController.vpnHolder {
        case .thisApp: return true
        case .pairedApp, .none, .other: return false
        }
    }

    private var isWaitingApproval: Bool {
        if case .waitingApproval = phase { return true }
        return false
    }

    private var settledPhase: Phase { host == nil ? .unpaired : .paired }

    /// 이 페어링 시도가 아직 유효한지(취소·교체되지 않았는지).
    private func ownsPairing(_ token: UUID) -> Bool {
        pairing?.token == token && !Task.isCancelled
    }

    private func runPairing(_ proposal: PairingProposal, token: UUID) async {
        defer {
            if pairing?.token == token { pairing = nil }
            endApproval(token)
        }
        phase = .requestingPairing
        confirmationCode = nil
        approvalToken = token

        let joined: JoinedHost
        do throws(PairingFailure) {
            joined = try await pairingService.join(proposal, deviceName: PairingDeviceName.sanitized(deviceName)) { [weak self] code in
                Task { @MainActor in self?.receiveConfirmationCode(code, token: token) }
            }
        } catch {
            endApproval(token)
            guard ownsPairing(token) else { return }
            if let message = error.userMessage { failPairing(message) } else { endPairingQuietly() }
            return
        }
        endApproval(token)
        guard ownsPairing(token) else { return }
        // 짝을 맺은 주소는 제안의 주소와 같아야 한다.
        guard joined.host == proposal.host else {
            failPairing(Self.pairedAddressMismatchMessage)
            return
        }
        phase = .requestingPairing
        confirmationCode = nil
        pairingExpiresAt = nil
        log(.info, "pairing", "짝 맺기 승인됨: \(joined.host)")
        await finishPairing(joined, proposal: proposal, token: token)
    }

    /// 이 시도의 확인 숫자 수신을 끝낸다. 그사이 다른 시도가 시작됐으면 그 시도의 토큰은 건드리지 않는다.
    private func endApproval(_ token: UUID) {
        if approvalToken == token { approvalToken = nil }
    }

    /// Mac이 확인된 뒤 받은 확인 숫자를 화면에 올린다.
    private func receiveConfirmationCode(_ code: String, token: UUID) {
        guard approvalToken == token, pairing?.token == token else { return }
        confirmationCode = code
        pairingExpiresAt = clock.now.addingTimeInterval(timing.pairingTimeout)
        phase = .waitingApproval(deviceName: PairingDeviceName.sanitized(deviceName))
        log(.info, "pairing", "Mac의 승인을 기다리는 중")
    }

    /// 짝을 맺은 뒤 `GET /v1/info`로 Mac 정보를 받아 이 iPhone의 페어링 기록(공용 설정)으로 둔다.
    private func finishPairing(_ joined: JoinedHost, proposal: PairingProposal, token: UUID) async {
        guard let api = makeAPI(joined.host) else {
            failPairing(PairingOfferIssue.hostNotAllowed.userMessage)
            return
        }
        var received: InfoResponse?
        for attempt in 0..<Self.pairingInfoAttempts {
            do {
                received = try await api.info()
                break
            } catch {
                guard ownsPairing(token), !(error is CancellationError) else { return }
                if attempt + 1 < Self.pairingInfoAttempts {
                    do { try await clock.sleep(for: timing.pairingInfoRetryInterval) } catch { return }
                    guard ownsPairing(token) else { return }
                }
            }
        }
        guard ownsPairing(token) else { return }
        guard let info = received else {
            failPairing(Self.pairingInfoFailedMessage)
            return
        }
        // 정보를 준 주소는 짝을 맺은 주소와 같아야 한다. 저장하는 주소는 실제로 페어링한 주소다.
        // 테스트 정책의 루프백만 예외다(가짜 호스트의 fqdn은 루프백이 아니다).
        let isLoopbackTest = policy.allowsLoopback && HostPolicy.loopbackHost(joined.host) != nil
        if !isLoopbackTest, HostPolicy.normalizedName(info.fqdn) != joined.host {
            failPairing(Self.pairedAddressMismatchMessage)
            return
        }
        let paired = PairedHost(hostId: info.hostId, hostName: info.hostName, fqdn: joined.host, pairedAt: clock.now,
                                updatePage: PairedHost.validUpdatePage(info.updatePage),
                                tailscaleHost: PairedHost.validTailscaleHost(info.tailscaleHost))
        pairingExpiresAt = nil
        if host?.fqdn != paired.fqdn || host?.hostId != paired.hostId {
            resetHostScopedState()
        }
        host = paired
        phase = .paired
        // 같은 Mac과 다시 짝이 되면 Mac의 기기 항목이 새로 만들어져 알림 등록이 비어 있다. 이번 실행의 확인을 내려 다시 등록한다.
        pushConfirmed = nil
        log(.info, "pairing", "페어링 승인: \(paired.hostName) (\(paired.fqdn))")
        lastApprovedFingerprint = proposal.fingerprint
        do {
            try store.save(paired)
            lastError = nil
        } catch {
            lastError = Self.saveFailedMessage
        }
        await refresh()
    }

    private func failPairing(_ message: String) {
        log(.warning, "pairing", "페어링 실패: \(message)")
        endPairingQuietly()
        lastError = message
    }

    private func endPairingQuietly() {
        pairingExpiresAt = nil
        confirmationCode = nil
        phase = settledPhase
    }

    /// 짝을 맺은 직후 `GET /v1/info`를 묻는 횟수.
    private static let pairingInfoAttempts = 3

    // MARK: 같은 Tailscale 계정의 Mac(페어링 없는 연결)

    /// 터널이 알려 준 같은 계정의 Mac 목록을 넣는다. 앱이 VPN 상태를 읽을 때마다 부른다.
    /// 주소 정책(`.ts.net` 이름)을 통과한 것만 둔다.
    /// 아직 페어링한 Mac이 없고 같은 계정의 Mac이 하나뿐이면(사용자가 방금 잊은 경우가 아닐 때) 자동으로 연결을 시도한다.
    public func setAccountHosts(_ hosts: [AccountHost]) {
        let valid = hosts.filter { policy.validatedHost($0.fqdn) == $0.fqdn }
        if accountHosts != valid { accountHosts = valid }
        maybeAutoConnectSingleAccountHost()
    }

    private func maybeAutoConnectSingleAccountHost() {
        guard host == nil,
              phase == .unpaired,
              !autoAccountJoinSuppressed,
              accountJoiningHost == nil,
              autoAccountJoinTask == nil,
              accountHosts.count == 1,
              let candidate = accountHosts.first,
              !autoAccountJoinAttempted.contains(candidate.fqdn),
              tunnelController.currentState() == .connected else { return }
        autoAccountJoinAttempted.insert(candidate.fqdn)
        autoAccountJoinTask = Task { @MainActor [weak self] in
            defer { self?.autoAccountJoinTask = nil }
            guard let self else { return }
            await self.connect(accountHost: candidate, silentFailure: true)
        }
    }

    /// 같은 Tailscale 계정의 Mac에 페어링 없이 연결한다. QR·코드·Mac의 승인이 없다: Mac이 이 iPhone 노드의 계정을 자기 계정과 견준다.
    /// Mac이 이 연결을 꺼 두었거나 계정이 다르면 그 까닭을 `lastError`에 남긴다(`silentFailure`가 아닐 때).
    public func connect(accountHost candidate: AccountHost) async {
        autoAccountJoinSuppressed = false
        await connect(accountHost: candidate, silentFailure: false)
    }

    private func connect(accountHost candidate: AccountHost, silentFailure: Bool) async {
        guard accountJoiningHost == nil else { return }
        cancelPairing()
        pendingConfirmation = nil
        if !silentFailure { lastError = nil }
        guard let fqdn = policy.validatedHost(candidate.fqdn), fqdn == candidate.fqdn, let api = makeAPI(fqdn) else {
            if !silentFailure { lastError = PairingOfferIssue.hostNotAllowed.userMessage }
            return
        }
        tunnel = tunnelController.currentState()
        guard tunnel == .connected else {
            if !silentFailure { lastError = Self.tunnelMessage(for: tunnel) }
            return
        }
        let generation = hostGeneration
        let token = UUID()
        accountJoinToken = token
        accountJoiningHost = fqdn
        phase = .requestingPairing
        idle.noteNeed()
        log(.info, "pairing", "같은 계정의 Mac에 연결 시작: \(fqdn)")
        defer {
            accountJoiningHost = nil
            if accountJoinToken == token { accountJoinToken = nil }
        }
        let joined: AccountJoinResponse
        do {
            joined = try await api.joinByAccount(deviceName: PairingDeviceName.sanitized(deviceName))
        } catch {
            guard accountJoinToken == token, generation == hostGeneration, !(error is CancellationError) else { return }
            if silentFailure {
                endPairingQuietly()
            } else {
                failPairing(Self.message(for: error))
            }
            return
        }
        // 그사이 취소했거나, 다른 페어링이 시작됐거나, Mac을 잊었으면 이 결과를 쓰지 않는다.
        guard accountJoinToken == token, generation == hostGeneration else { return }
        // 답한 Mac의 주소는 요청을 보낸 주소와 같아야 한다. 테스트 정책의 루프백만 예외다.
        let isLoopbackTest = policy.allowsLoopback && HostPolicy.loopbackHost(fqdn) != nil
        guard joined.state == .approved, isLoopbackTest || HostPolicy.normalizedName(joined.host.fqdn) == fqdn else {
            if silentFailure {
                endPairingQuietly()
            } else {
                failPairing(Self.accountHostMismatchMessage)
            }
            return
        }
        let paired = PairedHost(hostId: joined.host.hostId, hostName: joined.host.hostName, fqdn: fqdn, pairedAt: clock.now)
        if host?.fqdn != paired.fqdn || host?.hostId != paired.hostId { resetHostScopedState() }
        host = paired
        phase = .paired
        // Mac의 기기 항목이 새로 만들어졌을 수 있다. 알림 등록을 다시 확인한다.
        pushConfirmed = nil
        log(.info, "pairing", "같은 계정으로 연결됨: \(paired.hostName) (\(paired.fqdn))")
        do {
            try store.save(paired)
            lastError = nil
        } catch {
            lastError = Self.saveFailedMessage
        }
        await refresh()
    }

    // MARK: 페어링 대리 승인

    public func openDelegatedPairOffer() async throws -> DelegatedPairingOfferResponse {
        guard let current = host else { throw DelegatedPairOfferError.noHost }
        let generation = hostGeneration
        let response = try await viaHost(current, tunnel: { [self] in
            guard generation == hostGeneration else { return false }
            return await connectedForTransfer()
        }) { api in
            guard generation == hostGeneration else { throw CancellationError() }
            do {
                return try await api.openPairOffer()
            } catch let error as HostAPIError where error.status == 403 {
                // 이 요청의 403은 viaHost의 토큰 재등록 전에 처리한다.
                guard generation == hostGeneration else { throw CancellationError() }
                clearPairingApproval()
                throw DelegatedPairOfferError.approvalDisabled
            }
        }
        guard generation == hostGeneration else { throw CancellationError() }
        guard response.ok, response.keyless, Self.isKeylessPairOfferLink(response.link) else {
            throw DelegatedPairOfferError.invalidLink
        }
        return response
    }

    private static func isKeylessPairOfferLink(_ link: String) -> Bool {
        guard let parts = URLComponents(string: link, encodingInvalidCharacters: false),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              let fragment = parts.percentEncodedFragment, !fragment.isEmpty,
              PairingInput.isCustomSchemeAddress(link) || PairingInput.isHTTPSAddress(link)
        else { return false }

        for section in [parts.percentEncodedQuery ?? "", fragment] {
            for pair in section.split(whereSeparator: { "&?;".contains($0) }) {
                let rawName = pair.prefix { $0 != "=" }
                guard let name = rawName.replacingOccurrences(of: "+", with: " ").removingPercentEncoding else { return false }
                if name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "k" { return false }
            }
        }
        return true
    }

    private enum DelegatedPairOfferError: LocalizedError {
        case noHost, approvalDisabled, invalidLink

        var errorDescription: String? {
            switch self {
            case .noHost: String(localized: "페어링한 Mac이 없습니다.")
            case .approvalDisabled: String(localized: "이 Mac이 이 기기의 페어링 대리 승인을 받아들이지 않았습니다. Mac의 RemoteDebug 앱이 최신 버전인지 확인하세요.")
            case .invalidLink: String(localized: "Mac에서 안전한 페어링 초대 링크를 받지 못했습니다.")
            }
        }
    }

    private func clearPairingApproval() {
        // 앞서 시작한 목록 조회가 이전 권한과 요청을 되살리지 않게 한다.
        pairRequestRefreshGeneration &+= 1
        pairingApprovalRefused = true
        pendingPairRequests = []
        pairRequestsError = nil
    }

    public func refreshPairRequests() async {
        guard let current = host else { return }
        let generation = hostGeneration
        pairRequestRefreshGeneration &+= 1
        let refreshGeneration = pairRequestRefreshGeneration
        pairRequestRefreshesInFlight += 1
        isLoadingPairRequests = true
        defer {
            if generation == hostGeneration {
                pairRequestRefreshesInFlight = max(0, pairRequestRefreshesInFlight - 1)
                isLoadingPairRequests = pairRequestRefreshesInFlight > 0
            }
        }
        do {
            let response = try await viaHost(current, tunnel: { [self] in tunnelController.currentState() == .connected }) {
                try await $0.pairRequests()
            }
            guard generation == hostGeneration, refreshGeneration == pairRequestRefreshGeneration else { return }
            let now = Date()
            pendingPairRequests = response.requests.filter { $0.expiresAt > now }
            pairingApprovalRefused = !response.canApprove
            pairRequestsError = nil
        } catch let error as HostAPIError where error.status == 404 || error.status == 403 {
            // 404: 대리 승인을 모르는 이전 Mac 앱. 403: 페어링 해제(민감 정보 즉시 비움).
            guard generation == hostGeneration, refreshGeneration == pairRequestRefreshGeneration else { return }
            pendingPairRequests = []
            pairingApprovalRefused = true
            pairRequestsError = nil
        } catch is VPNNotConnected {
            guard generation == hostGeneration, refreshGeneration == pairRequestRefreshGeneration else { return }
            pairRequestsError = Self.tunnelOffMessage
        } catch {
            guard !(error is CancellationError), generation == hostGeneration,
                  refreshGeneration == pairRequestRefreshGeneration else { return }
            let message = Self.message(for: error)
            pairRequestsError = message
            log(.warning, "pairing", "대리 승인 요청 목록 받기 실패: \(Self.logDetail(for: error))")
        }
    }

    public func decidePairRequest(_ request: PendingPairingRequest, approve: Bool) async -> String? {
        switch await decidePairRequestOutcome(request, approve: approve) {
        case .decided, .ignored: nil
        case .failed(let message): message
        }
    }

    public func decidePairRequestOutcome(_ request: PendingPairingRequest, approve: Bool) async -> PairDecisionOutcome {
        guard decidingPairRequestID == nil else { return .ignored }
        guard let current = host else { return .failed(String(localized: "페어링한 Mac이 없습니다.")) }
        let generation = hostGeneration
        decidingPairRequestID = request.requestId
        defer {
            if generation == hostGeneration { decidingPairRequestID = nil }
        }

        let outcome: PairDecisionOutcome
        do {
            try await viaHost(current, tunnel: { [self] in
                guard generation == hostGeneration else { return false }
                return await connectedForTransfer()
            }) { api in
                guard generation == hostGeneration else { throw CancellationError() }
                let response = try await api.decidePairRequest(id: request.requestId, approve: approve)
                guard response.ok, response.requestId == request.requestId, response.decision == (approve ? "approve" : "deny") else {
                    throw HostAPIError.invalidResponse(status: 200, "unexpected pairing decision")
                }
            }
            outcome = .decided
        } catch {
            guard generation == hostGeneration else { return .ignored }
            let apiError = error as? HostAPIError
            switch apiError?.status {
            case 404, 410:
                outcome = .failed(String(localized: "이미 처리되었거나 만료된 요청입니다."))
            case 409:
                await refreshPairRequests()
                guard generation == hostGeneration else { return .ignored }
                let serverMessage = apiError?.code == HostAPIError.invalidResponseCode
                    ? ""
                    : (apiError?.message.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
                return .failed(serverMessage.isEmpty
                    ? String(localized: "이미 다른 기기에서 처리되었거나 처리 중인 요청입니다.")
                    : serverMessage)
            case 403:
                clearPairingApproval()
                return .failed(DelegatedPairOfferError.approvalDisabled.localizedDescription)
            default:
                if error is VPNNotConnected { return .failed(String(localized: "VPN을 켠 뒤 다시 보내세요.")) }
                return .failed(Self.message(for: error))
            }
        }

        guard generation == hostGeneration else { return .ignored }
        // 이미 처리한 요청을 앞서 시작한 목록 조회가 다시 표시하지 않게 한다.
        pairRequestRefreshGeneration &+= 1
        pendingPairRequests.removeAll { $0.requestId == request.requestId }
        return outcome
    }

    // MARK: 빌드 목록

    public func refresh() async {
        guard let current = host, makeAPI(current.fqdn) != nil else { return }
        let generation = hostGeneration
        if let running = activeRefresh, running.generation == generation {
            _ = await running.task.value
            return
        }
        let backgroundsAtStart = backgroundCount
        refreshWorkInFlight += 1
        defer { refreshWorkInFlight -= 1 }
        // 목록 받기 단계만 `isRefreshing`과 중복 합치기 범위로 둔다.
        // 뒤이은 로그·알림·검토 동기화가 오래 걸려도 화면 스피너는 목록이 오면 바로 멈춘다.
        let token = UUID()
        let task = Task<HostAPI?, Never> { [weak self] in
            guard let self else { return nil }
            defer {
                if self.activeRefresh?.token == token {
                    self.activeRefresh = nil
                    self.isRefreshing = false
                }
            }
            // 같은 네트워크면 직접 받는다. 아니면 VPN으로: 꺼져 있고 자동으로 켤 수 있으면 켜고 연결을 기다린다.
            // 그러지 못하면 연결될 때 이어 한다.
            let api: HostAPI
            do {
                let (info, list, used) = try await self.viaHost(current, tunnel: { [self] in
                    await self.connectedTunnel(queue: .refresh) && generation == self.hostGeneration && !Task.isCancelled
                }) { api -> (InfoResponse, [BuildDescriptor]?, HostAPI) in
                    let info = try await api.info()
                    // 다른 Mac이거나 규약이 다르면 빌드 목록을 받지 않는다.
                    guard info.hostId == current.hostId, info.protocolVersion == 1 else { return (info, nil, api) }
                    return (info, try await api.builds(omitInlineIcons: true), api)
                }
                api = used
                guard !Task.isCancelled, generation == self.hostGeneration else { return nil }
                guard info.hostId == current.hostId else {
                    self.failRefresh(Self.hostChangedMessage)
                    return nil
                }
                guard info.protocolVersion == 1, let list else {
                    self.failRefresh(HostAPIError.protocolMismatch("info.protocol").userMessage, code: HostAPIError.protocolMismatchCode)
                    return nil
                }
                if self.builds.map(\.id) != list.map(\.id) {
                    self.log(.info, "builds", "빌드 목록 \(list.count)개: " + list.map { "\($0.displayName) \($0.id) 게시 \(RDTimestamp.string($0.publishedAt))" }.joined(separator: ", "))
                }
                self.builds = self.hydrateIcons(in: list)
                self.fetchMissingIcons(api: api, generation: generation)
                self.buildsLoadedAt = self.clock.now
                if let previous = self.refreshError, self.lastError == previous { self.lastError = nil }
                self.refreshError = nil
                self.refreshErrorCode = nil
                let updatePage = PairedHost.validUpdatePage(info.updatePage)
                let tailscaleHost = PairedHost.validTailscaleHost(info.tailscaleHost)
                if var updated = self.host,
                   info.hostName != updated.hostName || updatePage != updated.updatePage || tailscaleHost != updated.tailscaleHost {
                    if updatePage != updated.updatePage { self.log(.info, "update", "업데이트 페이지: \(updatePage?.absoluteString ?? "없음")") }
                    if tailscaleHost != updated.tailscaleHost { self.log(.info, "vpn", "공식 Tailscale 직접 전송: \(tailscaleHost ?? "꺼짐")") }
                    updated.hostName = info.hostName
                    updated.updatePage = updatePage
                    updated.tailscaleHost = tailscaleHost
                    self.host = updated
                    try? self.store.save(updated)
                }
            } catch is VPNNotConnected {
                return nil
            } catch {
                guard !(error is CancellationError), !Task.isCancelled, generation == self.hostGeneration else { return nil }
                // 백그라운드에서는 iOS가 앱을 멈춰 요청이 끊긴다. 앱으로 돌아오면 다시 받으므로 오류로 올리지 않는다.
                guard !self.isBackgrounded, self.backgroundCount == backgroundsAtStart else {
                    self.log(.debug, "builds", "백그라운드에서 끊긴 목록 받기: \(Self.logDetail(for: error))")
                    return nil
                }
                let currentTunnel = self.tunnelController.currentState()
                if let apiError = error as? HostAPIError, apiError.isConnectionFailure,
                   !self.isDirectConnected, currentTunnel != .connected {
                    self.log(.info, "builds", "VPN 전환 중 목록 받기 중단(\(Self.logDetail(for: error))), 연결 후 다시 받음")
                    if self.autoStartTask != nil || currentTunnel == .connecting || currentTunnel == .disconnecting {
                        self.tunnel = currentTunnel
                        self.needsTunnel = true
                        self.refreshQueued = true
                    } else if self.autoStartDecision(currentTunnel) == .start {
                        self.tunnel = currentTunnel
                        self.needsTunnel = true
                        self.refreshQueued = true
                        Task { [weak self] in _ = await self?.autoStartTunnel() }
                    } else {
                        _ = self.ensureTunnel(queue: .refresh)
                    }
                    return nil
                }
                self.failRefresh(Self.message(for: error), code: (error as? HostAPIError)?.code, detail: Self.logDetail(for: error))
                return nil
            }
            guard !Task.isCancelled, generation == self.hostGeneration, self.backgroundCount == backgroundsAtStart else { return nil }
            await self.refreshResources(api: api, host: current, generation: generation)
            guard !Task.isCancelled, generation == self.hostGeneration, self.backgroundCount == backgroundsAtStart else { return nil }
            await self.refreshReviews(api: api, generation: generation)
            return api
        }
        activeRefresh = (token: token, generation: generation, task: task)
        isRefreshing = true
        guard let _ = await task.value else {
            // 목록을 받지 못했어도 Mac에 닿을 수 있으면 실패를 적은 로그는 보낸다. 로그도 못 보내면 `sendLogs()`가 남겨 두고 끝낸다.
            if !Task.isCancelled, generation == hostGeneration, !isBackgrounded, backgroundCount == backgroundsAtStart,
               isDirectConnected || tunnelController.currentState() == .connected {
                await sendLogs()
            }
            return
        }
        guard !Task.isCancelled, generation == hostGeneration, backgroundCount == backgroundsAtStart else { return }
        await flushReviewOutbox()
        guard !Task.isCancelled, generation == hostGeneration, backgroundCount == backgroundsAtStart else { return }
        await flushReviewDrafts()
        // 목록을 받은 경로로 알림 등록을 맞춘다. 실패해도 화면 오류는 띄우지 않고 다음 새로고침 때 다시 한다.
        guard !Task.isCancelled, generation == hostGeneration, backgroundCount == backgroundsAtStart else { return }
        await syncPush(host: current, generation: generation)
        guard !Task.isCancelled, generation == hostGeneration, backgroundCount == backgroundsAtStart else { return }
        await refreshPairRequests()
        guard !Task.isCancelled, generation == hostGeneration, backgroundCount == backgroundsAtStart else { return }
        await sendLogs()
        guard !Task.isCancelled, generation == hostGeneration, backgroundCount == backgroundsAtStart else { return }
        await sendCrashes()
    }

    // MARK: 빌드 아이콘 (docs/protocol-addenda.md F)

    /// 목록에 실려 온 아이콘은 보관하고, 해시만 온 빌드에는 보관해 둔 아이콘을 채운다.
    private func hydrateIcons(in list: [BuildDescriptor]) -> [BuildDescriptor] {
        list.map { build in
            var build = build
            guard let hash = build.iconHash else { return build }
            if let icon = build.icon {
                iconStore.save(icon, hash: hash)
            } else {
                build.icon = iconStore.load(hash: hash)
            }
            return build
        }
    }

    /// 보관해 두지 않은 아이콘을 뒤에서 받는다(같은 아이콘은 한 번, 한꺼번에 4개까지). 목록 받기와 동기화는 기다리지 않는다.
    /// 받지 못한 아이콘은 이름 타일로 남고 다음 새로고침 때 다시 받는다.
    private func fetchMissingIcons(api: HostAPI, generation: Int) {
        iconFetch?.task.cancel()
        iconFetch = nil
        var seen: Set<String> = []
        let missing = builds.compactMap { build -> (hash: String, buildID: String)? in
            guard build.icon == nil, let hash = build.iconHash, seen.insert(hash).inserted else { return nil }
            return (hash, build.id)
        }
        guard !missing.isEmpty else { return }
        let token = UUID()
        let task = Task { [weak self] in
            await withTaskGroup(of: (hash: String, result: Result<Data, any Error>).self) { group in
                var waiting = missing[...]
                func startNext() {
                    guard let next = waiting.popFirst() else { return }
                    group.addTask {
                        do { return (next.hash, .success(try await api.buildIcon(buildID: next.buildID))) }
                        catch { return (next.hash, .failure(error)) }
                    }
                }
                for _ in 0..<4 { startNext() }
                while let (hash, result) = await group.next() {
                    guard let self, !Task.isCancelled, generation == self.hostGeneration else {
                        group.cancelAll()
                        return
                    }
                    switch result {
                    case .success(let data): self.applyIcon(data, hash: hash)
                    case .failure(let error):
                        self.log(.debug, "builds", "아이콘 받기 실패: \(Self.logDetail(for: error))")
                        // Mac에 닿지 않으면 남은 아이콘은 다음 새로고침으로 미룬다.
                        if (error as? HostAPIError)?.isConnectionFailure == true { waiting = [] }
                    }
                    startNext()
                }
            }
            if let self, self.iconFetch?.token == token { self.iconFetch = nil }
        }
        iconFetch = Running(token: token, task: task)
    }

    private func applyIcon(_ data: Data, hash: String) {
        // 목록을 받은 뒤 Mac에서 아이콘이 바뀌었으면 해시가 다르다.
        guard BuildDescriptor.computeIconHash(data) == hash else { return }
        iconStore.save(data, hash: hash)
        for index in builds.indices where builds[index].icon == nil && builds[index].iconHash == hash {
            builds[index].icon = data
        }
    }

    // MARK: 파일

    /// 저장해 둔 파일 목록을 먼저 보인다. Mac에 닿기 전에도 받아 둔 파일이 어느 항목의 사본인지 알 수 있다.
    private func hydrateResources(for current: PairedHost) {
        guard resourcesLoadedAt == nil, let snapshot = resourceSnapshots.load(hostID: current.hostId) else { return }
        resources = snapshot.resources
        resourcesLoadedAt = snapshot.loadedAt
        resourcesFromCache = true
    }

    /// Mac에서 방금 받은 목록을 쓰고, 다음 실행을 위해 저장한다.
    private func applyResources(_ list: [ResourceDescriptor], from current: PairedHost) {
        resources = list
        resourcesLoadedAt = clock.now
        resourcesFromCache = false
        filesError = nil
        resourceSnapshots.save(ResourceSnapshot(hostID: current.hostId, resources: list, loadedAt: clock.now))
    }

    /// 파일 목록은 빌드 목록과 따로 받는다. 받지 못해도 빌드 목록은 그대로 쓰고, 이전 파일 목록도 그대로 둔다.
    private func refreshResources(api: HostAPI, host current: PairedHost, generation: Int) async {
        do {
            let list = try await api.resources()
            guard generation == hostGeneration else { return }
            if resources.map(\.id) != list.map(\.id) {
                log(.info, "files", "파일 목록 \(list.count)개: " + list.map { "\($0.name) \($0.id)" }.joined(separator: ", "))
            }
            applyResources(list, from: current)
        } catch let error as HostAPIError where error.code == "not_found" {
            // 파일 보내기를 모르는 이전 Mac 앱.
            if generation == hostGeneration { applyResources([], from: current) }
        } catch {
            guard !(error is CancellationError), generation == hostGeneration else { return }
            let message = Self.message(for: error)
            log(.warning, "files", "파일 목록 받기 실패: \(Self.logDetail(for: error))")
            // 백그라운드에서 끊긴 요청은 앱으로 돌아오면 다시 받으므로 화면에 올리지 않는다.
            if !isBackgrounded { filesError = message }
        }
        reloadReceivedFiles()
    }

    /// 받아 둔 파일 중 Mac 목록의 같은 내용이 있는지.
    public func isReceived(_ resource: ResourceDescriptor) -> Bool {
        ReceivedFileMatches(resources: resources.contains(resource) ? resources : resources + [resource], files: receivedFiles)
            .copies[resource.id]?.hasContent(of: resource) == true
    }

    /// 파일을 받아 Documents에 저장한다(같은 이름은 바꾼다). 이미 받는 중이면 아무것도 하지 않는다.
    public func download(_ resource: ResourceDescriptor) {
        guard !resource.isLink, downloadTasks[resource.id] == nil, let current = host, makeAPI(current.fqdn) != nil else { return }
        guard direct?.mayReach(current) == true || tunnelUsable() else { return }
        let generation = hostGeneration
        transferResources[resource.id] = resource
        fileDownloads[resource.id] = .downloading
        fileProgress[resource.id] = FileTransferProgress(received: 0, total: resource.size, startedAt: clock.now)
        log(.info, "files", "파일 받기 시작: \(resource.name) \(resource.size)바이트")
        notifyTransfer(resource, .receiving)
        let throttle = ProgressThrottle()
        let report: FileDownloader.Progress = { [weak self] received, expected in
            guard throttle.shouldReport(received, expected) else { return }
            Task { @MainActor in self?.noteProgress(resource, received: received, generation: generation) }
        }
        downloadTasks[resource.id] = Task { [weak self] in
            let result: Result<URL, any Error>
            do {
                guard let self else { throw CancellationError() }
                result = .success(try await self.viaHost(current, tunnel: { await self.connectedForTransfer() }, route: { direct in
                    if direct { self.directDownloads.insert(resource.id) } else { self.directDownloads.remove(resource.id) }
                }) { try await $0.download(resource, progress: report) })
            } catch {
                result = .failure(error)
            }
            guard let self else { return }
            self.directDownloads.remove(resource.id)
            self.downloadTasks[resource.id] = nil
            // 사용자가 그만둔 받기는 `cancelDownload`가 이미 상태를 지우고 알렸다. 그 사이 끝난 결과는 버린다.
            let wasCancelled = self.cancelledDownloads.remove(resource.id) != nil
            guard generation == self.hostGeneration, !wasCancelled else {
                if case .success(let temp) = result { try? FileManager.default.removeItem(at: temp) }
                return
            }
            self.transferResources[resource.id] = nil
            defer { self.fileProgress[resource.id] = nil }
            switch result {
            case .success(let temp):
                do {
                    try self.receivedStore.save(temp, as: resource, liveResourceIDs: Set(self.resources.map(\.id)))
                    self.fileDownloads[resource.id] = nil
                    self.log(.info, "files", "파일 받음: \(resource.name)")
                    self.notifyTransfer(resource, .received, received: resource.size)
                } catch {
                    try? FileManager.default.removeItem(at: temp)
                    let message = Self.fileSaveFailedMessage(for: error)
                    self.fileDownloads[resource.id] = .failed(message)
                    self.log(.error, "files", "파일 저장 실패: \(resource.name) \(error)")
                    self.notifyTransfer(resource, .failed(message))
                }
                self.reloadReceivedFiles()
            case .failure(let error) where error is CancellationError:
                self.fileDownloads[resource.id] = nil
                self.notifyTransfer(resource, .cancelled)
            case .failure(let error):
                let message = error is VPNNotConnected ? Self.vpnNotConnectedMessage(for: self.tunnel) : Self.message(for: error)
                self.fileDownloads[resource.id] = .failed(message)
                self.log(.warning, "files", "파일 받기 실패: \(resource.name) \(message) [\((error as? HostAPIError)?.message ?? String(describing: error))]")
                self.notifyTransfer(resource, .failed(message))
            }
        }
    }

    /// 앱을 다시 띄운 뒤 iOS가 이어 가던 전송을 넘겨받는다. 진행 중인 파일 id를 돌려준다.
    /// 앱이 시작할 때 한 번 부른다(시험은 부르지 않는다: 실제 백그라운드 세션을 만든다).
    @discardableResult
    public func attachBackgroundTransfers(_ downloader: FileDownloader = .shared) async -> [String] {
        let transfers = await downloader.attach { [weak self] event in
            Task { @MainActor in self?.handleOrphan(event) }
        }
        var active: [String] = []
        for t in transfers {
            guard let resource = Self.resource(from: t.context), downloadTasks[resource.id] == nil else { continue }
            active.append(resource.id)
            transferResources[resource.id] = resource
            fileDownloads[resource.id] = .downloading
            fileProgress[resource.id] = FileTransferProgress(received: t.received, total: resource.size, startedAt: clock.now)
            log(.info, "files", "백그라운드 전송 이어받음: \(resource.name) \(t.received)/\(resource.size)바이트")
            notifyTransfer(resource, .receiving, received: t.received)
        }
        return active
    }

    @ObservationIgnored private var orphanThrottles: [String: ProgressThrottle] = [:]
    /// 받는 중인 전송의 항목. 목록에서 빠진 뒤에도 취소를 알릴 수 있게 둔다.
    @ObservationIgnored private var transferResources: [String: ResourceDescriptor] = [:]
    /// 사용자가 그만둔 받기. 늦게 끝난 결과를 버리는 데 쓴다(이 실행에서 시작한 받기 / iOS에서 넘겨받은 전송).
    @ObservationIgnored private var cancelledDownloads: Set<String> = []
    @ObservationIgnored private var cancelledOrphans: Set<String> = []

    /// 앱을 다시 띄운 뒤 iOS가 넘겨준 전송의 소식을 화면 상태에 반영한다. 사용자가 그만둔 전송의 소식은 버린다.
    func handleOrphan(_ event: FileDownloader.OrphanEvent) {
        switch event {
        case .progress(_, let context, let received, let expected):
            guard let resource = Self.resource(from: context), downloadTasks[resource.id] == nil,
                  !cancelledOrphans.contains(resource.id)
            else { return }
            let throttle = orphanThrottles[resource.id] ?? ProgressThrottle()
            orphanThrottles[resource.id] = throttle
            guard throttle.shouldReport(received, expected) else { return }
            transferResources[resource.id] = resource
            fileDownloads[resource.id] = .downloading
            fileProgress[resource.id] = FileTransferProgress(received: received, total: resource.size,
                                                             startedAt: fileProgress[resource.id]?.startedAt ?? clock.now)
            notifyTransfer(resource, .receiving, received: received)
        case .finished(_, let context, let result):
            guard let resource = Self.resource(from: context), cancelledOrphans.remove(resource.id) == nil else {
                if case .success(let (file, _)) = result { try? FileManager.default.removeItem(at: file) }
                return
            }
            orphanThrottles[resource.id] = nil
            transferResources[resource.id] = nil
            fileProgress[resource.id] = nil
            switch result {
            case .success(let (file, response)):
                do {
                    do {
                        try HostAPI.checkDownloaded(file: file, response: response, resource: resource)
                    } catch {
                        throw OrphanFailure(message: Self.message(for: error))
                    }
                    do {
                        try receivedStore.save(file, as: resource, liveResourceIDs: Set(resources.map(\.id)))
                    } catch {
                        throw OrphanFailure(message: Self.fileSaveFailedMessage(for: error))
                    }
                    fileDownloads[resource.id] = nil
                    log(.info, "files", "파일 받음(백그라운드): \(resource.name)")
                    notifyTransfer(resource, .received, received: resource.size)
                } catch {
                    try? FileManager.default.removeItem(at: file)
                    let message = (error as? OrphanFailure)?.message ?? Self.message(for: error)
                    fileDownloads[resource.id] = .failed(message)
                    log(.warning, "files", "백그라운드 파일 확인·저장 실패: \(resource.name) \(message)")
                    notifyTransfer(resource, .failed(message))
                }
                reloadReceivedFiles()
            case .failure(let error) where error is CancellationError:
                fileDownloads[resource.id] = nil
                notifyTransfer(resource, .cancelled)
            case .failure(let error):
                let message = HostAPIError.connectionFailed("\(error)").userMessage
                fileDownloads[resource.id] = .failed(message)
                log(.warning, "files", "백그라운드 파일 받기 실패: \(resource.name) \(error)")
                notifyTransfer(resource, .failed(message))
            }
        }
    }

    private struct OrphanFailure: Error { var message: String }

    /// 받은 파일을 Documents에 두지 못한 이유의 안내.
    nonisolated static func fileSaveFailedMessage(for error: any Error) -> String {
        if (error as? CocoaError)?.code == .fileWriteInvalidFileName {
            return String(localized: "파일 이름이 올바르지 않아 저장하지 못했습니다.")
        }
        return String(localized: "iPhone에 저장하지 못했습니다. 저장 공간을 확인하세요.")
    }

    nonisolated static func resource(from context: Data?) -> ResourceDescriptor? {
        context.flatMap { try? RDJSON.decoder().decode(ResourceDescriptor.self, from: $0) }
    }

    private func noteProgress(_ resource: ResourceDescriptor, received: Int64, generation: Int) {
        guard generation == hostGeneration, fileDownloads[resource.id] == .downloading else { return }
        fileProgress[resource.id] = FileTransferProgress(received: received, total: resource.size, startedAt: fileProgress[resource.id]?.startedAt)
        notifyTransfer(resource, .receiving, received: received)
    }

    private func notifyTransfer(_ resource: ResourceDescriptor, _ phase: FileTransferUpdate.Phase, received: Int64? = nil) {
        let progress = FileTransferProgress(received: received ?? fileProgress[resource.id]?.received ?? 0, total: resource.size)
        onFileTransfer?(FileTransferUpdate(resourceID: resource.id, name: resource.name, progress: progress, phase: phase))
    }

    /// 받기를 그만둔다. 이 실행에서 시작한 받기와, 앱을 다시 띄운 뒤 iOS에서 넘겨받은 전송에 모두 쓴다.
    /// 화면 상태를 바로 지우고 취소를 알린다. 그 뒤에 도착한 결과는 저장하지 않는다.
    public func cancelDownload(_ resourceID: String) {
        let task = downloadTasks[resourceID]
        guard task != nil || fileDownloads[resourceID] == .downloading else { return }
        if task != nil { cancelledDownloads.insert(resourceID) } else { cancelledOrphans.insert(resourceID) }
        task?.cancel()
        downloader.cancel(key: resourceID)
        orphanThrottles[resourceID] = nil
        if let resource = transferResources.removeValue(forKey: resourceID) ?? resources.first(where: { $0.id == resourceID }) {
            log(.info, "files", "파일 받기 취소: \(resource.name)")
            notifyTransfer(resource, .cancelled)
        }
        fileDownloads[resourceID] = nil
        fileProgress[resourceID] = nil
    }

    /// `name`은 Documents 안의 파일 이름(`ReceivedFile.name`)이다.
    public func deleteReceivedFile(_ name: String) {
        do {
            try receivedStore.delete(name)
        } catch {
            log(.warning, "files", "파일 지우기 실패: \(name) \(error)")
            filesError = String(localized: "파일을 지우지 못했습니다. 파일 앱에서 다른 앱이 쓰고 있지 않은지 확인하세요.")
        }
        reloadReceivedFiles()
    }

    /// 파일 앱에서 바꾼 내용을 다시 읽는다.
    public func reloadReceivedFiles() {
        receivedFiles = receivedStore.list()
    }

    private func failRefresh(_ message: String, code: String? = nil, detail: String? = nil) {
        log(.warning, "builds", "목록 받기 실패: \(detail ?? message)")
        refreshError = message
        refreshErrorCode = code
        lastError = message
    }

    // MARK: 설치

    /// 설치 세션을 만들고 설치 창을 연 뒤 진행을 확인한다. 같은 빌드의 설치가 진행 중이면 아무것도 하지 않는다.
    public func install(_ build: BuildDescriptor) {
        let id = build.id
        guard installTasks[id] == nil else { return }
        guard let current = host, let api = makeAPI(current.fqdn) else { return }
        if let active = activeSessions[id] {
            // 멈춘 확인을 이어 간다(새 세션을 만들지 않는다).
            startSessionPolling(buildID: id, api: api, active: active)
            return
        }
        // 케이블이 꽂혀 있으면 VPN 없이 시작한다. Mac의 케이블이 아니면 작업 안에서 VPN 설치로 넘어간다.
        guard direct?.mayReachByCable(current) == true || tunnelUsable() else { return }
        log(.info, "install", "설치 요청: \(build.displayName) \(build.version) (\(build.buildNumber)) \(id)")
        installs[id] = .preparing
        let token = UUID()
        let generation = hostGeneration
        installTasks[id] = Running(token: token, task: Task { [weak self] in
            await self?.runInstall(buildID: id, api: api, token: token, generation: generation)
        })
    }

    /// 전송 중인 빌드의 진행. 전송 중이 아니면 `nil`.
    public func installProgress(for buildID: String) -> InstallProgress? {
        installs[buildID]?.progress
    }

    /// 끝난(완료·만료·실패) 설치 상태를 지운다. 진행 중이면 아무것도 하지 않는다.
    public func clearInstall(_ buildID: String) {
        guard installTasks[buildID] == nil, activeSessions[buildID] == nil,
              let state = installs[buildID], !state.isInProgress
        else { return }
        installs[buildID] = nil
    }

    /// 설치 창을 닫았거나 취소했을 때 같은 세션의 설치 창을 다시 연다. iOS 설치기를 기다릴 때만 동작한다.
    /// 호스트는 같은 세션의 매니페스트를 여러 번 내준다(docs/protocol.md 설치 세션).
    public func reopenInstaller(_ buildID: String) async {
        guard installs[buildID] == .waitingForInstaller, let active = activeSessions[buildID], let installURL = active.installURL else { return }
        let generation = hostGeneration
        let opened = await opener.open(installURL)
        guard generation == hostGeneration else { return }
        if !opened { lastError = Self.reopenFailedMessage }
    }

    /// iOS 설치기를 기다리는 설치를 그만둔다. 진행 확인을 멈추고 상태를 지운다.
    /// Mac의 세션은 그대로 두며 제한 시간이 지나면 만료된다. 다시 설치하면 새 세션을 연다.
    public func cancelInstall(_ buildID: String) {
        guard installs[buildID] == .waitingForInstaller else { return }
        installTasks[buildID]?.task.cancel()
        installTasks[buildID] = nil
        activeSessions[buildID] = nil
        installs[buildID] = nil
    }

    private func runInstall(buildID id: String, api: HostAPI, token: UUID, generation: Int) async {
        defer { finishInstallTask(id, token: token) }
        // USB 케이블로 Mac에 꽂혀 있으면 Mac이 케이블로 설치한다(VPN을 켜지 않는다).
        if await installOverCable(buildID: id, generation: generation) { return }
        guard generation == hostGeneration, !Task.isCancelled else {
            if generation == hostGeneration, installs[id] == .preparing { installs[id] = nil }
            return
        }
        // 설치 세션을 만들기 전에 VPN이 연결돼 있게 한다(꺼져 있으면 자동으로 켠다).
        guard await connectedForTransfer() else {
            guard generation == hostGeneration, installs[id] == .preparing else { return }
            installs[id] = Task.isCancelled ? nil : .failed(message: Self.vpnNotConnectedMessage(for: tunnel))
            return
        }
        guard generation == hostGeneration else { return }
        var sessionAPI = api
        let session: SessionResponse
        do {
            if let current = host, let officialAPI = makeOfficialTailscaleAPI(for: current) {
                do {
                    session = try await officialAPI.createSession(buildID: id)
                    sessionAPI = officialAPI
                } catch let error as HostAPIError where error.isConnectionFailure || error.code == "not_paired" || error.code == "too_many_attempts" {
                    officialTailscaleUnavailableUntil = clock.now.addingTimeInterval(60)
                    session = try await linkingOtherVPNNode(api) { try await $0.createSession(buildID: id) }
                }
            } else {
                session = try await linkingOtherVPNNode(api) { try await $0.createSession(buildID: id) }
            }
        } catch {
            guard generation == hostGeneration else { return }
            if Task.isCancelled || error is CancellationError {
                if installs[id] == .preparing { installs[id] = nil }
                return
            }
            installs[id] = Self.installState(for: error, creatingSession: true)
            return
        }
        guard generation == hostGeneration else { return }
        guard !Task.isCancelled else {
            if installs[id] == .preparing { installs[id] = nil }
            return
        }
        guard Self.isTrustedInstallURL(session.installUrl, manifestURL: session.manifestUrl, host: sessionAPI.host, policy: policy) else {
            installs[id] = .failed(message: Self.untrustedInstallURLMessage)
            return
        }
        log(.info, "install", "세션 \(session.sessionId) 만듦, 설치 창 여는 중: \(id)")
        let opened = await opener.open(session.installUrl)
        // 설치 창을 여는 동안 호스트를 잊었거나 바꿨으면 아무것도 쓰지 않는다.
        guard generation == hostGeneration else { return }
        guard opened else {
            installs[id] = .failed(message: Self.openFailedMessage)
            return
        }
        let active = ActiveSession(
            sessionID: session.sessionId,
            installURL: session.installUrl,
            deadline: clock.now.addingTimeInterval(timing.sessionTimeout),
            usesOfficialTailscale: sessionAPI.isOfficialTailscale
        )
        activeSessions[id] = active
        installs[id] = .waitingForInstaller
        // 확인이 멈췄으면(stopPolling) 세션을 남겨 두고 resumePolling에서 이어 간다.
        guard !Task.isCancelled else { return }
        await pollSession(buildID: id, api: sessionAPI, active: active, generation: generation)
    }

    /// Mac이 USB 케이블로 이 iPhone에 설치하게 한다(docs/protocol-addenda.md R).
    /// `true`면 케이블 설치로 끝까지 처리했다. `false`면 케이블 경로가 없거나 Mac이 받지 않아 VPN 설치로 가야 한다.
    private func installOverCable(buildID id: String, generation: Int) async -> Bool {
        guard let direct, let current = host, direct.mayReachByCable(current),
              let api = await direct.api(for: current, client: client, timeouts: timing.requestTimeouts), api.directLink == .cable
        else { return false }
        guard generation == hostGeneration, !Task.isCancelled else { return false }
        let started: CableInstallResponse
        do {
            started = try await api.startCableInstall(buildID: id)
        } catch let error as HostAPIError where error.isConnectionFailure {
            log(.info, "install", "USB 케이블 설치 요청 실패(\(error.code)), VPN 설치로 넘어감")
            direct.connectionFailed(final: false)
            directLink = nil
            return false
        } catch let error as HostAPIError where error.code == "not_paired" || error.code == "too_many_attempts" {
            log(.info, "install", "직접 연결 토큰을 Mac이 받지 않음(\(error.code)), VPN 설치로 넘어감")
            direct.rejected()
            directLink = nil
            return false
        } catch let error as HostAPIError where Self.cableInstallUnavailableCodes.contains(error.code) {
            // 이 Mac은 케이블 설치를 받지 않거나(이전 버전), 이 연결이 Mac에 꽂은 케이블이 아니다.
            log(.info, "install", "Mac이 USB 케이블 설치를 받지 않음(\(error.code)), VPN 설치로 넘어감")
            return false
        } catch {
            guard generation == hostGeneration else { return true }
            if Task.isCancelled || error is CancellationError {
                if installs[id] == .preparing { installs[id] = nil }
                return true
            }
            installs[id] = Self.installState(for: error, creatingSession: true)
            return true
        }
        guard generation == hostGeneration else { return true }
        log(.info, "install", "세션 \(started.sessionId) 만듦, Mac이 USB 케이블로 설치하는 중: \(id)")
        let active = ActiveSession(sessionID: started.sessionId, installURL: nil, deadline: clock.now.addingTimeInterval(timing.sessionTimeout))
        activeSessions[id] = active
        installs[id] = .installingOverCable
        guard !Task.isCancelled else { return true }
        await pollSession(buildID: id, api: api, active: active, generation: generation)
        return true
    }

    /// 케이블 설치를 받지 않는다는 뜻의 오류 코드: 경로를 모르는 이전 Mac(`not_found`), 케이블로 온 요청이 아님(`cable_required`).
    nonisolated static let cableInstallUnavailableCodes: Set<String> = ["not_found", "method_not_allowed", "cable_required"]

    /// 세션 진행을 물을 API. 케이블 설치의 세션은 지금 닿는 직접 경로로 묻고, 없으면 이미 연결된 VPN으로 묻는다(VPN을 켜지는 않는다).
    /// 공식 Tailscale 프록시(`:53443`)로 만든 세션은 쿨다운 중이 아니면 같은 경로로 묻고, 아니면 내장 Swiftail로 넘어간다.
    private func statusAPI(for active: ActiveSession, default api: HostAPI) async -> HostAPI? {
        if active.cable {
            guard let current = host else { return nil }
            if let direct = await direct?.api(for: current, client: client, timeouts: timing.requestTimeouts, cache: listCache) { return direct }
            return tunnelController.currentState() == .connected ? makeAPI(current.fqdn) : nil
        }
        if active.usesOfficialTailscale, let current = host {
            return makeOfficialTailscaleAPI(for: current) ?? makeAPI(current.fqdn) ?? api
        }
        return api
    }

    private func startSessionPolling(buildID id: String, api: HostAPI, active: ActiveSession) {
        let token = UUID()
        let generation = hostGeneration
        installTasks[id] = Running(token: token, task: Task { [weak self] in
            guard let self else { return }
            defer { self.finishInstallTask(id, token: token) }
            await self.pollSession(buildID: id, api: api, active: active, generation: generation)
        })
    }

    private func pollSession(buildID id: String, api: HostAPI, active: ActiveSession, generation: Int) async {
        func current() -> Bool { !Task.isCancelled && generation == hostGeneration }
        while true {
            if clock.now >= active.deadline {
                await finishSessionAfterDeadline(buildID: id, api: api, active: active, generation: generation)
                return
            }
            do { try await clock.sleep(for: timing.sessionPollInterval) } catch { return }
            guard current() else { return }
            let status: SessionStatus
            var polledAPI: HostAPI?
            do {
                // 케이블 경로가 잠깐 끊겼으면(잠금, 다시 꽂기) 다음 번에 다시 묻는다.
                guard let resolved = await statusAPI(for: active, default: api) else {
                    guard current() else { return }
                    continue
                }
                guard current() else { return }
                polledAPI = resolved
                status = try await resolved.sessionStatus(sessionID: active.sessionID)
            } catch let error as HostAPIError where error.isConnectionFailure {
                guard current() else { return }
                if active.cable { direct?.connectionFailed(final: false) }
                else if polledAPI?.isOfficialTailscale == true { officialTailscaleUnavailableUntil = clock.now.addingTimeInterval(60) }
                continue
            } catch let error as HostAPIError where polledAPI?.isOfficialTailscale == true && (error.code == "not_paired" || error.code == "too_many_attempts") {
                guard current() else { return }
                officialTailscaleUnavailableUntil = clock.now.addingTimeInterval(60)
                continue
            } catch {
                guard current(), !(error is CancellationError) else { return }
                conclude(id, Self.installState(for: error, creatingSession: false))
                return
            }
            guard current() else { return }
            if let terminal = Self.terminalState(status, cable: active.cable) {
                log(.info, "install", "세션 \(active.sessionID) \(status.state.rawValue): \(status.bytesServed)/\(status.size)바이트")
                conclude(id, terminal)
                return
            }
            let next = active.cable ? InstallState.installingOverCable : Self.progressState(status)
            if case .transferring = next, installs[id]?.progress == nil {
                log(.info, "install", "전송 시작: 세션 \(active.sessionID) \(status.state.rawValue)")
            }
            installs[id] = next
        }
    }

    /// 로컬 마감이 지나면 호스트에 한 번 더 묻고 끝난 상태(완료·만료·실패)면 그것을 따른다.
    /// 답을 못 받거나 아직 진행 중이면 시간 초과로 끝낸다.
    private func finishSessionAfterDeadline(buildID id: String, api: HostAPI, active: ActiveSession, generation: Int) async {
        var status: SessionStatus?
        if let resolved = await statusAPI(for: active, default: api) {
            do {
                status = try await resolved.sessionStatus(sessionID: active.sessionID)
            } catch let error as HostAPIError where resolved.isOfficialTailscale && (error.isConnectionFailure || error.code == "not_paired" || error.code == "too_many_attempts") {
                officialTailscaleUnavailableUntil = clock.now.addingTimeInterval(60)
                if let current = host, let fallback = makeAPI(current.fqdn) {
                    status = try? await fallback.sessionStatus(sessionID: active.sessionID)
                }
            } catch {}
        }
        guard !Task.isCancelled, generation == hostGeneration else { return }
        if let status, let terminal = Self.terminalState(status, cable: active.cable) {
            conclude(id, terminal)
        } else {
            conclude(id, .failed(message: active.cable ? Self.cableInstallTimeoutMessage : Self.installTimeoutMessage))
        }
    }

    /// 케이블 설치의 세션은 Mac이 설치를 마쳤을 때 `completed`가 되고, 실패하면 이유(`message`)가 온다.
    nonisolated private static func terminalState(_ status: SessionStatus, cable: Bool) -> InstallState? {
        switch status.state {
        case .completed: cable ? .installedOverCable : .completed
        case .expired: .expired
        case .failed:
            if cable, let message = status.message, !message.isEmpty { .failed(message: message) }
            else { .failed(message: cable ? cableInstallFailedMessage : sessionFailedMessage) }
        case .created, .manifestServed, .downloading: nil
        }
    }

    /// iOS는 설치 창에 앱 이름을 보여 주려고 매니페스트를 먼저 받는다(`manifest_served`). 사용자가 창을 닫거나 취소하면
    /// 세션은 거기서 멈추므로, IPA 전송(`downloading`)이 시작되기 전까지는 설치 창을 기다리는 상태로 둔다.
    /// 그래야 ‘다시 열기’와 ‘취소’가 마감까지 남는다.
    nonisolated private static func progressState(_ status: SessionStatus) -> InstallState {
        switch status.state {
        case .created, .manifestServed: .waitingForInstaller
        default: .transferring(bytesServed: status.bytesServed, size: status.size)
        }
    }

    nonisolated private static func installState(for error: any Error, creatingSession: Bool) -> InstallState {
        if let api = error as? HostAPIError {
            if api.code == "session_expired" { return .expired }
            if creatingSession, api.code == HostAPIError.timedOutCode {
                return .failed(message: createSessionTimeoutMessage)
            }
        }
        return .failed(message: message(for: error))
    }

    private func conclude(_ id: String, _ state: InstallState) {
        switch state {
        case .completed: log(.info, "install", "전송 완료: \(id)")
        case .installedOverCable: log(.info, "install", "USB 케이블 설치 완료: \(id)")
        case .expired: log(.warning, "install", "세션 만료: \(id)")
        case .failed(let message): log(.error, "install", "설치 실패: \(id): \(message)")
        default: break
        }
        installs[id] = state
        activeSessions[id] = nil
    }

    private func finishInstallTask(_ id: String, token: UUID) {
        if installTasks[id]?.token == token { installTasks[id] = nil }
    }

    /// 호스트가 만드는 설치 주소(sessions.go)와 정확히 같은 꼴인지 확인한다.
    ///
    /// - `itms-services://?action=download-manifest&url=<매니페스트>`: authority·경로·조각이 없고, 쿼리는 `action`과 `url` 하나씩뿐.
    /// - 매니페스트: `https`, 사용자 정보 없음, 포트 없음 또는 443, 쿼리·조각 없음, 호스트가 페어링한 주소와 같음,
    ///   경로가 `/i/<43자 base64url 토큰>/manifest.plist`, 같은 응답의 `manifestUrl`과 같음.
    /// - 테스트 정책(`allowsLoopback`)은 루프백 호스트에 한해 `http`와 다른 포트를 허용한다.
    nonisolated static func isTrustedInstallURL(_ url: URL, manifestURL: URL?, host: String, policy: HostPolicy) -> Bool {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              comps.scheme == "itms-services",
              comps.percentEncodedHost?.isEmpty ?? true,
              comps.user == nil, comps.password == nil, comps.port == nil,
              comps.percentEncodedPath.isEmpty,
              comps.fragment == nil,
              let items = comps.queryItems, items.count == 2,
              items.filter({ $0.name == "action" }).count == 1,
              items.filter({ $0.name == "url" }).count == 1,
              items.first(where: { $0.name == "action" })?.value == "download-manifest",
              let manifestText = items.first(where: { $0.name == "url" })?.value,
              let manifest = URLComponents(string: manifestText),
              manifest.user == nil, manifest.password == nil,
              manifest.query == nil, manifest.fragment == nil,
              let manifestHost = manifest.percentEncodedHost?.lowercased()
        else { return false }

        let expectedHost: String
        let expectedPort: Int?
        if let parsedExpected = URLComponents(string: "https://\(host)"), let h = parsedExpected.host?.lowercased(), let p = parsedExpected.port {
            expectedHost = h
            expectedPort = p
        } else {
            expectedHost = host.lowercased()
            expectedPort = nil
        }
        guard manifestHost == expectedHost else { return false }

        let loopbackTest = policy.allowsLoopback && HostPolicy.loopbackHost(expectedHost) != nil
        if loopbackTest {
            guard manifest.scheme == "https" || manifest.scheme == "http" else { return false }
        } else if let expectedPort {
            guard manifest.scheme == "https", manifest.port == expectedPort else { return false }
        } else {
            guard manifest.scheme == "https", manifest.port == nil || manifest.port == 443 else { return false }
        }
        guard isManifestPath(manifest.percentEncodedPath) else { return false }
        if let manifestURL, manifestURL.absoluteString != manifestText { return false }
        return true
    }

    nonisolated private static func isManifestPath(_ path: String) -> Bool {
        let prefix = "/i/", suffix = "/manifest.plist"
        guard path.hasPrefix(prefix), path.hasSuffix(suffix) else { return false }
        let token = path.dropFirst(prefix.count).dropLast(suffix.count)
        return token.count == 43 && token.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "_" || $0 == "-"
        }
    }

    // MARK: 폴링 중단·재개

    /// 진행 확인(설치 진행)을 멈추고 진행 중인 짝 맺기를 그만둔다. 앱이 백그라운드로 가거나 화면이 사라질 때 부른다.
    /// 설치 상태는 그대로 두고 `resumePolling()`으로 이어 간다. 짝 맺기는 연결과 1회용 제안이 걸려 있어 이어 갈 수 없다.
    public func stopPolling() {
        isBackgrounded = true
        backgroundCount += 1
        // 진행 중인 짝 맺기뿐 아니라 VPN을 기다리는 제안도 그만둔다(1회용 비밀이라 쥐고 있지 않는다).
        if pairing != nil || queuedPairing != nil {
            cancelPairing()
            lastError = Self.pairingInterruptedMessage
        }
        for running in installTasks.values { running.task.cancel() }
        installTasks = [:]
        activeRefresh?.task.cancel()
        activeRefresh = nil
        isRefreshing = false
        iconFetch?.task.cancel()
        iconFetch = nil
        resumeTask?.cancel()
        resumeTask = nil
    }

    /// 멈춘 설치 진행 확인을 다시 시작한다.
    public func resumePolling() {
        // 앱이 다시 활성이 됐다. 네트워크가 바뀌었을 수 있으니 직접 경로를 다시 찾는다.
        noteNetworkChange()
        isBackgrounded = false
        if let current = host, let api = makeAPI(current.fqdn) {
            for (id, active) in activeSessions where installTasks[id] == nil {
                startSessionPolling(buildID: id, api: api, active: active)
            }
        }
    }

    // MARK: 호스트 잊기

    /// 페어링한 Mac을 잊고 VPN을 끈다.
    public func forgetHost() async {
        autoAccountJoinSuppressed = true
        autoAccountJoinTask?.cancel()
        autoAccountJoinTask = nil
        await forgetPushRegistration()
        stopPolling()
        cancelPairing()
        pendingConfirmation = nil
        refreshQueued = false
        lastApprovedFingerprint = nil
        resetHostScopedState()
        store.clear()
        direct?.forget()
        directLink = nil
        host = nil
        phase = .unpaired
        needsTunnel = false
        lastError = nil
        vpnAutoStarted = false
        await tunnelController.disconnect()
        tunnel = tunnelController.currentState()
    }

    private func resetHostScopedState() {
        hostGeneration &+= 1
        pendingPairRequests = []
        pairingApprovalRefused = false
        decidingPairRequestID = nil
        isLoadingPairRequests = false
        pairRequestsError = nil
        pairRequestRefreshesInFlight = 0
        for running in installTasks.values { running.task.cancel() }
        installTasks = [:]
        activeSessions = [:]
        installs = [:]
        for task in downloadTasks.values { task.cancel() }
        downloadTasks = [:]
        fileDownloads = [:]
        fileProgress = [:]
        transferResources = [:]
        cancelledDownloads = []
        cancelledOrphans = []
        orphanThrottles = [:]
        resources = []
        resourcesLoadedAt = nil
        resourcesFromCache = false
        filesError = nil
        resourceSnapshots.clear()
        listCache.clear()
        speedTestTask?.cancel()
        speedTestTask = nil
        speedTestPhase = .idle
        reviews = []
        reviewsSupported = false
        reviewError = nil
        reviewMedia = [:]
        reviewOutboxFailures = [:]
        reviewDraftFailures = [:]
        for task in reviewOperations.values { task.cancel() }
        reviewOperations = [:]
        agentBoard = nil
        agentError = nil
        builds = []
        iconFetch?.task.cancel()
        iconFetch = nil
        buildsLoadedAt = nil
        remoteProjects = []
        activeRefresh?.task.cancel()
        activeRefresh = nil
        isRefreshing = false
        refreshError = nil
        refreshErrorCode = nil
        resumeTask?.cancel()
        resumeTask = nil
        officialTailscaleUnavailableUntil = nil
    }

    // MARK: 경로 선택 (docs/protocol-addenda.md O)

    /// 네트워크 경로가 바뀌었다(Wi-Fi ↔ 셀룰러, 다른 Wi-Fi, USB 케이블을 꽂거나 뽑음). 다음 요청에서 직접 경로를 다시 찾고 유휴 연결을 비운다.
    public func noteNetworkChange() {
        let transport = self.transport
        Task { await transport.resetConnections() }
        officialTailscaleUnavailableUntil = nil
        guard let direct else { return }
        direct.invalidate()
        directLink = nil
    }

    /// Mac의 공식 Tailscale 직접 전송 API. Mac이 `tailscaleHost`를 알렸고 쿨다운 중이 아니면 돌려준다.
    /// 기기 토큰이 있으면 함께 싣고, 없으면 같은 Tailscale 계정 인증(`Tailscale-User-Login`)을 사용한다.
    private func makeOfficialTailscaleAPI(for current: PairedHost) -> HostAPI? {
        guard let tsHost = current.tailscaleHost else { return nil }
        if let until = officialTailscaleUnavailableUntil, clock.now < until { return nil }
        let authorization = direct?.linkAuthorization(for: current)
        return HostAPI(
            tailscaleHost: tsHost,
            authorization: authorization,
            transport: transport,
            client: client,
            timeouts: timing.requestTimeouts,
            cache: listCache,
            cacheScope: current.hostId
        )
    }

    /// 직접 경로가 있거나 VPN이 연결돼 있다(꺼져 있으면 자동으로 켠다).
    private func reachable(_ current: PairedHost) async -> Bool {
        if let api = await direct?.api(for: current, client: client, timeouts: timing.requestTimeouts, cache: listCache) {
            directLink = api.directLink ?? .network
            return true
        }
        directLink = nil
        return await connectedForTransfer()
    }

    /// `work`를 Mac에 보낸다. 같은 네트워크면 직접 경로로 보내고, 연결 오류면 한 번 다시 찾아 보낸 뒤
    /// VPN(tailnet) 경로로 넘어간다. 직접 경로가 토큰을 거절하면 VPN 경로로 보내고 다시 등록한다.
    /// VPN 경로는 `ensure`가 `true`일 때만 쓴다(아니면 `VPNNotConnected`).
    /// 설치는 이 함수를 거치지 않는다: 설치 주소는 tailnet 이름이어야 iOS가 받는다.
    private func viaHost<T>(
        _ current: PairedHost,
        tunnel ensure: () async -> Bool,
        route: (Bool) -> Void = { _ in },
        _ work: (HostAPI) async throws -> T
    ) async throws -> T {
        if let direct {
            for attempt in 0..<2 {
                guard let api = await direct.api(for: current, client: client, timeouts: timing.requestTimeouts) else { break }
                let link = api.directLink ?? .network
                if directLink != link { log(.info, "direct", link == .cable ? "USB 케이블로 Mac에 직접 연결" : "같은 네트워크의 Mac에 직접 연결") }
                directLink = link
                route(true)
                do {
                    return try await work(api)
                } catch let error as HostAPIError where error.isConnectionFailure {
                    log(.info, "direct", "직접 연결 실패(\(error.code)), \(attempt == 0 ? "다시 찾음" : "VPN 경로로 넘어감")")
                    direct.connectionFailed(final: attempt == 1)
                } catch let error as HostAPIError where error.code == "not_paired" || error.code == "too_many_attempts" {
                    log(.info, "direct", "직접 연결 토큰을 Mac이 받지 않음(\(error.code)), VPN 경로로 다시 등록")
                    direct.rejected()
                    break
                }
            }
            directLink = nil
        }
        route(false)
        guard await ensure(), let api = makeAPI(current.fqdn) else { throw VPNNotConnected() }
        if let officialAPI = makeOfficialTailscaleAPI(for: current) {
            do {
                return try await work(officialAPI)
            } catch let error as HostAPIError where error.isConnectionFailure || error.code == "not_paired" || error.code == "too_many_attempts" {
                officialTailscaleUnavailableUntil = clock.now.addingTimeInterval(60)
                log(.info, "vpn", "공식 Tailscale 직접 전송 실패(\(error.code)), 내장 Swiftail로 전환")
            }
        }
        let result = try await linkingOtherVPNNode(api, work)
        // VPN 경로가 살아 있을 때 직접 연결 등록을 해 둔다(같은 Wi-Fi에 오면 VPN 없이 쓴다).
        if let direct, host?.hostId == current.hostId { await direct.enrollIfNeeded(using: api, host: current) }
        return result
    }

    /// tailnet 경로의 `work`를 보낸다. 다른 앱의 VPN(공식 Tailscale 앱 등)으로 보낸 요청을 Mac이 `not_paired`로 거절하면
    /// 그 VPN의 노드를 기기 토큰으로 이 기기 항목에 묶고(docs/protocol-addenda.md S) 한 번 다시 보낸다.
    private func linkingOtherVPNNode<T>(_ api: HostAPI, _ work: (HostAPI) async throws -> T) async throws -> T {
        do {
            return try await work(api)
        } catch let error as HostAPIError where error.code == "not_paired" && !api.isDirect && tunnelController.vpnHolder == .other {
            guard let current = host else { throw error }
            try await linkOtherVPNNode(using: api, host: current)
            return try await work(api)
        }
    }

    /// 다른 앱의 VPN 노드를 이 기기 항목에 묶거나, 같은 Tailscale 계정으로 자동 합류한다.
    /// 로그에는 결과와 오류 코드만 남기고 토큰은 남기지 않는다.
    private func linkOtherVPNNode(using api: HostAPI, host current: PairedHost) async throws {
        var linkFailureCode = "no_device_token"
        if let authorization = direct?.linkAuthorization(for: current) {
            do {
                let linked = try await api.linkNode(authorization: authorization)
                log(.info, "link", "다른 앱의 VPN 노드를 이 기기에 묶음: \(linked.nodeName)")
                return
            } catch let error as HostAPIError where !error.isConnectionFailure && error.code != HostAPIError.protocolMismatchCode {
                log(.info, "link", "다른 앱의 VPN 노드를 묶지 못함(\(error.status) \(error.code))")
                if error.code == "node_login_mismatch" { throw error }
                linkFailureCode = error.code
            }
        } else {
            log(.info, "link", "다른 앱의 VPN 노드를 Mac이 모름. 기기 토큰이 없어 같은 계정 자동 연결을 시도함")
        }

        // 기기 토큰이 없거나 거절됐으면 같은 Tailscale 계정 자동 합류(POST /v1/pair/account)로 한 번 더 복구한다.
        do {
            let joined = try await api.joinByAccount(deviceName: PairingDeviceName.sanitized(deviceName))
            if joined.state == .approved {
                log(.info, "link", "다른 앱의 VPN 노드가 같은 Tailscale 계정으로 자동 연결됨: \(joined.deviceId)")
                return
            }
        } catch let error as HostAPIError where !error.isConnectionFailure && error.code != HostAPIError.protocolMismatchCode {
            log(.info, "link", "다른 앱의 VPN 같은 계정 자동 연결 실패(\(error.status) \(error.code))")
            if error.code == "account_mismatch" {
                throw HostAPIError(status: error.status, code: "node_login_mismatch", message: error.message)
            }
        }
        throw HostAPIError(status: 403, code: HostAPIError.otherVPNUnlinkedCode, message: linkFailureCode)
    }

    // MARK: VPN

    /// VPN 구성을 확인(`prepare`)한 뒤 VPN을 켠다.
    public func connectTunnel() async {
        guard !Task.isCancelled else { return }
        vpnAutoStarted = false
        do {
            try await tunnelController.prepare()
        } catch {
            guard !(error is CancellationError) else { return }
            tunnel = tunnelController.currentState()
            lastError = Self.tunnelPrepareFailedMessage
            return
        }
        // 구성을 저장하는 동안 이 동작이 취소됐으면 VPN을 켜지 않는다.
        guard !Task.isCancelled else { return }
        do {
            try await tunnelController.connect()
        } catch {
            guard !(error is CancellationError) else { return }
            tunnel = tunnelController.currentState()
            lastError = Self.tunnelConnectFailedMessage
            return
        }
        tunnelDidChange(tunnelController.currentState())
    }

    public func disconnectTunnel() async {
        vpnAutoStarted = false
        await tunnelController.disconnect()
        tunnel = tunnelController.currentState()
    }

    /// 사용자가 모델을 거치지 않고 VPN을 켜거나 껐다(이 앱으로 넘겨받기, 짝 앱의 요청).
    /// 그 VPN은 자동으로 켠 것이 아니므로 자동으로 끄지 않는다.
    public func noteManualVPNChange() {
        vpnAutoStarted = false
    }

    /// 모델을 거치지 않고 켠 이 앱의 VPN을 자동으로 켠 것으로 본다(어느 VPN도 꺼져 있을 때 설치 때문에 켠 경우).
    /// Mac이 필요한 일이 없어지면 자동으로 켠 VPN과 같은 규칙으로 끈다.
    public func noteAutoStartedVPN() {
        vpnAutoStarted = true
        startIdleWatch()
    }

    // MARK: VPN 자동 켜기·끄기 (docs/protocol-addenda.md N)

    /// 같은 네트워크에서 직접 닿을 수 있거나, VPN이 연결돼 있거나, 꺼져 있어도 Mac이 필요할 때 자동으로 켤 수 있다.
    public var canReachHost: Bool {
        if let host, direct?.mayReach(host) == true { return true }
        let state = tunnelController.currentState()
        return state == .connected || autoStartTask != nil || autoStartDecision(state) == .start
    }

    private func autoStartDecision(_ state: TunnelState) -> AutoVPNPolicy.Start {
        AutoVPNPolicy.start(state: state, holder: tunnelController.vpnHolder, configuration: tunnelController.autoStartConfiguration)
    }

    /// VPN이 연결돼 있으면 `true`. 꺼져 있고 자동으로 켤 수 있으면 켜고, 연결되거나 실패할 때까지 기다린다.
    /// 이미 자동으로 켜는 중이면 그 결과를 함께 기다린다.
    private func autoStartTunnel() async -> Bool {
        let state = tunnelController.currentState()
        if state == .connected { return true }
        if let running = autoStartTask { return await running.value }
        guard autoStartDecision(state) == .start else { return false }
        let task = Task { [weak self] in await self?.performAutoStart() ?? false }
        autoStartTask = task
        return await task.value
    }

    private func performAutoStart() async -> Bool {
        isAutoStartingVPN = true
        defer {
            isAutoStartingVPN = false
            autoStartTask = nil
        }
        if let message = lastError, Self.tunnelMessages.contains(message) { lastError = nil }
        log(.info, "vpn", "Mac 연결이 필요해 VPN을 자동으로 켬")
        do {
            try await tunnelController.connectAutomatically()
        } catch {
            log(.warning, "vpn", "VPN 자동 켜기 실패: \(error.localizedDescription)")
            tunnel = tunnelController.currentState()
            return false
        }
        idle.noteNeed()
        let connected = await waitForAutoStart()
        // 켠 직후에는 iOS가 아직 상태를 알려 주지 않아 누가 켰는지 알 수 없다. 기다린 뒤에 본다.
        // 그사이 다른 앱의 VPN이 켜졌으면 그것을 쓴다. 그 VPN은 끄지 않는다.
        vpnAutoStarted = tunnelController.vpnHolder == .thisApp
        if vpnAutoStarted { startIdleWatch() }
        if !connected { log(.warning, "vpn", "자동으로 켠 VPN이 연결되지 않음: \(tunnelController.currentState().logText)") }
        // 연결됐으면 VPN을 기다리던 페어링·새로고침을 이어 간다.
        tunnelDidChange(tunnelController.currentState())
        return connected
    }

    /// 자동으로 켠 VPN이 연결될 때까지 기다린다. 로그인이 필요하거나 오류면 바로 `false`.
    private func waitForAutoStart() async -> Bool {
        let interval = timing.autoStartPollInterval
        let step = Double(interval.components.seconds) + Double(interval.components.attoseconds) / 1e18
        let steps = max(1, Int((timing.autoStartTimeout / max(step, 0.001)).rounded(.up)))
        // 켜기를 부른 직후에는 iOS가 아직 꺼짐으로 알려 줄 수 있다. 잠깐은 꺼짐도 기다린다.
        let offGrace = max(1, Int((3 / max(step, 0.001)).rounded(.up)))
        var sawActive = false
        for index in 0..<steps {
            switch tunnelController.currentState() {
            case .connected: return true
            case .needsLogin, .failed: return false
            case .off:
                if sawActive || index >= offGrace { return false }
            case .connecting, .disconnecting:
                sawActive = true
            }
            do { try await clock.sleep(for: interval) } catch { return false }
        }
        return tunnelController.currentState() == .connected
    }

    /// VPN을 기다리게 된 페어링을 위해 VPN을 자동으로 켠다. 켤 수 없으면 아무것도 하지 않는다.
    /// 돌려주는 작업은 페어링을 그만두면 취소된다.
    private func autoStartForQueuedWork() -> Task<Void, Never>? {
        guard autoStartTask != nil || autoStartDecision(tunnelController.currentState()) == .start else { return nil }
        return Task { [weak self] in
            guard let self, !(await self.autoStartTunnel()) else { return }
            if self.queuedPairing != nil || self.refreshQueued { self.lastError = Self.tunnelMessage(for: self.tunnel) }
        }
    }

    /// 설치·파일 받기를 시작해도 되는가. VPN이 연결돼 있거나 자동으로 켤 수 있으면 `true`,
    /// 아니면 VPN 안내를 띄운다. 실제 연결은 작업 안에서 `connectedForTransfer()`가 기다린다.
    private func tunnelUsable() -> Bool {
        let state = tunnelController.currentState()
        if state != .connected, autoStartTask != nil || autoStartDecision(state) == .start {
            idle.noteNeed()
            return true
        }
        return ensureTunnel(queue: nil)
    }

    /// 설치·파일 받기·보내기 바로 앞에서 VPN 연결을 확인한다. 안내 문구는 바꾸지 않는다.
    private func connectedForTransfer() async -> Bool {
        let connected = await autoStartTunnel()
        tunnel = tunnelController.currentState()
        if connected { idle.noteNeed() }
        return connected
    }

    /// 새로고침처럼 VPN이 연결되면 이어 할 수 있는 동작. 자동으로 켜지 못했으면 `ensureTunnel`과 같이 안내하고 기억한다.
    private func connectedTunnel(queue action: Deferred?) async -> Bool {
        if tunnelController.currentState() != .connected { _ = await autoStartTunnel() }
        return ensureTunnel(queue: action)
    }

    /// Mac이 필요한 일이 남았는가. 남아 있으면 자동으로 켠 VPN을 끄지 않는다.
    var hasVPNNeed: Bool {
        autoStartTask != nil || !activeMediaStreams.isEmpty || refreshWorkInFlight > 0 || iconFetch != nil || isSendingLogs || isSendingCrashes
            || !installTasks.isEmpty || !activeSessions.isEmpty || installs.values.contains(where: \.isInProgress)
            || downloadTasks.keys.contains { !directDownloads.contains($0) }
            || fileDownloads.contains { $0.value == .downloading && !directDownloads.contains($0.key) }
            || reviewMedia.contains { entry in
                if case .downloading = entry.value, !directDownloads.contains(entry.key) { return true }
                return false
            }
            || pairing != nil || queuedPairing != nil
    }

    /// 자동으로 켠 VPN을 쓸 일이 없어졌는지 주기적으로 본다. 다시 부르면 새로 센다.
    private func startIdleWatch() {
        idleTask?.cancel()
        idle = AutoVPNIdle()
        let clock = clock
        let interval = timing.autoOffCheckInterval
        let token = UUID()
        idleToken = token
        idleTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await clock.sleep(for: interval) } catch { return }
                guard let self, self.idleToken == token, await self.idleTick() else { return }
            }
        }
    }

    /// 계속 지켜봐야 하면 `true`.
    private func idleTick() async -> Bool {
        let action = idle.check(now: clock.now, autoStarted: vpnAutoStarted, holder: tunnelController.vpnHolder,
                                state: tunnelController.currentState(), hasNeed: hasVPNNeed, delay: timing.autoOffDelay)
        switch action {
        case .keep:
            return true
        case .forget:
            vpnAutoStarted = false
            return false
        case .turnOff:
            log(.info, "vpn", "자동으로 켠 VPN을 \(Int(timing.autoOffDelay))초 동안 쓰지 않아 끔")
            vpnAutoStarted = false
            await tunnelController.disconnect()
            tunnel = tunnelController.currentState()
            return false
        }
    }

    private func tunnelDidChange(_ state: TunnelState) {
        let previous = tunnel
        if state != tunnel { log(state.isFailure ? .warning : .info, "vpn", "VPN 상태: \(state.logText)") }
        tunnel = state
        guard state == .connected else { return }
        let becameConnected = previous != .connected
        let hasConnectionRefreshError = refreshErrorCode == HostAPIError.connectionFailedCode || refreshErrorCode == HostAPIError.timedOutCode
        let recoverFailedRefresh = becameConnected && host != nil && !isBackgrounded && activeRefresh == nil && hasConnectionRefreshError
        guard needsTunnel || queuedPairing != nil || refreshQueued || recoverFailedRefresh else {
            if becameConnected {
                let transport = self.transport
                Task { await transport.resetConnections() }
            }
            return
        }
        // 앱이 화면에 없는 동안 연결된 것으로는 1회용 제안을 보내지 않는다.
        if queuedPairing != nil, isBackgrounded {
            cancelPairing()
            lastError = Self.pairingInterruptedMessage
        }
        // 앱용 페어링은 이 앱의 터널이 연결됐을 때만 이어 간다. 바깥 VPN만 연결돼 있으면 그대로 기다린다.
        let waitsForOwnTunnel = queuedPairing != nil && !ownTunnelConnected
        needsTunnel = waitsForOwnTunnel
        if let message = lastError, Self.tunnelMessages.contains(message) { lastError = nil }
        if waitsForOwnTunnel { lastError = Self.pairingNeedsOwnTunnelMessage }
        var queued: PairingProposal?
        if !waitsForOwnTunnel {
            queued = queuedPairing
            queuedPairing = nil
        }
        let runRefresh = refreshQueued || recoverFailedRefresh
        refreshQueued = false
        if let queued { startPairing(queued) }
        if runRefresh {
            resumeTask?.cancel()
            resumeTask = Task { [weak self] in
                guard let self else { return }
                if becameConnected { await self.transport.resetConnections() }
                await self.refresh()
                self.resumeTask = nil
            }
        } else if becameConnected {
            let transport = self.transport
            Task { await transport.resetConnections() }
            maybeAutoConnectSingleAccountHost()
        }
    }

    private enum Deferred { case refresh }

    /// VPN이 연결돼 있으면 `true`. 아니면 안내를 띄우고, 연결되면 이어 할 동작을 기억한다.
    /// 앱용 페어링은 `startPairing`이 따로 기억한다.
    private func ensureTunnel(queue action: Deferred?) -> Bool {
        tunnel = tunnelController.currentState()
        if tunnel == .connected {
            needsTunnel = false
            idle.noteNeed()
            return true
        }
        needsTunnel = true
        switch action {
        case .refresh: refreshQueued = true
        case nil: break
        }
        lastError = Self.tunnelMessage(for: tunnel)
        return false
    }

    // MARK: 로그

    /// 쌓인 로그를 페어링한 Mac에 보낸다. 목록을 받은 뒤에도 자동으로 부른다.
    /// VPN이 꺼져 있으면 자동으로 켤 수 있을 때만 켜서 보낸다. 보내지 못하면 로그를 남겨 두고 다음에 다시 보낸다.
    public func sendLogs() async {
        guard !isSendingLogs, let current = host, makeAPI(current.fqdn) != nil, canReachHost else { return }
        isSendingLogs = true
        defer { isSendingLogs = false }
        guard await reachable(current) else { return }
        let generation = hostGeneration
        while generation == hostGeneration {
            let batch = logBook.nextBatch()
            if batch.isEmpty {
                logsSentAt = clock.now
                logSendError = nil
                return
            }
            do {
                _ = try await viaHost(current, tunnel: { [self] in await connectedForTransfer() }) { try await $0.sendLogs(batch) }
            } catch {
                guard !(error is CancellationError), !(error is VPNNotConnected) else { return }
                let message = Self.message(for: error)
                if logSendError != message {
                    log(.warning, "logs", "로그 보내기 실패: \(Self.logDetail(for: error))")
                }
                logSendError = message
                return
            }
            logBook.markSent(batch)
        }
    }

    /// 크래시 기록을 모으고 Mac에 보낸다. 이미 있는 기록이면 아무것도 하지 않는다.
    public func addCrash(_ report: CrashReport) async {
        guard report.text.utf8.count <= CrashReport.maxTextBytes else {
            log(.warning, "crash", "크래시 기록이 너무 커서 받지 않음: \(report.name) \(report.text.utf8.count)바이트")
            return
        }
        guard let item = crashBook.add(report) else { return }
        log(report.kind == .feedback ? .info : .error, "crash", "\(report.kind.label) 기록 \(item.id): \(report.name), \(report.bundleId) \(report.appVersion), \(report.crashedAt.formatted(Date.ISO8601FormatStyle()))")
        await sendCrashes()
    }

    /// 아직 보내지 않은 크래시 기록을 페어링한 Mac에 보낸다. 보내지 못하면 남겨 두고 다음에 다시 보낸다.
    public func sendCrashes() async {
        guard !isSendingCrashes, !crashBook.unsent.isEmpty, let current = host, makeAPI(current.fqdn) != nil,
              canReachHost
        else { return }
        isSendingCrashes = true
        defer { isSendingCrashes = false }
        guard await reachable(current) else { return }
        let generation = hostGeneration
        for item in crashBook.unsent where generation == hostGeneration {
            guard let report = crashBook.report(item) else { continue }
            do {
                try await viaHost(current, tunnel: { [self] in await connectedForTransfer() }) { try await $0.sendCrash(report) }
            } catch {
                guard !(error is CancellationError), !(error is VPNNotConnected) else { return }
                crashSendError = Self.message(for: error)
                return
            }
            crashBook.markSent(item.id)
        }
        crashSendError = nil
    }

    /// 로그 한 줄을 남긴다. 앱 수준 일(시작, 화면 전환)도 이것으로 남긴다.
    public func log(_ level: DeviceLogEntry.Level, _ source: String, _ message: String) {
        logBook.log(level, source, message)
    }

    // MARK: 새 빌드·파일 알림 (docs/protocol-addenda.md P)

    /// 이 앱이 알림 등록을 쓰는가(업데이트 앱은 `false`).
    public var isPushAvailable: Bool { push != nil }

    /// 설정 화면에 보이는 등록 상태.
    public var pushStatus: PushStatus {
        guard push != nil, pushEnabled else { return .off }
        guard let host else { return .pending }
        if pushUnsupportedHosts.contains(host.hostId) { return .unsupported }
        if let record = pushRecord, record.hostId == host.hostId, pushToken.map(record.matches(token:)) ?? true { return .registered }
        return .pending
    }

    /// 알림 스위치를 바꾼다. 권한은 앱이 먼저 받는다. 지금 닿는 경로(직접 연결·연결된 VPN)가 있으면 바로 Mac에 맞추고,
    /// 없으면 다음 새로고침 때 한다(이것만을 위해 VPN을 켜지 않는다).
    public func setPushEnabled(_ enabled: Bool) async {
        guard let push else { return }
        if enabled != pushEnabled { log(.info, "push", "새 빌드·파일 알림 \(enabled ? "켬" : "끔")") }
        push.store.enabled = enabled
        pushEnabled = enabled
        await syncPushIfReachable()
    }

    /// iOS가 준 기기 토큰(16진수). 바뀌었으면 지금 닿는 경로로 등록하고, 없으면 다음 새로고침 때 한다.
    public func receivePushToken(_ token: String) async {
        guard push != nil else { return }
        let normalized = token.lowercased()
        guard normalized != pushToken else { return }
        pushToken = normalized
        log(.info, "push", "기기 토큰 받음: \(normalized.pushTokenPrefix)")
        await syncPushIfReachable()
    }

    /// 알림을 눌러 앱이 열렸다. 갈 탭은 앱이 정하고, 모델은 목록을 새로 받는다(VPN 자동 켜기 규칙을 그대로 따른다).
    /// 목록을 새로 받고, 동작 버튼을 눌렀으면 그 항목을 찾아 돌려준다. 설치·열기는 화면 쪽이 한다.
    /// 그 사이 항목이 목록에서 빠졌으면 `.none`(목록만 보인다).
    @discardableResult
    public func openNotification(_ open: PushOpen) async -> PushFollowUp {
        log(.info, "push", "알림 열림: \(open.target) \(open.action)")
        await refresh()
        guard let id = open.id else { return .none }
        if open.target == .files, !resources.contains(where: { $0.id == id }) {
            // 파일 알림의 항목이 목록에 없다(Mac에서 지웠거나 목록을 받지 못했다). 파일 탭에서 알린다.
            log(.warning, "push", "알림의 파일이 목록에 없음: \(id)")
            filesError = Self.notifiedFileMissingMessage
            return .none
        }
        guard open.action != .show else { return .none }
        let followUp: PushFollowUp = switch open.action {
        case .show: .none
        case .install: builds.first { $0.id == id }.map(PushFollowUp.install) ?? .none
        case .openLink: resources.first { $0.id == id }.flatMap(\.link).flatMap(URL.init(string:)).map(PushFollowUp.openLink) ?? .none
        case .download: resources.first { $0.id == id && !$0.isLink }.map(PushFollowUp.download) ?? .none
        case .reviewOpen, .approve, .hold: reviews.contains { $0.id == id } ? .openReview(id) : .none
        }
        if followUp == .none { log(.warning, "push", "알림의 항목이 목록에 없음: \(id)") }
        return followUp
    }

    private func pushAction(for current: PairedHost) -> PushRegistrationPolicy.Action {
        guard let push else { return .none }
        return PushRegistrationPolicy.action(
            enabled: pushEnabled, token: pushToken, bundleId: push.bundleId, hostId: current.hostId,
            record: pushRecord, pendingRemoval: push.store.pendingRemoval,
            confirmedThisRun: pushConfirmed != nil && pushConfirmed == pushRecord,
            unsupported: pushUnsupportedHosts.contains(current.hostId))
    }

    /// 기록을 바꾼다. `nil`이면 지울 Mac 표시도 함께 지운다(Mac이 지웠음을 확인했거나 지울 수 없다).
    private func setPushRecord(_ record: PushRecord?) {
        push?.store.record = record
        pushRecord = record
        if record == nil {
            pushConfirmed = nil
            push?.store.pendingRemoval = nil
        }
    }

    /// 요청을 VPN을 켜지 않고 지금 닿는 경로로 보낸다. 다른 요청과 같이 직접 연결이 먼저고, 연결 오류나 토큰 거절이면
    /// 이미 연결된 VPN으로 넘어간다. 닿지 않으면 `VPNNotConnected`.
    private func viaReachable<T>(_ current: PairedHost, _ work: (HostAPI) async throws -> T) async throws -> T {
        try await viaHost(current, tunnel: { [self] in tunnelController.currentState() == .connected }, work)
    }

    private func syncPushIfReachable() async {
        guard push != nil, let current = host, pushAction(for: current) != .none else { return }
        await syncPush(host: current, generation: hostGeneration)
    }

    /// 판단(`PushRegistrationPolicy`)대로 등록하거나 지운다. 하는 사이 값이 바뀌었으면 한 번 더 맞춘다.
    /// Mac에 닿지 않으면 네트워크가 필요 없는 일만 하고 나머지는 다음 새로고침으로 미룬다.
    private func syncPush(host current: PairedHost, generation: Int) async {
        guard push != nil, !isSyncingPush, !isForgettingPush else { return }
        isSyncingPush = true
        defer {
            isSyncingPush = false
            let waiters = pushSyncWaiters
            pushSyncWaiters = []
            for waiter in waiters { waiter.resume() }
        }
        for _ in 0..<3 {
            guard generation == hostGeneration, !isForgettingPush else { return }
            switch pushAction(for: current) {
            case .none:
                return
            case .forget:
                setPushRecord(nil)
                return
            case .register(let record):
                // 판단은 지금 토큰으로 했다(기록에는 해시만 있다).
                guard let token = pushToken else { return }
                // 응답을 잃어도 Mac에는 등록됐을 수 있다. 끄면 Mac이 지웠다고 확인할 때까지 지우기를 보낸다.
                push?.store.pendingRemoval = current.hostId
                let api: HostAPI
                do {
                    api = try await viaReachable(current) { api in
                        try await api.registerPushToken(token: token, bundleId: record.bundleId)
                        return api
                    }
                } catch is VPNNotConnected {
                    log(.info, "push", "Mac에 닿지 않아 알림 등록을 다음 연결로 미룸")
                    return
                } catch let error as HostAPIError where error.code == "not_found" {
                    guard generation == hostGeneration else { return }
                    pushUnsupportedHosts.insert(current.hostId)
                    log(.info, "push", "이 Mac은 알림 등록을 지원하지 않음")
                    return
                } catch {
                    guard !(error is CancellationError) else { return }
                    log(.warning, "push", "알림 등록 실패(다음 새로고침 때 다시 시도): \(Self.message(for: error))")
                    return
                }
                guard generation == hostGeneration else { return }
                setPushRecord(record)
                pushConfirmed = record
                log(.info, "push", "알림 등록: 토큰 \(token.pushTokenPrefix) \(api.isDirect ? "직접 연결" : "VPN")")
            case .remove:
                // 응답을 잃어도 Mac은 지웠을 수 있다. 다시 켜면 반드시 다시 등록하도록 확인 표시를 먼저 내린다.
                pushConfirmed = nil
                do {
                    try await viaReachable(current) { try await $0.removePushToken() }
                } catch is VPNNotConnected {
                    log(.info, "push", "Mac에 닿지 않아 알림 등록 지우기를 다음 연결로 미룸")
                    return
                } catch let error as HostAPIError where error.code == "not_found" {
                    // 알림 등록을 모르는 Mac에는 지울 것이 없다.
                } catch {
                    guard !(error is CancellationError) else { return }
                    log(.warning, "push", "알림 등록 지우기 실패(다음 새로고침 때 다시 시도): \(Self.message(for: error))")
                    return
                }
                guard generation == hostGeneration else { return }
                setPushRecord(nil)
                log(.info, "push", "Mac에서 알림 등록을 지움")
            }
        }
    }

    /// Mac을 잊기 전에: 닿는 경로(직접 연결, 실패하면 이미 연결된 VPN)가 있으면 Mac에서 토큰을 지우고, 어느 쪽이든 기록을 비운다.
    /// 실패해도 잊기는 막지 않는다. 잊은 뒤에는 그 Mac과 인증이 끊겨 다시 시도할 수 없지만,
    /// Mac에서 페어링을 해제하면 코어가 기기 항목과 함께 토큰을 지운다.
    private func forgetPushRegistration() async {
        guard let push else { return }
        // 가고 있는 등록이 삭제보다 늦게 도착하면 Mac에 토큰이 남는다. 등록이 끝난 뒤에 지운다.
        isForgettingPush = true
        defer { isForgettingPush = false }
        if isSyncingPush {
            await withCheckedContinuation { pushSyncWaiters.append($0) }
        }
        if let current = host,
           pushRecord?.hostId == current.hostId || push.store.pendingRemoval == current.hostId,
           !pushUnsupportedHosts.contains(current.hostId) {
            do {
                try await viaReachable(current) { try await $0.removePushToken() }
                log(.info, "push", "Mac을 잊기 전에 알림 등록을 지움")
            } catch is VPNNotConnected {
                log(.info, "push", "Mac에 닿지 않아 잊기 전에 알림 등록을 지우지 못함")
            } catch {
                log(.info, "push", "Mac을 잊기 전에 알림 등록을 지우지 못함: \(Self.message(for: error))")
            }
        }
        setPushRecord(nil)
    }

    // MARK: 에이전트 요청

    public static let agentUnsupportedMessage = String(localized: "Mac의 RemoteDebug 앱이 에이전트 요청을 지원하지 않습니다. Mac 앱을 업데이트하세요.")

    /// Mac의 에이전트 상태(받는지, 프로젝트, 최근 요청)를 다시 받는다. VPN이 연결돼 있을 때만 한다.
    public func refreshAgent() async {
        guard let current = host, tunnel == .connected, let api = makeAPI(current.fqdn) else { return }
        let generation = hostGeneration
        do {
            let board = try await api.agentBoard()
            guard generation == hostGeneration else { return }
            agentBoard = board
            agentError = nil
        } catch let error as HostAPIError where error.code == "not_found" {
            guard generation == hostGeneration else { return }
            agentBoard = nil
            agentError = Self.agentUnsupportedMessage
        } catch {
            guard !(error is CancellationError), generation == hostGeneration else { return }
            agentError = Self.message(for: error)
        }
    }

    /// 요청을 Mac의 에이전트에 보낸다. 실패하면 안내 문구를 돌려준다.
    public func sendAgentRequest(_ submission: AgentSubmission) async -> String? {
        guard let current = host, let api = makeAPI(current.fqdn) else { return String(localized: "페어링한 Mac이 없습니다.") }
        guard tunnel == .connected else { return String(localized: "VPN을 켠 뒤 다시 보내세요.") }
        do {
            let id = try await api.submitAgentRequest(submission)
            log(.info, "agent", "에이전트 요청 \(id) 보냄")
        } catch let error as HostAPIError where error.code == "agent_disabled" {
            return String(localized: "Mac이 iPhone의 요청을 받지 않습니다. Mac 앱의 에이전트 화면에서 켜세요.")
        } catch let error as HostAPIError where error.code == "not_found" {
            return Self.agentUnsupportedMessage
        } catch {
            log(.warning, "agent", "에이전트 요청 실패: \(Self.message(for: error))")
            return Self.message(for: error)
        }
        await refreshAgent()
        return nil
    }

    public func cancelAgentRequest(_ id: String) async {
        guard let current = host, tunnel == .connected, let api = makeAPI(current.fqdn) else { return }
        do {
            try await api.cancelAgentRequest(id: id)
        } catch {
            guard !(error is CancellationError) else { return }
            agentError = Self.message(for: error)
        }
        await refreshAgent()
    }

    // MARK: 속도 측정

    /// 페어링한 Mac까지의 왕복 지연·다운로드·업로드 속도를 측정한다.
    /// `preferVPN`이 `true`면 같은 Wi-Fi 직접 연결로 우회하지 않고 VPN(tailnet) 경로를 우선 측정하며,
    /// VPN을 쓸 수 없을 때만 직접 연결로 내려간다. 실제 측정한 경로는 결과의 `route`에 기록한다.
    @discardableResult
    public func runSpeedTest(
        configuration: SpeedTestConfiguration = .standard,
        preferVPN: Bool = true,
        currentPeerPath: (@MainActor () async -> PeerPath?)? = nil
    ) async -> SpeedTestResult? {
        speedTestTask?.cancel()
        guard let current = host else {
            speedTestPhase = .failed(String(localized: "페어링한 Mac이 없습니다."))
            return nil
        }
        let generation = hostGeneration
        let task = Task<SpeedTestResult?, Never> { [weak self] in
            guard let self else { return nil }
            let resolved = await self.resolveSpeedTestAPI(for: current, preferVPN: preferVPN)
            guard !Task.isCancelled, self.hostGeneration == generation else {
                if self.hostGeneration == generation { self.speedTestPhase = .idle }
                return nil
            }
            guard let (api, usedDirect) = resolved else {
                self.speedTestPhase = .failed(String(localized: "Mac에 연결할 수 없습니다. VPN 연결 상태를 확인하세요."))
                return nil
            }
            let mono = ContinuousClock()
            do {
                self.speedTestPhase = .measuringLatency
                for _ in 0..<configuration.latencyWarmupCount {
                    try Task.checkCancellation()
                    try await api.speedTestLatency(timeout: min(15, configuration.timeoutSeconds))
                }
                var samplesMs: [Double] = []
                samplesMs.reserveCapacity(configuration.latencySampleCount)
                for _ in 0..<configuration.latencySampleCount {
                    try Task.checkCancellation()
                    let t0 = mono.now
                    try await api.speedTestLatency(timeout: min(15, configuration.timeoutSeconds))
                    let elapsed = t0.duration(to: mono.now)
                    samplesMs.append(Self.milliseconds(elapsed))
                }
                let latency = SpeedTestLatency(samplesMs: samplesMs)

                try Task.checkCancellation()
                self.speedTestPhase = .measuringDownload
                let dlStart = mono.now
                let downloaded = try await api.speedTestDownload(bytes: configuration.downloadBytes, timeout: configuration.timeoutSeconds)
                let dlSeconds = Self.seconds(dlStart.duration(to: mono.now))
                let download = SpeedTestTransfer(bytes: Int64(downloaded.count), durationSeconds: dlSeconds)

                try Task.checkCancellation()
                self.speedTestPhase = .measuringUpload
                let uploadPayload = SpeedTestPayload.bytes(count: configuration.uploadBytes)
                let ulStart = mono.now
                let uploadedBytes = try await api.speedTestUpload(uploadPayload, timeout: configuration.timeoutSeconds)
                let ulSeconds = Self.seconds(ulStart.duration(to: mono.now))
                let upload = SpeedTestTransfer(bytes: uploadedBytes, durationSeconds: ulSeconds)

                try Task.checkCancellation()
                let route: SpeedTestRoute
                if let usedDirect {
                    route = .direct(usedDirect)
                } else if api.isOfficialTailscale {
                    route = .officialTailscale
                } else {
                    let latestPath = await currentPeerPath?()
                    route = .vpn(latestPath)
                }
                guard !Task.isCancelled, self.hostGeneration == generation else {
                    if self.hostGeneration == generation { self.speedTestPhase = .idle }
                    return nil
                }
                let result = SpeedTestResult(
                    measuredAt: self.clock.now,
                    route: route,
                    latency: latency,
                    download: download,
                    upload: upload
                )
                self.speedTestPhase = .completed(result)
                self.log(.info, "speedtest", result.logSummary)
                return result
            } catch is CancellationError {
                if self.hostGeneration == generation { self.speedTestPhase = .idle }
                return nil
            } catch {
                guard !Task.isCancelled else {
                    if self.hostGeneration == generation { self.speedTestPhase = .idle }
                    return nil
                }
                let text = (error as? HostAPI.SpeedTestError)?.errorDescription ?? Self.message(for: error)
                if self.hostGeneration == generation {
                    self.speedTestPhase = .failed(text)
                    self.log(.warning, "speedtest", "속도 측정 실패: \(text)")
                }
                return nil
            }
        }
        speedTestTask = task
        let value = await task.value
        if speedTestTask == task { speedTestTask = nil }
        return value
    }

    /// 진행 중인 속도 측정을 취소하고 대기 상태로 돌린다.
    public func cancelSpeedTest() {
        speedTestTask?.cancel()
        speedTestTask = nil
        if speedTestPhase.isRunning {
            speedTestPhase = .idle
        }
    }

    private func resolveSpeedTestAPI(for current: PairedHost, preferVPN: Bool) async -> (HostAPI, DirectLinkKind?)? {
        if preferVPN {
            if await connectedForTransfer() {
                if let officialAPI = makeOfficialTailscaleAPI(for: current) {
                    if (try? await officialAPI.speedTestLatency(timeout: 3)) != nil {
                        return (officialAPI, nil)
                    }
                    officialTailscaleUnavailableUntil = clock.now.addingTimeInterval(60)
                }
                if let api = makeAPI(current.fqdn) {
                    return (api, nil)
                }
            }
            if let directAPI = await direct?.api(for: current, client: client, timeouts: timing.requestTimeouts, cache: listCache) {
                let kind = directAPI.directLink ?? .network
                directLink = kind
                return (directAPI, kind)
            }
            return nil
        } else {
            if let directAPI = await direct?.api(for: current, client: client, timeouts: timing.requestTimeouts, cache: listCache) {
                let kind = directAPI.directLink ?? .network
                directLink = kind
                return (directAPI, kind)
            }
            directLink = nil
            if await connectedForTransfer() {
                if let officialAPI = makeOfficialTailscaleAPI(for: current) {
                    if (try? await officialAPI.speedTestLatency(timeout: 3)) != nil {
                        return (officialAPI, nil)
                    }
                    officialTailscaleUnavailableUntil = clock.now.addingTimeInterval(60)
                }
                if let api = makeAPI(current.fqdn) {
                    return (api, nil)
                }
            }
            return nil
        }
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        seconds(duration) * 1_000
    }

    // MARK: 도움

    private func makeAPI(_ host: String) -> HostAPI? {
        HostAPI(host: host, policy: policy, transport: transport, client: client, timeouts: timing.requestTimeouts,
                cache: listCache, cacheScope: self.host?.hostId ?? host)
    }

    nonisolated static func message(for error: any Error) -> String {
        (error as? HostAPIError)?.userMessage ?? HostAPIError.invalidResponse(status: 0, "").userMessage
    }

    nonisolated static func logDetail(for error: any Error) -> String {
        guard let api = error as? HostAPIError else {
            return "\(message(for: error)) [\(String(describing: type(of: error)))]"
        }
        let suffix = api.message.isEmpty ? api.code : "\(api.code): \(api.message)"
        return "\(api.userMessage) [\(suffix)]"
    }

    /// 테스트용: 모델이 띄운 작업이 모두 끝날 때까지 기다린다.
    func waitForBackgroundWork() async {
        while true {
            if let autoStartTask {
                _ = await autoStartTask.value
                await Task.yield()
                continue
            }
            var tasks: [Task<Void, Never>] = installTasks.values.map(\.task) + Array(downloadTasks.values)
            if let pairing { tasks.append(pairing.task) }
            if let resumeTask { tasks.append(resumeTask) }
            if let iconFetch { tasks.append(iconFetch.task) }
            if tasks.isEmpty { return }
            for task in tasks { await task.value }
            await Task.yield()
        }
    }

    // MARK: 안내 문구

    public nonisolated static let tunnelOffMessage = String(localized: "VPN이 꺼져 있어 Mac에 연결할 수 없습니다. VPN을 켜세요.")
    public nonisolated static let tunnelConnectingMessage = String(localized: "VPN을 연결하는 중입니다. 연결되면 이어서 진행합니다.")
    public nonisolated static let tunnelNeedsLoginMessage = String(localized: "네트워크 계정 로그인이 필요합니다. 로그인한 뒤 VPN을 켜세요.")
    public nonisolated static let tunnelFailedMessage = String(localized: "VPN 연결에 실패했습니다. ‘다시 연결’을 누르세요.")
    public nonisolated static let pairingNeedsOwnTunnelMessage = String(localized: "다른 VPN이 켜져 있습니다. 이 앱의 VPN을 켜면 페어링을 이어서 진행합니다.")
    public nonisolated static let tunnelMessages: Set<String> = [tunnelOffMessage, tunnelConnectingMessage, tunnelNeedsLoginMessage, tunnelFailedMessage, pairingNeedsOwnTunnelMessage]
    public nonisolated static let tunnelPrepareFailedMessage = String(localized: "VPN 구성을 저장하지 못했습니다. VPN을 다시 켜고 'VPN 구성 추가' 알림이 뜨면 허용을 누르세요.")
    public nonisolated static let vpnNotConnectedMessage = String(localized: "VPN이 연결되지 않았습니다. VPN 상태를 확인한 뒤 다시 시도하세요.")
    public nonisolated static let vpnLoginBeforeRetryMessage = String(localized: "네트워크 계정 로그인이 필요합니다. 로그인한 뒤 다시 시도하세요.")

    /// 설치·파일 받기를 시작하려다 VPN이 연결되지 않았을 때의 안내.
    public nonisolated static func vpnNotConnectedMessage(for state: TunnelState) -> String {
        state.isNeedsLogin ? vpnLoginBeforeRetryMessage : vpnNotConnectedMessage
    }

    public nonisolated static let tunnelConnectFailedMessage = String(localized: "VPN을 켜지 못했습니다. 잠시 뒤 VPN을 다시 켜세요.")
    public nonisolated static let accountHostMismatchMessage = String(localized: "응답한 Mac의 주소가 연결하려던 Mac과 다릅니다. Mac의 QR 코드로 페어링하세요.")
    public nonisolated static let pairedAddressMismatchMessage = String(localized: "승인한 Mac의 주소가 링크와 다릅니다. Mac에 표시된 QR 코드로 다시 페어링하세요.")
    public nonisolated static let pairingInfoFailedMessage = String(localized: "Mac과 짝을 맺었지만 Mac 정보를 받지 못했습니다. VPN 연결을 확인하고 Mac에서 QR 코드를 새로 열어 다시 페어링하세요.")
    public nonisolated static let pairingInterruptedMessage = String(localized: "앱이 화면에서 벗어나 페어링이 중단되었습니다. Mac에서 QR 코드를 새로 열고 다시 시도하세요.")
    public nonisolated static let saveFailedMessage = String(localized: "페어링 정보를 저장하지 못했습니다. 앱을 다시 열면 다시 페어링해야 합니다.")
    public nonisolated static let notifiedFileMissingMessage = String(localized: "알림의 항목이 Mac 목록에 없습니다. Mac에서 지웠을 수 있습니다. 목록을 새로고침하세요.")
    public nonisolated static let hostChangedMessage = String(localized: "이 주소의 Mac이 페어링한 Mac과 다릅니다. 다시 페어링하세요.")
    public nonisolated static let openFailedMessage = String(localized: "설치 창을 열지 못했습니다. 설치를 다시 누르세요.")
    public nonisolated static let reopenFailedMessage = String(localized: "설치 창을 다시 열지 못했습니다. 설치를 취소한 뒤 다시 설치하세요.")
    public nonisolated static let untrustedInstallURLMessage = String(localized: "설치 주소가 페어링한 Mac을 가리키지 않아 열지 않았습니다. iPhone 앱과 Mac 앱을 최신 버전으로 맞추세요.")
    public nonisolated static let sessionExpiredMessage = InstallState.expiredMessage
    public nonisolated static let sessionFailedMessage = String(localized: "Mac에서 설치를 중단했습니다. Mac에서 빌드를 내렸거나 이 기기의 페어링이 해제되었을 수 있습니다. 빌드 목록을 새로고침하세요.")
    public nonisolated static let cableInstallFailedMessage = String(localized: "Mac이 USB 케이블로 설치하지 못했습니다. iPhone의 잠금을 풀고 케이블을 확인한 뒤 다시 설치하세요.")
    public nonisolated static let cableInstallTimeoutMessage = String(localized: "제한 시간 안에 USB 케이블 설치가 끝났는지 확인하지 못했습니다. 홈 화면에서 앱이 설치되었는지 확인하고, 없으면 다시 설치하세요.")
    public nonisolated static let installTimeoutMessage = String(localized: "제한 시간 안에 전송이 끝났는지 확인하지 못했습니다. 홈 화면에서 앱이 설치되었는지 확인하고, 없으면 다시 설치하세요.")
    public nonisolated static let createSessionTimeoutMessage = String(localized: "Mac이 빌드를 확인하는 동안 응답 시간이 지났습니다. 잠시 뒤 다시 설치하세요.")

    /// 앱용 페어링이 이 앱의 터널을 기다릴 때의 안내. 바깥 VPN이 연결돼 있으면 그 이유를 말한다.
    public nonisolated static func pairingTunnelMessage(for state: TunnelState) -> String {
        state == .connected ? pairingNeedsOwnTunnelMessage : tunnelMessage(for: state)
    }

    public nonisolated static func tunnelMessage(for state: TunnelState) -> String {
        switch state {
        case .connecting: tunnelConnectingMessage
        case .needsLogin: tunnelNeedsLoginMessage
        case .failed: tunnelFailedMessage
        case .off, .disconnecting, .connected: tunnelOffMessage
        }
    }
}


// MARK: - 검토 요청 (docs/protocol-addenda.md U)

extension ClientModel {
    public static let reviewUnsupportedMessage = String(localized: "Mac의 RemoteDebug 앱이 검토 요청을 지원하지 않습니다. Mac 앱을 업데이트하세요.")
    /// 백그라운드 동작 버튼이 Mac에 답을 보내는 데 쓰는 시간(초).
    public static let backgroundDecisionBudget: TimeInterval = 20

    public var activeHostPendingDecisions: [PendingReviewDecision] {
        guard let hostId = host?.hostId else { return [] }
        return pendingReviewDecisions.filter { $0.hostId == hostId }
    }

    public var orphanPendingDecisions: [PendingReviewDecision] {
        guard let hostId = host?.hostId else { return pendingReviewDecisions }
        return pendingReviewDecisions.filter { $0.hostId != hostId }
    }

    /// 탭 배지에 쓸 수: 현재 연결된 Mac의 열린 검토와 보내지 못한 답(같은 검토는 한 번).
    public var pendingReviewCount: Int {
        guard let hostId = host?.hostId else { return 0 }
        let activeQueued = pendingReviewDecisions.filter { $0.hostId == hostId }.map(\.reviewId)
        return Set(reviews.filter { $0.state.isOpen }.map(\.id) + activeQueued).count
    }

    public var hasActiveHostPendingReviews: Bool {
        guard let hostId = host?.hostId else { return false }
        return pendingReviewDecisions.contains { $0.hostId == hostId }
            || pendingReviewDrafts.contains { $0.hostId == hostId }
    }

    /// 이 검토에 보내지 못한 답이 있는가.
    public func queuedDecision(for reviewID: String) -> PendingReviewDecision? {
        pendingReviewDecisions.last { $0.reviewId == reviewID && $0.hostId == host?.hostId }
    }

    /// 이 검토에 동기화 대기 중인 초안이 있는가.
    public func queuedDraft(for reviewID: String) -> PendingReviewDraft? {
        pendingReviewDrafts.last { $0.reviewId == reviewID && $0.hostId == host?.hostId }
    }

    /// 저장된 Mac만 불러온다. 목록을 받지 않고 VPN도 켜지 않는다(화면 없이 깨어난 알림 동작 버튼이 쓴다).
    /// 화면이 뜨면 `restore()`가 이어서 목록을 받는다. Mac이 있으면 `true`.
    @discardableResult
    public func loadSavedHost() -> Bool {
        guard host == nil else { return true }
        guard let saved = store.load(), let fqdn = policy.validatedHost(saved.fqdn), fqdn == saved.fqdn else { return false }
        hostGeneration &+= 1
        host = saved
        hydrateResources(for: saved)
        savedHostNeedsRefresh = true
        if phase == .unpaired { phase = .paired }
        log(.info, "pairing", "저장된 Mac 불러옴(알림 동작): \(saved.hostName)")
        return true
    }

    fileprivate func refreshReviews(api: HostAPI, generation: Int) async {
        do {
            let list = try await api.reviews()
            guard generation == hostGeneration else { return }
            applyReviews(list)
        } catch let error as HostAPIError where error.code == "not_found" {
            // 검토 요청을 모르는 이전 Mac 앱.
            guard generation == hostGeneration else { return }
            reviews = []
            reviewsSupported = false
            reviewError = nil
        } catch {
            guard !(error is CancellationError), generation == hostGeneration else { return }
            reviewError = Self.message(for: error)
            log(.warning, "review", "검토 목록 받기 실패: \(Self.logDetail(for: error))")
        }
    }

    private func applyReviews(_ list: [ReviewItem]) {
        let sorted = list.sorted(by: ReviewItem.inboxOrder)
        if reviews.map(\.id) != sorted.map(\.id) || reviews.map(\.revision) != sorted.map(\.revision) {
            log(.info, "review", "검토 목록 \(sorted.count)개: " + sorted.map { "\($0.id) r\($0.revision) \($0.state.rawValue)" }.joined(separator: ", "))
        }
        reviews = sorted
        if !reviewsSupported { log(.info, "review", "Mac이 검토 요청을 지원함") }
        reviewsSupported = true
        reviewError = nil
        pruneReviewCache(keeping: sorted)
    }

    private func replaceReview(_ item: ReviewItem) {
        if let index = reviews.firstIndex(where: { $0.id == item.id }) { reviews[index] = item } else { reviews.append(item) }
        reviews.sort(by: ReviewItem.inboxOrder)
    }

    /// 검토 목록만 다시 받는다. 직접 경로가 있거나 VPN이 이미 연결돼 있을 때만 한다(검토 탭의 주기적 새로고침).
    public func refreshReviews() async {
        guard let current = host, makeAPI(current.fqdn) != nil else { return }
        let generation = hostGeneration
        do {
            let list = try await viaHost(current, tunnel: { [self] in tunnelController.currentState() == .connected }) { try await $0.reviews() }
            guard generation == hostGeneration else { return }
            applyReviews(list)
        } catch let error as HostAPIError where error.code == "not_found" {
            guard generation == hostGeneration else { return }
            reviews = []
            reviewsSupported = false
        } catch is VPNNotConnected {
            return
        } catch {
            guard !(error is CancellationError), generation == hostGeneration else { return }
            reviewError = Self.message(for: error)
        }
        await flushReviewOutbox()
        await flushReviewDrafts()
    }

    /// 앱 화면에서 답을 보낸다. VPN이 꺼져 있으면 자동으로 켤 수 있을 때 켠다. 닿지 못하면 이 iPhone에 두고 `queued`다.
    public func decide(
        _ item: ReviewItem,
        _ decision: ReviewDecisionKind,
        note: String = "",
        checklist: [ReviewChecklistResult]? = nil,
        annotations: [ReviewAnnotation]? = nil,
        mediaDecisions: [ReviewMediaDecision]? = nil,
        selections: [String: [String]]? = nil
    ) async -> ReviewSubmitOutcome {
        await submitDecision(
            reviewID: item.id,
            title: item.title,
            revision: item.revision,
            decision: decision,
            note: note,
            checklist: checklist,
            annotations: annotations,
            mediaDecisions: mediaDecisions,
            selections: selections,
            via: .app,
            tunnel: { [self] in await connectedForTransfer() }
        )
    }

    /// 알림의 동작 버튼(승인, 보류)이 백그라운드에서 보낸다. 직접 경로나 이미 연결된 VPN만 쓰고 VPN을 켜지 않는다.
    public func decideFromNotification(reviewID: String, revision: Int?, decision: ReviewDecisionKind) async -> ReviewSubmitOutcome {
        let known = reviews.first { $0.id == reviewID }
        guard let revision = revision ?? known?.revision else { return .failed(String(localized: "검토 항목을 찾지 못했습니다.")) }
        return await submitDecision(
            reviewID: reviewID,
            title: known?.title ?? "",
            revision: revision,
            decision: decision,
            note: "",
            checklist: nil,
            annotations: nil,
            mediaDecisions: nil,
            selections: nil,
            via: .notification,
            tunnel: { [self] in tunnelController.currentState() == .connected },
            deadline: Self.backgroundDecisionBudget
        )
    }

    private func runSerializedReviewOp<T: Sendable>(
        reviewID: String,
        _ work: @MainActor @escaping () async -> T
    ) async -> T {
        let previous = reviewOperations[reviewID]
        let task = Task { @MainActor () -> T in
            await previous?.value
            return await work()
        }
        let barrier = Task { @MainActor in _ = await task.value }
        reviewOperations[reviewID] = barrier
        let value = await task.value
        if reviewOperations[reviewID] == barrier {
            reviewOperations[reviewID] = nil
        }
        return value
    }

    private func submitDecision(
        reviewID: String,
        title: String,
        revision: Int,
        decision: ReviewDecisionKind,
        note: String,
        checklist: [ReviewChecklistResult]?,
        annotations: [ReviewAnnotation]?,
        mediaDecisions: [ReviewMediaDecision]?,
        selections: [String: [String]]?,
        via: ReviewDecisionVia,
        tunnel ensure: @escaping () async -> Bool,
        deadline: TimeInterval? = nil
    ) async -> ReviewSubmitOutcome {
        await runSerializedReviewOp(reviewID: reviewID) { [self] in
            guard let current = host, makeAPI(current.fqdn) != nil else {
                return .failed(String(localized: "페어링한 Mac이 없습니다."))
            }
            let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
            let known = reviews.first { $0.id == reviewID }
            if decision == .revise {
                let canRevise: Bool
                if let known {
                    let draft = (known.draft?.revision == revision) ? known.draft : nil
                    canRevise = ReviewRules.canRevise(
                        note: trimmed,
                        annotations: annotations ?? draft?.annotations ?? [],
                        checklist: checklist ?? draft?.checklist ?? [],
                        mediaDecisions: mediaDecisions ?? draft?.mediaDecisions ?? [],
                        item: known
                    )
                } else {
                    canRevise = !trimmed.isEmpty
                }
                if !canRevise {
                    return .failed(String(localized: "수정 요청에는 메모가 필요합니다."))
                }
            }
            let entry = PendingReviewDecision(
                reviewId: reviewID,
                title: title,
                revision: revision,
                decision: decision,
                note: trimmed,
                via: via,
                decisionId: UUID().uuidString,
                createdAt: clock.now,
                hostId: current.hostId,
                checklist: checklist,
                annotations: annotations,
                mediaDecisions: mediaDecisions,
                selections: selections
            )
            let generation = hostGeneration
            do {
                let item: ReviewItem
                if let deadline {
                    item = try await Self.withDeadline(deadline) { [self] in try await send(entry, current: current, ensure: ensure) }
                } else {
                    item = try await send(entry, current: current, ensure: ensure)
                }
                guard generation == hostGeneration else { return .sent(item) }
                replaceReview(item)
                removeFromOutbox(reviewID: reviewID)
                if decision != .hold {
                    removeDraftFromOutbox(reviewID: reviewID, hostID: current.hostId)
                }
                log(.info, "review", "검토 답 보냄: \(reviewID) r\(revision) \(decision.rawValue) (\(via.rawValue))")
                return .sent(item)
            } catch {
                let result = outcome(for: error)
                switch result {
                case .queued:
                    enqueue(entry)
                    if decision != .hold {
                        removeDraftFromOutbox(reviewID: reviewID, hostID: current.hostId)
                    }
                    log(.info, "review", "검토 답을 Mac에 보내지 못해 둠: \(reviewID) \(decision.rawValue)")
                case .changed:
                    removeDraftFromOutbox(reviewID: reviewID, hostID: current.hostId)
                    log(.info, "review", "검토 항목이 바뀌어 답을 보내지 않음: \(reviewID)")
                    if deadline == nil { await refreshReviews() }
                case .verificationIncomplete(let detail):
                    log(.info, "review", "승인 전 필수 확인 미완료: \(reviewID) \(detail)")
                default:
                    log(.warning, "review", "검토 답 실패: \(reviewID) \(Self.message(for: error))")
                }
                return result
            }
        }
    }

    /// 작성 중 초안을 Mac에 저장한다. 오프라인·미연결이면 초안 큐에 보관한다.
    @discardableResult
    public func saveReviewDraft(_ item: ReviewItem, request: ReviewDraftRequest) async -> ReviewDraftOutcome {
        await runSerializedReviewOp(reviewID: item.id) { [self] in
            guard let current = host, makeAPI(current.fqdn) != nil else {
                return .failed(String(localized: "페어링한 Mac이 없습니다."))
            }
            if let problem = ReviewRules.validateDraft(request, for: item) {
                return .failed(problem)
            }
            let entry = PendingReviewDraft(
                reviewId: item.id,
                title: item.title,
                revision: request.revision,
                baseVersion: request.baseVersion,
                note: request.note.trimmingCharacters(in: .whitespacesAndNewlines),
                checklist: request.checklist,
                annotations: request.annotations,
                mediaDecisions: request.mediaDecisions,
                selections: request.selections,
                createdAt: clock.now,
                hostId: current.hostId
            )
            let generation = hostGeneration
            do {
                let updated = try await viaHost(current, tunnel: { [self] in await connectedForTransfer() }) {
                    try await $0.saveReviewDraft(reviewID: item.id, request)
                }
                guard generation == hostGeneration else { return .saved(updated) }
                replaceReview(updated)
                removeDraftFromOutbox(reviewID: item.id, hostID: current.hostId)
                return .saved(updated)
            } catch {
                let res = draftOutcome(for: error)
                switch res {
                case .queued:
                    enqueueDraft(entry)
                    return .queued
                case .conflict:
                    removeDraftFromOutbox(reviewID: item.id, hostID: current.hostId)
                    let latest = try? await viaHost(current, tunnel: { [self] in tunnelController.currentState() == .connected }) {
                        try await $0.review(id: item.id)
                    }
                    if let latest, generation == hostGeneration {
                        replaceReview(latest)
                        return .conflict(latest)
                    }
                    return .conflict(nil)
                case .changed, .closed:
                    removeDraftFromOutbox(reviewID: item.id, hostID: current.hostId)
                    await refreshReviewsQuietly(current: current, generation: generation)
                    return res
                default:
                    return res
                }
            }
        }
    }

    private func send(_ entry: PendingReviewDecision, current: PairedHost, ensure: @escaping () async -> Bool) async throws -> ReviewItem {
        try await viaHost(current, tunnel: ensure) { try await $0.submitReviewDecision(reviewID: entry.reviewId, entry.request) }
    }

    private func outcome(for error: any Error) -> ReviewSubmitOutcome {
        if error is VPNNotConnected || error is DeadlineExceeded { return .queued }
        guard let error = error as? HostAPIError else { return error is CancellationError ? .queued : .failed(Self.message(for: error)) }
        if error.isConnectionFailure { return .queued }
        switch error.code {
        case "review_changed": return .changed
        case "review_closed": return .closed
        case "verification_incomplete": return .verificationIncomplete(error.userMessage)
        case "draft_conflict": return .draftConflict
        case "not_paired": return .notPaired
        case "not_found": return .failed(Self.reviewUnsupportedMessage)
        default: return .failed(error.userMessage)
        }
    }

    private func draftOutcome(for error: any Error) -> ReviewDraftOutcome {
        if error is VPNNotConnected || error is DeadlineExceeded { return .queued }
        guard let error = error as? HostAPIError else { return error is CancellationError ? .queued : .failed(Self.message(for: error)) }
        if error.isConnectionFailure { return .queued }
        switch error.code {
        case "draft_conflict": return .conflict(nil)
        case "review_changed": return .changed
        case "review_closed": return .closed
        case "not_paired": return .notPaired
        case "not_found": return .failed(Self.reviewUnsupportedMessage)
        default: return .failed(error.userMessage)
        }
    }

    private func enqueue(_ entry: PendingReviewDecision) {
        pendingReviewDecisions = ReviewOutbox.adding(entry, to: pendingReviewDecisions)
        reviewOutbox.save(pendingReviewDecisions)
    }

    private func removeFromOutbox(reviewID: String) {
        let before = pendingReviewDecisions.count
        pendingReviewDecisions.removeAll { $0.reviewId == reviewID && $0.hostId == host?.hostId }
        reviewOutboxFailures[reviewID] = nil
        if before != pendingReviewDecisions.count { reviewOutbox.save(pendingReviewDecisions) }
    }

    private func enqueueDraft(_ entry: PendingReviewDraft) {
        pendingReviewDrafts = ReviewOutbox.addingDraft(entry, to: pendingReviewDrafts)
        reviewDrafts.save(pendingReviewDrafts)
    }

    private func removeDraftFromOutbox(reviewID: String, hostID: String?) {
        let before = pendingReviewDrafts.count
        pendingReviewDrafts.removeAll { $0.reviewId == reviewID && $0.hostId == hostID }
        reviewDraftFailures[reviewID] = nil
        if before != pendingReviewDrafts.count { reviewDrafts.save(pendingReviewDrafts) }
    }

    /// 보내지 못한 답을 다시 보낸다. 직접 경로나 이미 연결된 VPN만 쓴다. 연결이 안 되면 멈추고 다음에 다시 한다.
    public func flushReviewOutbox() async {
        guard !isFlushingReviews, let current = host, makeAPI(current.fqdn) != nil else { return }
        let parts = ReviewOutbox.partition(pendingReviewDecisions, hostId: current.hostId, now: clock.now)
        if !parts.drop.isEmpty {
            log(.info, "review", "오래된 검토 답 \(parts.drop.count)개를 버림")
            pendingReviewDecisions.removeAll { entry in parts.drop.contains { $0.decisionId == entry.decisionId } }
            reviewOutbox.save(pendingReviewDecisions)
        }
        guard !parts.send.isEmpty else { return }
        isFlushingReviews = true
        defer { isFlushingReviews = false }
        let generation = hostGeneration
        for entry in parts.send {
            do {
                let item = try await send(entry, current: current, ensure: { [self] in tunnelController.currentState() == .connected })
                guard generation == hostGeneration else { return }
                replaceReview(item)
                removeFromOutbox(reviewID: entry.reviewId)
                log(.info, "review", "보내지 못했던 검토 답을 보냄: \(entry.reviewId) \(entry.decision.rawValue)")
            } catch {
                guard generation == hostGeneration else { return }
                let result = outcome(for: error)
                if result == .queued { return }
                pendingReviewDecisions.removeAll { $0.decisionId == entry.decisionId }
                reviewOutbox.save(pendingReviewDecisions)
                let message: String = switch result {
                case .changed: String(localized: "검토 항목이 바뀌어 보내지 않았습니다. 새 수정본을 확인하세요.")
                case .closed: String(localized: "이미 처리된 검토라 보내지 않았습니다.")
                case .verificationIncomplete(let text): text
                case .draftConflict: String(localized: "다른 기기에서 초안이 먼저 바뀌었습니다. 최신 내용을 확인하세요.")
                case .notPaired: String(localized: "이 iPhone은 Mac의 허용 목록에 없습니다.")
                case .failed(let text): text
                default: Self.message(for: error)
                }
                reviewOutboxFailures[entry.reviewId] = message
                log(.warning, "review", "보내지 못했던 검토 답을 Mac이 받지 않음: \(entry.reviewId) \(message)")
            }
        }
        await refreshReviewsQuietly(current: current, generation: generation)
    }

    private func refreshReviewsQuietly(current: PairedHost, generation: Int) async {
        guard let list = try? await viaHost(current, tunnel: { [self] in tunnelController.currentState() == .connected }, { try await $0.reviews() }),
              generation == hostGeneration else { return }
        applyReviews(list)
    }

    /// 사용자가 보내지 못한 답을 지운다.
    public func discardQueuedDecision(_ entry: PendingReviewDecision) {
        pendingReviewDecisions.removeAll { $0.decisionId == entry.decisionId }
        reviewOutbox.save(pendingReviewDecisions)
    }

    public func clearReviewOutboxFailure(_ reviewID: String) { reviewOutboxFailures[reviewID] = nil }

    // MARK: 원격 취소·삭제(검토·파일·빌드·앱·프로젝트)

    private nonisolated static let remoteManagementUnsupportedMessage = String(localized: "Mac 앱이 이 기능을 지원하지 않습니다. Mac 앱을 최신 버전으로 업데이트하세요.")
    private nonisolated static let notPairedMessage = String(localized: "페어링한 Mac이 없습니다.")

    /// Mac의 검토 요청을 취소(철회)하고 목록에서 제거한다. 성공하면 `nil`, 실패하면 안내 문구.
    public func withdrawReview(_ reviewID: String) async -> String? {
        guard let current = host else { return Self.notPairedMessage }
        let generation = hostGeneration
        do {
            try await viaHost(current, tunnel: { await connectedForTransfer() }) { api in
                try await api.withdrawReview(id: reviewID)
            }
            guard generation == hostGeneration else { return nil }
            reviews.removeAll { $0.id == reviewID }
            removeFromOutbox(reviewID: reviewID)
            removeDraftFromOutbox(reviewID: reviewID, hostID: current.hostId)
            listCache.clear()
            log(.info, "review", "검토 요청 취소: \(reviewID)")
            return nil
        } catch let error as HostAPIError where error.code == "review_not_found" {
            guard generation == hostGeneration else { return nil }
            reviews.removeAll { $0.id == reviewID }
            removeFromOutbox(reviewID: reviewID)
            removeDraftFromOutbox(reviewID: reviewID, hostID: current.hostId)
            listCache.clear()
            return nil
        } catch let error as HostAPIError where error.code == "not_found" || error.code == "method_not_allowed" {
            return Self.remoteManagementUnsupportedMessage
        } catch is VPNNotConnected {
            return Self.vpnNotConnectedMessage(for: tunnel)
        } catch {
            return Self.message(for: error)
        }
    }

    /// Mac의 공유 목록에서 파일·링크 하나를 삭제한다. 성공하면 `nil`, 실패하면 안내 문구.
    public func deleteSharedResource(_ resourceID: String) async -> String? {
        guard let current = host else { return Self.notPairedMessage }
        let generation = hostGeneration
        do {
            try await viaHost(current, tunnel: { await connectedForTransfer() }) { api in
                try await api.deleteResource(id: resourceID)
            }
            guard generation == hostGeneration else { return nil }
            resources.removeAll { $0.id == resourceID }
            if let loadedAt = resourcesLoadedAt {
                resourceSnapshots.save(ResourceSnapshot(hostID: current.hostId, resources: resources, loadedAt: loadedAt))
            }
            listCache.clear()
            log(.info, "files", "Mac 공유 파일 삭제: \(resourceID)")
            return nil
        } catch let error as HostAPIError where error.code == "resource_not_found" {
            guard generation == hostGeneration else { return nil }
            resources.removeAll { $0.id == resourceID }
            if let loadedAt = resourcesLoadedAt {
                resourceSnapshots.save(ResourceSnapshot(hostID: current.hostId, resources: resources, loadedAt: loadedAt))
            }
            listCache.clear()
            return nil
        } catch let error as HostAPIError where error.code == "not_found" || error.code == "method_not_allowed" {
            return Self.remoteManagementUnsupportedMessage
        } catch is VPNNotConnected {
            return Self.vpnNotConnectedMessage(for: tunnel)
        } catch {
            return Self.message(for: error)
        }
    }

    /// Mac의 게시 목록에서 빌드 하나를 삭제한다. 성공하면 `nil`, 실패하면 안내 문구.
    public func deleteBuild(_ buildID: String) async -> String? {
        guard let current = host else { return Self.notPairedMessage }
        let generation = hostGeneration
        do {
            try await viaHost(current, tunnel: { await connectedForTransfer() }) { api in
                try await api.deleteBuild(id: buildID)
            }
            guard generation == hostGeneration else { return nil }
            removeDeletedBuilds(Set([buildID]))
            listCache.clear()
            log(.info, "install", "Mac 빌드 삭제: \(buildID)")
            return nil
        } catch let error as HostAPIError where error.code == "build_not_found" {
            guard generation == hostGeneration else { return nil }
            removeDeletedBuilds(Set([buildID]))
            listCache.clear()
            return nil
        } catch let error as HostAPIError where error.code == "not_found" || error.code == "method_not_allowed" {
            return Self.remoteManagementUnsupportedMessage
        } catch is VPNNotConnected {
            return Self.vpnNotConnectedMessage(for: tunnel)
        } catch {
            return Self.message(for: error)
        }
    }

    /// Mac의 게시 목록에서 한 앱(번들 ID)의 모든 버전을 삭제한다. 성공하면 `nil`, 실패하면 안내 문구.
    public func deleteApp(bundleID: String) async -> String? {
        guard let current = host else { return Self.notPairedMessage }
        let generation = hostGeneration
        do {
            let deleted = try await viaHost(current, tunnel: { await connectedForTransfer() }) { api in
                try await api.deleteApp(bundleID: bundleID)
            }
            guard generation == hostGeneration else { return nil }
            let matching = Set(builds.filter { $0.bundleId == bundleID }.map(\.id)).union(deleted)
            removeDeletedBuilds(matching)
            listCache.clear()
            log(.info, "install", "Mac 앱 모든 버전 삭제: \(bundleID) (\(deleted.count)개)")
            return nil
        } catch let error as HostAPIError where error.code == "build_not_found" {
            guard generation == hostGeneration else { return nil }
            let matching = Set(builds.filter { $0.bundleId == bundleID }.map(\.id))
            removeDeletedBuilds(matching)
            listCache.clear()
            return nil
        } catch let error as HostAPIError where error.code == "not_found" || error.code == "method_not_allowed" {
            return Self.remoteManagementUnsupportedMessage
        } catch is VPNNotConnected {
            return Self.vpnNotConnectedMessage(for: tunnel)
        } catch {
            return Self.message(for: error)
        }
    }

    /// Mac에 연결된 프로젝트 목록을 받아 온다. 성공하면 `nil`, 실패하면 안내 문구.
    public func refreshRemoteProjects() async -> String? {
        guard let current = host else { return Self.notPairedMessage }
        let generation = hostGeneration
        do {
            let list = try await viaHost(current, tunnel: { await connectedForTransfer() }) { api in
                try await api.projects()
            }
            guard generation == hostGeneration else { return nil }
            remoteProjects = list
            return nil
        } catch let error as HostAPIError where error.code == "not_found" || error.code == "method_not_allowed" {
            return Self.remoteManagementUnsupportedMessage
        } catch is VPNNotConnected {
            return Self.vpnNotConnectedMessage(for: tunnel)
        } catch {
            return Self.message(for: error)
        }
    }

    /// Mac의 RemoteDebug 프로젝트 목록에서 프로젝트 하나를 삭제한다. 성공하면 `nil`, 실패하면 안내 문구.
    public func deleteRemoteProject(_ projectID: String) async -> String? {
        guard let current = host else { return Self.notPairedMessage }
        let generation = hostGeneration
        do {
            try await viaHost(current, tunnel: { await connectedForTransfer() }) { api in
                try await api.deleteProject(id: projectID)
            }
            guard generation == hostGeneration else { return nil }
            remoteProjects.removeAll { $0.id == projectID }
            log(.info, "host", "Mac 프로젝트 삭제: \(projectID)")
            return nil
        } catch let error as HostAPIError where error.code == "project_not_found" {
            guard generation == hostGeneration else { return nil }
            remoteProjects.removeAll { $0.id == projectID }
            return nil
        } catch let error as HostAPIError where error.code == "not_found" || error.code == "method_not_allowed" {
            return Self.remoteManagementUnsupportedMessage
        } catch is VPNNotConnected {
            return Self.vpnNotConnectedMessage(for: tunnel)
        } catch {
            return Self.message(for: error)
        }
    }

    private func removeDeletedBuilds(_ ids: Set<String>) {
        builds.removeAll { ids.contains($0.id) }
        for id in ids {
            installTasks[id]?.task.cancel()
            installTasks[id] = nil
            activeSessions[id] = nil
            installs[id] = nil
        }
    }
    public func clearReviewDraftFailure(_ reviewID: String) { reviewDraftFailures[reviewID] = nil }

    /// 보류 중이던 초안 동기화 큐를 다시 보낸다.
    public func flushReviewDrafts() async {
        guard !isFlushingReviewDrafts, let current = host, makeAPI(current.fqdn) != nil else { return }
        let parts = ReviewOutbox.partitionDrafts(pendingReviewDrafts, hostId: current.hostId, now: clock.now)
        if !parts.drop.isEmpty {
            pendingReviewDrafts.removeAll { entry in parts.drop.contains { $0.id == entry.id } }
            reviewDrafts.save(pendingReviewDrafts)
        }
        guard !parts.send.isEmpty else { return }
        isFlushingReviewDrafts = true
        defer { isFlushingReviewDrafts = false }
        let generation = hostGeneration
        let queuedFinalDecisionIDs = Set(activeHostPendingDecisions.filter { $0.decision != .hold }.map(\.reviewId))
        for entry in parts.send {
            if queuedFinalDecisionIDs.contains(entry.reviewId) {
                removeDraftFromOutbox(reviewID: entry.reviewId, hostID: entry.hostId)
                continue
            }
            do {
                let item = try await viaHost(current, tunnel: { [self] in tunnelController.currentState() == .connected }) {
                    try await $0.saveReviewDraft(reviewID: entry.reviewId, entry.request)
                }
                guard generation == hostGeneration else { return }
                replaceReview(item)
                removeDraftFromOutbox(reviewID: entry.reviewId, hostID: entry.hostId)
            } catch {
                guard generation == hostGeneration else { return }
                let outcome = draftOutcome(for: error)
                if case .queued = outcome { return }
                removeDraftFromOutbox(reviewID: entry.reviewId, hostID: entry.hostId)
                if case .conflict = outcome {
                    reviewDraftFailures[entry.reviewId] = String(localized: "다른 기기에서 초안이 먼저 바뀌어 최신 내용을 불러옵니다.")
                }
            }
        }
    }

    // MARK: 미디어

    /// 받아 둔 미디어의 위치. 이름은 SHA-256이라 같은 내용이면 다시 받지 않는다.
    public func cachedReviewMediaURL(reviewID: String, media: ReviewMedia) -> URL {
        let ext = (media.name as NSString).pathExtension.lowercased()
        return reviewCacheDirectory.appendingPathComponent(reviewID, isDirectory: true)
            .appendingPathComponent(media.sha256.lowercased() + (ext.isEmpty ? "" : "." + ext))
    }

    /// 이미 받아 둔 미디어의 위치. 없으면 `nil`이고 내려받지 않는다. 캐시 이름은 SHA-256이라 수정본과 무관하다.
    public func cachedReviewMediaURL(for item: ReviewItem, media: ReviewMedia, revision: Int? = nil) -> URL? {
        let url = cachedReviewMediaURL(reviewID: item.id, media: media)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 스트리밍을 시작한다. 돌려준 임대를 `endMediaStream`에 넘길 때까지 자동으로 켠 VPN을 끄지 않는다.
    public func beginMediaStream() -> UUID {
        let lease = UUID()
        activeMediaStreams.insert(lease)
        idle.noteNeed()
        return lease
    }

    /// 임대를 놓는다. 여러 번 불러도 같다. 마지막 임대면 VPN을 끄기까지의 대기 시간을 지금부터 센다.
    public func endMediaStream(_ leaseID: UUID) {
        guard activeMediaStreams.remove(leaseID) != nil else { return }
        idle.noteNeed()
    }

    /// `target`의 `range` 바이트를 받는다. 다른 요청과 같은 경로 규칙(직접 연결 → VPN)을 쓴다.
    public func fetchMediaRange(target: MediaStreamTarget, range: Range<Int64>) async throws -> MediaStreamChunk {
        try Task.checkCancellation()
        guard let current = host else { throw MediaStreamError.notConnected }
        let generation = hostGeneration
        try Task.checkCancellation()
        do {
            let chunk = try await viaHost(current, tunnel: { [self] in await connectedForTransfer() }) { api in
                switch target {
                case .reviewMedia(let reviewID, let revision, let media):
                    try await api.fetchReviewMediaRange(reviewID: reviewID, revision: revision, mediaID: media.id,
                                                        range: range, expectedSHA256: media.sha256)
                case .resource(let descriptor):
                    try await api.fetchResourceRange(id: descriptor.id, range: range, expectedSHA256: descriptor.sha256)
                }
            }
            // 받는 동안 다른 Mac으로 바뀌었으면 이 조각은 버린다.
            guard generation == hostGeneration else { throw MediaStreamError.notConnected }
            return chunk
        } catch is VPNNotConnected {
            throw MediaStreamError.notConnected
        }
    }

    /// 검토 동영상의 적응형(ABR) HLS 자산(`master.m3u8`, `v_<tier>.m3u8`, `v_<tier>.mp4`)을 받는다.
    /// 다른 요청과 같은 경로 규칙(직접 연결 → 공식 Tailscale → 내장 Swiftail)을 쓴다.
    public func fetchReviewStreamAsset(
        reviewID: String,
        revision: Int?,
        media: ReviewMedia,
        asset: String,
        range: Range<Int64>? = nil
    ) async throws -> ReviewStreamFetchResult {
        try Task.checkCancellation()
        guard let current = host else { throw MediaStreamError.notConnected }
        let generation = hostGeneration
        try Task.checkCancellation()
        do {
            let result = try await viaHost(current, tunnel: { [self] in await connectedForTransfer() }) { api in
                try await api.fetchReviewStreamAsset(
                    reviewID: reviewID,
                    revision: revision,
                    mediaID: media.id,
                    asset: asset,
                    range: range
                )
            }
            guard generation == hostGeneration else { throw MediaStreamError.notConnected }
            return result
        } catch is VPNNotConnected {
            throw MediaStreamError.notConnected
        }
    }

    /// 현재 Mac 연결 경로와 최근 속도 측정 결과를 바탕으로 스트림 초기 대역폭 힌트를 만든다.
    public func currentStreamNetworkHint(isExpensive: Bool = false, isConstrained: Bool = false) -> StreamNetworkHint {
        let route: StreamNetworkHint.RouteKind
        if isDirectConnected {
            route = .directLAN
        } else if let current = host, makeOfficialTailscaleAPI(for: current) != nil {
            route = .officialTailscale
        } else if host != nil {
            route = .builtinSwiftail
        } else {
            route = .unknown
        }
        var recentBps: Double?
        if case .completed(let result) = speedTestPhase,
           Date().timeIntervalSince(result.measuredAt) <= 600,
           result.download.bytesPerSecond.isFinite,
           result.download.bytesPerSecond > 0 {
            recentBps = result.download.bytesPerSecond * 8.0
        }
        return StreamNetworkHint(
            route: route,
            isExpensive: isExpensive,
            isConstrained: isConstrained,
            recentMeasuredDownloadBps: recentBps
        )
    }

    public func reviewMediaState(for item: ReviewItem, media: ReviewMedia, revision: Int? = nil) -> ReviewMediaState? {
        let targetRev = revision ?? item.revision
        return reviewMedia[ReviewMediaState.key(reviewID: item.id, mediaID: media.id, sha256: media.sha256, revision: targetRev)]
    }

    public func webBundleRootURL(reviewID: String, media: ReviewMedia) -> URL {
        reviewCacheDirectory.appendingPathComponent(reviewID, isDirectory: true)
            .appendingPathComponent("web-\(media.sha256.lowercased())", isDirectory: true)
    }

    /// 미디어를 받아 Caches/Reviews에 둔다. 이미 있으면 바로 `ready`다.
    public func loadReviewMedia(_ item: ReviewItem, _ media: ReviewMedia, revision: Int? = nil) async {
        let targetRevision = revision ?? item.revision
        let key = ReviewMediaState.key(reviewID: item.id, mediaID: media.id, sha256: media.sha256, revision: targetRevision)
        let target = cachedReviewMediaURL(reviewID: item.id, media: media)
        if FileManager.default.fileExists(atPath: target.path) { reviewMedia[key] = .ready(target); return }
        if case .downloading = reviewMedia[key] { return }
        guard let current = host, makeAPI(current.fqdn) != nil else { return }
        let generation = hostGeneration
        reviewMedia[key] = .downloading(received: 0, total: media.size)
        let throttle = ProgressThrottle()
        let report: FileDownloader.Progress = { [weak self] received, expected in
            guard throttle.shouldReport(received, expected) else { return }
            Task { @MainActor in
                guard let self, case .downloading = self.reviewMedia[key] else { return }
                self.reviewMedia[key] = .downloading(received: received, total: media.size)
            }
        }
        defer { directDownloads.remove(key) }
        do {
            let apiRevision = (revision == nil || revision == item.revision) ? nil : revision
            let file = try await viaHost(current, tunnel: { [self] in await connectedForTransfer() }, route: { [self] direct in
                if direct { directDownloads.insert(key) } else { directDownloads.remove(key) }
            }) {
                try await $0.downloadReviewMedia(reviewID: item.id, revision: apiRevision, media: media, progress: report)
            }
            guard generation == hostGeneration else { try? FileManager.default.removeItem(at: file); return }
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: file, to: target)
            reviewMedia[key] = .ready(target)
            log(.info, "review", "검토 미디어 받음: \(item.id) \(media.id) \(media.size)바이트")
        } catch is VPNNotConnected {
            reviewMedia[key] = .failed(String(localized: "Mac에 연결되지 않았습니다. VPN을 켜거나 같은 Wi-Fi에서 다시 시도하세요."))
        } catch {
            guard generation == hostGeneration else { return }
            reviewMedia[key] = error is CancellationError ? nil : .failed(Self.message(for: error))
        }
    }

    /// 웹 번들을 안전하게 받아 풀어 시작 HTML 경로를 돌려준다.
    public func prepareWebBundle(for item: ReviewItem, media: ReviewMedia, revision: Int? = nil) async throws -> (rootURL: URL, entryURL: URL) {
        let targetRevision = revision ?? item.revision
        await loadReviewMedia(item, media, revision: revision)
        let key = ReviewMediaState.key(reviewID: item.id, mediaID: media.id, sha256: media.sha256, revision: targetRevision)
        switch reviewMedia[key] {
        case .ready(let fileURL):
            guard let entryPoint = media.entryPoint else {
                return (fileURL.deletingLastPathComponent(), fileURL)
            }
            let destination = webBundleRootURL(reviewID: item.id, media: media)
            let entryURL = try await Task.detached(priority: .userInitiated) {
                try ReviewWebBundleArchive.extractArchive(at: fileURL, to: destination, expectedEntryPoint: entryPoint)
            }.value
            return (destination, entryURL)
        case .failed(let message):
            throw ReviewMediaContentError.failed(message)
        default:
            throw ReviewMediaContentError.failed(String(localized: "웹 번들을 내려받지 못했습니다."))
        }
    }

    /// 텍스트·문서·자막 본문을 UTF-8 문자열로 읽는다(`maxBytes` 초과분은 잘라 낸다).
    public func loadTextContent(for item: ReviewItem, media: ReviewMedia, revision: Int? = nil, maxBytes: Int = 2 << 20) async throws -> String {
        let targetRevision = revision ?? item.revision
        await loadReviewMedia(item, media, revision: revision)
        let key = ReviewMediaState.key(reviewID: item.id, mediaID: media.id, sha256: media.sha256, revision: targetRevision)
        switch reviewMedia[key] {
        case .ready(let fileURL):
            return try await Task.detached(priority: .userInitiated) {
                let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
                let slice = data.count > maxBytes ? Data(data.prefix(maxBytes)) : data
                guard let text = String(data: slice, encoding: .utf8) else {
                    throw ReviewMediaContentError.failed(String(localized: "UTF-8 텍스트로 읽을 수 없는 파일입니다."))
                }
                return text
            }.value
        case .failed(let message):
            throw ReviewMediaContentError.failed(message)
        default:
            throw ReviewMediaContentError.failed(String(localized: "문서를 내려받지 못했습니다."))
        }
    }

    // MARK: 검토 리소스 공유·보관

    /// 이미 받아 둔 검토 첨부를 사람이 읽기 좋은 파일 이름으로 공유 스테이징 경로에 준비해 돌려준다(추가 디스크 복사 없음).
    public func stagedReviewShareURL(for item: ReviewItem, media: ReviewMedia, revision: Int? = nil) -> URL? {
        guard let cached = cachedReviewMediaURL(for: item, media: media, revision: revision) else { return nil }
        let safePrefix = String(media.sha256.lowercased().prefix(16))
        let safeMediaID = ReviewMediaExport.sanitizedIdentifierComponent(media.id, fallback: "media", maxLength: 32)
        let dir = reviewCacheDirectory
            .appendingPathComponent(item.id, isDirectory: true)
            .appendingPathComponent("share", isDirectory: true)
            .appendingPathComponent("\(safePrefix)-\(safeMediaID)", isDirectory: true)
        let fileName = ReviewMediaExport.sanitizedFileName(for: media)
        let destination = dir.appendingPathComponent(fileName, isDirectory: false)
        do {
            try ReviewMediaExport.stageFile(from: cached, to: destination)
            return destination
        } catch {
            return cached
        }
    }

    /// 검토 첨부 하나를 필요 시 내려받은 뒤 사람이 읽기 좋은 파일 이름의 URL로 준비한다.
    public func prepareReviewMediaForShare(_ item: ReviewItem, _ media: ReviewMedia, revision: Int? = nil) async -> Result<URL, ReviewShareFailure> {
        if let staged = stagedReviewShareURL(for: item, media: media, revision: revision) {
            return .success(staged)
        }
        await loadReviewMedia(item, media, revision: revision)
        if Task.isCancelled {
            return .failure(.cancelled)
        }
        let targetRevision = revision ?? item.revision
        let key = ReviewMediaState.key(reviewID: item.id, mediaID: media.id, sha256: media.sha256, revision: targetRevision)
        if let staged = stagedReviewShareURL(for: item, media: media, revision: revision) {
            return .success(staged)
        }
        if case .failed(let message) = reviewMedia[key] {
            return .failure(.failed(message))
        }
        return .failure(.failed(String(localized: "첨부 파일을 내려받지 못했습니다.")))
    }

    /// 여러 검토 첨부를 한꺼번에 공유할 수 있도록 내려받고 겹치지 않는 파일 이름으로 준비한다.
    public func prepareReviewResourcesForShare(
        _ item: ReviewItem,
        mediaList: [ReviewMedia],
        revision: Int? = nil,
        onProgress: @MainActor (_ completed: Int, _ total: Int) -> Void = { _, _ in }
    ) async -> ReviewBatchShareResult {
        let total = mediaList.count
        guard total > 0 else { return ReviewBatchShareResult(urls: [], failed: []) }

        let batchID = ReviewMediaExport.sanitizedIdentifierComponent(
            "batch-\(item.revision)-\(UUID().uuidString.prefix(8))",
            fallback: "batch",
            maxLength: 48
        )
        let batchDir = reviewCacheDirectory
            .appendingPathComponent(item.id, isDirectory: true)
            .appendingPathComponent("share", isDirectory: true)
            .appendingPathComponent(batchID, isDirectory: true)

        var usedNames = Set<String>()
        var urls: [URL] = []
        var failed: [ReviewBatchShareResult.Failure] = []
        var completed = 0
        onProgress(0, total)

        for media in mediaList {
            if Task.isCancelled { break }
            await loadReviewMedia(item, media, revision: revision)
            if Task.isCancelled { break }

            let targetRevision = revision ?? item.revision
            let key = ReviewMediaState.key(reviewID: item.id, mediaID: media.id, sha256: media.sha256, revision: targetRevision)
            if let cached = cachedReviewMediaURL(for: item, media: media, revision: revision) {
                let desired = ReviewMediaExport.sanitizedFileName(for: media)
                let uniqueName = ReviewMediaExport.deduplicatedFileName(desired, used: &usedNames)
                let destination = batchDir.appendingPathComponent(uniqueName, isDirectory: false)
                do {
                    try ReviewMediaExport.stageFile(from: cached, to: destination)
                    urls.append(destination)
                } catch {
                    failed.append(.init(mediaID: media.id, displayName: media.displayName, message: error.localizedDescription))
                }
            } else if case .failed(let message) = reviewMedia[key] {
                failed.append(.init(mediaID: media.id, displayName: media.displayName, message: message))
            } else {
                failed.append(.init(mediaID: media.id, displayName: media.displayName, message: String(localized: "첨부 파일을 내려받지 못했습니다.")))
            }
            completed += 1
            onProgress(completed, total)
        }
        return ReviewBatchShareResult(urls: urls, failed: failed)
    }

    /// 검토 첨부를 필요 시 내려받은 뒤 파일 앱(Documents)에 독립 사본으로 보관한다.
    public func saveReviewMediaToFiles(_ item: ReviewItem, _ media: ReviewMedia, revision: Int? = nil) async -> Result<ReceivedFile, ReviewShareFailure> {
        switch await prepareReviewMediaForShare(item, media, revision: revision) {
        case .failure(let failure):
            return .failure(failure)
        case .success(let stagedURL):
            do {
                let preferredName = ReviewMediaExport.sanitizedFileName(for: media)
                let saved = try receivedStore.saveCopy(from: stagedURL, preferredName: preferredName, sha256: media.sha256)
                reloadReceivedFiles()
                log(.info, "review", "검토 첨부를 파일 탭에 보관: \(item.id) \(saved.name)")
                return .success(saved)
            } catch {
                return .failure(.failed(Self.message(for: error)))
            }
        }
    }

    private enum ReviewMediaContentError: LocalizedError {
        case failed(String)
        var errorDescription: String? {
            switch self {
            case .failed(let msg): msg
            }
        }
    }

    /// 목록에 없거나 7일 넘게 닫혀 있는 검토 및 더 이상 참조하지 않는 이전 sha256 캐시를 지운다.
    private func pruneReviewCache(keeping items: [ReviewItem]) {
        let fm = FileManager.default
        guard let folders = try? fm.contentsOfDirectory(at: reviewCacheDirectory, includingPropertiesForKeys: nil) else { return }
        let now = clock.now
        let closedLongAgo = Set(items.filter { !$0.state.isOpen && now.timeIntervalSince($0.updatedAtDate ?? now) > 7 * 24 * 3600 }.map(\.id))
        let itemsByID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })

        for folder in folders {
            let reviewID = folder.lastPathComponent
            guard let item = itemsByID[reviewID], !closedLongAgo.contains(reviewID) else {
                try? fm.removeItem(at: folder)
                reviewMedia = reviewMedia.filter { !$0.key.hasPrefix(reviewID + "/") }
                continue
            }
            var keptSHAs = Set(item.media.map { $0.sha256.lowercased() })
            for snap in item.revisions {
                let avail = Set(snap.availableMediaIds)
                for m in snap.media where avail.contains(m.id) {
                    keptSHAs.insert(m.sha256.lowercased())
                }
            }
            let keptPrefixes = Set(keptSHAs.map { String($0.prefix(16)) })
            if let children = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                for child in children {
                    let name = child.lastPathComponent.lowercased()
                    if name == "share" {
                        pruneShareSubdirectory(at: child, keepingPrefixes: keptPrefixes, now: now, fileManager: fm)
                    } else if name.hasPrefix("web-") {
                        let sha = String(name.dropFirst(4))
                        if !keptSHAs.contains(sha) { try? fm.removeItem(at: child) }
                    } else {
                        let stem = ((name as NSString).deletingPathExtension).lowercased()
                        if !keptSHAs.contains(stem) { try? fm.removeItem(at: child) }
                    }
                }
            }
        }
    }

    private func pruneShareSubdirectory(at shareDir: URL, keepingPrefixes: Set<String>, now: Date, fileManager fm: FileManager) {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let entries = try? fm.contentsOfDirectory(at: shareDir, includingPropertiesForKeys: keys) else { return }
        for entry in entries {
            let name = entry.lastPathComponent.lowercased()
            if name.hasPrefix("batch-") {
                let modified = (try? entry.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? now
                if now.timeIntervalSince(modified) > 24 * 3600 {
                    try? fm.removeItem(at: entry)
                }
                continue
            }
            let prefix = String(name.split(separator: "-", maxSplits: 1).first ?? "")
            if !keepingPrefixes.contains(prefix) {
                try? fm.removeItem(at: entry)
            }
        }
    }

    struct DeadlineExceeded: Error {}

    /// `seconds` 안에 끝나지 않으면 `DeadlineExceeded`를 던지고 작업을 취소한다.
    static func withDeadline<T: Sendable>(_ seconds: TimeInterval, _ work: @escaping @MainActor () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw DeadlineExceeded()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw DeadlineExceeded() }
            return first
        }
    }
}
