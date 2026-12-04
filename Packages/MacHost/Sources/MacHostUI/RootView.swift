import AppKit
import MacHostKit
import RDModels
import SwiftUI
import UniformTypeIdentifiers

public enum SidebarItem: String, CaseIterable, Identifiable, Hashable, Sendable {
    case apps, agent, files, reviews, devices, network, activity, logs, crashes

    public var id: String { rawValue }

    var title: String {
        switch self {
        case .apps: String(localized: "앱")
        case .agent: String(localized: "에이전트")
        case .files: String(localized: "보낸 파일")
        case .reviews: String(localized: "검토")
        case .devices: String(localized: "기기")
        case .network: String(localized: "네트워크")
        case .crashes: String(localized: "크래시·피드백")
        case .activity: String(localized: "활동")
        case .logs: String(localized: "iPhone 로그")
        }
    }

    /// 매일 쓰는 화면: 앱, 검토, 기기(파일 공유는 `FilesFeature.isEnabled`일 때만 표시).
    static var daily: [SidebarItem] {
        [.apps]
            + (FilesFeature.isEnabled ? [.files] : [])
            + (ReviewFeature.isEnabled ? [.reviews] : [])
            + [.devices]
    }
    /// 가끔 보는 화면: 기록과 연결 상태. 에이전트 요청은 기능을 켰을 때만 보인다.
    static var occasional: [SidebarItem] {
        [.crashes, .logs, .activity, .network] + (AgentFeature.isEnabled ? [.agent] : [])
    }

    var symbol: String {
        switch self {
        case .apps: "square.grid.2x2"
        case .agent: "terminal"
        case .files: "doc.on.doc"
        case .reviews: "checkmark.seal"
        case .devices: "iphone"
        case .network: "network"
        case .crashes: "exclamationmark.triangle"
        case .activity: "list.bullet.rectangle"
        case .logs: "doc.text.magnifyingglass"
        }
    }
}

/// 네트워크 화면에서 입력한 인증 키. 공유를 시작·다시 시작하는 모든 버튼이 꺼내 쓰고 바로 지운다. 저장하지 않는다.
@MainActor
@Observable
final class AuthKeyDraft {
    var value = ""
    /// 이 키로 다시 시작하는 중이다. 끝날 때까지 시작·다시 시작을 받지 않는다(빈 키가 먼저 시작되면 입력한 키를 잃는다).
    var isRestarting = false

    /// 입력한 키를 꺼내고 입력란을 비운다.
    func take() -> String {
        defer { value = "" }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public struct RootView: View {
    @Environment(HostModel.self) private var model
    @Environment(ProjectsModel.self) private var projects: ProjectsModel?
    @Environment(AgentDesk.self) private var agentDesk: AgentDesk?
    @State private var selection: SidebarItem
    @State private var showingImporter = false
    @State private var showingPairing = false
    @State private var showingPhoneInstall = false
    @Environment(PhoneAppInstaller.self) private var phoneInstaller: PhoneAppInstaller?
    @State private var importQueue: ImportQueue
    @State private var authKey = AuthKeyDraft()
    @State private var seenRequests: [PairRequestEvent] = []
    @AppStorage(SetupChecklistCard.hiddenKey) private var checklistHidden = false

    public init(selection: SidebarItem = .apps) {
        self.init(selection: selection, importQueue: ImportQueue())
    }

    init(selection: SidebarItem, importQueue: ImportQueue) {
        _selection = State(initialValue: selection)
        _importQueue = State(initialValue: importQueue)
    }

    public var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section {
                    ForEach(SidebarItem.daily) { sidebarRow($0) }
                }
                Section("기록과 연결") {
                    ForEach(SidebarItem.occasional) { sidebarRow($0) }
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 220)
            .safeAreaInset(edge: .top) {
                HStack(spacing: 10) {
                    AppMark(size: 34)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("RemoteDebug").font(.headline)
                        Text(model.nodeName).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.top, 6)
                .padding(.bottom, 8)
            }
            .safeAreaInset(edge: .bottom) {
                SharingStatusFooter()
                    .padding(10)
            }
        } detail: {
            GeometryReader { proxy in
                VStack(spacing: 0) {
                    topNoticeBanners
                    detail
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: BuildFileTypes.importable,
                      allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            selection = .apps
            Task { await importQueue.importURLs(urls, using: importer) }
        }
        // 대화상자는 줄의 첫 항목을 보여 주고, 버튼은 보여 준 그 항목(id)에만 답한다. 닫힐 때 SwiftUI가 부르는
        // isPresented setter는 줄을 건드리지 않는다(버튼 동작과 겹쳐 다른 항목을 처리하지 않게).
        .confirmationDialog(
            "Debug 구성으로 빌드한 앱인가요?",
            isPresented: ImportConfirmation.isPresented(importQueue),
            presenting: importQueue.current
        ) { item in
            Button("Debug 빌드로 가져오기") { importQueue.confirm(item.id, using: importer) }
            Button("가져오지 않기", role: .cancel) { importQueue.skip(item.id) }
        } message: { item in
            Text(ImportConfirmation.message(item))
        }
        .sheet(isPresented: $showingPairing) {
            PairingSheet()
        }
        .sheet(isPresented: $showingPhoneInstall) {
            if let phoneInstaller {
                PhoneAppInstallSheet().environment(phoneInstaller)
            }
        }
        .task(id: model.pairRequests.map(\.requestId)) {
            noteNewRequests()
            // 120초 대기 시간이 지나면 요청과 알림을 내린다.
            while !Task.isCancelled, !model.pairRequests.isEmpty {
                try? await Task.sleep(for: .seconds(1))
                model.pruneExpiredPairRequests()
            }
        }
        .tint(RDTheme.tint)
        .environment(importQueue)
        .environment(authKey)
        .environment(\.showPairing, PairingPresenter { showingPairing = true })
        .environment(\.showPhoneInstall, phoneInstaller != nil ? PhoneAppInstallPresenter { showingPhoneInstall = true } : nil)
        .environment(\.showNetwork, NetworkPresenter { selection = .network })
        .environment(\.showReviews, ReviewPresenter { selection = .reviews })
        .environment(\.connectProjects, ProjectConnector { urls in
            guard let projects else { return }
            selection = .apps
            Task { for url in urls { await projects.connectAndBuild(url) } }
        })
        .onChange(of: projects?.suggestions.count ?? 0) { old, new in
            if new > old { selection = .apps }
        }
        .onChange(of: model.diagnosticsOpenRequested, initial: true) { _, requested in
            if requested {
                selection = .crashes
                model.diagnosticsOpenRequested = false
            }
        }
        // 도움말 메뉴에서 시작하기를 다시 열면 그 카드가 있는 앱 화면으로 간다.
        .onChange(of: checklistHidden) { _, hidden in
            if !hidden { selection = .apps }
        }
        .focusedSceneValue(\.importBuilds, ImportBuildsAction { showingImporter = true })
    }

    private var importer: ImportQueue.Importer {
        { [model] url, mode in await model.importBuild(url, mode: mode) }
    }

    @ViewBuilder private var topNoticeBanners: some View {
        VStack(spacing: 0) {
            if let request = Self.noticeRequest(model: model, selection: selection, showingPairing: showingPairing) {
                PairRequestNotice(request: request) { selection = .devices }
            }
            // 빌드 화면의 시작하기 카드가 같은 원인과 버튼을 보여 주는 동안에는 띄우지 않는다.
            if SharingIssueBanner.shows(model.guidance, selection: selection),
               !(selection == .apps && SetupChecklistCard.coversSharing(model, hidden: checklistHidden)) {
                SharingIssueBanner(guidance: model.guidance)
            }
            if let message = model.lastError {
                ErrorBanner(message: message) { model.lastError = nil }
            }
            if model.isMigratingFeedbackKeys || model.diagnosticsImports > 0 {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    if model.isMigratingFeedbackKeys {
                        Text("기존 진단 키를 이전하는 중… 키체인 접근 요청이 표시되면 응답하세요.")
                    } else {
                        Text("암호화된 진단을 복호화하는 중…")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            }
            if !model.diagnosticsImportErrors.isEmpty {
                ErrorBanner(message: model.diagnosticsImportErrors.joined(separator: "\n")) {
                    model.diagnosticsImportErrors.removeAll()
                }
            }
        }
    }

    @ViewBuilder private var detail: some View {
        switch selection {
        case .apps: AppsView(showImporter: { showingImporter = true })
        case .agent: AgentView()
        case .files: FilesView()
        case .reviews: ReviewsView()
        case .devices: DevicesView()
        case .network: NetworkView()
        case .activity: ActivityView()
        case .logs: DeviceLogsView()
        case .crashes: CrashLogsView()
        }
    }

    /// 페어링 시트가 닫혀 있고 기기 화면이 아닐 때 창 위에 띄울 요청.
    static func noticeRequest(model: HostModel, selection: SidebarItem, showingPairing: Bool) -> PairRequestEvent? {
        guard !showingPairing, selection != .devices else { return nil }
        return model.pendingPairRequests.first
    }

    /// 새 요청이 오거나 요청이 만료되면 VoiceOver로 읽어 주고, 새 요청은 앱이 뒤에 있을 때 Dock 아이콘으로도 알린다.
    private func noteNewRequests() {
        let current = model.pendingPairRequests
        let announcements = PairRequestAnnouncements.make(previous: seenRequests, current: current, now: Date())
        let hasNew = current.contains { request in !seenRequests.contains { $0.requestId == request.requestId } }
        seenRequests = current
        for text in announcements { PairRequestAnnouncements.post(text) }
        if hasNew, let app = NSApp, !app.isActive {
            app.requestUserAttention(.informationalRequest)
        }
    }

    private func sidebarRow(_ item: SidebarItem) -> some View {
        Label(item.title, systemImage: item.symbol)
            .badge(badge(for: item))
            .tag(item)
    }

    private func badge(for item: SidebarItem) -> Int {
        switch item {
        case .devices: model.pendingPairRequests.count
        case .apps: importQueue.pending.count + (projects?.suggestions.count ?? 0)
        case .agent: agentDesk?.jobs.count { !$0.state.isFinished } ?? 0
        case .reviews: model.reviewDesk.openCount
        default: 0
        }
    }
}

/// 페어링 시트를 여는 동작(창에 하나).
struct PairingPresenter {
    let open: () -> Void
    func callAsFunction() { open() }
}

/// 네트워크 화면으로 가는 동작(창에 하나).
struct NetworkPresenter {
    let open: () -> Void
    func callAsFunction() { open() }
}

/// 검토 화면으로 가는 동작(창에 하나).
struct ReviewPresenter {
    let open: () -> Void
    func callAsFunction() { open() }
}

/// 끌어 놓은 프로젝트 파일·폴더를 연결하고 빌드하는 동작(창에 하나).
struct ProjectConnector {
    let connect: ([URL]) -> Void
    func callAsFunction(_ urls: [URL]) { connect(urls) }

    /// 끌어 놓은 항목 중 빌드 파일(.app, .ipa)이 아닌 것. 프로젝트인지는 연결할 때 메인 스레드 밖에서 확인한다.
    static func projectURLs(in urls: [URL]) -> [URL] {
        urls.filter { !["app", "ipa"].contains($0.pathExtension.lowercased()) }
    }
}

extension EnvironmentValues {
    @Entry var connectProjects = ProjectConnector { _ in }
    @Entry var showPairing = PairingPresenter {}
    /// iPhone 앱 설치 창. 설치기가 없으면(테스트 호스트·미리보기) nil.
    @Entry var showPhoneInstall: PhoneAppInstallPresenter? = nil
    @Entry var showNetwork = NetworkPresenter {}
    @Entry var showReviews = ReviewPresenter {}
}

/// 페어링 요청의 도착과 만료를 VoiceOver로 알린다.
enum PairRequestAnnouncements {
    /// `previous`에 없던 요청과, 시간이 지나 사라진 요청의 문장.
    static func make(previous: [PairRequestEvent], current: [PairRequestEvent], now: Date) -> [String] {
        let arrived = current.filter { request in !previous.contains { $0.requestId == request.requestId } }
        let expired = previous.filter { request in
            request.expiresAt <= now && !current.contains { $0.requestId == request.requestId }
        }
        return arrived.map { String(localized: "\(PairRequestRow.sentence($0)). 만료되기 전에 기기 화면에서 허용하거나 거부하세요.") }
            + expired.map { String(localized: "\(PairRequestRow.displayName($0))의 페어링 요청이 만료됐습니다. iPhone에서 다시 요청하세요.") }
    }

    @MainActor
    static func post(_ text: String) {
        guard let app = NSApp else { return }
        NSAccessibility.post(element: app, notification: .announcementRequested, userInfo: [
            .announcement: text,
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }
}

/// 창 위 알림: 페어링 요청이 왔다. 허용·거부는 기기 화면에서 한다.
struct PairRequestNotice: View {
    let request: PairRequestEvent
    let show: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "iphone.badge.exclamationmark")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(PairRequestRow.sentence(request))
                    .font(.headline)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let remaining = max(0, Int(request.expiresAt.timeIntervalSince(context.date).rounded(.down)))
                    Text("\(remaining / 60):\(String(format: "%02d", remaining % 60)) 안에 허용하거나 거부하지 않으면 요청이 만료됩니다.")
                        .monospacedDigit()
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("요청 보기", action: show)
                .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar, ignoresSafeAreaEdges: [])
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("페어링 요청")
    }
}

/// 사이드바 아래: 공유 상태 한 줄. 공유 중지는 옆의 메뉴에 둔다. 시작·복구 버튼은 문제가 있을 때 창 위 배너에 나온다.
struct SharingStatusFooter: View {
    @Environment(HostModel.self) private var model

    var body: some View {
        HStack(spacing: 6) {
            GuidanceLabel(guidance: model.guidance)
                .font(.callout)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            if model.isRunning || model.isStarting {
                StopSharingMenu()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// 사이드바 아래 상태 줄 옆의 메뉴. 받고 있는 설치가 있으면 멈추기 전에 묻는다.
struct StopSharingMenu: View {
    @Environment(HostModel.self) private var model
    @State private var confirming = false

    static let title = String(localized: "공유 중지")

    /// 멈추기 전에 확인을 받아야 하는가(iPhone이 받고 있는 설치가 있다).
    static func needsConfirmation(_ model: HostModel) -> Bool { !model.installsInProgress.isEmpty }

    var body: some View {
        Menu {
            Button(Self.title) {
                if Self.needsConfirmation(model) {
                    confirming = true
                } else {
                    Task { await model.stop() }
                }
            }
        } label: {
            Label("공유 메뉴", systemImage: "ellipsis.circle")
        }
        .labelStyle(.iconOnly)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("공유 중지")
        .confirmationDialog("공유를 멈출까요?", isPresented: $confirming) {
            Button(Self.title, role: .destructive) { Task { await model.stop() } }
            Button("돌아가기", role: .cancel) {}
        } message: {
            Text(Self.confirmationMessage(installs: model.installsInProgress.count))
        }
    }

    static func confirmationMessage(installs: Int) -> String {
        if FilesFeature.isEnabled {
            return String(localized: "iPhone이 받고 있는 설치 \(installs)건이 끊깁니다. 공유를 다시 시작할 때까지 iPhone에서 빌드와 파일을 받을 수 없습니다.")
        }
        return String(localized: "iPhone이 받고 있는 설치 \(installs)건이 끊깁니다. 공유를 다시 시작할 때까지 iPhone에서 빌드와 검토 항목을 받을 수 없습니다.")
    }
}

/// 공유 시작. 시작하는 동안에는 진행 표시만 보인다(중지는 사이드바 아래 메뉴에 있다).
/// 네트워크 화면에 입력한 인증 키가 있으면 그 키로 시작하고 지운다.
struct SharingButton: View {
    @Environment(HostModel.self) private var model
    @Environment(AuthKeyDraft.self) private var authKey

    var body: some View {
        if model.isStarting {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("공유 시작 중").foregroundStyle(.secondary)
            }
        } else if !model.isRunning {
            Button {
                SharingActions.start(model, authKey: authKey)
            } label: {
                Label("공유 시작", systemImage: "play.fill")
            }
            .buttonStyle(.borderedProminent)
            .disabled(authKey.isRestarting)
        }
    }
}

/// 공유에 문제가 있을 때 창 위에 띄우는 배너: 원인과 고칠 버튼 하나. 네트워크 화면에는 같은 내용이 있어 띄우지 않는다.
struct SharingIssueBanner: View {
    @Environment(HostModel.self) private var model
    @Environment(\.showNetwork) private var showNetwork
    let guidance: StatusGuidance

    /// 사용자가 손써야 하는 상태에서만 띄운다. 시작 중·인증서 발급 중처럼 기다리면 되는 상태는 사이드바 아래 상태 줄만 바뀐다.
    static func shows(_ guidance: StatusGuidance, selection: SidebarItem) -> Bool {
        guard selection != .network else { return false }
        switch guidance.kind {
        case .ready, .starting, .issuingCertificate, .waitingForLoginURL: return false
        case .stopped, .needsLogin, .needsMachineAuth, .needsLockSignature, .certificatesDisabled, .magicDNSDisabled, .error, .unknown: return true
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: GuidanceLabel.symbol(guidance.kind))
                .foregroundStyle(GuidanceLabel.tint(guidance.kind))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(guidance.title).font(.headline)
                Text(guidance.message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            action
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar, ignoresSafeAreaEdges: [])
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("공유 문제")
    }

    @ViewBuilder private var action: some View {
        if guidance.kind == .certificatesDisabled || guidance.kind == .magicDNSDisabled,
           let url = URL(string: StatusGuidance.dnsConsoleURL) {
            Button("DNS 설정 페이지 열기") { NSWorkspace.shared.open(url) }
        } else {
            switch guidance.action {
            case .start: SharingButton()
            case .openLoginPage:
                Button("로그인 페이지 열기") { model.openLoginPage() }
                    .buttonStyle(.borderedProminent)
            case .restart: RestartSharingButton()
            case nil:
                Button("네트워크 화면 열기") { showNetwork() }
            }
        }
    }
}

/// 공유를 멈췄다가 다시 시작한다. 입력한 인증 키가 있으면 그 키로 시작하고 지운다.
struct RestartSharingButton: View {
    @Environment(HostModel.self) private var model
    @Environment(AuthKeyDraft.self) private var authKey
    var title = String(localized: "공유 다시 시작")

    var body: some View {
        Button(title) {
            SharingActions.restart(model, authKey: authKey)
        }
        .disabled(authKey.isRestarting)
    }
}

/// 공유 시작·다시 시작 버튼의 동작. 입력한 인증 키는 눌린 순간 꺼내고 입력란을 비운다.
/// 다시 시작하는 동안 온 클릭은 받지 않는다(nil). 그 시작이 꺼낸 키를 쓴다.
@MainActor
enum SharingActions {
    @discardableResult
    static func start(_ model: HostModel, authKey: AuthKeyDraft) -> Task<Void, Never>? {
        guard !authKey.isRestarting else { return nil }
        let key = authKey.take()
        return Task { await model.start(authKey: key) }
    }

    @discardableResult
    static func restart(_ model: HostModel, authKey: AuthKeyDraft) -> Task<Void, Never>? {
        guard !authKey.isRestarting else { return nil }
        authKey.isRestarting = true
        let key = authKey.take()
        return Task {
            defer { authKey.isRestarting = false }
            await model.stop()
            await model.start(authKey: key)
        }
    }
}

/// 공유 상태 한 줄과 상태별 기호(색만으로 구분하지 않는다).
struct GuidanceLabel: View {
    let guidance: StatusGuidance

    /// 상태 한 줄. 정상이면 사용자가 할 수 있는 일로 말한다.
    static func title(_ guidance: StatusGuidance) -> String {
        guidance.kind == .ready ? String(localized: "iPhone에서 받을 수 있음") : guidance.title
    }

    var body: some View {
        Label {
            Text(Self.title(guidance))
        } icon: {
            if guidance.kind == .starting || guidance.kind == .issuingCertificate || guidance.kind == .waitingForLoginURL {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: Self.symbol(guidance.kind))
                    .foregroundStyle(Self.tint(guidance.kind))
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("공유 상태: \(Self.title(guidance))")
    }

    static func symbol(_ kind: StatusGuidance.Kind) -> String {
        switch kind {
        case .ready: "checkmark.circle.fill"
        case .stopped: "pause.circle"
        case .starting, .issuingCertificate, .waitingForLoginURL: "clock"
        case .needsLogin, .needsMachineAuth: "person.badge.key"
        case .needsLockSignature: "signature"
        case .certificatesDisabled, .magicDNSDisabled: "lock.slash"
        case .error, .unknown: "exclamationmark.triangle.fill"
        }
    }

    static func tint(_ kind: StatusGuidance.Kind) -> Color {
        switch kind {
        case .ready: .green
        case .stopped, .starting, .issuingCertificate, .waitingForLoginURL: .secondary
        case .needsLogin, .needsMachineAuth, .needsLockSignature, .certificatesDisabled, .magicDNSDisabled: .orange
        case .error, .unknown: .red
        }
    }
}

struct ErrorBanner: View {
    let message: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .accessibilityHidden(true)
            Text(message)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("닫기", action: dismiss)
                .accessibilityLabel("오류 메시지 닫기")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar, ignoresSafeAreaEdges: [])
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("오류")
    }
}

// MARK: 가져오기

/// Debug 구성 확인 대화상자의 내용과 표시 여부.
@MainActor
enum ImportConfirmation {
    /// `번들 ID 버전 (빌드 번호)`.
    static func title(_ item: ImportQueue.Pending) -> String {
        "\(item.identity.bundleId) \(item.identity.version) (\(item.identity.buildNumber))"
    }

    static func message(_ item: ImportQueue.Pending) -> String {
        String(localized: "\(title(item))\n\(item.url.path)\n\n구성을 폴더 이름이나 debug.dylib로 확인할 수 없습니다. Xcode에서 Debug 구성으로 빌드한 것이 맞을 때만 가져오세요.")
    }

    /// 대화상자가 닫힐 때 SwiftUI가 부르는 setter는 줄을 건드리지 않는다. 답은 버튼이 항목 id로 한다.
    static func isPresented(_ queue: ImportQueue) -> Binding<Bool> {
        Binding(get: { queue.current != nil }, set: { _ in })
    }
}

enum BuildFileTypes {
    static let ipa = UTType(filenameExtension: "ipa") ?? .data
    static let importable: [UTType] = [.applicationBundle, ipa]
}

struct ImportBuildsAction {
    let perform: () -> Void
    func callAsFunction() { perform() }
}

extension FocusedValues {
    @Entry var importBuilds: ImportBuildsAction?
}

/// 도움말 > 시작하기 보기: 숨긴 시작하기 카드를 다시 연다.
public struct SetupChecklistCommand: View {
    @Environment(\.openWindow) private var openWindow
    let windowID: String

    public init(windowID: String) {
        self.windowID = windowID
    }

    public var body: some View {
        Button("시작하기 보기") {
            SetupChecklistCard.reopen()
            openWindow(id: windowID)
        }
    }
}

/// 메뉴 막대의 파일 > 빌드 가져오기… (⌘O).
public struct ImportCommand: View {
    @FocusedValue(\.importBuilds) private var importBuilds

    public init() {}

    public var body: some View {
        Button("빌드 가져오기…") { importBuilds?() }
            .keyboardShortcut("o")
            .disabled(importBuilds == nil)
    }
}
