import PhoneClientKit
import RDModels
import SwiftUI

/// Mac의 에이전트(Claude Code, Codex)에 요청을 보내고 진행과 답을 본다.
struct AgentScreen: View {
    var state: PhoneViewState
    var actions: PhoneActions
    var selectedJobID: Binding<String?>? = nil

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.openSettingsAction) private var openSettingsAction
    @State private var path: [String] = []
    @State private var localSelection: String?
    private var selectionBinding: Binding<String?> { selectedJobID ?? $localSelection }
    @State private var draft = ""
    @State private var projectID = ""
    @State private var tool: AgentTool?
    @State private var continuing: AgentJob?
    @State private var isSending = false
    @State private var problem: String?
    @FocusState private var editing: Bool

    private var board: AgentBoard? { state.agentBoard }

    var body: some View {
        Group {
            if sizeClass == .regular {
                NavigationSplitView {
                    requestList(useSplitSelection: true)
                        .navigationSplitViewColumnWidth(min: 330, ideal: 370, max: 440)
                } detail: {
                    agentDetailColumn
                }
                .navigationSplitViewStyle(.balanced)
            } else {
                NavigationStack(path: $path) {
                    requestList(useSplitSelection: false)
                        .navigationDestination(for: String.self) { id in
                            agentDetailView(for: id)
                        }
                }
            }
        }
        // 이 탭이 보이는 동안 Mac의 진행 상황을 받아 온다. 실행 중인 요청이 있으면 더 자주 받는다.
        .task(id: PollKey(reachable: state.tunnel == .connected && state.host != nil, busy: isBusy)) {
            let interval: Duration = isBusy ? .seconds(2) : .seconds(6)
            while !Task.isCancelled {
                await actions.refreshAgent()
                try? await Task.sleep(for: interval)
            }
        }
        .onChange(of: sizeClass) { _, newValue in
            syncSelectionForSizeClass(newValue)
        }
        .onChange(of: board?.requests.map(\.id) ?? []) { _, ids in
            reconcileSplitSelection(ids)
        }
    }

    @ViewBuilder
    private func requestList(useSplitSelection: Bool) -> some View {
        Group {
            if useSplitSelection {
                List(selection: selectionBinding) {
                    requestListRows(useSplitSelection: true)
                }
            } else {
                List {
                    requestListRows(useSplitSelection: false)
                }
            }
        }
        .listStyle(.insetGrouped)
        .tint(PhoneTheme.tint)
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await actions.refreshAgent() }
        .navigationTitle("에이전트")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let openSettingsAction {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { openSettingsAction() } label: {
                        Label("설정", systemImage: "gearshape")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func requestListRows(useSplitSelection: Bool) -> some View {
        if state.host == nil {
            ContentUnavailableView {
                Label("페어링한 Mac 없음", systemImage: "laptopcomputer.slash")
            } description: {
                Text("빌드 탭에서 Mac과 페어링하면 Mac의 에이전트에 요청을 보낼 수 있습니다.")
            }
        } else if state.tunnel != .connected {
            ContentUnavailableView {
                Label("VPN 꺼짐", systemImage: "network.slash")
            } description: {
                Text("빌드 탭에서 RemoteDebug VPN을 켜면 요청을 보낼 수 있습니다.")
            }
        } else if let board {
            if board.enabled {
                composer(board)
            } else {
                Section {
                    Label("Mac이 이 기기의 요청을 받지 않습니다", systemImage: "hand.raised")
                        .font(.headline)
                    Text("Mac RemoteDebug 앱의 에이전트 화면에서 \"페어링한 iPhone의 요청 받기\"를 켜세요.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            if !board.requests.isEmpty {
                Section("요청") {
                    ForEach(board.requests) { job in
                        if useSplitSelection {
                            AgentJobRow(job: job).tag(job.id)
                        } else {
                            NavigationLink(value: job.id) { AgentJobRow(job: job) }
                        }
                    }
                }
            }
        } else if let message = state.agentError {
            Section {
                Label(message, systemImage: "exclamationmark.triangle")
            }
        } else {
            Section {
                HStack {
                    ProgressView()
                    Text("Mac에서 받는 중").foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var agentDetailColumn: some View {
        if let selectedID = selectionBinding.wrappedValue ?? board?.requests.first?.id,
           board?.requests.contains(where: { $0.id == selectedID }) == true {
            agentDetailView(for: selectedID)
        } else if state.host == nil || state.tunnel != .connected {
            ContentUnavailableView(
                "Mac 연결이 필요합니다",
                systemImage: "sparkles",
                description: Text("페어링과 VPN 연결 후 Mac 에이전트에 작업을 요청할 수 있습니다.")
            )
        } else {
            ContentUnavailableView(
                "요청을 선택하세요",
                systemImage: "sparkles",
                description: Text("왼쪽에서 보낸 요청을 고르면 진행 상황과 답을 볼 수 있습니다.")
            )
        }
    }

    private func agentDetailView(for id: String) -> some View {
        AgentJobDetail(job: board?.requests.first { $0.id == id }, cancel: actions.cancelAgentRequest) { job in
            continuing = job
            if sizeClass != .regular { path = [] }
            editing = true
        }
    }

    private func syncSelectionForSizeClass(_ newSizeClass: UserInterfaceSizeClass?) {
        if newSizeClass == .regular {
            if selectionBinding.wrappedValue == nil {
                selectionBinding.wrappedValue = path.last ?? board?.requests.first?.id
            }
            path = []
        } else if let current = selectionBinding.wrappedValue, path.isEmpty,
                  board?.requests.contains(where: { $0.id == current }) == true {
            path = [current]
        }
    }

    private func reconcileSplitSelection(_ ids: [String]) {
        guard sizeClass == .regular else { return }
        if let current = selectionBinding.wrappedValue, ids.contains(current) { return }
        selectionBinding.wrappedValue = ids.first
    }

    private struct PollKey: Hashable {
        var reachable: Bool
        var busy: Bool
    }

    private var isBusy: Bool {
        state.agentBoard?.requests.contains { !$0.state.isFinished } ?? false
    }

    private func selectedProject(_ board: AgentBoard) -> String {
        board.projects.contains { $0.id == projectID } ? projectID : board.projects.first?.id ?? ""
    }

    private func selectedTool(_ board: AgentBoard) -> AgentTool? {
        tool.flatMap { board.agents.contains($0) ? $0 : nil } ?? board.agents.first
    }

    @ViewBuilder
    private func composer(_ board: AgentBoard) -> some View {
        Section {
            if let continuing {
                HStack {
                    Label("\(continuing.projectName) · \(continuing.agent.title): \(continuing.text)", systemImage: "arrowshape.turn.up.left")
                        .font(.subheadline)
                        .lineLimit(2)
                    Spacer()
                    Button("새 요청으로") { self.continuing = nil }
                        .font(.subheadline)
                        .buttonStyle(.borderless)
                }
            } else if board.projects.isEmpty {
                Text("Mac RemoteDebug 앱의 프로젝트 화면에서 프로젝트를 연결하면 그 폴더에서 에이전트를 실행합니다.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if board.agents.isEmpty {
                Text("Mac에서 claude, codex 명령을 찾지 못했습니다.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                Picker("프로젝트", selection: Binding(get: { selectedProject(board) }, set: { projectID = $0 })) {
                    ForEach(board.projects) { Text($0.name).tag($0.id) }
                }
                if board.agents.count > 1 {
                    Picker("에이전트", selection: Binding(get: { selectedTool(board) ?? .claude }, set: { tool = $0 })) {
                        ForEach(board.agents) { Text($0.title).tag($0) }
                    }
                }
            }
            TextField("에이전트에 보낼 요청", text: $draft, axis: .vertical)
                .lineLimit(3...10)
                .focused($editing)
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(.red)
            }
            Button {
                send(board)
            } label: {
                HStack {
                    Text("보내기")
                    if isSending { ProgressView().controlSize(.small) }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canSend(board))
        } header: {
            Text(continuing == nil ? "새 요청" : "이어서 요청")
        }
    }

    private func canSend(_ board: AgentBoard) -> Bool {
        guard !isSending, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return continuing != nil || (!selectedProject(board).isEmpty && selectedTool(board) != nil)
    }

    private func send(_ board: AgentBoard) {
        let submission = AgentSubmission(text: draft, project: continuing?.project ?? selectedProject(board),
                                         agent: continuing?.agent ?? selectedTool(board), continues: continuing?.id ?? "")
        isSending = true
        Task {
            problem = await actions.sendAgentRequest(submission)
            isSending = false
            if problem == nil {
                draft = ""
                continuing = nil
                editing = false
            }
        }
    }
}

extension AgentJob.State {
    var label: String {
        switch self {
        case .queued: String(localized: "대기 중")
        case .running: String(localized: "실행 중")
        case .done: String(localized: "완료")
        case .failed: String(localized: "실패")
        case .cancelled: String(localized: "멈춤")
        }
    }
}

struct AgentStateMark: View {
    var state: AgentJob.State

    var body: some View {
        switch state {
        case .queued: Image(systemName: "clock").foregroundStyle(.secondary)
        case .running: ProgressView().controlSize(.small)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        case .cancelled: Image(systemName: "stop.circle").foregroundStyle(.secondary)
        }
    }
}

struct AgentJobRow: View {
    var job: AgentJob

    var body: some View {
        HStack(spacing: 12) {
            AgentStateMark(state: job.state)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(job.text).lineLimit(2)
                Text("\(job.projectName) · \(job.agent.title) · \(job.origin) · \(job.state.label)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

/// 요청 하나의 진행과 답.
private struct AgentJobDetail: View {
    var job: AgentJob?
    var cancel: @MainActor @Sendable (String) async -> Void
    var continueJob: (AgentJob) -> Void

    var body: some View {
        List {
            if let job {
                Section("요청") {
                    Text(job.text).textSelection(.enabled)
                    LabeledContent("상태") {
                        HStack(spacing: 6) {
                            AgentStateMark(state: job.state)
                            Text(job.state.label)
                        }
                    }
                    LabeledContent("프로젝트", value: job.projectName)
                    LabeledContent("에이전트", value: job.agent.title)
                    LabeledContent("보낸 곳", value: job.origin)
                    LabeledContent("보낸 시각", value: job.createdAt.formatted(date: .abbreviated, time: .shortened))
                }
                if job.state.isFinished {
                    if !job.output.isEmpty {
                        Section(job.state == .done ? "답" : "결과") {
                            Text(job.output).textSelection(.enabled)
                            Button("답 복사") { UIPasteboard.general.string = job.output }
                        }
                    }
                    if job.canContinue {
                        Section {
                            Button("이어서 요청") { continueJob(job) }
                        }
                    }
                } else {
                    if !job.activity.isEmpty {
                        Section("진행") {
                            Text(job.activity)
                                .font(.callout)
                                .textSelection(.enabled)
                        }
                    }
                    Section {
                        Button("멈추기", role: .destructive) { Task { await cancel(job.id) } }
                    }
                }
            } else {
                ContentUnavailableView("Mac의 목록에서 지워진 요청입니다", systemImage: "trash")
            }
        }
        .listStyle(.insetGrouped)
        .readableListMargins(maxWidth: 740)
        .tint(PhoneTheme.tint)
        .navigationTitle("요청")
        .navigationBarTitleDisplayMode(.inline)
    }
}
