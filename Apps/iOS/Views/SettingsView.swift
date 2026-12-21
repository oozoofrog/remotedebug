import PhoneClientKit
import RDModels
import SwiftUI

/// 페어링한 Mac 잊기, VPN 진단, 제어 서버 URL.
struct SettingsView: View {
    var state: SettingsViewState
    var actions: SettingsActions
    var onOpenPairRequests: () -> Void
    var onOpenInviteDevice: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.pairingApprovalModel) private var pairingModel
    @State private var confirmsForget = false
    @State private var controlURLDraft: String
    @State private var controlURLInvalid = false
    @State private var controlURLSaved = false
    @State private var updaterOpenFailed = false
    @State private var onDemand: Bool
    @State private var onDemandError: String?
    @State private var savingOnDemand = false
    @State private var pushOn: Bool
    @State private var pushDenied = false
    @State private var savingPush = false

    init(state: SettingsViewState, actions: SettingsActions, onOpenPairRequests: @escaping () -> Void = {},
         onOpenInviteDevice: @escaping () -> Void = {}) {
        self.state = state
        self.actions = actions
        self.onOpenPairRequests = onOpenPairRequests
        self.onOpenInviteDevice = onOpenInviteDevice
        _controlURLDraft = State(initialValue: state.controlURL)
        _onDemand = State(initialValue: state.onDemand)
        _pushOn = State(initialValue: state.pushEnabled)
    }

    var body: some View {
        NavigationStack {
            Form {
                macSection
                pairRequestsSection
                WebInstallLinkSection(url: state.host?.webInstallURL, showQR: true)
                if let status = state.pushStatus {
                    pushSection(status)
                }
                onDemandSection
                VPNDiagnosticsSection(state: state, actions: actions)
                logSection
                CrashSection(state: state, actions: actions)
                advancedSection
                appSection
            }
            .navigationTitle("설정")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("완료") { dismiss() }
                }
            }
            .confirmationDialog(
                "이 Mac을 잊을까요?",
                isPresented: $confirmsForget,
                titleVisibility: .visible
            ) {
                Button("Mac 잊기", role: .destructive) {
                    Task {
                        await actions.forgetHost()
                        dismiss()
                    }
                }
                Button("취소", role: .cancel) {}
            } message: {
                Text("페어링 정보를 지우고 VPN을 끕니다. 다시 쓰려면 Mac에서 새 코드로 페어링해야 합니다.")
            }
        }
    }

    // MARK: Mac

    @ViewBuilder
    private var macSection: some View {
        Section("페어링한 Mac") {
            if let host = state.host {
                LabeledContent("이름", value: host.hostName)
                LabeledContent("주소") {
                    Text(host.fqdn).textSelection(.enabled)
                }
                LabeledContent("페어링한 날", value: host.pairedAt.formatted(date: .abbreviated, time: .shortened))
                NavigationLink {
                    RemoteProjectsView(projects: state.remoteProjects, actions: actions)
                } label: {
                    Label("연결된 프로젝트", systemImage: "folder.badge.gearshape")
                }
                Button("이 Mac 잊기", role: .destructive) { confirmsForget = true }
            } else {
                Text("페어링한 Mac이 없습니다.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: 페어링 승인

    @ViewBuilder
    private var pairRequestsSection: some View {
        if let pairingModel, pairingModel.canApprovePairing || !pairingModel.pendingPairRequests.isEmpty {
            Section {
                Button {
                    onOpenPairRequests()
                } label: {
                    LabeledContent {
                        let count = pairingModel.pendingPairRequests.count
                        if count > 0 {
                            Text("\(count)")
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .lineLimit(1)
                                .fixedSize()
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(.orange, in: Capsule())
                                .accessibilityLabel("대기 중 \(count)건")
                        }
                    } label: {
                        Label("페어링 승인 요청", systemImage: "person.badge.key")
                    }
                }
                if pairingModel.canApprovePairing {
                    Button {
                        onOpenInviteDevice()
                    } label: {
                        Label("새 기기 페어링 초대 (QR)", systemImage: "qrcode")
                    }
                }
            } footer: {
                Text("다른 iPhone·iPad가 이 Mac에 페어링을 요청하면 이 기기에서 허용하거나 거부합니다.")
            }
        }
    }

    // MARK: 알림

    private func pushSection(_ status: PushStatus) -> some View {
        Section {
            Toggle(FilesFeature.isEnabled ? "새 빌드·파일 알림" : "새 빌드·검토 알림", isOn: Binding(
                get: { pushOn },
                set: { enabled in
                    pushOn = enabled
                    savingPush = true
                    Task {
                        let applied = await actions.setPushEnabled(enabled)
                        if !applied { pushOn = false }
                        pushDenied = !applied
                        savingPush = false
                    }
                }
            ))
            .disabled(savingPush)
            if pushDenied {
                Label("iOS 설정에서 이 앱의 알림이 꺼져 있습니다.", systemImage: "bell.slash")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                Button("iOS 설정 열기", action: actions.openNotificationSettings)
            } else if pushOn {
                LabeledContent("상태", value: status.label)
            }
        } header: {
            Text("알림")
        } footer: {
            Text(FilesFeature.isEnabled
                ? "Mac에 새 빌드가 게시되거나 Mac에서 파일·링크를 보내면 알립니다. 알림 내용은 Apple 푸시 서버를 거칩니다."
                : "Mac에 새 빌드가 게시되거나 검토 요청이 오면 알립니다. 알림 내용은 Apple 푸시 서버를 거칩니다.")
        }
        .task {
            // 켜 둔 뒤 iOS 설정에서 알림을 껐을 수 있다.
            if pushOn { pushDenied = await actions.pushDenied() }
        }
    }

    // MARK: 주문형 연결

    private var onDemandSection: some View {
        Section {
            Toggle("Mac에 연결할 때 VPN 자동으로 켜기(주문형)", isOn: Binding(
                get: { onDemand },
                set: { enabled in
                    onDemand = enabled
                    onDemandError = nil
                    savingOnDemand = true
                    Task {
                        onDemandError = await actions.setOnDemand(enabled)
                        if onDemandError != nil { onDemand = !enabled }
                        savingOnDemand = false
                    }
                }
            ))
            .disabled(savingOnDemand || (!state.canSetOnDemand && !onDemand))
            if let onDemandError {
                Label(onDemandError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("VPN 자동 연결")
        } footer: {
            if state.canSetOnDemand || onDemand {
                Text("꺼 두어도 이 앱을 쓰는 동안에는 Mac이 필요할 때 VPN을 자동으로 켜고, 쓰지 않으면 30초 뒤에 끕니다. 이 설정을 켜면 iOS가 페어링한 Mac 주소로 가는 연결을 볼 때 VPN을 켭니다. 그래서 VPN을 직접 꺼도 iOS가 다시 켭니다. 실기기에서 확인하지 않은 기능입니다.")
            } else {
                Text("이 앱의 VPN을 한 번 켠 뒤에 설정할 수 있습니다. 꺼 두어도 이 앱을 쓰는 동안에는 Mac이 필요할 때 VPN을 자동으로 켜고, 쓰지 않으면 30초 뒤에 끕니다. 이 설정을 켜면 iOS가 페어링한 Mac 주소로 가는 연결을 볼 때 VPN을 켭니다. 그래서 VPN을 직접 꺼도 iOS가 다시 켭니다. 실기기에서 확인하지 않은 기능입니다.")
            }
        }
    }

    // MARK: 진단 로그

    private var logSection: some View {
        Section {
            LabeledContent("보내지 않은 줄", value: "\(state.unsentLogCount)")
            if let sent = state.logsSentAt {
                LabeledContent("마지막으로 보냄", value: sent.formatted(date: .omitted, time: .standard))
            }
            if let error = state.logSendError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            Button {
                Task { await actions.sendLogs() }
            } label: {
                HStack {
                    Text("Mac에 지금 보내기")
                    if state.isSendingLogs {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(!state.canSendLogs || state.isSendingLogs)
            NavigationLink("최근 로그 \(state.recentLogs.count)줄") {
                LogListView(entries: state.recentLogs)
            }
            .disabled(state.recentLogs.isEmpty)
        } header: {
            Text("진단 로그")
        } footer: {
            Text(state.canSendLogs
                 ? "빌드 목록을 받을 때마다 자동으로 보냅니다. Mac 앱의 로그 화면에서 볼 수 있습니다."
                 : "VPN이 연결되고 Mac과 페어링되어 있어야 보낼 수 있습니다. 그 전까지는 이 기기에 남겨 둡니다.")
        }
    }

    // MARK: 이 앱

    private var appSection: some View {
        Section {
            LabeledContent("버전", value: state.appVersion)
            LabeledContent("처음 실행", value: state.installedAt?.formatted(date: .abbreviated, time: .standard) ?? String(localized: "알 수 없음"))
            Button {
                Task { updaterOpenFailed = await !actions.openUpdaterApp() }
            } label: {
                Label("RD 업데이트 열기", systemImage: "arrow.up.forward.app")
            }
            if updaterOpenFailed {
                Label("RD 업데이트를 열지 못했습니다. 빌드 목록의 RD 업데이트 빌드에서 설치하세요.", systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("이 앱")
        } footer: {
            Text("이 앱의 새 빌드는 RD 업데이트에서 설치합니다. RD 업데이트가 없으면 빌드 목록의 RD 업데이트 빌드에서 설치하세요.")
        }
    }

    // MARK: 고급

    @ViewBuilder
    private var advancedSection: some View {
        Section {
            TextField("비우면 Tailscale 기본 서버", text: $controlURLDraft)
                .keyboardType(.URL)
                .textContentType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onSubmit(saveControlURL)
                .onChange(of: controlURLDraft) {
                    controlURLInvalid = false
                    controlURLSaved = false
                }
                .accessibilityLabel("제어 서버 URL")
            Button("저장", action: saveControlURL)
                .disabled(controlURLDraft == state.controlURL)
        } header: {
            Text("제어 서버 URL")
        } footer: {
            if controlURLInvalid {
                Text("https://로 시작하는 주소를 입력하세요.").foregroundStyle(.red)
            } else if controlURLSaved {
                Label("저장했습니다. 다음에 VPN을 켤 때 적용됩니다.", systemImage: "checkmark")
            } else {
                Text("다음에 VPN을 켤 때 적용됩니다.")
            }
        }
    }

    private func saveControlURL() {
        if actions.saveControlURL(controlURLDraft) {
            controlURLSaved = true
        } else {
            controlURLInvalid = true
        }
    }

    static func mib(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(1))) + " MiB"
    }

    static func phaseLabel(_ phase: TunnelExtensionPhase) -> String {
        switch phase {
        case .starting: String(localized: "시작 중")
        case .running: String(localized: "실행 중")
        case .stopping: String(localized: "멈추는 중")
        case .failed: String(localized: "실패")
        }
    }
}

/// iPhone·iPad 설정 화면이 공유하는 VPN·릴레이 접속 정보 및 속도 측정 구역.
struct VPNDiagnosticsSection: View {
    var state: SettingsViewState
    var actions: SettingsActions

    var body: some View {
        relaySection
        speedTestSection
    }

    private var relaySection: some View {
        Section {
            LabeledContent("이 기기의 tailnet 이름") {
                Text(state.nodeHostname).textSelection(.enabled)
            }
            LabeledContent("VPN", value: state.vpnStatusLabel)
            if let ownerLabel = Self.vpnOwnerLabel(state.vpnOwner) {
                LabeledContent("VPN 제어", value: ownerLabel)
            }
            if let direct = state.directLink {
                LabeledContent("직접 연결", value: Self.directLinkLabel(direct))
            }
            if let reply = state.reply {
                if let status = reply.status {
                    LabeledContent("tailnet 상태", value: status.backendState.rawValue)
                    if !status.tailscaleIPs.isEmpty {
                        LabeledContent("tailnet 주소") {
                            Text(status.tailscaleIPs.joined(separator: "\n"))
                                .multilineTextAlignment(.trailing)
                                .textSelection(.enabled)
                        }
                    }
                    if let path = status.peerPath {
                        LabeledContent("Mac까지의 경로", value: path.label)
                        if path.direct {
                            if let addr = path.addr, !addr.isEmpty {
                                LabeledContent("직접 UDP 주소") {
                                    Text(addr)
                                        .multilineTextAlignment(.trailing)
                                        .textSelection(.enabled)
                                }
                            }
                            if let relay = path.relayDisplay {
                                LabeledContent("기본 릴레이(DERP)", value: relay)
                            }
                        } else {
                            LabeledContent("릴레이(DERP)") {
                                Text(path.relayDisplay ?? String(localized: "확인 중"))
                                    .multilineTextAlignment(.trailing)
                                    .textSelection(.enabled)
                            }
                        }
                    } else if state.host != nil {
                        LabeledContent("Mac까지의 경로") {
                            Text("최근 통신 후 표시")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let tunnel = status.tunnel {
                        LabeledContent("피어", value: String(localized: "\(String(tunnel.peerCount))개"))
                        LabeledContent("경로", value: String(localized: "\(String(tunnel.routes.count))개"))
                        LabeledContent("MTU", value: "\(tunnel.mtu)")
                    }
                }
                if let footprint = reply.physFootprintMiB {
                    LabeledContent("확장 메모리(phys_footprint)", value: SettingsView.mib(footprint))
                }
                LabeledContent("확장 단계", value: SettingsView.phaseLabel(reply.phase))
            } else {
                Text("VPN이 켜져 있을 때 릴레이와 확장 상태를 표시합니다.")
                    .foregroundStyle(.secondary)
            }
            if let error = state.reply?.lastError ?? state.disconnectMessage {
                LabeledContent("마지막 오류") {
                    Text(error)
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                }
            }
        } header: {
            Text("VPN · 릴레이 접속 정보")
        }
    }

    private var speedTestSection: some View {
        Section {
            if state.speedTest.isRunning {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(Self.runningLabel(state.speedTest))
                    Spacer()
                    Button("중지", role: .cancel) {
                        actions.cancelSpeedTest()
                    }
                }
            } else {
                Button {
                    Task { await actions.runSpeedTest() }
                } label: {
                    Label(Self.buttonLabel(state.speedTest), systemImage: "speedometer")
                }
                .disabled(!state.canRunSpeedTest)
            }

            if case .completed(let result) = state.speedTest {
                LabeledContent("측정 경로") {
                    Text(result.route.displayLabel)
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("왕복 지연(RTT)") {
                    Text(Self.latencyText(result.latency))
                        .monospacedDigit()
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("다운로드") {
                    Text(Self.transferText(result.download))
                        .monospacedDigit()
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("업로드") {
                    Text(Self.transferText(result.upload))
                        .monospacedDigit()
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("측정 시각", value: result.measuredAt.formatted(date: .omitted, time: .standard))
            }

            if case .failed(let message) = state.speedTest {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("연결 속도 측정")
        } footer: {
            Text(state.canRunSpeedTest
                 ? "페어링한 Mac과 비압축 데이터(다운로드 2 MiB · 업로드 1 MiB)를 주고받아 VPN 경로의 왕복 지연과 전송 속도를 측정합니다."
                 : "Mac과 페어링하고 VPN 또는 직접 연결이 가능할 때 측정할 수 있습니다.")
        }
        .onDisappear {
            if state.speedTest.isRunning {
                actions.cancelSpeedTest()
            }
        }
    }

    static func vpnOwnerLabel(_ holder: VPNHolder) -> String? {
        switch holder {
        case .none: nil
        case .thisApp: String(localized: "이 앱의 VPN")
        case .pairedApp: String(localized: "RD 업데이트의 VPN")
        case .other: String(localized: "다른 앱의 VPN")
        }
    }

    static func directLinkLabel(_ link: DirectLinkKind) -> String {
        switch link {
        case .network: String(localized: "같은 Wi-Fi 직접 연결")
        case .cable: String(localized: "USB 케이블")
        }
    }

    static func runningLabel(_ phase: SpeedTestPhase) -> String {
        switch phase {
        case .measuringLatency: String(localized: "왕복 지연 측정 중…")
        case .measuringDownload: String(localized: "다운로드 측정 중…")
        case .measuringUpload: String(localized: "업로드 측정 중…")
        default: String(localized: "측정 중…")
        }
    }

    static func buttonLabel(_ phase: SpeedTestPhase) -> String {
        if case .completed = phase {
            return String(localized: "다시 측정")
        }
        return String(localized: "속도 측정")
    }

    static func latencyText(_ latency: SpeedTestLatency) -> String {
        let med = latency.medianMs.formatted(.number.precision(.fractionLength(1)))
        let low = latency.minMs.formatted(.number.precision(.fractionLength(1)))
        let high = latency.maxMs.formatted(.number.precision(.fractionLength(1)))
        return String(localized: "\(med) ms (\(low)–\(high) ms · \(latency.samples)회)")
    }

    static func transferText(_ transfer: SpeedTestTransfer) -> String {
        let mbps = transfer.megabitsPerSecond.formatted(.number.precision(.fractionLength(1)))
        let mib = transfer.mebibytesPerSecond.formatted(.number.precision(.fractionLength(2)))
        return "\(mbps) Mbps (\(mib) MiB/s)"
    }
}

/// 이 iPhone에 남은 최근 로그(새 것부터).
struct LogListView: View {
    let entries: [DeviceLogEntry]

    var body: some View {
        List(entries.reversed()) { entry in
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(entry.at.formatted(date: .omitted, time: .standard))
                        .monospacedDigit()
                    Text(entry.source)
                        .fontWeight(.semibold)
                    if entry.level == .warning || entry.level == .error {
                        Image(systemName: entry.level == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(entry.level == .error ? .red : .orange)
                            .accessibilityLabel(entry.level == .error ? "오류" : "경고")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                Text(entry.message)
                    .font(.footnote)
                    .textSelection(.enabled)
            }
        }
        .navigationTitle("최근 로그")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Mac에 연결된 Xcode 프로젝트 목록을 보고 별도로 삭제한다.
struct RemoteProjectsView: View {
    var projects: [RemoteProjectSummary]
    var actions: SettingsActions

    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var projectToDelete: RemoteProjectSummary?

    var body: some View {
        List {
            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }
            if isLoading && projects.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("프로젝트 목록을 받는 중")
                }
            } else if projects.isEmpty {
                ContentUnavailableView("연결된 프로젝트가 없습니다", systemImage: "folder",
                                       description: Text("Mac 앱에서 연결한 Xcode 프로젝트가 여기에 나타납니다."))
            } else {
                Section {
                    ForEach(projects) { project in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(project.name).font(.headline)
                            Text(project.container)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .truncationMode(.middle)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                projectToDelete = project
                            } label: {
                                Label("프로젝트 삭제", systemImage: "trash")
                            }
                        }
                        .contextMenu {
                            Button(role: .destructive) {
                                projectToDelete = project
                            } label: {
                                Label("프로젝트 삭제", systemImage: "trash")
                            }
                        }
                    }
                } footer: {
                    Text("프로젝트를 삭제하면 Mac의 RemoteDebug 목록에서만 빠집니다. 디스크의 원본 폴더와 게시된 빌드는 유지됩니다.")
                }
            }
        }
        .navigationTitle("연결된 프로젝트")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await reload() }
                } label: {
                    if isLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("새로고침", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(isLoading)
            }
        }
        .task { await reload() }
        .confirmationDialog(
            "프로젝트를 삭제할까요?",
            isPresented: Binding(get: { projectToDelete != nil }, set: { if !$0 { projectToDelete = nil } }),
            titleVisibility: .visible,
            presenting: projectToDelete
        ) { project in
            Button("프로젝트 삭제", role: .destructive) {
                Task {
                    if let message = await actions.deleteRemoteProject(project.id) {
                        errorMessage = message
                    }
                }
            }
            Button("취소", role: .cancel) {}
        } message: { project in
            Text("\(project.name): Mac의 RemoteDebug 프로젝트 목록에서 삭제합니다. 디스크의 원본 폴더와 게시된 빌드는 그대로 둡니다.")
        }
    }

    private func reload() async {
        isLoading = true
        errorMessage = await actions.refreshRemoteProjects()
        isLoading = false
    }
}
