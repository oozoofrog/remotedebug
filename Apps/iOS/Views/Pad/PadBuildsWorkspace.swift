import PhoneClientKit
import RDModels
import SwiftUI
import UIKit

/// iPad 전용 빌드 대시보드: 상단 연결 히어로 카드 + 2열 앱 빌드 카드 격자 + 우측 빌드 상세/크래시 인스펙터.
struct PadBuildsWorkspace: View {
    var state: PhoneViewState
    var actions: PhoneActions
    var settings: SettingsViewState?
    var settingsActions: SettingsActions?
    var showsSettings: Binding<Bool>? = nil
    var showsPairingSheet: Binding<Bool>? = nil
    @Binding var selectedBundleID: String?
    var presentsSettingsSheetLocally: Bool = true
    var onModalDismiss: () -> Void = {}

    @Environment(\.openSettingsAction) private var openSettingsAction
    @Environment(\.crashPanel) private var crashPanel
    @State private var localShowsSettings = false
    @State private var localShowsPairingSheet = false
    @State private var showsConnectionSheet = false
    @State private var showsInspector = false
    @State private var showsAppCrashes: BuildDescriptor?
    @State private var deleteBuildTarget: BuildDescriptor?
    @State private var deleteAppTarget: AppBuildGroup<BuildDescriptor>?
    @State private var deleteError: String?
    @State private var updaterOpenFailed = false
    @State private var reloginBusy = false
    @State private var vpnBusy = false
    @State private var workspaceWidth: CGFloat = 0

    private var settingsPresented: Binding<Bool> {
        showsSettings ?? $localShowsSettings
    }

    private var pairingSheetPresented: Binding<Bool> {
        showsPairingSheet ?? $localShowsPairingSheet
    }

    private var appBuilds: [BuildDescriptor] {
        state.builds.filter { $0.bundleId != AppPair.otherAppID }
    }

    private var updaterBuilds: [BuildDescriptor] {
        state.builds.filter { $0.bundleId == AppPair.otherAppID }
    }

    private var appGroups: [AppBuildGroup<BuildDescriptor>] {
        AppBuildGrouping.groups(appBuilds)
    }

    private var updaterGroups: [AppBuildGroup<BuildDescriptor>] {
        AppBuildGrouping.groups(updaterBuilds)
    }

    private var selectedGroup: AppBuildGroup<BuildDescriptor>? {
        guard let selectedBundleID else { return appGroups.first }
        return appGroups.first { $0.bundleId == selectedBundleID }
            ?? updaterGroups.first { $0.bundleId == selectedBundleID }
            ?? appGroups.first
    }

    private var pairingActive: Bool {
        state.queuedPairingHost != nil || state.isPairingInFlight
    }

    private var usesDockedInspector: Bool { workspaceWidth >= 980 }

    var body: some View {
        NavigationStack {
            HStack(spacing: 0) {
                ScrollView {
                VStack(alignment: .leading, spacing: PadLayout.cardSpacing) {
                    if state.pendingPairRequestCount > 0 {
                        PendingPairRequestsBanner(count: state.pendingPairRequestCount, open: actions.openPairRequests)
                    }

                    if let message = state.topBannerError {
                        errorCard(message)
                    }

                    if let mismatch = state.tailnetMismatch {
                        tailnetMismatchCard(phone: mismatch.phone, mac: mismatch.mac)
                    }

                    if state.host != nil || state.connectionStatus.isShownBeforePairing(vpnNeeded: state.needsTunnel || state.queuedPairingHost != nil) {
                        connectionHeroCard
                    }

                    if state.host != nil, state.vpnPair.hasNewerStoreBuild {
                        updateNoticeCard
                    }

                    if pairingActive {
                        pairingProgressCard
                    }

                    if state.offersAccountHosts {
                        accountHostsCard
                    }

                    if state.host == nil, !state.isPairingInFlight, state.queuedPairingHost == nil {
                        unpairedOnboardingCard
                    }

                    if state.host != nil {
                        buildsGridSection
                        if !updaterGroups.isEmpty {
                            updaterGridSection
                        }
                    }
                }
                .frame(maxWidth: 1180, alignment: .leading)
                .padding(PadLayout.canvasPadding)
                .frame(maxWidth: .infinity)
            }
            .padCanvasBackground()
            .refreshable {
                if state.host != nil { await actions.refresh() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if state.host != nil && selectedGroup != nil && showsInspector && usesDockedInspector {
                Divider()
                buildInspector
                    .frame(width: 350)
                    .background(Color(.systemGroupedBackground))
            }
        }
        .onDisappear { showsInspector = false }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Text("빌드")
                    .font(.headline)
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                if state.host != nil {
                    Button {
                        if state.isRefreshing { return }
                        Task { await actions.refresh() }
                    } label: {
                        if state.isRefreshing {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("새로고침", systemImage: "arrow.clockwise")
                        }
                    }
                    .accessibilityLabel("빌드 목록 새로고침")

                    if selectedGroup != nil {
                        Button {
                            if selectedBundleID == nil { selectedBundleID = selectedGroup?.bundleId }
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showsInspector.toggle()
                            }
                        } label: {
                            Label("빌드 정보", systemImage: "sidebar.right")
                        }
                        .keyboardShortcut("i", modifiers: .command)
                    }
                }

                if settings != nil || openSettingsAction != nil {
                    Button {
                        if let openSettingsAction, !presentsSettingsSheetLocally {
                            openSettingsAction()
                        } else {
                            settingsPresented.wrappedValue = true
                        }
                    } label: {
                        Label("설정", systemImage: "gearshape")
                    }
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { state.host != nil && selectedGroup != nil && showsInspector && !usesDockedInspector },
            set: { if !$0 { showsInspector = false } }
        )) {
            NavigationStack {
                buildInspector
                    .navigationTitle("빌드 정보")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("닫기") { showsInspector = false }
                        }
                    }
            }
            .presentationSizing(.form)
        }
            .sheet(isPresented: $showsConnectionSheet) {
                NavigationStack {
                    ConnectionDetailView(state: state, actions: actions, pairAnotherMac: {
                        showsConnectionSheet = false
                        pairingSheetPresented.wrappedValue = true
                    })
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("완료") { showsConnectionSheet = false }
                        }
                    }
                }
                .presentationSizing(.page)
            }
            .sheet(item: $showsAppCrashes) { build in
                if let crashPanel {
                    AppCrashSheet(app: build, panel: crashPanel)
                }
            }
            .confirmationDialog(
                "이 버전을 Mac에서 삭제할까요?",
                isPresented: Binding(get: { deleteBuildTarget != nil }, set: { if !$0 { deleteBuildTarget = nil } }),
                titleVisibility: .visible,
                presenting: deleteBuildTarget
            ) { build in
                Button("이 버전 삭제", role: .destructive) {
                    Task {
                        if let message = await actions.deleteBuild(build.id) {
                            deleteError = message
                        }
                    }
                }
                Button("취소", role: .cancel) {}
            } message: { build in
                Text("\(build.displayName) \(build.version) (\(build.buildNumber))의 배포용 IPA를 Mac에서 삭제합니다. 이 기기에 설치된 앱은 유지됩니다.")
            }
            .confirmationDialog(
                "앱과 모든 버전을 Mac에서 삭제할까요?",
                isPresented: Binding(get: { deleteAppTarget != nil }, set: { if !$0 { deleteAppTarget = nil } }),
                titleVisibility: .visible,
                presenting: deleteAppTarget
            ) { group in
                Button("모든 버전 삭제", role: .destructive) {
                    Task {
                        if let message = await actions.deleteApp(group.bundleId) {
                            deleteError = message
                        }
                    }
                }
                Button("취소", role: .cancel) {}
            } message: { group in
                let count = 1 + group.older.count
                Text("\(group.latest.displayName)의 배포된 모든 버전 \(String(count))개(IPA)를 Mac에서 삭제합니다. 연결된 프로젝트와 이 기기에 설치된 앱은 유지됩니다.")
            }
            .alert("빌드 삭제", isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })) {
                Button("확인", role: .cancel) {}
            } message: {
                Text(deleteError ?? "")
            }
            .sheet(isPresented: Binding(
                get: { presentsSettingsSheetLocally && settingsPresented.wrappedValue },
                set: { if presentsSettingsSheetLocally { settingsPresented.wrappedValue = $0 } }
            ), onDismiss: onModalDismiss) {
                if let settings, let settingsActions {
                    PadSettingsView(
                        state: settings,
                        actions: settingsActions,
                        onOpenPairRequests: actions.openPairRequests,
                        onOpenInviteDevice: actions.openInviteDevice
                    )
                    .tint(PhoneTheme.tint)
                    .presentationSizing(.page)
                }
            }
            .sheet(isPresented: pairingSheetPresented, onDismiss: onModalDismiss) {
                NavigationStack {
                    Form {
                        Section {
                            PairingForm(handleScanned: actions.handleScanned) {
                                pairingSheetPresented.wrappedValue = false
                            }
                        } footer: {
                            Text("새 Mac이 승인하기 전까지는 지금 Mac을 계속 사용합니다.")
                        }
                    }
                    .navigationTitle("다른 Mac과 페어링")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("닫기") { pairingSheetPresented.wrappedValue = false }
                        }
                    }
                }
                .presentationSizing(.form)
            }
            .alert(
                state.pendingPairing?.fromLink == true ? String(localized: "링크로 페어링할까요?") : String(localized: "다른 Mac과 페어링할까요?"),
                isPresented: Binding(
                    get: { state.pendingPairing != nil },
                    set: { presented in if !presented { actions.dismissPending() } }
                ),
                presenting: state.pendingPairing
            ) { _ in
                Button("페어링 요청") { actions.confirmPending() }
                Button("취소", role: .cancel) { actions.dismissPending() }
            } message: { pending in
                Text(pendingMessage(pending))
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { workspaceWidth = $0 }
        .onChange(of: state.builds.map(\.id)) { _, _ in
            if let current = selectedBundleID,
               !appGroups.contains(where: { $0.bundleId == current }),
               !updaterGroups.contains(where: { $0.bundleId == current }) {
                selectedBundleID = appGroups.first?.bundleId
            }
        }
    }

    // MARK: - 상단 연결 히어로 & 배너 카드

    private var connectionHeroCard: some View {
        let status = state.connectionStatus
        let problem = status.problem
        let tint: Color = problem != nil ? .orange : (status == .standby ? .secondary : .green)
        let symbol = problem != nil ? state.vpnSymbol : (status == .working ? "network" : (status == .standby ? "pause.circle" : "checkmark.circle.fill"))

        return PadSurfaceCard(accentBorder: problem != nil ? .orange.opacity(0.6) : nil, borderWidth: 1.5) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 14) {
                    Image(systemName: "laptopcomputer")
                        .font(.system(size: 28))
                        .foregroundStyle(PhoneTheme.tint)
                        .frame(width: 48, height: 48)
                        .background(PhoneTheme.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text(state.host?.hostName ?? String(localized: "연결 상태"))
                                .font(.headline)
                            PadStatusPill(text: state.connectionLine, systemImage: symbol, color: tint)
                        }
                        if let fqdn = state.host?.fqdn {
                            Text(fqdn)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }

                    Spacer(minLength: 12)

                    HStack(spacing: 8) {
                        Button("연결 상세") { showsConnectionSheet = true }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        if state.host != nil {
                            Button("다른 Mac 페어링") { pairingSheetPresented.wrappedValue = true }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                    }
                }

                if let problem {
                    Divider()
                    if case .lockSignature = problem, let wait = state.lockWait {
                        LockSignNote(command: wait.signCommand)
                    } else {
                        let cause: String? = if case .unavailable = problem {
                            TunnelStateMapping.simulatorUnavailableMessage
                        } else {
                            state.vpnDetail
                        }
                        HStack(spacing: 12) {
                            if let cause {
                                Text(cause)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            problemRecoveryButton(problem)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func problemRecoveryButton(_ problem: ConnectionStatus.Problem) -> some View {
        switch problem {
        case .vpnOff:
            Button("VPN 켜기") { runVPN(actions.connectTunnel) }
                .buttonStyle(.borderedProminent)
                .disabled(vpnBusy)
        case .needsLogin(let hasURL):
            if hasURL, let url = state.loginURL {
                Button {
                    actions.openLogin(url)
                } label: {
                    Label("로그인 페이지 열기", systemImage: "safari")
                }
                .buttonStyle(.borderedProminent)
            } else {
                ProgressView()
                    .accessibilityLabel("tailnet 로그인 주소를 받는 중입니다.")
            }
        case .failed(let running):
            Button("다시 연결") { runVPN(running ? actions.restartTunnel : actions.connectTunnel) }
                .buttonStyle(.borderedProminent)
                .disabled(vpnBusy)
        case .unavailable, .lockSignature:
            EmptyView()
        }
    }

    private func runVPN(_ work: @escaping @MainActor @Sendable () async -> Void) {
        vpnBusy = true
        Task {
            await work()
            vpnBusy = false
        }
    }

    private func errorCard(_ message: String) -> some View {
        PadSurfaceCard(accentBorder: .orange.opacity(0.6), borderWidth: 1.5) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.subheadline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    actions.clearError()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("안내 닫기")
            }
        }
    }

    private func tailnetMismatchCard(phone: String, mac: String) -> some View {
        PadSurfaceCard(accentBorder: .orange.opacity(0.6), borderWidth: 1.5) {
            VStack(alignment: .leading, spacing: 10) {
                Label("Mac과 다른 Tailscale 계정에 로그인됨", systemImage: "person.2.slash")
                    .font(.headline)
                    .foregroundStyle(.orange)
                Text("이 기기는 \(phone)에, Mac은 \(mac)에 있어 서로 닿지 않습니다. Mac과 같은 계정으로 다시 로그인하세요.")
                    .font(.subheadline)
                Button {
                    reloginBusy = true
                    Task {
                        await actions.reloginTunnel()
                        reloginBusy = false
                    }
                } label: {
                    HStack {
                        Text("다른 계정으로 로그인")
                        if reloginBusy { ProgressView().controlSize(.small) }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(reloginBusy)
                Text("이 기기에 저장된 Tailscale 로그인을 지우고 VPN을 다시 켭니다. 로그인 페이지가 나오면 Mac과 같은 계정을 고르세요.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var updateNoticeCard: some View {
        PadSurfaceCard(accentBorder: PhoneTheme.tint.opacity(0.6), borderWidth: 1.5) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.app")
                    .font(.title2)
                    .foregroundStyle(PhoneTheme.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("새 RemoteDebug 빌드가 있습니다. RD 업데이트에서 설치하세요.")
                        .font(.subheadline.weight(.medium))
                    if updaterOpenFailed {
                        Text("RD 업데이트를 열지 못했습니다. 아래 RD 업데이트 빌드 칸에서 설치하세요.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                Spacer()
                Button {
                    Task { updaterOpenFailed = await !actions.openUpdaterApp() }
                } label: {
                    Label("RD 업데이트 열기", systemImage: "arrow.up.forward.app")
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    @ViewBuilder
    private var pairingProgressCard: some View {
        PadSurfaceCard(accentBorder: PhoneTheme.tint.opacity(0.6), borderWidth: 1.5) {
            VStack(alignment: .leading, spacing: 12) {
                if let queued = state.queuedPairingHost {
                    Label("VPN이 연결되면 \(queued)에 페어링을 요청합니다.", systemImage: "clock")
                        .font(.headline)
                    HStack(spacing: 12) {
                        Button(state.vpnPair.owner == .other ? "이 앱으로 VPN 가져오기" : "VPN 켜기") {
                            Task { await actions.takeOverVPN() }
                        }
                        .buttonStyle(.borderedProminent)
                        Button("페어링 취소", role: .destructive, action: actions.cancelPairing)
                            .buttonStyle(.bordered)
                    }
                } else {
                    switch state.phase {
                    case .requestingPairing:
                        HStack(spacing: 12) {
                            ProgressView()
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Mac에 연결하는 중").font(.headline)
                                Text("방금 연결한 VPN은 Mac에 닿기까지 최대 1분 걸릴 수 있습니다.")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("페어링 취소", role: .destructive, action: actions.cancelPairing)
                                .buttonStyle(.bordered)
                        }
                    case .waitingApproval(let deviceName):
                        VStack(alignment: .leading, spacing: 10) {
                            if let code = state.confirmationCode {
                                ConfirmationCodeView(code: code)
                            }
                            HStack(spacing: 12) {
                                ProgressView()
                                Text("Mac의 승인을 기다리는 중").font(.headline)
                            }
                            Text("Mac 화면의 숫자와 같은지 확인하고, 같으면 Mac 앱에서 ‘\(deviceName)’의 페어링을 승인하세요. 다르면 취소하세요.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            if let expiresAt = state.pairingExpiresAt {
                                PairingCountdown(expiresAt: expiresAt)
                            }
                            Button("페어링 취소", role: .destructive, action: actions.cancelPairing)
                                .buttonStyle(.bordered)
                        }
                    case .unpaired, .paired:
                        EmptyView()
                    }
                }
            }
        }
    }

    /// 같은 Tailscale 계정으로 로그인한 Mac. 페어링 없이 연결한다(docs/protocol-addenda.md W).
    private var accountHostsCard: some View {
        PadSurfaceCard(padding: 24, cornerRadius: 20) {
            VStack(alignment: .leading, spacing: 14) {
                Text("같은 Tailscale 계정의 Mac")
                    .font(.title3.bold())
                VStack(spacing: 12) {
                    AccountHostRows(hosts: state.accountHosts, connect: actions.connectAccountHost)
                }
                Text(AccountHostRows.footer)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: 820)
        .frame(maxWidth: .infinity)
    }

    private var unpairedOnboardingCard: some View {
        PadSurfaceCard(padding: 24, cornerRadius: 20) {
            HStack(alignment: .center, spacing: 24) {
                VStack(alignment: .leading, spacing: 10) {
                    Image(systemName: "laptopcomputer.and.ipad")
                        .font(.system(size: 40))
                        .foregroundStyle(PhoneTheme.tint)
                    Text("Mac 페어링")
                        .font(.title2.bold())
                    Text("Mac 앱의 페어링 화면에 있는 QR 코드를 스캔하세요. Mac이 보낸 링크를 이 기기에서 열어도 됩니다.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(spacing: 10) {
                    PairingForm(handleScanned: actions.handleScanned, onSubmit: {}, isPrimary: true)
                }
                .frame(width: workspaceWidth >= 700 ? 280 : 220)
            }
        }
        .frame(maxWidth: 820)
        .frame(maxWidth: .infinity)
    }

    // MARK: - 빌드 격자

    private var buildsGridSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            PadSectionHeader("빌드", count: appGroups.count) {
                if let loaded = state.buildsLoadedAt {
                    Text("\(loaded.formatted(date: .omitted, time: .shortened))에 받은 목록")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if state.buildsLoadedAt == nil {
                notLoadedCard
            } else {
                if let error = state.displayedRefreshError {
                    PadSurfaceCard(accentBorder: .orange.opacity(0.6), borderWidth: 1.5) {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("목록을 새로 받지 못했습니다. 아래는 이전 목록입니다.", systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .font(.footnote.weight(.medium))
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Button("다시 시도") { Task { await actions.refresh() } }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                    }
                }
                if appGroups.isEmpty {
                    PadSurfaceCard {
                        ContentUnavailableView {
                            Label("공유 중인 빌드가 없습니다", systemImage: "shippingbox")
                        } description: {
                            Text("Mac 앱에서 빌드를 공유한 뒤 새로고침하세요.")
                        }
                        .frame(maxWidth: .infinity)
                    }
                } else {
                    let columns = [GridItem(.adaptive(minimum: 340, maximum: 540), spacing: 16, alignment: .top)]
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(appGroups) { group in
                            appGroupCard(group)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var notLoadedCard: some View {
        PadSurfaceCard {
            if state.isRefreshing {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("빌드 목록을 받는 중")
                }
            } else if let error = state.displayedRefreshError {
                VStack(alignment: .leading, spacing: 8) {
                    Text(error)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("다시 시도") { Task { await actions.refresh() } }
                        .buttonStyle(.borderedProminent)
                }
            } else if !state.isHostReachable {
                Text("VPN이 연결되면 빌드 목록을 받습니다.")
                    .foregroundStyle(.secondary)
            } else {
                Button("빌드 목록 받기") { Task { await actions.refresh() } }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var updaterGridSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            PadSectionHeader("RD 업데이트 빌드", count: updaterGroups.count) {
                Text("RemoteDebug를 업데이트하는 앱입니다. 여기서 설치하거나 새 빌드로 올립니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            let columns = [GridItem(.adaptive(minimum: 340, maximum: 540), spacing: 16, alignment: .top)]
            LazyVGrid(columns: columns, spacing: 16) {
                ForEach(updaterGroups) { group in
                    appGroupCard(group)
                }
            }
        }
    }

    private func appGroupCard(_ group: AppBuildGroup<BuildDescriptor>) -> some View {
        let build = group.latest
        let install = state.installs[build.id]
        let preparation = state.installPreparations[build.id]
        let installed = state.installedApps[build.bundleId]
        let isInstalledBuild = installed?.version == build.version && installed?.buildNumber == build.buildNumber
        let isPreparing: Bool = if case .working = preparation { true } else { false }
        let selected = showsInspector && selectedGroup?.bundleId == group.bundleId
        let installTitle: String = {
            guard installed != nil else { return String(localized: "설치") }
            return isInstalledBuild ? String(localized: "다시 설치") : String(localized: "업데이트")
        }()
        let crashCount = crashPanel?.state.crashes.count { $0.bundleId == build.bundleId } ?? 0

        return PadSurfaceCard(
            accentBorder: selected ? PhoneTheme.tint : nil,
            borderWidth: 2,
            tintFill: selected ? PhoneTheme.tint.opacity(0.05) : nil
        ) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 12) {
                    PhoneBuildIcon(build: build, size: 56)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(build.displayName)
                            .font(.headline)
                            .lineLimit(1)
                        Text("버전 \(build.version) (\(build.buildNumber)) · \(BuildRow.size(build.ipa.size))")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text("게시 \(build.publishedAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(build.bundleId)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    if install == nil && !isPreparing {
                        Button { actions.install(build) } label: {
                            Label(installTitle, systemImage: "arrow.down.circle.fill")
                                .font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .accessibilityLabel("\(build.displayName) \(installTitle)")
                    }
                }

                if let installed {
                    if isInstalledBuild {
                        PadStatusPill("이 빌드가 설치되어 있습니다", systemImage: "checkmark.circle.fill", color: .green)
                    } else {
                        PadStatusPill(
                            text: String(localized: "설치된 버전 \(installed.version) (\(installed.buildNumber))"),
                            systemImage: "ipad",
                            color: .secondary
                        )
                    }
                }

                if build.signing.profileExpires < .now {
                    Label(
                        "프로비저닝 프로파일이 \(build.signing.profileExpires.formatted(date: .abbreviated, time: .omitted))에 만료되었습니다. 설치해도 실행되지 않을 수 있습니다.",
                        systemImage: "calendar.badge.exclamationmark"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                }

                if let notes = build.releaseNotes, !notes.isEmpty {
                    Text(verbatim: notes)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                switch preparation {
                case .working(let text):
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(text)
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                case .failed(let text):
                    Label(text, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                case nil:
                    EmptyView()
                }

                if let install {
                    InstallStatusView(build: build, state: install, actions: actions.installActions)
                }

                Divider()

                HStack(spacing: 12) {
                    Button {
                        selectedBundleID = group.bundleId
                        showsInspector = true
                    } label: {
                        Label(
                            group.older.isEmpty
                                ? String(localized: "상세 정보")
                                : String(localized: "상세 · 이전 빌드 \(String(group.older.count))개"),
                            systemImage: "info.circle"
                        )
                        .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.borderless)

                    Spacer()

                    if installed != nil, crashPanel != nil {
                        Button {
                            showsAppCrashes = build
                        } label: {
                            Label(
                                crashCount == 0 ? "크래시 기록" : "크래시 기록 \(crashCount)개",
                                systemImage: "waveform.path.ecg"
                            )
                            .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .contextMenu {
            Button(role: .destructive) {
                deleteBuildTarget = build
            } label: {
                Label("이 버전 삭제", systemImage: "trash")
            }
            Button(role: .destructive) {
                deleteAppTarget = group
            } label: {
                Label("앱과 모든 버전 삭제 (\(String(1 + group.older.count))개)", systemImage: "trash.slash")
            }
        }
    }

    // MARK: - 우측 빌드 인스펙터

    @ViewBuilder
    private var buildInspector: some View {
        if let group = selectedGroup {
            let latest = group.latest
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 12) {
                        PhoneBuildIcon(build: latest, size: 52)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(latest.displayName).font(.headline)
                            Text(latest.bundleId).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("서명 및 빌드 정보").font(.headline)
                        LabeledContent("최신 버전", value: "\(latest.version) (\(latest.buildNumber))")
                        LabeledContent("크기", value: BuildRow.size(latest.ipa.size))
                        LabeledContent("최소 OS", value: latest.minOS)
                        LabeledContent("팀 ID", value: latest.signing.teamId)
                        LabeledContent("프로파일 만료", value: latest.signing.profileExpires.formatted(date: .abbreviated, time: .omitted))
                        LabeledContent("게시 시각", value: latest.publishedAt.formatted(date: .abbreviated, time: .shortened))
                    }
                    .font(.subheadline)

                    if let notes = latest.releaseNotes, !notes.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("업데이트 내역").font(.headline)
                            Text(verbatim: notes)
                                .font(.footnote)
                                .textSelection(.enabled)
                        }
                    }

                    if !group.older.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("이전 빌드 (\(String(group.older.count))개)").font(.headline)
                            ForEach(group.older) { old in
                                VStack(alignment: .leading, spacing: 6) {
                                    BuildRow(
                                        build: old,
                                        install: state.installs[old.id],
                                        actions: actions.installActions,
                                        isOlder: true,
                                        installed: state.installedApps[old.bundleId],
                                        preparation: state.installPreparations[old.id]
                                    )
                                    Button(role: .destructive) {
                                        deleteBuildTarget = old
                                    } label: {
                                        Label("이 버전 삭제", systemImage: "trash")
                                            .font(.caption)
                                    }
                                    .buttonStyle(.borderless)
                                }
                                .padding(10)
                                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                            }
                        }
                    }

                    if state.installedApps[latest.bundleId] != nil, crashPanel != nil {
                        Button {
                            showsAppCrashes = latest
                        } label: {
                            Label("크래시 기록 보기", systemImage: "waveform.path.ecg")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }

                    Divider()

                    VStack(spacing: 8) {
                        Button(role: .destructive) {
                            deleteBuildTarget = latest
                        } label: {
                            Label("최신 버전 삭제", systemImage: "trash")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)

                        Button(role: .destructive) {
                            deleteAppTarget = group
                        } label: {
                            Label("앱과 모든 버전 삭제 (\(String(1 + group.older.count))개)", systemImage: "trash.slash")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(16)
            }
        } else {
            ContentUnavailableView("앱을 선택하세요", systemImage: "shippingbox")
        }
    }

    private func pendingMessage(_ pending: PendingPairingPrompt) -> String {
        if pending.fromLink {
            if let current = state.host {
                return String(localized: "\(pending.host)에 페어링을 요청합니다. 이 링크는 다른 앱이나 웹 페이지에서 열렸을 수 있으니, 직접 연 Mac 앱의 링크일 때만 진행하세요. 새 Mac이 승인하기 전까지는 지금 Mac(\(current.hostName))을 계속 사용합니다.")
            }
            return String(localized: "\(pending.host)에 페어링을 요청합니다. 이 링크는 다른 앱이나 웹 페이지에서 열렸을 수 있으니, 직접 연 Mac 앱의 링크일 때만 진행하세요.")
        }
        if let current = state.host {
            return String(localized: "\(pending.host)에 페어링을 요청합니다. 새 Mac이 승인하기 전까지는 지금 Mac(\(current.hostName))을 계속 사용합니다.")
        }
        return String(localized: "진행 중인 페어링을 멈추고 \(pending.host)에 페어링을 요청합니다.")
    }
}
