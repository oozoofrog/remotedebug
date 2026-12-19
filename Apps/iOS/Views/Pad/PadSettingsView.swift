import PhoneClientKit
import RDModels
import SwiftUI

/// iPad 전용 설정 화면: 좌측 범주 목록 + 우측 선택 범주 상세(`NavigationStack` + `Form`).
struct PadSettingsView: View {
    enum Category: String, CaseIterable, Identifiable, Hashable {
        case connection
        case notificationsVPN
        case diagnosticsLogs
        case crashFeedback
        case advancedApp

        var id: Self { self }

        var title: String {
            switch self {
            case .connection: String(localized: "연결 및 기기")
            case .notificationsVPN: String(localized: "알림 및 VPN")
            case .diagnosticsLogs: String(localized: "진단 및 로그")
            case .crashFeedback: String(localized: "크래시 및 피드백")
            case .advancedApp: String(localized: "고급 및 앱 정보")
            }
        }

        var symbol: String {
            switch self {
            case .connection: "laptopcomputer"
            case .notificationsVPN: "bell.badge"
            case .diagnosticsLogs: "waveform.path.ecg"
            case .crashFeedback: "exclamationmark.triangle"
            case .advancedApp: "gearshape.2"
            }
        }
    }

    var state: SettingsViewState
    var actions: SettingsActions
    var onOpenPairRequests: () -> Void
    var onOpenInviteDevice: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.pairingApprovalModel) private var pairingModel
    @State private var selectedCategory: Category? = .connection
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

    init(
        state: SettingsViewState,
        actions: SettingsActions,
        onOpenPairRequests: @escaping () -> Void = {},
        onOpenInviteDevice: @escaping () -> Void = {}
    ) {
        self.state = state
        self.actions = actions
        self.onOpenPairRequests = onOpenPairRequests
        self.onOpenInviteDevice = onOpenInviteDevice
        _controlURLDraft = State(initialValue: state.controlURL)
        _onDemand = State(initialValue: state.onDemand)
        _pushOn = State(initialValue: state.pushEnabled)
    }

    var body: some View {
        NavigationSplitView {
            List(Category.allCases, selection: $selectedCategory) { category in
                HStack {
                    Label(category.title, systemImage: category.symbol)
                    Spacer(minLength: 4)
                    if category == .connection, let count = pairingModel?.pendingPairRequests.count, count > 0 {
                        Text("\(String(count))")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .lineLimit(1)
                            .fixedSize()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(.orange, in: Capsule())
                    }
                }
                .tag(category)
            }
            .listStyle(.sidebar)
            .navigationTitle("설정")
            .navigationBarTitleDisplayMode(.inline)
            .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 270)
        } detail: {
            let category = selectedCategory ?? .connection
            NavigationStack {
                detailForm(for: category)
                    .navigationTitle(category.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("완료") { dismiss() }
                        }
                    }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .tint(PhoneTheme.tint)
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

    @ViewBuilder
    private func detailForm(for category: Category) -> some View {
        switch category {
        case .connection:
            Form {
                macSection
                pairRequestsSection
            }
        case .notificationsVPN:
            Form {
                if let status = state.pushStatus {
                    pushSection(status)
                }
                onDemandSection
            }
        case .diagnosticsLogs:
            Form {
                diagnosticsSection
                logSection
            }
        case .crashFeedback:
            Form {
                CrashSection(state: state, actions: actions)
            }
        case .advancedApp:
            Form {
                advancedSection
                appSection
            }
        }
    }

    // MARK: - 섹션

    @ViewBuilder
    private var macSection: some View {
        Section("페어링한 Mac") {
            if let host = state.host {
                LabeledContent("이름", value: host.hostName)
                LabeledContent("주소") {
                    Text(host.fqdn).textSelection(.enabled)
                }
                LabeledContent("페어링한 날", value: host.pairedAt.formatted(date: .abbreviated, time: .shortened))
                Button("이 Mac 잊기", role: .destructive) { confirmsForget = true }
            } else {
                Text("페어링한 Mac이 없습니다.")
                    .foregroundStyle(.secondary)
            }
        }
    }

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
            if pushOn { pushDenied = await actions.pushDenied() }
        }
    }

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

    @ViewBuilder
    private var diagnosticsSection: some View {
        Section {
            LabeledContent("이 기기의 tailnet 이름") {
                Text(state.nodeHostname).textSelection(.enabled)
            }
            LabeledContent("VPN", value: state.vpnStatusLabel)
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
                        LabeledContent("Mac까지의 경로") {
                            Text(path.direct ? [path.label, path.addr].compactMap { $0 }.joined(separator: "\n") : path.label)
                                .multilineTextAlignment(.trailing)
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
                Text("VPN이 켜져 있을 때 확장 상태를 표시합니다.")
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
            Text("VPN 진단")
        }
    }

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

    private func saveControlURL() {
        if actions.saveControlURL(controlURLDraft) {
            controlURLSaved = true
        } else {
            controlURLInvalid = true
        }
    }
}
