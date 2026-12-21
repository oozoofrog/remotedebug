import PhoneClientKit
import RDModels
import SwiftUI
import UIKit

/// 검토 탭(docs/protocol-addenda.md U.10). 대기·보류는 위에 펼쳐 두고, 완료된 항목은 접어 둔다.
struct ReviewInboxScreen: View {
    enum Filter: String, CaseIterable, Identifiable {
        case all
        case open
        case done

        var id: Self { self }
        var title: String {
            switch self {
            case .all: String(localized: "전체")
            case .open: String(localized: "대기 중")
            case .done: String(localized: "완료됨")
            }
        }
    }

    let model: ClientModel
    /// 알림으로 연 검토 id. 상세를 띄우고 비운다.
    @Binding var openReview: String?
    var selectedReviewID: Binding<String?>? = nil
    @State private var path: [String] = []
    /// 넓은 화면(iPad)에서 오른쪽에 보이는 검토 id.
    @State private var localSelection: String?
    private var selectionBinding: Binding<String?> { selectedReviewID ?? $localSelection }
    @State private var showsDone = false
    @State private var searchText = ""
    @State private var filter: Filter = .all
    @State private var reviewToWithdraw: ReviewItem?
    @State private var withdrawError: String?
    @Environment(\.horizontalSizeClass) private var sizeClass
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

    /// 현재 연결된 Mac용이지만 목록에 없는 대기 답(아직 목록을 받지 못했거나 철회 직전).
    private var orphanQueued: [PendingReviewDecision] {
        model.activeHostPendingDecisions.filter { entry in !model.reviews.contains { $0.id == entry.reviewId } }
    }

    var body: some View {
        Group {
            if sizeClass == .regular {
                // iPad: 왼쪽 목록, 오른쪽 상세.
                NavigationSplitView {
                    List(selection: selectionBinding) { listContent }
                        .listStyle(.sidebar)
                        .modifier(inboxChrome)
                        .navigationSplitViewColumnWidth(min: 320, ideal: 360, max: 420)
                } detail: {
                    NavigationStack {
                        if let current = selectionBinding.wrappedValue {
                            ReviewDetailView(model: model, reviewID: current)
                                .id(current)
                        } else if openItems.isEmpty && doneItems.isEmpty {
                            ContentUnavailableView("검수할 항목이 없습니다", systemImage: "checkmark.seal",
                                                   description: Text("Mac 에이전트가 검토를 요청하면 여기에 나타납니다."))
                        } else {
                            ContentUnavailableView("검토 항목을 고르세요", systemImage: "checkmark.seal",
                                                   description: Text("왼쪽 목록에서 항목을 고르면 여기에 보입니다."))
                        }
                    }
                }
                .navigationSplitViewStyle(.balanced)
            } else {
                NavigationStack(path: $path) {
                    List { listContent }
                        .listStyle(.sidebar)
                        .modifier(inboxChrome)
                        .navigationDestination(for: String.self) { id in
                            ReviewDetailView(model: model, reviewID: id)
                        }
                }
            }
        }
        .task {
            // 탭이 보이는 동안 대기 중인 검토·초안이 있으면 10초마다 새로 받는다.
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
            path = [id]
            selectionBinding.wrappedValue = id
        }
        .onChange(of: path) { _, newPath in
            guard sizeClass != .regular else { return }
            let target = newPath.last
            if selectionBinding.wrappedValue != target { selectionBinding.wrappedValue = target }
        }
        .onChange(of: selectionBinding.wrappedValue) { _, newSelection in
            guard sizeClass == .regular else { return }
            let expected = newSelection.map { [$0] } ?? []
            if path != expected { path = expected }
        }
        .onChange(of: sizeClass) { _, newClass in
            // Slide Over·창 크기 변경으로 모양이 바뀌어도 보던 항목을 이어서 보인다.
            if newClass == .regular {
                selectionBinding.wrappedValue = path.last ?? visibleOpenItems.first?.id ?? visibleDoneItems.first?.id
            } else {
                let expected = selectionBinding.wrappedValue.map { [$0] } ?? []
                if path != expected { path = expected }
            }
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

    private func ensureSplitSelection() {
        guard sizeClass == .regular else { return }
        if let current = selectionBinding.wrappedValue, allVisibleIDs.contains(current) { return }
        selectionBinding.wrappedValue = visibleOpenItems.first?.id ?? visibleDoneItems.first?.id
    }

    private var inboxChrome: some ViewModifier {
        ReviewInboxChrome(
            model: model,
            searchText: $searchText,
            filter: $filter,
            openSettingsAction: openSettingsAction
        )
    }

    @ViewBuilder private var listContent: some View {
        if let error = model.reviewError {
            Section {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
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
                        NavigationLink(value: item.id) { ReviewRow(model: model, item: item) }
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
                                    .font(.caption).foregroundStyle(.orange)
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
                        NavigationLink(value: item.id) { ReviewRow(model: model, item: item) }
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
}

private struct ReviewInboxChrome: ViewModifier {
    let model: ClientModel
    @Binding var searchText: String
    @Binding var filter: ReviewInboxScreen.Filter
    var openSettingsAction: OpenSettingsAction?

    func body(content: Content) -> some View {
        content
            .searchable(text: $searchText, prompt: "검토 검색")
            .navigationTitle("검토")
            .refreshable { await model.refreshReviews() }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Picker("필터", selection: $filter) {
                            ForEach(ReviewInboxScreen.Filter.allCases) { option in
                                Text(option.title).tag(option)
                            }
                        }
                    } label: {
                        Label("필터", systemImage: filter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    }
                    if let openSettingsAction {
                        Button { openSettingsAction() } label: {
                            Label("설정", systemImage: "gearshape")
                        }
                    }
                }
            }
    }
}

/// 목록 한 줄: 썸네일, 제목, 봇·프로젝트·시각, 상태.
struct ReviewRow: View {
    let model: ClientModel
    let item: ReviewItem

    var body: some View {
        HStack(spacing: 12) {
            ReviewThumbnail(model: model, item: item)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).font(.body.weight(.medium)).lineLimit(2)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                HStack(spacing: 6) {
                    ReviewStateBadge(state: item.state)
                    if item.revision > 1 { Text("수정본 \(String(item.revision))").font(.caption2).foregroundStyle(.secondary) }
                    if item.requiresInAppReview {
                        Label("확인", systemImage: "checklist")
                            .font(.caption2).foregroundStyle(PhoneTheme.tint)
                    }
                    if let queued = model.queuedDecision(for: item.id) {
                        Label("전송 대기: \(ReviewWords.decision(queued.decision))", systemImage: "clock.arrow.circlepath")
                            .font(.caption2).foregroundStyle(.orange)
                    } else if model.queuedDraft(for: item.id) != nil {
                        Label("초안 대기", systemImage: "square.and.pencil")
                            .font(.caption2).foregroundStyle(.orange)
                    }
                }
            }
        }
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

/// 첫 썸네일. 받아 둔 것이 없으면 받는다. 썸네일이 없으면 대표 첨부 종류 기호.
struct ReviewThumbnail: View {
    let model: ClientModel
    let item: ReviewItem

    var body: some View {
        Group {
            if let thumb = item.thumbnail,
               case .ready(let url) = model.reviewMediaState(for: item, media: thumb) {
                PreviewImage(url: url, maxPixels: 256) { preview in
                    Image(uiImage: preview.image).resizable().scaledToFill()
                }
            } else {
                let firstKind = item.inspectableMedia.first?.kind
                Image(systemName: firstKind.map(ReviewWords.symbol) ?? "globe")
                    .font(.title3).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.secondary.opacity(0.12))
            }
        }
        .frame(width: 64, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: "\(item.id)-\(item.thumbnail?.sha256 ?? "")") {
            if let thumb = item.thumbnail { await model.loadReviewMedia(item, thumb) }
        }
        .accessibilityHidden(true)
    }
}

struct ReviewStateBadge: View {
    let state: ReviewState
    var body: some View {
        Text(ReviewWords.state(state))
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }
    private var color: Color {
        switch state {
        case .pending: .orange
        case .held: PhoneTheme.heldBadge
        case .approved: .green
        case .revisionRequested: .blue
        case .withdrawn: .secondary
        }
    }
}

enum ReviewWords {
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

    static func delivery(_ delivery: ReviewDelivery) -> String? {
        switch delivery.state {
        case .none: nil
        case .pending: String(localized: "봇에 전달하는 중")
        case .delivered: String(localized: "봇에 전달함")
        case .failed: String(localized: "봇에 전달하지 못함: \(delivery.lastError ?? "")")
        }
    }
}
