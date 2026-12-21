import AppKit
import MacHostKit
import RDModels
import SwiftUI

/// 봇이나 Mac·iPhone에서 올린 검토 요청을 미리보고 검증 체크리스트·코멘트·최종 결정을 처리한다.
struct ReviewsView: View {
    enum Filter: String, CaseIterable, Identifiable {
        case open, done, all
        var id: String { rawValue }
        var title: String {
            switch self {
            case .open: "대기·보류"
            case .done: "완료"
            case .all: "전체"
            }
        }
    }

    @Environment(HostModel.self) private var model
    @State private var selection: String?
    @State private var filter: Filter = .open
    @State private var showsInspector = true
    @State private var showsComposeSheet = false
    @State private var droppedComposeURLs: [URL] = []
    @State private var isDropTargeted = false
    @State private var actionError: String?
    @State private var reviewToWithdraw: StoredReview?
    @State private var editor = ReviewDraftEditor()

    private var desk: ReviewDesk { model.reviewDesk }

    private var filteredReviews: [StoredReview] {
        desk.reviews.filter { stored in
            switch filter {
            case .open: stored.item.state.isOpen
            case .done: stored.item.state == .approved || stored.item.state == .revisionRequested
            case .all: true
            }
        }.sorted { ReviewItem.inboxOrder($0.item, $1.item) }
    }

    private var selectedStored: StoredReview? {
        guard let selection else { return filteredReviews.first }
        return desk.reviews.first(where: { $0.id == selection })
    }

    private var extraBlockedHosts: [String] {
        [model.nodeName, model.status?.fqdn].compactMap { $0 }.filter { !$0.isEmpty }
    }

    var body: some View {
        Group {
            if desk.reviews.isEmpty {
                ContentUnavailableView {
                    Label("검토 요청 없음", systemImage: "checkmark.seal")
                } description: {
                    Text("파일·폴더를 끌어 놓거나 상단의 + 버튼을 눌러 검토를 만들거나, 에이전트가 rd review / MCP로 초안을 올리면 여기와 iPhone에 함께 보입니다.")
                } actions: {
                    Button("새 검토 요청 만들기…") {
                        droppedComposeURLs = []
                        showsComposeSheet = true
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    listColumn
                        .frame(minWidth: 165, idealWidth: 205, maxWidth: 280)
                    detailColumn
                        .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
                    if showsInspector, let stored = selectedStored {
                        ReviewInspectorView(stored: stored, editor: editor) { message in
                            actionError = message
                        }
                        .frame(minWidth: 240, idealWidth: 280, maxWidth: 340, maxHeight: .infinity)
                    }
                }
            }
        }
        .overlay {
            if isDropTargeted {
                RDTheme.cardShape
                    .strokeBorder(RDTheme.tint, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                    .padding(12)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            droppedComposeURLs = files
            showsComposeSheet = true
            return true
        } isTargeted: { isDropTargeted = $0 }
        .navigationTitle("검토")
        .toolbar {
            ToolbarItemGroup {
                Picker("보기", selection: $filter) {
                    ForEach(Filter.allCases) { f in Text(f.title).tag(f) }
                }
                .pickerStyle(.segmented)
                Button {
                    droppedComposeURLs = []
                    showsComposeSheet = true
                } label: {
                    Label("새 검토", systemImage: "plus")
                }
                .help("새 검토 요청 만들기")
                if selectedStored != nil {
                    Button {
                        showsInspector.toggle()
                    } label: {
                        Label("검증 패널", systemImage: "sidebar.right")
                    }
                    .help("검증·결정 패널 열기/닫기")
                }
            }
        }
        .sheet(isPresented: $showsComposeSheet) {
            let drafts = droppedComposeURLs.map { url in
                ReviewComposeSheet.MediaDraft(path: url.path, label: url.lastPathComponent)
            }
            let firstTitle = drafts.first?.shownFileName ?? ""
            ReviewComposeSheet(initialTitle: firstTitle, initialMedia: drafts) { created in
                selection = created.id
                editor.sync(with: created, force: true)
            }
        }
        .alert("검토 요청을 처리하지 못했습니다", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
        .confirmationDialog(
            "이 검토 요청을 취소할까요?",
            isPresented: Binding(get: { reviewToWithdraw != nil }, set: { if !$0 { reviewToWithdraw = nil } }),
            titleVisibility: .visible,
            presenting: reviewToWithdraw
        ) { stored in
            Button("검토 취소", role: .destructive) {
                Task {
                    do throws(ReviewDeskFailure) { try await desk.withdraw(stored.id) } catch { actionError = error.message }
                }
            }
            Button("돌아가기", role: .cancel) {}
        } message: { stored in
            Text("'\(stored.item.title)' 요청을 취소합니다. iPhone·iPad 목록에서 제거되고 더 이상 답을 받지 않습니다.")
        }
        .onChange(of: selectedStored) { _, next in
            if let next {
                editor.sync(with: next)
            }
        }
        .task(id: desk.reviews.count) {
            if selection == nil, let first = filteredReviews.first {
                selection = first.id
                editor.sync(with: first)
            }
        }
    }

    private var listColumn: some View {
        List(selection: $selection) {
            if filteredReviews.isEmpty {
                Text("표시할 검토 항목이 없습니다.")
                    .foregroundStyle(.secondary)
            }
            ForEach(filteredReviews) { stored in
                row(stored)
                    .tag(stored.id)
                    .contextMenu {
                        if stored.item.state != .withdrawn {
                            Button("검토 취소…", role: .destructive) { reviewToWithdraw = stored }
                        }
                    }
            }
        }
        .listStyle(.sidebar)
    }

    private func row(_ stored: StoredReview) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(stored.item.title).lineLimit(1)
                Spacer()
                ReviewStateChip(state: stored.item.state)
            }
            Text(subtitle(stored.item)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.vertical, 2)
    }

    private func subtitle(_ item: ReviewItem) -> String {
        var parts: [String] = []
        if let bot = item.sourceBot { parts.append(bot) }
        if let project = item.project { parts.append(project.name) }
        if item.revision > 1 { parts.append(String(localized: "수정본 \(String(item.revision))")) }
        parts.append(String(localized: "첨부 \(String(item.inspectableMedia.count))개"))
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var detailColumn: some View {
        if let stored = selectedStored {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header(stored)
                    if let summary = stored.item.summary {
                        Text(summary).textSelection(.enabled)
                    }
                    if !stored.item.metadata.isEmpty {
                        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                            ForEach(Array(stored.item.metadata.enumerated()), id: \.offset) { _, entry in
                                GridRow {
                                    Text(entry.key).foregroundStyle(.secondary)
                                    Text(entry.value).textSelection(.enabled)
                                }
                            }
                        }
                    }

                    ReviewContentCanvas(
                        stored: stored,
                        editor: editor,
                        extraBlockedHosts: extraBlockedHosts,
                        onRequestInspector: { showsInspector = true }
                    )

                    answer(stored)
                    delivery(stored)
                    actions(stored)
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            ContentUnavailableView("검토 항목을 고르세요", systemImage: "checkmark.seal")
        }
    }

    private func header(_ stored: StoredReview) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(stored.item.title).font(.title2.bold()).textSelection(.enabled)
                ReviewStateChip(state: stored.item.state)
            }
            Text(subtitle(stored.item)).foregroundStyle(.secondary)
            if let url = stored.item.reviewUrl.flatMap(URL.init(string:)) {
                Link(destination: url) { Label(url.absoluteString, systemImage: "safari") }
            }
            Text(verbatim: stored.id + (stored.item.itemId.map { " · " + $0 } ?? ""))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }

    static func symbol(_ kind: ReviewMediaKind) -> String {
        switch kind {
        case .video: "film"
        case .audio: "waveform"
        case .image: "photo"
        case .subtitle: "captions.bubble"
        case .document: "doc.text"
        case .webBundle: "globe"
        case .file: "doc"
        }
    }

    @ViewBuilder private func answer(_ stored: StoredReview) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("기록된 답").font(.headline)
            if let decision = stored.item.decision {
                decisionRow(decision, item: stored.item)
            } else {
                Text("Mac 또는 iPhone의 결정을 기다립니다.").foregroundStyle(.secondary)
            }
            if !stored.item.history.isEmpty {
                DisclosureGroup("이전 답 \(stored.item.history.count)개") {
                    ForEach(Array(stored.item.history.enumerated()), id: \.offset) { _, decision in
                        decisionRow(decision, item: stored.item)
                    }
                }
            }
        }
    }

    private func decisionRow(_ decision: ReviewDecision, item: ReviewItem) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(ReviewText.decision(decision.decision)) · 수정본 \(String(decision.revision)) · \(decision.deviceName)")
            if let selections = decision.selections, !selections.isEmpty {
                let labels = item.selectedOptionLabels(from: selections)
                if !labels.isEmpty {
                    Text("선택: \(labels.joined(separator: ", "))")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(RDTheme.tint)
                }
            }
            if !decision.note.isEmpty { Text(decision.note).foregroundStyle(.secondary).textSelection(.enabled) }
            if let date = decision.decidedAtDate { Text(date, format: .dateTime).font(.caption).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder private func delivery(_ stored: StoredReview) -> some View {
        if stored.hasPushDelivery || stored.decisionFile != nil {
            VStack(alignment: .leading, spacing: 4) {
                Text("봇에 전달").font(.headline)
                if let url = stored.callbackUrl {
                    Text(verbatim: url).font(.caption.monospaced()).textSelection(.enabled)
                    if stored.item.decision != nil, let delivery = stored.webhookDelivery ?? stored.item.delivery {
                        Text(ReviewText.delivery(delivery)).foregroundStyle(delivery.state == .failed ? .red : .secondary)
                    }
                }
                ForEach(stored.notifyTargets, id: \.deliveryKey) { target in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: target.displayLabel).font(.caption.monospaced()).textSelection(.enabled)
                        if stored.item.decision != nil {
                            if let status = stored.notifyDeliveries[target.deliveryKey] {
                                Text(ReviewText.delivery(status)).font(.caption).foregroundStyle(status.state == .failed ? .red : .secondary)
                            } else if stored.item.decision?.decision == .hold && !target.onHold {
                                Text("보류 시 건너뜀").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if let path = stored.decisionFile {
                    Text(verbatim: path).font(.caption.monospaced()).textSelection(.enabled)
                }
                if let error = stored.fileError { Text(error).foregroundStyle(.red) }
            }
        }
    }

    private func actions(_ stored: StoredReview) -> some View {
        HStack {
            if stored.hasPushDelivery && stored.item.decision != nil {
                Button("다시 전달") {
                    do throws(ReviewDeskFailure) { try desk.redeliver(stored.id) } catch { actionError = error.message }
                }
            }
            if stored.item.state != .withdrawn {
                Button("검토 취소…", role: .destructive) {
                    reviewToWithdraw = stored
                }
                .help("iPhone·iPad 목록에서 빼고 답을 받지 않습니다.")
            }
        }
    }
}

/// 상태 표시.
struct ReviewStateChip: View {
    let state: ReviewState
    var body: some View {
        Text(ReviewText.state(state))
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }
    private var color: Color {
        switch state {
        case .pending: .orange
        case .held: .yellow
        case .approved: .green
        case .revisionRequested: .blue
        case .withdrawn: .secondary
        }
    }
}

enum ReviewText {
    static func state(_ state: ReviewState) -> String {
        switch state {
        case .pending: String(localized: "대기")
        case .held: String(localized: "보류")
        case .approved: String(localized: "승인")
        case .revisionRequested: String(localized: "수정 요청")
        case .withdrawn: String(localized: "철회")
        }
    }

    static func decision(_ kind: ReviewDecisionKind) -> String {
        switch kind {
        case .approve: String(localized: "승인")
        case .revise: String(localized: "수정 요청")
        case .hold: String(localized: "보류")
        }
    }

    static func delivery(_ delivery: ReviewDelivery) -> String {
        let attempts = String(delivery.attempts)
        switch delivery.state {
        case .none: return String(localized: "전달할 곳 없음")
        case .pending: return delivery.attempts == 0 ? String(localized: "전달 중")
            : String(localized: "다시 보내는 중(\(attempts)번 실패: \(delivery.lastError ?? ""))")
        case .delivered: return String(localized: "전달함")
        case .failed: return String(localized: "전달하지 못함(\(attempts)번 시도: \(delivery.lastError ?? ""))")
        }
    }
}
