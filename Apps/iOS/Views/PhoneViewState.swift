import Foundation
import PhoneClientKit
import RDModels

/// 화면이 그리는 값. `ClientModel`과 `TunnelController`에서 만들고, 미리보기는 직접 만든다.
struct PhoneViewState {
    var phase: ClientModel.Phase = .unpaired
    var host: PairedHost?
    var pairingExpiresAt: Date?
    var queuedPairingHost: String?
    /// 시작하기 전에 사용자에게 묻는 페어링.
    var pendingPairing: PendingPairingPrompt?
    /// Mac이 공유 중인 빌드. 이 앱 자신의 빌드는 뺀다(업데이트 앱에서 설치한다).
    var builds: [BuildDescriptor] = []
    var buildsLoadedAt: Date?
    var refreshError: String?
    var refreshErrorCode: String?
    var installs: [String: InstallState] = [:]
    /// 설치 전에 VPN을 이 앱으로 옮기는 단계(빌드 id별).
    var installPreparations: [String: InstallPreparation] = [:]
    var tunnel: TunnelState = .off
    /// `false`면 VPN 컨트롤을 비활성화한다(시뮬레이터).
    var tunnelAvailable = true
    /// 시스템 VPN이 켜져 있거나 켜지는 중이다. `tunnel`이 `failed`여도 VPN은 돌고 있을 수 있다(코어 오류).
    var tunnelActive = false
    var lastError: String?
    var isRefreshing = false
    var needsTunnel = false
    /// Mac이 필요한 동작 때문에 앱이 VPN을 켜는 중이다.
    var vpnAutoStarting = false
    /// 지금 VPN은 앱이 자동으로 켠 것이다(쓰지 않으면 끈다).
    var vpnAutoStarted = false
    /// 이 앱의 VPN 구성이 있고 선택돼 있어, Mac이 필요할 때 자동으로 켤 수 있다.
    var vpnAutoStartReady = false
    /// Mac과 VPN 없이 직접 주고받고 있으면 그 길(같은 Wi-Fi, USB 케이블).
    var directLink: DirectLinkKind?
    var directConnected: Bool { directLink != nil }
    /// 이 앱의 터널에서 페어링한 Mac까지 가는 경로. 모르거나 다른 앱의 VPN이면 `nil`.
    var peerPath: PeerPath?
    /// Tailnet Lock 서명을 기다리는 중이면 서명에 넣을 값.
    var lockWait: LockWait?
    /// Mac이 보낸 파일.
    var resources: [ResourceDescriptor] = []
    /// `resources`를 Mac에서 받은 시각. 받은 적이 없으면 `nil`.
    var resourcesLoadedAt: Date?
    /// `resources`가 이번 실행에서 받은 것이 아니라 저장해 둔 목록이다.
    var resourcesFromCache = false
    /// 파일 탭의 실패 안내(목록 받기, 지우기, 알림으로 연 항목).
    var filesError: String?
    /// 이 iPhone에 받아 둔 파일.
    var receivedFiles: [ReceivedFile] = []
    var fileDownloads: [String: FileDownloadState] = [:]
    var fileProgress: [String: FileTransferProgress] = [:]
    /// 게시된 빌드의 번들 ID별로 이 iPhone에 설치된 버전. 읽지 못한 앱은 없다.
    var installedApps: [String: InstalledApp] = [:]
    /// Mac의 에이전트 요청 상태. 아직 받지 못했으면 `nil`.
    var agentBoard: AgentBoard?
    var agentError: String?
    /// 이 iPhone 노드의 MagicDNS 이름(VPN이 연결됐을 때).
    var nodeFQDN: String?
    /// 진행 중이거나 VPN을 기다리는 페어링의 Mac 주소.
    var pairingHost: String?
    /// 승인 대기 중 Mac 화면의 숫자와 견줄 확인 숫자(6자리).
    var confirmationCode: String?
    /// 업데이트 앱과 지금 VPN을 켠 쪽.
    var vpnPair = VPNPairState()
    /// 이 기기가 허용·거부할 수 있는 다른 기기의 페어링 요청 수(issue #1).
    var pendingPairRequestCount = 0
    /// 이 기기와 같은 Tailscale 계정으로 로그인한 Mac(addenda W). 페어링 없이 연결할 수 있다.
    var accountHosts: [AccountHost] = []
    /// 계정으로 연결하는 중인 Mac의 주소.
    var accountJoiningHost: String?
}

/// 사용자에게 시작 여부를 묻는 페어링. `fromLink`는 앱 밖에서 배달된 링크(아니면 다른 Mac으로 바꾸는 경우).
struct PendingPairingPrompt: Equatable {
    var host: String
    var fromLink: Bool
}

/// 업데이트 앱(RD 업데이트)의 설치 여부와 지금 VPN을 켠 쪽.
struct VPNPairState: Equatable {
    var owner: VPNHolder = .none
    /// 이 iPhone에 설치된 업데이트 앱. 없거나 읽지 못했으면 `nil`.
    var installed: InstalledApp?
    /// 짝 앱이 이 iPhone에 있는가(짝 앱의 주소를 열 수 있는지로 안다). 버전을 읽지 못하는 기기에서도 참이다.
    var present = false
    /// Mac에 게시된 업데이트 앱 빌드(최신). 없으면 `nil`.
    var published: BuildDescriptor?
    /// 지금 실행 중인 것보다 새 RemoteDebug 빌드가 Mac에 있다. 업데이트 앱에서 설치한다.
    var hasNewerStoreBuild = false
}

extension PhoneViewState {
    @MainActor
    init(model: ClientModel, tunnelAvailable: Bool, tunnelActive: Bool, installedAt: Date? = nil, nodeFQDN: String? = nil) {
        self.init(
            phase: model.phase,
            host: model.host,
            pairingExpiresAt: model.pairingExpiresAt,
            queuedPairingHost: model.queuedPairing?.host,
            pendingPairing: model.pendingConfirmation.map { PendingPairingPrompt(host: $0.host, fromLink: $0.reason == .openedLink) },
            builds: AppBuildFilter.hiding(Bundle.main.bundleIdentifier, in: model.builds),
            buildsLoadedAt: model.buildsLoadedAt,
            refreshError: model.refreshError,
            installs: model.installs,
            tunnel: model.tunnel,
            tunnelAvailable: tunnelAvailable,
            tunnelActive: tunnelActive,
            lastError: model.lastError,
            isRefreshing: model.isRefreshing,
            needsTunnel: model.needsTunnel,
            resources: model.resources,
            receivedFiles: model.receivedFiles,
            fileDownloads: model.fileDownloads,
            fileProgress: model.fileProgress
        )
        self.nodeFQDN = nodeFQDN
        self.refreshErrorCode = model.refreshErrorCode
        self.resourcesLoadedAt = model.resourcesLoadedAt
        self.resourcesFromCache = model.resourcesFromCache
        self.filesError = model.filesError
        self.vpnAutoStarting = model.isAutoStartingVPN
        self.vpnAutoStarted = model.vpnAutoStarted
        self.directLink = model.directLink
        self.pairingHost = model.pairingHost
        self.confirmationCode = model.confirmationCode
        self.agentBoard = model.agentBoard
        self.agentError = model.agentError
        self.pendingPairRequestCount = model.pendingPairRequests.count
        self.accountHosts = model.accountHosts
        self.accountJoiningHost = model.accountJoiningHost
        self.vpnPair.hasNewerStoreBuild = SelfUpdate.candidate(in: model.builds, bundleID: Bundle.main.bundleIdentifier, installedAt: installedAt) != nil
    }

    /// iPhone이 Mac과 다른 tailnet에 로그인했으면 두 tailnet 이름. 같거나 모르면 `nil`.
    var tailnetMismatch: (phone: String, mac: String)? {
        let mac = host?.fqdn ?? pairingHost ?? queuedPairingHost
        guard TailnetMatch.isDifferent(phone: nodeFQDN, host: mac),
              let phoneNet = TailnetMatch.tailnet(of: nodeFQDN), let macNet = TailnetMatch.tailnet(of: mac)
        else { return nil }
        return (phoneNet, macNet)
    }

    /// Mac 목록의 이 파일과 같은 내용으로 받아 둔 파일. 받을 때 기록한 항목 id로 찾고, 예전 기록은 이름으로 찾는다.
    /// 사용자가 파일 앱에서 넣은 같은 이름의 파일은 이 항목의 사본으로 보지 않는다.
    func receivedFile(for resource: ResourceDescriptor) -> ReceivedFile? {
        guard let copy = ReceivedFileMatches(resources: resources.contains(resource) ? resources : resources + [resource],
                                             files: receivedFiles).copies[resource.id],
              copy.hasContent(of: resource)
        else { return nil }
        return copy
    }

    /// Mac과 지금 주고받을 수 있다(VPN 연결 또는 같은 Wi-Fi·USB 직접 연결).
    var isHostReachable: Bool { tunnel == .connected || directConnected }

    /// 연결 상태에 맞게 조정한 오류 문구. VPN·직접 연결이 이미 살아 있으면 "VPN이 켜져 있는지" 대신 Mac 상태 확인을 안내한다.
    func displayErrorMessage(for message: String, code: String? = nil) -> String {
        HostAPIError.displayMessage(for: message, code: code, isHostReachable: isHostReachable)
    }

    /// 화면 맨 위 오류 배너에 보일 문구. 빌드 목록 새로고침 오류는 빌드 칸 안에서 원인과 '다시 시도'와 함께 한 번만 보인다.
    var topBannerError: String? {
        guard let message = lastError else { return nil }
        if host != nil, message == refreshError { return nil }
        return displayErrorMessage(for: message)
    }

    /// 빌드 칸에 보일 새로고침 실패 문구. 새로고침 중이면 이전 실패 문구를 감춘다.
    var displayedRefreshError: String? {
        guard !isRefreshing, let message = refreshError else { return nil }
        return displayErrorMessage(for: message, code: refreshErrorCode)
    }

    /// 파일 탭에서 "VPN 켜기"를 권할 수 있다.
    var canOfferVPN: Bool { tunnelAvailable && !isHostReachable }

    /// VPN이 켜지는 중이다.
    var isVPNStarting: Bool { tunnel == .connecting || vpnAutoStarting }

    /// 파일 탭 위쪽에 보일 실패 안내 하나.
    var filesProblem: String? { filesError ?? refreshError ?? lastError }

    /// 페어링했지만 Mac의 파일 목록을 한 번도 받지 못했다. 이때는 받아 둔 파일이 Mac 목록에 있는지 알 수 없다.
    var awaitsFirstFileList: Bool { host != nil && resourcesLoadedAt == nil }

    /// 페어링 전 화면에 같은 계정의 Mac을 보일 수 있다: 아직 Mac이 없고, 다른 페어링이 진행 중이 아니다.
    var offersAccountHosts: Bool {
        host == nil && !isPairingInFlight && queuedPairingHost == nil && !accountHosts.isEmpty
    }

    var isPairingInFlight: Bool {
        switch phase {
        case .requestingPairing, .waitingApproval: true
        case .unpaired, .paired: false
        }
    }
}

/// 화면의 의도. 실제 앱은 `ClientModel`·`TunnelController`에 연결한다.
@MainActor
struct PhoneActions {
    /// QR로 읽은 글자. 페어링 QR이 아니면 안내 문구를 돌려준다.
    var handleScanned: (_ text: String) -> String?
    var cancelPairing: () -> Void
    /// 같은 Tailscale 계정의 Mac에 페어링 없이 연결한다(addenda W).
    var connectAccountHost: @MainActor @Sendable (AccountHost) async -> Void = { _ in }
    var confirmPending: () -> Void
    var dismissPending: () -> Void
    var refresh: @MainActor @Sendable () async -> Void
    var install: (BuildDescriptor) -> Void
    var clearInstall: (_ buildID: String) -> Void
    /// 같은 설치 세션의 iOS 설치 창을 다시 연다.
    var reopenInstaller: @MainActor @Sendable (_ buildID: String) async -> Void
    /// iOS 설치기를 기다리는 설치를 그만둔다.
    var cancelInstall: (_ buildID: String) -> Void
    var connectTunnel: @MainActor @Sendable () async -> Void
    var disconnectTunnel: @MainActor @Sendable () async -> Void
    /// 켜져 있는 VPN을 끄고, 꺼질 때까지 기다린 뒤 다시 켠다.
    var restartTunnel: @MainActor @Sendable () async -> Void
    var openLogin: (URL) -> Void
    /// 저장된 Tailscale 로그인을 지우고 VPN을 다시 켠다(다른 계정으로 로그인).
    var reloginTunnel: @MainActor @Sendable () async -> Void = {}
    var connectWithAuthKey: @MainActor @Sendable (_ key: String) async -> Void
    /// 업데이트 앱을 열어 거기서 VPN을 켠 뒤 돌아온다(이 앱의 VPN은 iOS가 끈다).
    var moveVPNToUpdater: @MainActor @Sendable () async -> Void = {}
    /// 업데이트 앱의 VPN을 이 앱의 터널로 넘겨받는다.
    var takeOverVPN: @MainActor @Sendable () async -> Void = {}
    /// 업데이트 앱을 연다. 열지 못하면(설치돼 있지 않음) `false`.
    var openUpdaterApp: @MainActor @Sendable () async -> Bool = { true }
    var clearError: () -> Void
    /// 파일 탭의 실패 안내를 닫는다.
    var clearFilesError: () -> Void = {}
    /// 빌드 탭으로 간다(페어링은 빌드 탭에서 한다).
    var openBuilds: () -> Void = {}
    /// Mac이 보낸 파일을 받아 Documents에 저장한다.
    var downloadFile: (ResourceDescriptor) -> Void = { _ in }
    var cancelDownload: (_ resourceID: String) -> Void = { _ in }
    var deleteReceivedFile: (_ name: String) -> Void = { _ in }
    /// Mac 공유 목록에서 파일·링크를 삭제한다. 실패하면 안내 문구를 돌려준다.
    var deleteSharedResource: @MainActor @Sendable (_ id: String) async -> String? = { _ in nil }
    /// Mac 게시 목록에서 빌드 하나를 삭제한다. 실패하면 안내 문구를 돌려준다.
    var deleteBuild: @MainActor @Sendable (_ id: String) async -> String? = { _ in nil }
    /// Mac 게시 목록에서 한 앱의 모든 버전을 삭제한다. 실패하면 안내 문구를 돌려준다.
    var deleteApp: @MainActor @Sendable (_ bundleID: String) async -> String? = { _ in nil }
    var refreshAgent: @MainActor @Sendable () async -> Void = {}
    /// 요청을 Mac의 에이전트에 보낸다. 실패하면 안내 문구를 돌려준다.
    var sendAgentRequest: @MainActor @Sendable (AgentSubmission) async -> String? = { _ in nil }
    var cancelAgentRequest: @MainActor @Sendable (_ id: String) async -> Void = { _ in }
    /// 페어링 승인 요청 시트를 연다.
    var openPairRequests: () -> Void = {}
    /// 새 기기 초대(QR) 시트를 연다.
    var openInviteDevice: () -> Void = {}

    var installActions: InstallActions {
        InstallActions(install: install, clearInstall: clearInstall, reopenInstaller: reopenInstaller, cancelInstall: cancelInstall)
    }
}

/// 설정 화면이 그리는 값.
struct SettingsViewState {
    var host: PairedHost?
    var nodeHostname: String
    var vpnStatusLabel: String
    var reply: TunnelStatusReply?
    var disconnectMessage: String?
    var controlURL: String
    /// 이 앱의 버전 `0.1.0 (1)`.
    var appVersion: String = ""
    /// 이 빌드를 처음 실행한 시각(설치 직후).
    var installedAt: Date?
    /// 진단 로그.
    var recentLogs: [DeviceLogEntry] = []
    var unsentLogCount = 0
    var logsSentAt: Date?
    var logSendError: String?
    var isSendingLogs = false
    /// Mac에 보낼 수 있는지(페어링했고 VPN이 연결됨).
    var canSendLogs = false
    /// 주문형 연결 설정(공용 설정에 저장된 값).
    var onDemand = false
    /// 주문형 연결 규칙을 둘 수 있는가(이 앱의 VPN 구성이 있다).
    var canSetOnDemand = false
    /// 모은 크래시 기록(최근 것이 앞).
    var crashes: [CrashBook.Item] = []
    var crashSendError: String?
    /// 새 빌드·파일 알림 스위치.
    var pushEnabled = false
    /// 알림 등록 상태. `nil`이면 알림 칸을 보이지 않는다.
    var pushStatus: PushStatus?
    /// 현재 활성 직접 연결(같은 Wi-Fi 또는 USB 케이블). 없으면 `nil`.
    var directLink: DirectLinkKind?
    /// 지금 시스템 VPN을 켠 쪽(이 앱 / RD 업데이트 / 다른 앱 / 없음).
    var vpnOwner: VPNHolder = .none
    /// 설정 화면의 속도 측정 상태.
    var speedTest: SpeedTestPhase = .idle
    /// Mac과 페어링돼 있고 연결(VPN 또는 직접 연결)이 가능해 속도 측정을 실행할 수 있는지.
    var canRunSpeedTest = false
    /// Mac에 연결된 Xcode 프로젝트 목록.
    var remoteProjects: [RemoteProjectSummary] = []
}

@MainActor
struct SettingsActions {
    var forgetHost: @MainActor @Sendable () async -> Void
    /// 저장하면 `true`. 형식이 틀리면 `false`.
    var saveControlURL: (String) -> Bool
    var sendLogs: @MainActor @Sendable () async -> Void = {}
    /// 주문형 연결을 켜거나 끈다. 저장하지 못하면 안내 문구를 돌려준다.
    var setOnDemand: @MainActor @Sendable (Bool) async -> String? = { _ in nil }
    /// 업데이트 앱을 연다. 열지 못하면(설치돼 있지 않음) `false`.
    var openUpdaterApp: @MainActor @Sendable () async -> Bool = { true }
    /// iPhone 설정 앱을 연다(분석 데이터 화면을 먼저 시도한다).
    var openAnalyticsData: () -> Void = {}
    /// RemoteDebug 앱에 대한 피드백을 기록에 더하고 Mac에 보낸다. `includeLogs`면 최근 진단 로그를 붙인다.
    var sendFeedback: @MainActor @Sendable (_ message: String, _ includeLogs: Bool, _ attachments: [CrashReport.Attachment]) async -> Void = { _, _, _ in }
    var crashText: (CrashBook.Item) -> String? = { _ in nil }
    var crashFile: (CrashBook.Item) -> URL? = { _ in nil }
    var deleteCrash: (_ id: String) -> Void = { _ in }
    /// 크래시 파일을 읽어 기록에 더한다. 실패하면 안내 문구를 돌려준다.
    var importCrash: @MainActor @Sendable (URL) async -> String? = { _ in nil }
    /// 알림 스위치를 바꾼다. 켤 때 권한을 묻고, 권한이 없어 켜지 못하면 `false`.
    var setPushEnabled: @MainActor @Sendable (Bool) async -> Bool = { _ in true }
    /// iOS 설정에서 이 앱의 알림이 거부돼 있는가.
    var pushDenied: @MainActor @Sendable () async -> Bool = { false }
    /// iOS 설정 앱의 이 앱 알림 화면을 연다.
    var openNotificationSettings: () -> Void = {}
    /// 페어링한 Mac과의 지연·다운로드·업로드 속도를 측정한다.
    var runSpeedTest: @MainActor @Sendable () async -> Void = {}
    /// 진행 중인 속도 측정을 중지한다.
    var cancelSpeedTest: () -> Void = {}
    /// Mac에 연결된 프로젝트 목록을 새로 받는다. 실패하면 안내 문구를 돌려준다.
    var refreshRemoteProjects: @MainActor @Sendable () async -> String? = { nil }
    /// Mac의 프로젝트 목록에서 프로젝트 하나를 삭제한다. 실패하면 안내 문구를 돌려준다.
    var deleteRemoteProject: @MainActor @Sendable (_ id: String) async -> String? = { _ in nil }
}
