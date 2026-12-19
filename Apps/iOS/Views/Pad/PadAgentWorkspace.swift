import PhoneClientKit
import RDModels
import SwiftUI
import UIKit

/// iPad 전용 에이전트 워크스페이스: 좌측 요청 기록 목록 + 우측 대화 스레드 무대 + 하단 전용 입력 컴포저.
struct PadAgentWorkspace: View {
    var state: PhoneViewState
    var actions: PhoneActions
    @Binding var selectedJobID: String?

    @Environment(\.openSettingsAction) private var openSettingsAction
    @State private var draft = ""
    @State private var projectID = ""
    @State private var tool: AgentTool?
    @State private var continuing: AgentJob?
    @State private var isSending = false
    @State private var problem: String?
    @State private var copiedJobID: String?
    @State private var wantsNewDraft = false
    @FocusState private var editing: Bool

    private var board: AgentBoard? { state.agentBoard }

    private var activeJobs: [AgentJob] {
        (board?.requests ?? []).filter { !$0.state.isFinished }
    }

    private var finishedJobs: [AgentJob] {
        (board?.requests ?? []).filter { $0.state.isFinished }
    }

    private var selectedJob: AgentJob? {
        guard let selectedJobID else { return nil }
        return board?.requests.first { $0.id == selectedJobID }
    }

    private var isBusy: Bool {
        board?.requests.contains { !$0.state.isFinished } ?? false
    }

    private struct PollKey: Hashable {
        var reachable: Bool
        var busy: Bool
    }

    var body: some View {
        NavigationStack {
            HStack(spacing: 0) {
                List(selection: $selectedJobID) {
                    sidebarRows
                }
                .listStyle(.insetGrouped)
                .refreshable { await actions.refreshAgent() }
                .frame(width: 340)
                .background(Color(.systemGroupedBackground))

                Divider()

                detailCanvas
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padCanvasBackground()
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Text("에이전트")
                        .font(.headline)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if board?.enabled == true {
                        Button {
                            startNewRequest()
                        } label: {
                            Label("새 요청", systemImage: "square.and.pencil")
                        }
                    }
                    if let openSettingsAction {
                        Button { openSettingsAction() } label: {
                            Label("설정", systemImage: "gearshape")
                        }
                    }
                }
            }
        }
        .task(id: PollKey(reachable: (state.tunnel == .connected || state.directConnected) && state.host != nil, busy: isBusy)) {
            let interval: Duration = isBusy ? .seconds(2) : .seconds(6)
            while !Task.isCancelled {
                await actions.refreshAgent()
                try? await Task.sleep(for: interval)
            }
        }
        .onAppear { reconcileSelection(board?.requests.map(\.id) ?? []) }
        .onChange(of: board?.requests.map(\.id) ?? []) { _, ids in
            reconcileSelection(ids)
        }
        .onChange(of: selectedJobID) { _, newValue in
            if newValue != nil { wantsNewDraft = false }
        }
    }

    // MARK: - 좌측 기록 목록

    @ViewBuilder
    private var sidebarRows: some View {
        if state.host == nil {
            ContentUnavailableView {
                Label("페어링한 Mac 없음", systemImage: "laptopcomputer.slash")
            } description: {
                Text("빌드 탭에서 Mac과 페어링하면 Mac의 에이전트에 요청을 보낼 수 있습니다.")
            }
        } else if state.tunnel != .connected && !state.directConnected {
            ContentUnavailableView {
                Label("VPN 꺼짐", systemImage: "network.slash")
            } description: {
                Text("빌드 탭에서 RemoteDebug VPN을 켜면 요청을 보낼 수 있습니다.")
            }
        } else if let board {
            if !board.enabled {
                Section {
                    Label("Mac이 이 기기의 요청을 받지 않습니다", systemImage: "hand.raised")
                        .font(.subheadline.weight(.semibold))
                    Text("Mac RemoteDebug 앱의 에이전트 화면에서 \"페어링한 iPhone의 요청 받기\"를 켜세요.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if !activeJobs.isEmpty {
                Section("진행 중인 요청") {
                    ForEach(activeJobs) { job in
                        AgentJobRow(job: job).tag(job.id)
                    }
                }
            }
            if !finishedJobs.isEmpty {
                Section("완료된 요청") {
                    ForEach(finishedJobs) { job in
                        AgentJobRow(job: job).tag(job.id)
                    }
                }
            }
            if activeJobs.isEmpty && finishedJobs.isEmpty {
                ContentUnavailableView(
                    "보낸 요청이 없습니다",
                    systemImage: "sparkles",
                    description: Text("오른쪽 아래 입력창에서 새 요청을 보내세요.")
                )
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

    // MARK: - 우측 스레드 캔버스 & 하단 컴포저

    private var detailCanvas: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: PadLayout.cardSpacing) {
                if state.host == nil || (state.tunnel != .connected && !state.directConnected) {
                    ContentUnavailableView(
                        "Mac 연결이 필요합니다",
                        systemImage: "sparkles",
                        description: Text("페어링과 VPN 연결 후 Mac 에이전트에 작업을 요청할 수 있습니다.")
                    )
                    .frame(maxWidth: .infinity, minHeight: 340)
                } else if let job = selectedJob {
                    jobThreadCards(job)
                } else if let board, board.enabled {
                    PadSurfaceCard(padding: 24, cornerRadius: 18) {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("새 에이전트 요청", systemImage: "sparkles")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(PhoneTheme.tint)
                            Text("아래 입력창에서 프로젝트와 에이전트를 고르고 작업 내용을 적어 바로 실행하세요.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    ContentUnavailableView(
                        "요청을 선택하세요",
                        systemImage: "sparkles",
                        description: Text("왼쪽에서 보낸 요청을 고르면 진행 상황과 답을 볼 수 있습니다.")
                    )
                    .frame(maxWidth: .infinity, minHeight: 340)
                }
            }
            .frame(maxWidth: 960, alignment: .leading)
            .padding(PadLayout.canvasPadding)
            .frame(maxWidth: .infinity)
        }
        .padCanvasBackground()
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) {
            if let board, board.enabled, state.host != nil, (state.tunnel == .connected || state.directConnected) {
                composerDock(board)
            }
        }
    }

    @ViewBuilder
    private func jobThreadCards(_ job: AgentJob) -> some View {
        PadSurfaceCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    AgentStateMark(state: job.state)
                    Text(job.state.label)
                        .font(.headline)
                    Spacer()
                    if !job.state.isFinished {
                        Button("멈추기", role: .destructive) {
                            Task { await actions.cancelAgentRequest(job.id) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else if job.canContinue {
                        Button {
                            continuing = job
                            editing = true
                        } label: {
                            Label("이어서 요청", systemImage: "arrowshape.turn.up.left")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }

                Divider()

                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    GridRow {
                        Text("프로젝트").foregroundStyle(.secondary)
                        Text(job.projectName)
                    }
                    GridRow {
                        Text("에이전트").foregroundStyle(.secondary)
                        Text(job.agent.title)
                    }
                    GridRow {
                        Text("보낸 곳").foregroundStyle(.secondary)
                        Text(job.origin)
                    }
                    GridRow {
                        Text("보낸 시각").foregroundStyle(.secondary)
                        Text(job.createdAt.formatted(date: .abbreviated, time: .shortened))
                    }
                }
                .font(.subheadline)
            }
        }

        PadSurfaceCard {
            VStack(alignment: .leading, spacing: 8) {
                Text("요청")
                    .font(.headline)
                Text(job.text)
                    .font(.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }

        if job.state.isFinished {
            if !job.output.isEmpty {
                PadSurfaceCard {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(job.state == .done ? "답" : "결과")
                                .font(.headline)
                            Spacer()
                            Button {
                                UIPasteboard.general.string = job.output
                                copiedJobID = job.id
                            } label: {
                                Label(copiedJobID == job.id ? "복사함" : "답 복사", systemImage: copiedJobID == job.id ? "checkmark" : "doc.on.doc")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        Text(job.output)
                            .font(.callout)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        } else if !job.activity.isEmpty {
            PadSurfaceCard {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("진행").font(.headline)
                    }
                    Text(job.activity)
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func composerDock(_ board: AgentBoard) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                if let continuing {
                    HStack(spacing: 6) {
                        Image(systemName: "arrowshape.turn.up.left.fill")
                            .foregroundStyle(PhoneTheme.tint)
                        Text("이어서 요청: \(continuing.projectName) · \(continuing.agent.title)")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(PhoneTheme.tint.opacity(0.14), in: Capsule())

                    Button("새 요청으로") { self.continuing = nil }
                        .font(.caption)
                        .buttonStyle(.borderless)
                } else if board.projects.isEmpty {
                    Text("Mac RemoteDebug 앱의 프로젝트 화면에서 프로젝트를 연결하면 그 폴더에서 에이전트를 실행합니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if board.agents.isEmpty {
                    Text("Mac에서 claude, codex 명령을 찾지 못했습니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Menu {
                        ForEach(board.projects) { project in
                            Button {
                                projectID = project.id
                            } label: {
                                if selectedProject(board) == project.id {
                                    Label(project.name, systemImage: "checkmark")
                                } else {
                                    Text(project.name)
                                }
                            }
                        }
                    } label: {
                        let projectTitle = board.projects.first { $0.id == selectedProject(board) }?.name ?? String(localized: "프로젝트")
                        HStack(spacing: 4) {
                            Image(systemName: "folder")
                            Text(projectTitle)
                        }
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.secondary.opacity(0.14), in: Capsule())
                    }

                    if board.agents.count > 1 {
                        Menu {
                            ForEach(board.agents) { agent in
                                Button {
                                    tool = agent
                                } label: {
                                    if selectedTool(board) == agent {
                                        Label(agent.title, systemImage: "checkmark")
                                    } else {
                                        Text(agent.title)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "terminal")
                                Text(selectedTool(board)?.title ?? String(localized: "에이전트"))
                            }
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.secondary.opacity(0.14), in: Capsule())
                        }
                    }
                }
                Spacer()
            }

            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack(alignment: .bottom, spacing: 10) {
                TextField("에이전트에 보낼 요청", text: $draft, axis: .vertical)
                    .lineLimit(2...6)
                    .textFieldStyle(.roundedBorder)
                    .focused($editing)

                Button {
                    send(board)
                } label: {
                    HStack(spacing: 6) {
                        if isSending { ProgressView().controlSize(.small) }
                        Text("보내기")
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canSend(board))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: PadLayout.dockMaxWidth)
        .background(.regularMaterial, in: shape)
        .overlay(shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 1))
        .shadow(color: .black.opacity(0.08), radius: 12, y: 4)
        .padding(.horizontal, PadLayout.canvasPadding)
        .padding(.bottom, 8)
    }

    // MARK: - 상태 도우미

    private func startNewRequest() {
        wantsNewDraft = true
        selectedJobID = nil
        continuing = nil
        editing = true
    }

    private func reconcileSelection(_ ids: [String]) {
        if let current = selectedJobID {
            if !ids.contains(current) {
                selectedJobID = ids.first
            }
        } else if !wantsNewDraft {
            selectedJobID = ids.first
        }
    }

    private func selectedProject(_ board: AgentBoard) -> String {
        board.projects.contains { $0.id == projectID } ? projectID : board.projects.first?.id ?? ""
    }

    private func selectedTool(_ board: AgentBoard) -> AgentTool? {
        tool.flatMap { board.agents.contains($0) ? $0 : nil } ?? board.agents.first
    }

    private func canSend(_ board: AgentBoard) -> Bool {
        guard !isSending, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return continuing != nil || (!selectedProject(board).isEmpty && selectedTool(board) != nil)
    }

    private func send(_ board: AgentBoard) {
        let submission = AgentSubmission(
            text: draft,
            project: continuing?.project ?? selectedProject(board),
            agent: continuing?.agent ?? selectedTool(board),
            continues: continuing?.id ?? ""
        )
        isSending = true
        Task {
            problem = await actions.sendAgentRequest(submission)
            isSending = false
            if problem == nil {
                draft = ""
                continuing = nil
                wantsNewDraft = false
                editing = false
                await actions.refreshAgent()
                if selectedJobID == nil {
                    selectedJobID = board.requests.first?.id ?? state.agentBoard?.requests.first?.id
                }
            }
        }
    }
}
