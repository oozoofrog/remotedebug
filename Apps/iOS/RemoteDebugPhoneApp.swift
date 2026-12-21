import PhoneClientKit
import RDModels
import SwiftUI
import UIKit
import UserNotifications

@main
struct RemoteDebugPhoneApp: App {
    @UIApplicationDelegateAdaptor(PhoneAppDelegate.self) private var appDelegate
    @State private var services = AppServices()

    var body: some Scene {
        WindowGroup {
            RootView(services: services)
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("설정…") {
                    services.navigation.showsSettings = true
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(after: .toolbar) {
                Button("새로고침") {
                    Task {
                        await services.model.refresh()
                        await services.model.refreshReviews()
                    }
                }
                .keyboardShortcut("r", modifiers: .command)
                Divider()
                Button("빌드") { services.navigation.tab = .builds }
                    .keyboardShortcut("1", modifiers: .command)
                if FilesFeature.isEnabled {
                    Button("파일") { services.navigation.tab = .files }
                        .keyboardShortcut("2", modifiers: .command)
                }
                if ReviewFeature.isEnabled && (services.model.reviewsSupported || services.model.hasActiveHostPendingReviews) {
                    Button("검토") { services.navigation.tab = .reviews }
                        .keyboardShortcut("3", modifiers: .command)
                }
                if AgentFeature.isEnabled {
                    Button("에이전트") { services.navigation.tab = .agent }
                        .keyboardShortcut("4", modifiers: .command)
                }
            }
        }
    }
}

/// 앱 전역 탭·시트 탐색 상태. 단축키·메뉴 명령·전역 설정 시트에서 공유한다.
@MainActor
@Observable
final class AppNavigationState {
    var tab: PhoneTab = .builds
    /// 알림으로 연 검토 id. 검토 탭이 상세를 띄우고 비운다.
    var openReview: String?
    /// 어느 탭에서나 여는 공통 설정 시트.
    var showsSettings = false
    /// 다른 기기의 페어링 요청을 허용·거부하는 시트(issue #1).
    var showsPairRequests = false
    /// 빌드 탭의 다른 Mac 페어링 시트.
    var showsPairingSheet = false
    /// 새 기기 초대(QR) 시트.
    var showsInviteDevice = false
    /// 크기 클래스(iPad ↔ Slide Over/iPhone) 전환 시 선택 상태를 이어 가기 위한 활성 항목.
    var selectedReviewID: String?
    var selectedFileRoute: FileItem.Route?
    /// 파일 탭의 검색·필터·정렬·보기 방식. iPhone 화면과 iPad 화면이 함께 써서 크기 클래스가 바뀌어도 남는다.
    let filesBrowser = FilesBrowserState()
    var selectedAgentJobID: String?
    var selectedBuildBundleID: String?
}

/// 앱 수명 동안 하나만 있는 모델과 어댑터.
@MainActor
final class AppServices {
    let tunnel: TunnelController
    let opener: UIKitURLOpener
    let model: ClientModel
    let transfers = FileTransferActivities()
    let navigation = AppNavigationState()
    private let directConnection = DirectConnection()
    /// 업데이트 앱을 설치하기 전에 필요하면 VPN을 이 앱으로 넘겨받는다.
    let installer: GuardedInstaller
    private var crashDiagnostics: CrashDiagnostics?
    /// 이 빌드를 처음 실행한 시각. 그 뒤에 게시된 같은 앱의 빌드가 있으면 업데이트 앱에서 설치하라고 알린다.
    let installedAt = SelfUpdate.installDate(of: .main)
    let appVersion: String = {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }()

    init() {
        let settings = TunnelSettingsStore()
        let tunnel = TunnelController(settings: settings)
        let opener = UIKitURLOpener()
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        self.tunnel = tunnel
        self.opener = opener
        self.installer = GuardedInstaller(tunnel: tunnel, role: .store)
        let logBook = DeviceLogBook(fileURL: DeviceLogBook.defaultFileURL())
        #if DEBUG && targetEnvironment(simulator)
        let simBootstrap = Self.simulatorDirectBootstrap()
        let pairedStore: any PairedHostStoring = simBootstrap?.store
            ?? UserDefaultsPairedHostStore(defaults: SharedContainer.defaults, legacy: .standard)
        let activeDirect: DirectRoute = simBootstrap?.route ?? directConnection.route
        #else
        let pairedStore: any PairedHostStoring = UserDefaultsPairedHostStore(defaults: SharedContainer.defaults, legacy: .standard)
        let activeDirect: DirectRoute = directConnection.route
        #endif
        self.model = ClientModel(
            deviceName: UIDevice.current.name,
            client: ClientInfo(osVersion: UIDevice.current.systemVersion, appVersion: appVersion),
            // 업데이트 앱이 같은 Mac을 보도록 공용 설정에 둔다. 예전 값은 처음 한 번 옮긴다.
            store: pairedStore,
            opener: opener,
            tunnel: tunnel,
            pairingService: SwiftailPairingService(
                localAddresses: { [tunnel] in
                    await MainActor.run { tunnel.lastReply?.status?.tailscaleIPs ?? [] }
                },
                onDiagnosticLog: { line in
                    Task { @MainActor in logBook.log(.info, "pairing", line) }
                }
            ),
            // 빌드 설정 RD_PAIR_LINK_HOST로 넣은 연결 도메인 주소. 없으면 remotedebug://pair 링크만 받는다.
            pairingLinkBase: PairingLinkBase.fromInfo(Bundle.main.infoDictionary),
            logBook: logBook,
            crashBook: CrashBook(directory: CrashBook.defaultDirectory()),
            direct: activeDirect,
            // 알림 스위치와 등록 기록은 이 앱 전용 설정에 둔다(업데이트 앱은 알림을 쓰지 않는다).
            push: bundleID.isEmpty ? nil : PushSetup(store: UserDefaultsPushSettingsStore(), bundleId: bundleID),
            reviewOutbox: FileReviewOutboxStore.standard(),
            reviewDrafts: FileReviewDraftStore.standard(),
            // 마지막으로 받은 파일 목록. Mac에 닿지 못해도 받아 둔 파일이 어느 항목의 사본인지 보인다.
            resourceSnapshots: FileResourceSnapshotStore.standard()
        )
        directConnection.onNetworkChange = { [weak model] in model?.noteNetworkChange() }
        tunnel.onMemoryLog = { [weak model] line in model?.log(.info, "vpn", line) }
        let transfers = self.transfers
        let model = self.model
        model.onFileTransfer = { transfers.handle($0) }
        let push = PushNotifications.shared
        push.onLog = { [weak model] line in model?.log(.warning, "push", line) }
        push.onForeground = { [weak model] in
            // 앱이 앞에 있을 때 온 알림: 배너와 함께 목록도 새로 받는다. VPN을 켤 수 없으면 받지 않는다.
            guard let model, model.host != nil, model.canReachHost else { return }
            Task { await model.refresh() }
        }
        // 잠금 화면의 승인·보류. 화면 없이 깨어났으면 터널 상태를 먼저 불러와 실제 VPN 상태를 반영한다(VPN은 켜지 않는다).
        push.onBackgroundDecision = { [weak model, weak tunnel] open in
            guard let model, let id = open.id else { return .failed(String(localized: "검토 항목을 찾지 못했습니다.")) }
            if let tunnel { await tunnel.reload() }
            guard model.loadSavedHost() else { return .failed(String(localized: "페어링한 Mac이 없습니다.")) }
            return await model.decideFromNotification(reviewID: id, revision: open.revision, decision: open.action == .approve ? .approve : .hold)
        }
        push.onToken = { [weak model] token in
            guard let model else { return }
            Task { await model.receivePushToken(token) }
        }
        let diagnostics = CrashDiagnostics { [weak model] report in await model?.addCrash(report) }
        diagnostics.start()
        crashDiagnostics = diagnostics
        // 페어링 링크(QR)에 Mac이 넣은 1회용 Tailscale 키가 있으면 로그인 없이 VPN을 켠다.
        // 앱이 링크로 처음 열릴 때도 쓰이도록 화면보다 먼저 연결한다.
        // 페어링을 그만두면 이 작업이 취소된다. 취소됐으면 VPN을 켜지 않고 키도 넘기지 않는다.
        model.connectWithAuthKey = { [weak model] key in
            guard let model, !Task.isCancelled else { return }
            if tunnel.isTunnelActive {
                await model.disconnectTunnel()
                await tunnel.waitUntilStopped()
            }
            guard !Task.isCancelled else { return }
            tunnel.setPendingAuthKey(key)
            await model.connectTunnel()
            tunnel.setPendingAuthKey("")
        }
        // iOS가 백그라운드에서 앱을 다시 띄운 경우에도 이어 가던 전송을 넘겨받는다(화면이 없어도 실행된다).
        Task { @MainActor in
            let active = await model.attachBackgroundTransfers()
            transfers.endStale(keeping: Set(active))
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    private struct SimulatorDirectConfig: Decodable {
        var hostId: String
        var hostName: String
        var fqdn: String
        var directId: String
        var deviceId: String
        var token: String
        var spki: String
        var port: Int
        var address: String?
    }

    private struct SimulatorLoopbackNetwork: LocalNetworkChecking {
        let isOnLocalNetwork = true
    }

    private static func simulatorDirectBootstrap() -> (store: InMemoryPairedHostStore, route: DirectRoute)? {
        guard let raw = ProcessInfo.processInfo.environment["RD_SIM_DIRECT_JSON"]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let config = try? JSONDecoder().decode(SimulatorDirectConfig.self, from: data) else {
            return nil
        }
        DirectEndpoint.allowsSimulatorLoopback = true
        let store = InMemoryPairedHostStore(
            host: PairedHost(
                hostId: config.hostId,
                hostName: config.hostName,
                fqdn: config.fqdn,
                pairedAt: .now
            )
        )
        let credential = DirectCredential(
            hostId: config.hostId,
            directId: config.directId,
            deviceId: config.deviceId,
            token: config.token,
            spki: config.spki,
            port: config.port,
            lastAddress: config.address ?? "127.0.0.1",
            lastLink: .network
        )
        let route = DirectRoute(
            store: InMemoryDirectCredentialStore(credential),
            browser: BonjourDirectBrowser(),
            network: SimulatorLoopbackNetwork(),
            transports: PinnedTransportFactory()
        )
        return (store, route)
    }
    #endif
}

/// 아래 탭. 알림을 누르면 알림 종류에 맞는 탭으로 간다.
enum PhoneTab: Hashable {
    case builds, files, reviews, agent
}

/// 지금 모달이 닫힌 뒤 이어서 열 시트.
enum NextModalSheet: Equatable {
    case pairRequests
    case inviteDevice
}

/// `ClientModel`·`TunnelController`를 화면 값과 동작으로 잇는다.
struct RootView: View {
    let services: AppServices
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var installedApps: [String: InstalledApp] = [:]
    @State private var loggedInstalledApps = false
    /// 이 기기에 설치된 업데이트 앱.
    @State private var updaterInstalled: InstalledApp?
    /// 업데이트 앱의 주소를 열 수 있는가. 설치된 버전을 읽지 못하는 iOS에서도 설치 여부는 이것으로 안다.
    @State private var updaterPresent = false
    @State private var crashNotice: String?
    @State private var updateNotice: String?
    /// 지금 떠 있는 모달이 닫힌 뒤 이어서 열 시트. 마지막 요청 하나만 남긴다.
    @State private var nextSheetAfterDismiss: NextModalSheet?

    private var model: ClientModel { services.model }
    private var tunnel: TunnelController { services.tunnel }
    private var navigation: AppNavigationState { services.navigation }
    private var hasBlockingSheet: Bool { navigation.showsSettings || navigation.showsPairingSheet }
    private var hasBlockingAlert: Bool { crashNotice != nil || updateNotice != nil || model.pendingConfirmation != nil }

    /// 터널이 찾은 같은 Tailscale 계정의 Mac(addenda W). VPN이 꺼지면 빈 목록이다.
    /// 형을 적은 속성으로 둔다. 화면 본문의 식에 그대로 쓰면 형 검사가 시간 안에 끝나지 않는다.
    private var tunnelAccountHosts: [AccountHost] {
        tunnel.lastReply?.status?.accountHosts ?? []
    }

    /// 터널이 알려 준 목록을 모델에 넣는다(페어링 없이 연결할 수 있는 Mac).
    private func syncAccountHosts(_ hosts: [AccountHost]) {
        model.setAccountHosts(hosts)
    }

    /// Mac과 짝을 맺는 중(연결·승인 대기)인가.
    private var pairingActive: Bool {
        switch model.phase {
        case .requestingPairing, .waitingApproval: true
        case .unpaired, .paired: false
        }
    }

    private var state: PhoneViewState {
        var state = PhoneViewState(model: model, tunnelAvailable: tunnel.isAvailable, tunnelActive: tunnel.isTunnelActive,
                                   installedAt: services.installedAt, nodeFQDN: tunnel.lastReply?.status?.fqdn)
        state.installedApps = installedApps
        state.installPreparations = services.installer.preparations
        if model.isAutoStartingVPN {
            // 설치를 눌렀는데 VPN이 꺼져 있었다. 연결될 때까지 빌드 줄에 단계를 보여 준다.
            for (id, install) in model.installs where install == .preparing && state.installPreparations[id] == nil {
                state.installPreparations[id] = .working(VPNStatusText.autoStarting)
            }
        }
        state.vpnAutoStartReady = tunnel.autoStartConfiguration == .ready
        state.peerPath = tunnel.peerPath
        state.lockWait = tunnel.lockWait
        state.vpnPair.owner = tunnel.vpnHolder
        state.vpnPair.installed = updaterInstalled
        state.vpnPair.present = updaterPresent
        state.vpnPair.published = AppBuildFilter.only(AppPair.otherAppID, in: model.builds).first
        return state
    }

    /// 크래시 파일(.ips)을 읽어 기록에 더하고 Mac에 보낸다. 실패하면 안내 문구를 돌려준다.
    private func importCrash(_ url: URL) async -> String? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { return String(localized: "\(url.lastPathComponent) 파일을 읽을 수 없습니다.") }
        guard data.count <= CrashReport.maxTextBytes else { return String(localized: "\(url.lastPathComponent)은 너무 큽니다(1.5MB까지).") }
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { return String(localized: "\(url.lastPathComponent)은 글자로 된 크래시 파일이 아닙니다.") }
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
        await model.addCrash(CrashReport.ips(name: url.lastPathComponent, text: text, fallbackDate: modified))
        return nil
    }

    /// 게시된 빌드의 앱이 이 iPhone에 어떤 버전으로 설치돼 있는지 다시 읽는다. 결과가 바뀌면 진단 로그에 남긴다.
    private func reloadInstalledApps() {
        let updater = InstalledApps.lookup(AppPair.otherAppID).app
        if updater != updaterInstalled { updaterInstalled = updater }
        let present = AppPair.url(toOther: .open, returning: false).map { UIApplication.shared.canOpenURL($0) } ?? false
        if present != updaterPresent { updaterPresent = present }
        var found: [String: InstalledApp] = [:]
        var traces: [String] = []
        // 이 앱 자신의 빌드는 목록에 없다.
        for bundleID in Set(AppBuildFilter.hiding(Bundle.main.bundleIdentifier, in: model.builds).map(\.bundleId)).sorted() {
            let lookup = InstalledApps.lookup(bundleID)
            found[bundleID] = lookup.app
            traces.append("\(bundleID) [\(lookup.trace)]")
        }
        guard found != installedApps || (installedApps.isEmpty && !traces.isEmpty && !loggedInstalledApps) else { return }
        loggedInstalledApps = true
        installedApps = found
        model.log(.info, "installed", "설치된 앱 조회: \(traces.joined(separator: "; "))")
    }

    var body: some View {
        @Bindable var nav = services.navigation
        let state = self.state
        let settings = currentSettingsState()
        let settingsActions = currentSettingsActions()

        TabView(selection: $nav.tab) {
            Tab("빌드", systemImage: "shippingbox", value: PhoneTab.builds) {
                if sizeClass == .regular {
                    padBuildsScreen(state, settings: settings, settingsActions: settingsActions)
                } else {
                    buildsScreen(state, settings: settings, settingsActions: settingsActions)
                }
            }
            if FilesFeature.isEnabled {
                Tab("파일", systemImage: "doc.on.doc", value: PhoneTab.files) {
                    if sizeClass == .regular {
                        PadFilesWorkspace(state: state, actions: actions, browser: nav.filesBrowser, selectedRoute: $nav.selectedFileRoute)
                    } else {
                        FilesScreen(state: state, actions: actions, browser: nav.filesBrowser, selectedRoute: $nav.selectedFileRoute)
                    }
                }
                .badge(state.fileDownloads.values.filter { $0 == .downloading }.count)
            }
            // Mac이 검토 요청을 지원할 때만(GET /v1/reviews가 200) 또는 현재 Mac에 전송 대기 답/초안이 있을 때 보인다.
            if ReviewFeature.isEnabled && (model.reviewsSupported || model.hasActiveHostPendingReviews) {
                Tab("검토", systemImage: "checkmark.seal", value: PhoneTab.reviews) {
                    if sizeClass == .regular {
                        PadReviewWorkspace(model: model, openReview: $nav.openReview, selectedReviewID: $nav.selectedReviewID)
                    } else {
                        ReviewInboxScreen(model: model, openReview: $nav.openReview, selectedReviewID: $nav.selectedReviewID)
                    }
                }
                .badge(model.pendingReviewCount)
            }
            if AgentFeature.isEnabled {
                Tab("에이전트", systemImage: "terminal", value: PhoneTab.agent) {
                    if sizeClass == .regular {
                        PadAgentWorkspace(state: state, actions: actions, selectedJobID: $nav.selectedAgentJobID)
                    } else {
                        AgentScreen(state: state, actions: actions, selectedJobID: $nav.selectedAgentJobID)
                    }
                }
                .badge(state.agentBoard?.requests.count { !$0.state.isFinished } ?? 0)
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .tint(PhoneTheme.tint)
        .task {
            model.log(.info, "app", "앱 시작: 버전 \(services.appVersion), 처음 실행 \(Self.stamp(services.installedAt)), iOS \(UIDevice.current.systemVersion)")
            await tunnel.reload()
            // 알림을 켜 두었고 권한이 있으면 토큰을 다시 받는다(바뀔 수 있다). 여기서 권한을 묻지 않는다.
            if model.pushEnabled, await PushNotifications.shared.isAuthorized() {
                PushNotifications.shared.registerForRemoteNotifications()
            }
            await model.restore()
        }
        .onChange(of: PushNotifications.shared.pendingOpen, initial: true) { _, open in
            // 알림이나 동작 버튼을 눌렀다. 앱이 꺼져 있다 시작한 경우에도 화면이 뜬 뒤 여기서 처리한다.
            guard let open else { return }
            PushNotifications.shared.pendingOpen = nil
            switch open.target {
            case .builds: nav.tab = .builds
            case .files: if FilesFeature.isEnabled { nav.tab = .files }
            case .reviews: nav.tab = .reviews
            case .unchanged: break
            }
            Task {
                let followUp = await model.openNotification(open)
                // 파일·링크 알림은 알린 항목을 바로 연다. 목록에 없으면 모델이 파일 탭에 안내를 남긴다.
                if open.target == .files, FilesFeature.isEnabled, let id = open.id,
                   let resource = model.resources.first(where: { $0.id == id }) {
                    nav.filesBrowser.endSelecting()
                    nav.selectedFileRoute = resource.isLink ? .link(id) : .file(id)
                }
                switch followUp {
                case .install(let build): services.installer.install(build, with: model)
                case .openLink(let url): _ = await services.opener.open(url)
                case .download(let resource): model.download(resource)
                case .openReview(let id):
                    nav.tab = .reviews
                    nav.openReview = id
                    nav.selectedReviewID = id
                case .none: break
                }
            }
        }
        .onChange(of: PushNotifications.shared.pendingPairingOpen, initial: true) { _, open in
            guard open != nil else { return }
            consumePendingPairingOpenIfReady()
        }
        .onChange(of: hasBlockingAlert) { _, blocking in
            guard !blocking else { return }
            Task { @MainActor in presentPendingModalIfReady() }
        }
        .sheet(isPresented: $nav.showsSettings, onDismiss: presentPendingModalIfReady) {
            Group {
                if sizeClass == .regular {
                    PadSettingsView(
                        state: settings,
                        actions: settingsActions,
                        onOpenPairRequests: actions.openPairRequests,
                        onOpenInviteDevice: actions.openInviteDevice
                    )
                } else {
                    SettingsView(
                        state: settings,
                        actions: settingsActions,
                        onOpenPairRequests: actions.openPairRequests,
                        onOpenInviteDevice: actions.openInviteDevice
                    )
                }
            }
            .tint(PhoneTheme.tint)
            .presentationSizing(.page)
        }
        .sheet(isPresented: $nav.showsPairRequests, onDismiss: presentPendingModalIfReady) {
            PendingPairRequestsSheet(model: model, onOpenInvite: { requestOpenInviteDevice() })
                .presentationSizing(.form)
        }
        .sheet(isPresented: $nav.showsInviteDevice, onDismiss: presentPendingModalIfReady) {
            InviteDeviceSheet(model: model)
                .presentationSizing(.form)
        }
        // 환경 값은 위의 시트들보다 뒤(바깥)에 둔다. `.environment`는 그 안쪽 뷰에만 내려가므로, 시트보다 앞에 두면
        // 시트 내용(설정 화면의 `pairingApprovalModel`)이 값을 받지 못해 페어링 승인 구역이 사라진다.
        .environment(\.mediaStreamModel, model)
        .environment(\.pairingApprovalModel, model)
        .environment(\.crashPanel, CrashPanel(state: settings, actions: settingsActions))
        .environment(\.openSettingsAction, OpenSettingsAction(token: ObjectIdentifier(nav)) { nav.showsSettings = true })
        .onChange(of: pairingActive, initial: true) { _, active in
            // 확인 숫자를 Mac 화면과 견주는 동안 화면이 꺼지면 앱이 백그라운드로 가 페어링이 끊긴다.
            UIApplication.shared.isIdleTimerDisabled = active
        }
        .onChange(of: model.host?.fqdn, initial: true) { _, fqdn in
            // 터널이 이 Mac까지의 경로(직접·중계)를 알아보게 한다.
            tunnel.pathPeer = fqdn
        }
        .onChange(of: tunnelAccountHosts, initial: true) { _, hosts in syncAccountHosts(hosts) }
        .onChange(of: tunnel.disconnectMessage) { _, message in
            if let message { model.log(.warning, "vpn", "터널 종료: \(message)") }
        }
        .onOpenURL { url in
            // 공유 시트나 파일 앱에서 넘긴 크래시 파일.
            if url.isFileURL {
                Task {
                    let error = await importCrash(url)
                    crashNotice = error ?? (model.crashBook.unsent.isEmpty
                        ? String(localized: "크래시 기록을 Mac에 보냈습니다.")
                        : String(localized: "크래시 기록을 받았습니다. Mac과 연결되면 보냅니다."))
                }
            } else if let request = AppPair.request(from: url) {
                Task { await handleVPNRequest(request.action, returning: request.returning) }
            } else if let request = UpdateLink.request(from: url) {
                nav.tab = .builds
                Task { await handleUpdateRequest(request) }
            } else {
                #if RD_TEST_LINKS
                // 시험 링크 빌드: `remotedebug://test?probe=on|off`로 Mac의 설치 페이지를 1초마다 불러 성공·실패가 바뀌는 시각을 남긴다.
                if url.host == "test", let probe = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "probe" })?.value {
                    TunnelProbe.shared.set(on: probe == "on", fqdn: model.host?.fqdn) { [weak model] line in model?.log(.info, "probe", line) }
                    return
                }
                // 시험 링크 빌드: `remotedebug://test?fetch=<호스트>[&range=bytes=0-1048575]`로 그 호스트의 `/file`을 받아 시간을 잰다.
                if url.host == "test", let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                   let host = items.first(where: { $0.name == "fetch" })?.value {
                    TunnelFetch.start(host: host, range: items.first(where: { $0.name == "range" })?.value) { [weak model] line in
                        model?.log(.info, "probe", line)
                    }
                    return
                }
                // 시험 링크 빌드: `remotedebug://test?download=<리소스 id>`로 파일 받기를 시작한다(전송 시간 측정용).
                if url.host == "test", let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "download" })?.value {
                    Task {
                        await model.refresh()
                        if let resource = model.resources.first(where: { $0.id == id }) {
                            model.download(resource)
                        } else {
                            model.log(.warning, "files", "시험 받기: 리소스 \(id)가 목록에 없음")
                        }
                    }
                    return
                }
                #endif
                // 페어링 확인과 진행 상태는 빌드 탭에 있다.
                nav.tab = .builds
                model.handle(url: url)
            }
        }
        .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
            // 연결 도메인(universal link)으로 온 페어링 링크. 보통은 onOpenURL로 오지만 이 경로로 올 때도 받는다.
            guard let url = activity.webpageURL else { return }
            if model.handle(url: url) { nav.tab = .builds }
        }
        .alert("크래시 기록", isPresented: Binding(get: { crashNotice != nil }, set: { if !$0 { crashNotice = nil } })) {
            Button("확인") { crashNotice = nil }
        } message: {
            Text(crashNotice ?? "")
        }
        .alert("업데이트", isPresented: Binding(get: { updateNotice != nil }, set: { if !$0 { updateNotice = nil } })) {
            Button("확인") { updateNotice = nil }
        } message: {
            Text(updateNotice ?? "")
        }
        .onChange(of: model.builds.map(\.bundleId), initial: true) { _, _ in
            reloadInstalledApps()
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            handleScenePhase(phase)
        }
    }

    private func currentSettingsState() -> SettingsViewState {
        SettingsViewState(
            host: model.host,
            nodeHostname: tunnel.settings.hostname,
            vpnStatusLabel: tunnel.isAvailable ? TunnelStateMapping.label(tunnel.vpnStatus) : String(localized: "사용할 수 없음"),
            reply: tunnel.lastReply,
            disconnectMessage: tunnel.disconnectMessage,
            controlURL: tunnel.settings.controlURL,
            appVersion: services.appVersion,
            installedAt: services.installedAt,
            recentLogs: model.logBook.recent,
            unsentLogCount: model.logBook.unsentCount,
            logsSentAt: model.logsSentAt,
            logSendError: model.logSendError,
            isSendingLogs: model.isSendingLogs,
            canSendLogs: model.host != nil && model.canReachHost,
            onDemand: tunnel.settings.onDemand,
            canSetOnDemand: tunnel.autoStartConfiguration != .missing,
            crashes: model.crashBook.items,
            crashSendError: model.crashSendError,
            pushEnabled: model.pushEnabled,
            pushStatus: model.isPushAvailable ? model.pushStatus : nil,
            directLink: model.directLink,
            vpnOwner: tunnel.vpnHolder,
            speedTest: model.speedTestPhase,
            canRunSpeedTest: model.host != nil && model.canReachHost,
            remoteProjects: model.remoteProjects
        )
    }

    private func currentSettingsActions() -> SettingsActions {
        SettingsActions(
            forgetHost: { await model.forgetHost() },
            saveControlURL: { text in
                guard let normalized = TunnelSettingsStore.normalizedControlURL(text) else { return false }
                tunnel.settings.controlURL = normalized
                return true
            },
            sendLogs: { await model.sendLogs() },
            setOnDemand: { enabled in
                let previous = tunnel.settings.onDemand
                tunnel.settings.onDemand = enabled
                do {
                    try await tunnel.syncOnDemand()
                    model.log(.info, "vpn", "주문형 연결 \(enabled ? "켬" : "끔")")
                    return nil
                } catch {
                    tunnel.settings.onDemand = previous
                    model.log(.warning, "vpn", "주문형 연결 설정 저장 실패: \(error.localizedDescription)")
                    return String(localized: "설정을 저장하지 못했습니다. \(error.localizedDescription)")
                }
            },
            openUpdaterApp: { await openUpdater(.open, returning: false) },
            openAnalyticsData: openAnalyticsData,
            sendFeedback: { await sendFeedback($0, includeLogs: $1, attachments: $2) },
            crashText: { model.crashBook.text($0) },
            crashFile: { model.crashBook.fileURL($0) },
            deleteCrash: { model.crashBook.remove($0) },
            importCrash: { await importCrash($0) },
            setPushEnabled: { enabled in
                let push = PushNotifications.shared
                guard enabled else {
                    await model.setPushEnabled(false)
                    return true
                }
                // 스위치를 켤 때만 권한을 묻는다.
                guard await push.requestAuthorization() else {
                    model.log(.info, "push", "알림 권한이 없어 알림을 켜지 않음")
                    return false
                }
                await model.setPushEnabled(true)
                push.registerForRemoteNotifications()
                return true
            },
            pushDenied: { await PushNotifications.shared.isDenied() },
            openNotificationSettings: {
                guard let url = URL(string: UIApplication.openNotificationSettingsURLString) else { return }
                UIApplication.shared.open(url)
            },
            runSpeedTest: {
                _ = await model.runSpeedTest(preferVPN: true) {
                    await tunnel.refreshStatusNow()
                    return tunnel.peerPath
                }
            },
            cancelSpeedTest: {
                model.cancelSpeedTest()
            },
            refreshRemoteProjects: { await model.refreshRemoteProjects() },
            deleteRemoteProject: { await model.deleteRemoteProject($0) }
        )
    }

    private func buildsScreen(_ state: PhoneViewState, settings: SettingsViewState, settingsActions: SettingsActions) -> some View {
        @Bindable var nav = services.navigation
        return PhoneScreen(
            state: state,
            actions: actions,
            settings: settings,
            settingsActions: settingsActions,
            showsSettings: $nav.showsSettings,
            showsPairingSheet: $nav.showsPairingSheet,
            presentsSettingsSheetLocally: false,
            onModalDismiss: presentPendingModalIfReady
        )
    }

    private func padBuildsScreen(_ state: PhoneViewState, settings: SettingsViewState, settingsActions: SettingsActions) -> some View {
        @Bindable var nav = services.navigation
        return PadBuildsWorkspace(
            state: state,
            actions: actions,
            settings: settings,
            settingsActions: settingsActions,
            showsSettings: $nav.showsSettings,
            showsPairingSheet: $nav.showsPairingSheet,
            selectedBundleID: $nav.selectedBuildBundleID,
            presentsSettingsSheetLocally: false,
            onModalDismiss: presentPendingModalIfReady
        )
    }

    /// 페어링 승인 시트를 열도록 요청한다. 다른 시트가 열려 있으면 먼저 닫고 닫힌 뒤 연다.
    private func requestOpenPairRequests() {
        if navigation.showsPairRequests || navigation.showsInviteDevice {
            Task { await model.refreshPairRequests() }
            return
        }
        if hasBlockingSheet {
            nextSheetAfterDismiss = .pairRequests
            navigation.showsSettings = false
            navigation.showsPairingSheet = false
            return
        }
        if hasBlockingAlert {
            nextSheetAfterDismiss = .pairRequests
            return
        }
        nextSheetAfterDismiss = nil
        navigation.showsPairRequests = true
    }

    /// 새 기기 초대 시트를 열도록 요청한다. 설정·페어링 승인 시트가 열려 있으면 먼저 닫고, 닫힌 뒤(`onDismiss`) 연다.
    private func requestOpenInviteDevice() {
        guard !navigation.showsInviteDevice else { return }
        if hasBlockingSheet || navigation.showsPairRequests {
            nextSheetAfterDismiss = .inviteDevice
            navigation.showsSettings = false
            navigation.showsPairingSheet = false
            navigation.showsPairRequests = false
            return
        }
        if hasBlockingAlert {
            nextSheetAfterDismiss = .inviteDevice
            return
        }
        nextSheetAfterDismiss = nil
        navigation.showsInviteDevice = true
    }

    /// 페어링 요청 알림을 처리한다. 다른 모달이 떠 있으면 소비하지 않고 닫히기를 기다린다.
    private func consumePendingPairingOpenIfReady() {
        guard PushNotifications.shared.pendingPairingOpen != nil else { return }
        if navigation.showsPairRequests || navigation.showsInviteDevice {
            // 초대 시트도 대기 중인 요청을 QR 아래에 보여 준다. 목록만 다시 받는다.
            PushNotifications.shared.pendingPairingOpen = nil
            nextSheetAfterDismiss = nil
            model.log(.info, "push", "페어링 요청 알림 열림")
            Task { await model.refreshPairRequests() }
            return
        }
        if hasBlockingSheet {
            navigation.showsSettings = false
            navigation.showsPairingSheet = false
            return
        }
        guard !hasBlockingAlert else { return }
        PushNotifications.shared.pendingPairingOpen = nil
        // 알림을 누른 것이 가장 최근 의도다. 이전에 미뤄 둔 시트는 버린다.
        nextSheetAfterDismiss = nil
        model.log(.info, "push", "페어링 요청 알림 열림")
        navigation.showsPairRequests = true
    }

    /// 다른 모달·알림이 닫힌 뒤 대기 중이던 페어링 승인 시트나 새 기기 초대 시트를 연다.
    private func presentPendingModalIfReady() {
        guard !hasBlockingSheet, !hasBlockingAlert, !navigation.showsPairRequests, !navigation.showsInviteDevice else { return }
        if PushNotifications.shared.pendingPairingOpen != nil {
            consumePendingPairingOpenIfReady()
            return
        }
        guard let next = nextSheetAfterDismiss else { return }
        nextSheetAfterDismiss = nil
        switch next {
        case .pairRequests: navigation.showsPairRequests = true
        case .inviteDevice: navigation.showsInviteDevice = true
        }
    }

    /// RemoteDebug 앱에 대한 피드백을 크래시·피드백 기록에 더한다. Mac과 연결돼 있으면 바로 보낸다.
    private func sendFeedback(_ message: String, includeLogs: Bool, attachments: [CrashReport.Attachment]) async {
        var details = "iOS: \(UIDevice.current.systemVersion)\nVPN: \(TunnelStateMapping.label(tunnel.vpnStatus))"
        if includeLogs {
            let lines = model.logBook.recent.suffix(100).map(\.line)
            if !lines.isEmpty { details += "\n\n최근 진단 로그\n" + lines.joined(separator: "\n") }
        }
        await model.addCrash(CrashReport.feedback(
            message: message, bundleId: Bundle.main.bundleIdentifier ?? "", appVersion: services.appVersion, details: details, attachments: attachments, date: Date()))
    }

    /// 업데이트 앱을 열어 요청을 넘긴다. `returning`이면 업데이트 앱이 일을 마치고 이 앱으로 돌아온다. 열지 못하면 `false`.
    @discardableResult
    private func openUpdater(_ action: AppPair.Action, returning: Bool) async -> Bool {
        guard let url = AppPair.url(toOther: action, returning: returning) else { return false }
        // 업데이트 앱이 켜면 iOS가 이 앱의 터널을 끈다. 따로 끄지 않는다(끄면 그 사이 연결이 비는 시간이 길어진다).
        let opened = await services.opener.open(url)
        if !opened { model.log(.warning, "vpn", "업데이트 앱을 열지 못함(설치돼 있지 않을 수 있음)") }
        return opened
    }

    /// 다른 앱이 `remotedebug://update?bundleId=…`로 요청한 업데이트를 처리한다.
    /// 빌드 목록을 새로 받은 뒤 해당 앱의 최신(또는 지정한) 빌드를 설치한다.
    private func handleUpdateRequest(_ request: UpdateLinkRequest) async {
        model.log(.info, "update", "외부 앱 업데이트 요청: \(request.bundleId)\(request.buildId.map { " (\($0))" } ?? "")")
        guard model.host != nil else {
            updateNotice = String(localized: "먼저 RemoteDebug에서 Mac과 페어링하세요.")
            return
        }
        await model.refresh()
        guard let build = UpdateLink.selectBuild(for: request, in: model.builds, excluding: Bundle.main.bundleIdentifier) else {
            updateNotice = String(localized: "Mac에 게시된 업데이트 빌드를 찾을 수 없습니다. Mac 앱에서 빌드를 게시했는지 확인하세요.")
            return
        }
        services.installer.install(build, with: model)
    }

    /// 업데이트 앱이 보낸 요청: 이 앱의 터널로 VPN을 켜거나 끈다. `returning`이면 마친 뒤 업데이트 앱으로 돌아간다.
    private func handleVPNRequest(_ action: AppPair.Action, returning: Bool) async {
        switch action {
        case .open:
            return
        case .connect:
            model.log(.info, "vpn", "업데이트 앱의 요청으로 이 앱의 VPN을 켬")
            model.noteManualVPNChange()
            do { try await tunnel.connectOwn() } catch { model.log(.error, "vpn", "켜기 실패: \(error.localizedDescription)") }
            // 다 뜬 뒤에 돌아간다.
            await tunnel.waitUntilOwnTunnelSettles()
            // 로그인이 필요하면 이 앱에 머문다.
            if case .needsLogin = tunnel.state { return }
            if returning {
                // 요청한 업데이트 앱이 같은 로그인으로 다시 켜도록 넘긴다.
                await openUpdater(.connect, returning: true)
                return
            }
        case .disconnect:
            model.log(.info, "vpn", "업데이트 앱의 요청으로 이 앱의 VPN을 끔")
            await model.disconnectTunnel()
            await tunnel.waitUntilStopped()
        }
        if returning { await openUpdater(.open, returning: false) }
    }

    /// iPhone 설정 앱을 연다. 분석 데이터 화면 주소를 먼저 시도하고, 열지 못하면 이 앱의 설정 화면을 연다.
    private func openAnalyticsData() {
        model.log(.info, "crash", "iPhone 설정 열기(분석 데이터)")
        guard let deep = URL(string: "App-prefs:Privacy&path=PROBLEM_REPORTING/DIAGNOSTIC_USAGE_DATA") else { return }
        UIApplication.shared.open(deep) { opened in
            guard !opened, let fallback = URL(string: UIApplication.openSettingsURLString) else { return }
            UIApplication.shared.open(fallback)
        }
    }

    private func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            UNUserNotificationCenter.current().removeAllDeliveredNotifications()
            model.log(.debug, "app", "앱 활성")
            model.resumePolling()
            // 파일 앱에서 지우거나 바꾼 받은 파일을 다시 읽는다.
            model.reloadReceivedFiles()
            // 설치가 끝났거나 홈 화면에서 앱을 지웠을 수 있다.
            reloadInstalledApps()
            Task {
                // 다른 앱의 VPN 여부를 읽은 뒤에 판단한다.
                try? await Task.sleep(for: .seconds(1))
                tunnel.refreshExternal()
            }
            Task {
                await tunnel.reload()
                // 앱으로 돌아올 때 새 빌드를 바로 보여 준다. VPN이 꺼져 있으면 자동으로 켤 수 있을 때만 받는다
                // (켤 수 없으면 안내를 다시 띄우지 않는다).
                if model.host != nil, model.canReachHost { await model.refresh() }
            }
        case .background:
            model.log(.debug, "app", "앱 백그라운드")
            model.stopPolling()
        default:
            break
        }
    }

    private static func stamp(_ date: Date?) -> String {
        date.map(RDTimestamp.string) ?? "알 수 없음"
    }

    private var actions: PhoneActions {
        PhoneActions(
            handleScanned: { text in model.pair(scanned: text) },
            cancelPairing: { model.cancelPairing() },
            connectAccountHost: { await model.connect(accountHost: $0) },
            confirmPending: { model.confirmPending() },
            dismissPending: { model.dismissPending() },
            refresh: { await model.refresh() },
            install: { services.installer.install($0, with: model) },
            clearInstall: {
                services.installer.clear($0)
                model.clearInstall($0)
            },
            reopenInstaller: { await model.reopenInstaller($0) },
            cancelInstall: { model.cancelInstall($0) },
            connectTunnel: { await model.connectTunnel() },
            disconnectTunnel: {
                if !TunnelStateMapping.isActive(tunnel.vpnStatus), tunnel.pairedAppOwnsVPN {
                    // 업데이트 앱의 터널이다. 그 앱을 열어 끄고 돌아온다.
                    await openUpdater(.disconnect, returning: true)
                } else {
                    await model.disconnectTunnel()
                }
            },
            restartTunnel: {
                // 돌고 있는 터널에 startVPNTunnel을 부르지 않는다. 끈 뒤 꺼질 때까지 기다렸다가 켠다.
                await model.disconnectTunnel()
                await tunnel.waitUntilStopped()
                await model.connectTunnel()
            },
            openLogin: { url in Task { _ = await services.opener.open(url) } },
            reloginTunnel: {
                model.log(.info, "vpn", "다른 계정으로 로그인: 서버에서 로그아웃하고 저장된 로그인을 지운 뒤 VPN을 다시 켭니다")
                if tunnel.isTunnelActive {
                    await model.disconnectTunnel()
                    await tunnel.waitUntilStopped()
                }
                tunnel.setPendingResetLogin()
                await model.connectTunnel()
            },
            connectWithAuthKey: { key in
                // 시스템 VPN이 켜져 있거나 끄는 중이면(로그인 필요·오류 등) 다 꺼진 뒤 인증 키와 함께 다시 켠다.
                if tunnel.isTunnelActive {
                    await model.disconnectTunnel()
                    await tunnel.waitUntilStopped()
                }
                tunnel.setPendingAuthKey(key)
                await model.connectTunnel()
                // 시작 전에 실패했으면 키를 남기지 않는다.
                tunnel.setPendingAuthKey("")
            },
            moveVPNToUpdater: {
                model.log(.info, "vpn", "VPN을 업데이트 앱으로 옮김")
                await openUpdater(.connect, returning: true)
            },
            takeOverVPN: {
                model.log(.info, "vpn", "업데이트 앱의 VPN을 이 앱으로 넘겨받음")
                model.noteManualVPNChange()
                do { try await tunnel.connectOwn() } catch { model.log(.error, "vpn", "넘겨받기 실패: \(error.localizedDescription)") }
            },
            openUpdaterApp: { await openUpdater(.open, returning: false) },
            clearError: { model.clearError() },
            clearFilesError: { model.clearFilesError() },
            openBuilds: { navigation.tab = .builds },
            downloadFile: { model.download($0) },
            cancelDownload: { model.cancelDownload($0) },
            deleteReceivedFile: { model.deleteReceivedFile($0) },
            deleteSharedResource: { await model.deleteSharedResource($0) },
            deleteBuild: { await model.deleteBuild($0) },
            deleteApp: { await model.deleteApp(bundleID: $0) },
            refreshAgent: { await model.refreshAgent() },
            sendAgentRequest: { await model.sendAgentRequest($0) },
            cancelAgentRequest: { await model.cancelAgentRequest($0) },
            openPairRequests: { requestOpenPairRequests() },
            openInviteDevice: { requestOpenInviteDevice() }
        )
    }
}
