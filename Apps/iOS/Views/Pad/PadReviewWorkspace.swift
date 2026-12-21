import PhoneClientKit
import RDModels
import SwiftUI

/// iPad 전용 검토 워크스페이스: 좌측 검토 보관함(인라인 필터) + 우측 전체 무대 상세(`PadReviewDetailView`).
struct PadReviewWorkspace: View {
    let model: ClientModel
    @Binding var openReview: String?
    @Binding var selectedReviewID: String?

    @State private var showsInboxPane = true
    @State private var showsDone = false
    @State private var searchText = ""
    @State private var filter: ReviewInboxScreen.Filter = .all
    @State private var reviewToWithdraw: ReviewItem?
    @State private var withdrawError: String?
    @Environment(\.openSettingsAction) private var openSettingsAction

    private var openItems: [ReviewItem] { model.reviews.filter { $0.state.isOpen } }
    private var doneItems: [ReviewItem] { model.reviews.filter { !$0.state.isOpen && $0.state != .withdrawn } }

    private var trimmedSearch: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func matchesSearch(_ item: ReviewItem) -> Bool {
        guard !trimmedSearch.isEmpty else { return true }
        return item.title.localizedStandardContains(trimmedSearch)
            || (item.summary?.localizedStandardContains(trimmedSearch) ?? false)
            || (item.sourceBot?.localizedStandardContains(trimmedSearch) ?? false)
            || (item.project?.name.localizedStandardContains(trimmedSearch) ?? false)
    }

    private var visibleOpenItems: [ReviewItem] {
        filter == .done ? [] : openItems.filter(matchesSearch)
    }

    private var visibleDoneItems: [ReviewItem] {
        filter == .open ? [] : doneItems.filter(matchesSearch)
    }

    private var allVisibleIDs: [String] {
        (visibleOpenItems + visibleDoneItems).map(\.id)
    }

    private var orphanQueued: [PendingReviewDecision] {
        model.activeHostPendingDecisions.filter { entry in !model.reviews.contains { $0.id == entry.reviewId } }
    }

    var body: some View {
        NavigationStack {
            HStack(spacing: 0) {
                if showsInboxPane {
                    VStack(spacing: 0) {
                        inlineSearchField
                            .padding(.horizontal, 12)
                            .padding(.top, 8)
                            .padding(.bottom, 6)
                        Picker("필터", selection: $filter) {
                            ForEach(ReviewInboxScreen.Filter.allCases) { option in
                                Text(option.title).tag(option)
                            }
                        }
                        .pickerStyle(.segmented)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 8)
                        Divider()
                        List(selection: $selectedReviewID) {
                            listContent
                        }
                        .listStyle(.insetGrouped)
                        .refreshable { await model.refreshReviews() }
                    }
                    .frame(width: 340)
                    .background(Color(.systemGroupedBackground))

                    Divider()
                }

                Group {
                    if let selection = selectedReviewID {
                        PadReviewDetailView(model: model, reviewID: selection, showsInboxPane: $showsInboxPane)
                            .id(selection)
                    } else if openItems.isEmpty && doneItems.isEmpty {
                        ContentUnavailableView(
                            "검수할 항목이 없습니다",
                            systemImage: "checkmark.seal",
                            description: Text("Mac 에이전트가 검토를 요청하면 여기에 나타납니다.")
                        )
                    } else {
                        ContentUnavailableView(
                            "검토 항목을 고르세요",
                            systemImage: "checkmark.seal",
                            description: Text("왼쪽 목록에서 항목을 고르면 여기에 보입니다.")
                        )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padCanvasBackground()
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Text("검토")
                        .font(.headline)
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showsInboxPane.toggle()
                        }
                    } label: {
                        Label(
                            showsInboxPane ? String(localized: "집중 보기") : String(localized: "목록 보기"),
                            systemImage: showsInboxPane ? "arrow.up.left.and.arrow.down.right" : "sidebar.left"
                        )
                    }
                    .keyboardShortcut("\\", modifiers: .command)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        Task { await model.refreshReviews() }
                    } label: {
                        Label("새로고침", systemImage: "arrow.clockwise")
                    }
                    if let openSettingsAction {
                        Button { openSettingsAction() } label: {
                            Label("설정", systemImage: "gearshape")
                        }
                    }
                }
            }
        }
        .task {
            await model.refreshReviews()
            ensureSplitSelection()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                if !openItems.isEmpty || model.hasActiveHostPendingReviews {
                    await model.refreshReviews()
                }
            }
        }
        .onAppear { ensureSplitSelection() }
        .onChange(of: allVisibleIDs) { _, _ in
            ensureSplitSelection()
        }
        .onChange(of: openReview, initial: true) { _, id in
            guard let id else { return }
            openReview = nil
            filter = .all
            searchText = ""
            selectedReviewID = id
        }
        .confirmationDialog(
            "이 검토 요청을 취소할까요?",
            isPresented: Binding(get: { reviewToWithdraw != nil }, set: { if !$0 { reviewToWithdraw = nil } }),
            titleVisibility: .visible,
            presenting: reviewToWithdraw
        ) { item in
            Button("검토 취소", role: .destructive) {
                Task {
                    if let message = await model.withdrawReview(item.id) {
                        withdrawError = message
                    }
                }
            }
            Button("돌아가기", role: .cancel) {}
        } message: { item in
            Text("'\(item.title)' 요청을 취소합니다. 목록에서 제거되고 더 이상 답을 받지 않습니다.")
        }
        .alert("검토 취소", isPresented: Binding(get: { withdrawError != nil }, set: { if !$0 { withdrawError = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(withdrawError ?? "")
        }
    }

    private var inlineSearchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            TextField("검토 검색", text: $searchText)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder
    private var listContent: some View {
        if let error = model.reviewError {
            Section {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        }

        let hasAnyItems = !openItems.isEmpty || !doneItems.isEmpty || !orphanQueued.isEmpty
        let hasVisibleItems = !visibleOpenItems.isEmpty || !visibleDoneItems.isEmpty || (!trimmedSearch.isEmpty ? false : !orphanQueued.isEmpty)

        if hasAnyItems && !hasVisibleItems {
            if !trimmedSearch.isEmpty {
                ContentUnavailableView.search(text: searchText)
            } else {
                ContentUnavailableView {
                    Label("조건에 맞는 검토가 없습니다", systemImage: "line.3.horizontal.decrease.circle")
                } actions: {
                    Button("전체 보기") { filter = .all }
                        .buttonStyle(.bordered)
                }
            }
        } else {
            if filter != .done {
                Section {
                    if visibleOpenItems.isEmpty && orphanQueued.isEmpty {
                        Text("검수할 항목이 없습니다.").foregroundStyle(.secondary)
                    }
                    ForEach(visibleOpenItems) { item in
                        PadReviewRow(model: model, item: item)
                            .tag(item.id)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) { reviewToWithdraw = item } label: {
                                    Label("검토 취소", systemImage: "xmark.circle")
                                }
                            }
                            .contextMenu {
                                Button(role: .destructive) { reviewToWithdraw = item } label: {
                                    Label("검토 취소", systemImage: "xmark.circle")
                                }
                            }
                    }
                    if trimmedSearch.isEmpty {
                        ForEach(orphanQueued) { entry in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.title.isEmpty ? entry.reviewId : entry.title).lineLimit(1)
                                Label("전송 대기: \(ReviewWords.decision(entry.decision))", systemImage: "clock.arrow.circlepath")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                } header: {
                    Text("검수 대기")
                }
            }

            if !visibleDoneItems.isEmpty {
                let doneExpanded = Binding(
                    get: { filter == .done || !trimmedSearch.isEmpty ? true : showsDone },
                    set: { showsDone = $0 }
                )
                Section(isExpanded: doneExpanded) {
                    ForEach(visibleDoneItems) { item in
                        PadReviewRow(model: model, item: item)
                            .tag(item.id)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) { reviewToWithdraw = item } label: {
                                    Label("검토 취소", systemImage: "xmark.circle")
                                }
                            }
                            .contextMenu {
                                Button(role: .destructive) { reviewToWithdraw = item } label: {
                                    Label("검토 취소", systemImage: "xmark.circle")
                                }
                            }
                    }
                } header: {
                    Text("완료된 항목 \(visibleDoneItems.count)개")
                }
            }
        }
    }

    private func ensureSplitSelection() {
        if let current = selectedReviewID, allVisibleIDs.contains(current) { return }
        selectedReviewID = visibleOpenItems.first?.id ?? visibleDoneItems.first?.id
    }
}

private struct PadReviewRow: View {
    let model: ClientModel
    let item: ReviewItem

    var body: some View {
        HStack(spacing: 12) {
            ReviewThumbnail(model: model, item: item)
                .scaleEffect(x: 72.0 / 64.0, y: 54.0 / 48.0)
                .frame(width: 72, height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                HStack(spacing: 6) {
                    ReviewStateBadge(state: item.state)
                    if item.effectiveMode == .choice {
                        HStack(spacing: 3) {
                            Image(systemName: "hand.tap")
                            Text("후보 선택")
                        }
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(PhoneTheme.tint.opacity(0.14), in: Capsule())
                        .foregroundStyle(PhoneTheme.tint)
                    }
                    if item.revision > 1 {
                        Text("수정본 \(String(item.revision))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if let queued = model.queuedDecision(for: item.id) {
                        Label("전송 대기: \(ReviewWords.decision(queued.decision))", systemImage: "clock.arrow.circlepath")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    } else if model.queuedDraft(for: item.id) != nil {
                        Label("초안 대기", systemImage: "square.and.pencil")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String {
        var parts: [String] = []
        if let bot = item.sourceBot { parts.append(bot) }
        if let project = item.project { parts.append(project.name) }
        let attachments = item.inspectableMedia.count
        if attachments > 0 { parts.append(String(localized: "첨부 \(String(attachments))개")) }
        if let date = item.updatedAtDate { parts.append(date.formatted(.relative(presentation: .named))) }
        return parts.joined(separator: " · ")
    }
}
