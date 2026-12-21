import PhoneClientKit
import RDModels
import SwiftUI
import UIKit

/// iPad 검토 상세 화면: 전체 폭 미디어 무대(`단독 보기` / `나란히 비교`), 접을 수 있는 우측 인스펙터, 하단 플로팅 결정 도크.
struct PadReviewDetailView: View {
    enum StageLayout: String, Hashable {
        case single
        case compare
    }

    let model: ClientModel
    let reviewID: String
    @Binding var showsInboxPane: Bool

    @State private var draft = iOSReviewDraftState()
    @State private var share = ReviewShareCoordinator()
    @State private var playbackStore = ReviewPlaybackStore()
    @Namespace private var mediaZoom
    @State private var detailSize: CGSize = .zero
    @State private var stageLayout: StageLayout = .single
    @State private var showsInspector = false
    @State private var initializedForKey: String?
    @State private var showsQuickNotePopover = false
    @State private var showsRevise = false
    @State private var sending = false
    @State private var confirmsWithdraw = false
    @State private var notice: String?

    private var item: ReviewItem? { model.reviews.first { $0.id == reviewID } }

    private var inspectableMedia: [ReviewMedia] {
        guard let item else { return [] }
        if let rev = draft.selectedRevision, let snap = item.revisionSnapshot(rev) {
            return snap.inspectableMedia
        }
        return item.inspectableMedia
    }

    private var activeMedia: ReviewMedia? {
        if let id = draft.selectedMediaID, let found = inspectableMedia.first(where: { $0.id == id }) {
            return found
        }
        return inspectableMedia.first
    }

    private var isChoiceMode: Bool { item?.effectiveMode == .choice }

    private var mediaByID: [String: ReviewMedia] {
        Dictionary(uniqueKeysWithValues: inspectableMedia.map { ($0.id, $0) })
    }

    private var choiceCandidatePairs: [(option: ReviewOption, media: ReviewMedia)] {
        guard let group = item?.primaryChoiceGroup else { return [] }
        return group.options.compactMap { opt in
            guard let mid = opt.mediaId, let media = mediaByID[mid] else { return nil }
            return (opt, media)
        }
    }

    private var visualCompareSlots: [PadReviewCompareStage.CandidateSlot] {
        if isChoiceMode {
            let visualPairs = choiceCandidatePairs
                .filter { $0.media.kind == .video || $0.media.kind == .image }
                .map { PadReviewCompareStage.CandidateSlot(option: $0.option, media: $0.media) }
            if visualPairs.count >= 2 { return visualPairs }
        }
        return inspectableMedia
            .filter { $0.kind == .video || $0.kind == .image }
            .map { PadReviewCompareStage.CandidateSlot(option: nil, media: $0) }
    }

    private var compareReferenceMedia: [ReviewMedia] {
        guard let item, isChoiceMode, let group = item.primaryChoiceGroup else {
            let slotIDs = Set(visualCompareSlots.map(\.id))
            return inspectableMedia.filter { !slotIDs.contains($0.id) }
        }
        return item.referenceMedia(for: group, in: inspectableMedia)
    }

    private var canCompare: Bool { visualCompareSlots.count >= 2 }

    private var singleStageMediaHeight: CGFloat {
        guard detailSize.height > 0 else { return 460 }
        let reserve: CGFloat = item?.state.isOpen == true ? 290 : 210
        return min(580, max(340, detailSize.height - reserve))
    }

    private var usesDockedInspector: Bool { detailSize.width >= 720 }

    private func selectedChoiceOption(in group: ReviewOptionGroup) -> ReviewOption? {
        guard let selectedID = draft.selections[group.id]?.first else { return nil }
        return group.options.first { $0.id == selectedID }
    }

    private func subtitle(for item: ReviewItem) -> String {
        var parts: [String] = []
        if let bot = item.sourceBot { parts.append(bot) }
        if let project = item.project { parts.append(project.name) }
        if let rev = draft.selectedRevision {
            parts.append("r\(rev)")
        } else if item.revision > 1 {
            parts.append("r\(item.revision)")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        Group {
            if let item {
                HStack(spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            stageControlHeader(item)

                            if stageLayout == .compare && canCompare {
                                PadReviewCompareStage(
                                    model: model,
                                    item: item,
                                    candidates: visualCompareSlots,
                                    referenceMedia: compareReferenceMedia,
                                    choiceGroup: item.primaryChoiceGroup,
                                    revision: draft.selectedRevision,
                                    stageHeight: detailSize.height,
                                    draft: draft,
                                    share: share,
                                    playbackStore: playbackStore,
                                    zoomNamespace: mediaZoom
                                ) { mediaID in
                                    draft.selectMedia(mediaID)
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        stageLayout = .single
                                    }
                                }
                            } else {
                                singleMediaStage(item)
                            }

                            if let raw = item.reviewUrl, let url = URL(string: raw) {
                                ReviewLinkCard(
                                    raw: raw,
                                    url: url,
                                    extraBlockedHosts: model.host.map { [$0.fqdn] } ?? []
                                )
                            }
                        }
                        .frame(maxWidth: stageLayout == .compare && canCompare ? .infinity : 1080, alignment: .leading)
                        .padding(PadLayout.canvasPadding)
                        .frame(maxWidth: .infinity)
                    }
                    .padCanvasBackground()
                    .scrollEdgeEffectStyle(.soft, for: .bottom)
                    .safeAreaInset(edge: .bottom) {
                        if item.state.isOpen {
                            floatingDecisionDock(item)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if showsInspector && usesDockedInspector {
                        Divider()
                        ScrollView {
                            VStack(alignment: .leading, spacing: 18) {
                                inspectorContents(item)
                            }
                            .padding(16)
                        }
                        .frame(width: 330)
                        .background(Color(.systemGroupedBackground))
                    }
                }
                .background { keyboardShortcuts }
                .modifier(ReviewSharePresenter(share: share))
                .sheet(isPresented: Binding(
                    get: { showsInspector && !usesDockedInspector },
                    set: { if !$0 { showsInspector = false } }
                )) {
                    NavigationStack {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 18) {
                                inspectorContents(item)
                            }
                            .padding(16)
                        }
                        .navigationTitle("정보·메모")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("닫기") { showsInspector = false }
                            }
                        }
                    }
                    .presentationSizing(.form)
                }
                .sheet(isPresented: $showsRevise) { reviseSheet(item) }
                .fullScreenCover(isPresented: $draft.isFullScreenGallery) {
                    ReviewFullScreenGallery(
                        model: model,
                        item: item,
                        mediaList: inspectableMedia,
                        revision: draft.selectedRevision,
                        draft: draft,
                        playbackStore: playbackStore,
                        usesZoomTransition: true,
                        onClose: { draft.isFullScreenGallery = false }
                    )
                    .modifier(ZoomNavigationTransitionModifier(
                        sourceID: draft.selectedMediaID ?? activeMedia?.id,
                        namespace: mediaZoom
                    ))
                }
                .onAppear {
                    draft.sync(with: item)
                    playbackStore.syncContext(reviewID: item.id, revision: draft.selectedRevision ?? item.revision)
                    initializePresentationIfNeeded(for: item)
                    syncInlinePlaybackMode(for: item)
                }
                .onChange(of: item) { _, next in
                    draft.sync(with: next)
                    playbackStore.syncContext(reviewID: next.id, revision: draft.selectedRevision ?? next.revision)
                    initializePresentationIfNeeded(for: next)
                    syncInlinePlaybackMode(for: next)
                }
                .onChange(of: draft.selectedRevision) { _, rev in
                    if !canCompare && stageLayout == .compare {
                        stageLayout = .single
                    }
                    playbackStore.syncContext(reviewID: item.id, revision: rev ?? item.revision)
                    syncInlinePlaybackMode(for: item)
                }
                .onChange(of: draft.selectedMediaID) { _, _ in
                    guard !draft.isFullScreenGallery, !(stageLayout == .compare && canCompare) else { return }
                    playbackStore.setInlineSingle(mediaID: activeMedia?.id)
                }
                .onChange(of: stageLayout) { _, _ in
                    guard !draft.isFullScreenGallery else { return }
                    syncInlinePlaybackMode(for: item)
                }
                .onDisappear {
                    if !draft.isFullScreenGallery {
                        playbackStore.stopAll()
                    }
                }
            } else {
                ContentUnavailableView(
                    "검토 항목이 없습니다",
                    systemImage: "checkmark.seal",
                    description: Text("봇이 철회했거나 목록에서 빠졌습니다. 목록을 새로 받으세요.")
                )
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
            detailSize = newSize
            if let item { initializePresentationIfNeeded(for: item) }
        }
        .alert("검토", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(notice ?? "")
        }
        .confirmationDialog(
            "이 검토 요청을 취소할까요?",
            isPresented: $confirmsWithdraw,
            titleVisibility: .visible
        ) {
            Button("검토 취소", role: .destructive) {
                guard let current = item else { return }
                Task {
                    if let message = await model.withdrawReview(current.id) {
                        notice = message
                    }
                }
            }
            Button("돌아가기", role: .cancel) {}
        } message: {
            if let item {
                Text("'\(item.title)' 요청을 취소합니다. 목록에서 제거되고 더 이상 답을 받지 않습니다.")
            }
        }
    }

    // MARK: - 상단 공유 메뉴 & 단축키

    private func shareMenuButton(_ item: ReviewItem) -> some View {
        Menu {
            if let media = activeMedia {
                Button {
                    Task {
                        await share.shareSingle(
                            model: model,
                            item: item,
                            media: media,
                            revision: draft.selectedRevision,
                            anchor: .detailToolbar
                        )
                    }
                } label: {
                    Label("현재 첨부 공유", systemImage: "square.and.arrow.up")
                }
                Button {
                    Task {
                        await share.saveToFiles(
                            model: model,
                            item: item,
                            media: media,
                            revision: draft.selectedRevision
                        )
                    }
                } label: {
                    Label("현재 첨부를 파일 탭에 보관", systemImage: "folder.badge.plus")
                }
            }
            if inspectableMedia.count > 1 {
                Divider()
                Button {
                    Task {
                        await share.shareAll(
                            model: model,
                            item: item,
                            mediaList: inspectableMedia,
                            revision: draft.selectedRevision,
                            anchor: .detailToolbar
                        )
                    }
                } label: {
                    Label("모든 첨부 공유 (\(String(inspectableMedia.count))개)", systemImage: "square.and.arrow.up.on.square")
                }
            }
            if item.state != .withdrawn {
                Divider()
                Button(role: .destructive) {
                    confirmsWithdraw = true
                } label: {
                    Label("검토 취소", systemImage: "xmark.circle")
                }
            }
        } label: {
            Image(systemName: "square.and.arrow.up")
                .frame(width: 18, height: 18)
        }
        .buttonStyle(.bordered)
        .disabled(share.isBusy)
        .accessibilityLabel("공유")
        .background {
            ActivityShareAnchor(request: $share.request, anchor: .detailToolbar)
                .allowsHitTesting(false)
        }
    }

    private var keyboardShortcuts: some View {
        ZStack {
            Button("인스펙터") { showsInspector.toggle() }
                .keyboardShortcut("i", modifiers: .command)
            Button("이전 첨부") { stepMedia(-1) }
                .keyboardShortcut("[", modifiers: .command)
            Button("다음 첨부") { stepMedia(1) }
                .keyboardShortcut("]", modifiers: .command)
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: - 상단 무대 제어 바

    private func stageControlHeader(_ item: ReviewItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.title3.bold())
                        .textSelection(.enabled)
                    let sub = subtitle(for: item)
                    if !sub.isEmpty {
                        Text(sub)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 8)

                HStack(spacing: 8) {
                    if !inspectableMedia.isEmpty {
                        shareMenuButton(item)
                    }
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showsInspector.toggle()
                        }
                    } label: {
                        Image(systemName: "sidebar.right")
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel(showsInspector ? String(localized: "인스펙터 가리기") : String(localized: "정보·메모"))
                }
            }

            HStack(spacing: 10) {
                ReviewStateBadge(state: item.state)

                if isChoiceMode {
                    PadStatusPill("후보 비교", systemImage: "square.split.2x1", color: PhoneTheme.tint)
                }

                if !item.revisions.isEmpty {
                    Picker("수정본", selection: $draft.selectedRevision) {
                        Text("현재 r\(item.revision)").tag(Optional<Int>.none)
                        ForEach(item.revisions) { snap in
                            Text("r\(snap.revision)").tag(Optional(snap.revision))
                        }
                    }
                    .pickerStyle(.menu)
                }

                Spacer(minLength: 8)

                if canCompare {
                    Picker("보기 방식", selection: $stageLayout) {
                        Label("단독 보기", systemImage: "rectangle").tag(StageLayout.single)
                        Label("나란히 비교", systemImage: "rectangle.split.2x1").tag(StageLayout.compare)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 260)
                }
            }

            if isChoiceMode, let summary = item.summary, !summary.isEmpty {
                Text(summary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            if let queued = model.queuedDecision(for: item.id) {
                Label("Mac에 보내지 못한 답: \(ReviewWords.decision(queued.decision)). Mac에 닿으면 다시 보냅니다.", systemImage: "clock.arrow.circlepath")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            if let failure = model.reviewOutboxFailures[item.id] {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        }
    }

    // MARK: - 단독 보기 무대

    @ViewBuilder
    private func singleMediaStage(_ item: ReviewItem) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if inspectableMedia.count > 1 {
                singleMediaFilmstrip(item)
            }

            if let media = activeMedia {
                PadSurfaceCard(padding: 16, cornerRadius: 16) {
                    VStack(alignment: .leading, spacing: 12) {
                        ReviewMediaViewerSection(
                            model: model,
                            item: item,
                            media: media,
                            revision: draft.selectedRevision,
                            draft: draft,
                            share: share,
                            playbackStore: playbackStore,
                            zoomNamespace: mediaZoom,
                            preferredMediaHeight: singleStageMediaHeight
                        )
                        if isChoiceMode,
                           item.state.isOpen,
                           let group = item.primaryChoiceGroup,
                           let option = item.option(forMediaID: media.id, in: group) {
                            inlineCandidatePickButton(option: option, in: group, item: item)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func singleMediaFilmstrip(_ item: ReviewItem) -> some View {
        if isChoiceMode, let group = item.primaryChoiceGroup, !choiceCandidatePairs.isEmpty {
            let referenceList = item.referenceMedia(for: group, in: inspectableMedia)
            VStack(alignment: .leading, spacing: 8) {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(choiceCandidatePairs, id: \.option.id) { pair in
                            let viewing = activeMedia?.id == pair.media.id
                            let picked = (draft.selections[group.id] ?? []).contains(pair.option.id)
                            Button {
                                draft.selectMedia(pair.media.id)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: picked ? "checkmark.circle.fill" : ReviewWords.symbol(pair.media.kind))
                                        .foregroundStyle(picked ? .green : (viewing ? PhoneTheme.tint : .secondary))
                                    Text(pair.option.label).lineLimit(1)
                                }
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(
                                    viewing ? PhoneTheme.tint.opacity(0.18) : Color(uiColor: .secondarySystemGroupedBackground),
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule().strokeBorder(picked ? .green.opacity(0.8) : (viewing ? PhoneTheme.tint : Color.primary.opacity(0.08)), lineWidth: 1.5)
                                )
                            }
                            .buttonStyle(.plain)
                            .contextMenu { attachmentContextMenu(for: pair.media, item: item) }
                        }
                    }
                }
                .scrollIndicators(.hidden)

                if !referenceList.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: 6) {
                            Text("참고")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(referenceList) { media in
                                let selected = activeMedia?.id == media.id
                                Button {
                                    draft.selectMedia(media.id)
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: ReviewWords.symbol(media.kind))
                                        Text(media.displayName)
                                    }
                                    .font(.caption)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(selected ? PhoneTheme.tint.opacity(0.16) : Color.secondary.opacity(0.10), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .contextMenu { attachmentContextMenu(for: media, item: item) }
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                }
            }
        } else {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(inspectableMedia) { media in
                        let selected = activeMedia?.id == media.id
                        Button {
                            draft.selectMedia(media.id)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: ReviewWords.symbol(media.kind))
                                Text(media.displayName)
                            }
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                selected ? PhoneTheme.tint.opacity(0.18) : Color(uiColor: .secondarySystemGroupedBackground),
                                in: Capsule()
                            )
                                .overlay(
                                    Capsule().strokeBorder(selected ? PhoneTheme.tint : Color.primary.opacity(0.08), lineWidth: 1.2)
                                )
                        }
                        .buttonStyle(.plain)
                        .contextMenu { attachmentContextMenu(for: media, item: item) }
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
    }

    private func inlineCandidatePickButton(option: ReviewOption, in group: ReviewOptionGroup, item: ReviewItem) -> some View {
        let isPicked = (draft.selections[group.id] ?? []).contains(option.id)
        return Button {
            draft.toggleOption(option.id, in: group) {
                draft.scheduleAutosave(item: item, model: model)
            }
        } label: {
            Label(
                isPicked ? String(localized: "선택된 후보: \(option.label)") : String(localized: "이 후보 선택: \(option.label)"),
                systemImage: isPicked ? "checkmark.circle.fill" : "circle"
            )
            .font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .tint(isPicked ? Color(red: 0.09, green: 0.48, blue: 0.22) : PhoneTheme.pillFill)
        .controlSize(.large)
    }

    @ViewBuilder
    private func attachmentContextMenu(for media: ReviewMedia, item: ReviewItem) -> some View {
        Button {
            Task {
                await share.shareSingle(model: model, item: item, media: media, revision: draft.selectedRevision, anchor: .detailToolbar)
            }
        } label: {
            Label("공유", systemImage: "square.and.arrow.up")
        }
        Button {
            Task {
                await share.saveToFiles(model: model, item: item, media: media, revision: draft.selectedRevision)
            }
        } label: {
            Label("파일 탭에 보관", systemImage: "folder.badge.plus")
        }
        if media.kind != .webBundle {
            Button {
                Task {
                    await share.openQuickLook(model: model, item: item, media: media, revision: draft.selectedRevision)
                }
            } label: {
                Label("빠른 보기", systemImage: "eye")
            }
        }
    }

    // MARK: - 우측 인스펙터 내용

    @ViewBuilder
    private func inspectorContents(_ item: ReviewItem) -> some View {
        if isChoiceMode, let group = item.primaryChoiceGroup {
            inspectorChoiceGroup(group, item: item)
        } else if let summary = item.summary {
            VStack(alignment: .leading, spacing: 6) {
                Text("요약").font(.headline)
                Text(summary).textSelection(.enabled)
            }
        }

        noteSection(item)

        ReviewVerificationSections(
            model: model,
            item: item,
            draft: draft,
            hidesPrimaryChoiceGroup: isChoiceMode
        )

        if !item.metadata.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("정보").font(.headline)
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                    ForEach(Array(item.metadata.enumerated()), id: \.offset) { _, entry in
                        GridRow {
                            Text(entry.key).foregroundStyle(.secondary)
                            Text(entry.value).textSelection(.enabled)
                        }
                    }
                }
                .font(.caption)
            }
        }

        if let decision = item.decision {
            VStack(alignment: .leading, spacing: 6) {
                Text("답").font(.headline)
                decisionSummaryRow(decision, item: item)
                if let delivery = item.delivery, let text = ReviewWords.delivery(delivery) {
                    Text(text)
                        .font(.footnote)
                        .foregroundStyle(delivery.state == .failed ? .orange : .secondary)
                }
            }
        }

        if !item.history.isEmpty {
            DisclosureGroup("이전 답 \(item.history.count)개") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(item.history.enumerated()), id: \.offset) { _, dec in
                        decisionSummaryRow(dec, item: item)
                    }
                }
                .padding(.top, 4)
            }
            .font(.subheadline)
        }
    }

    private func inspectorChoiceGroup(_ group: ReviewOptionGroup, item: ReviewItem) -> some View {
        let isEditable = item.state.isOpen
        return VStack(alignment: .leading, spacing: 10) {
            Text(group.title).font(.headline)
            VStack(spacing: 8) {
                ForEach(group.options) { option in
                    let chosen = (draft.selections[group.id] ?? []).contains(option.id)
                    Button {
                        if let mid = option.mediaId { draft.selectMedia(mid) }
                        guard isEditable else { return }
                        draft.toggleOption(option.id, in: group) {
                            draft.scheduleAutosave(item: item, model: model)
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(chosen ? .green : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.label)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                if let desc = option.description {
                                    Text(desc)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if option.mediaId != nil {
                                Image(systemName: activeMedia?.id == option.mediaId ? "play.circle.fill" : "play.circle")
                                    .foregroundStyle(activeMedia?.id == option.mediaId ? PhoneTheme.tint : .secondary)
                            }
                        }
                        .padding(10)
                        .background(chosen ? Color.green.opacity(0.12) : Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .strokeBorder(chosen ? Color.green.opacity(0.7) : .clear, lineWidth: 1.5)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func noteSection(_ item: ReviewItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(isChoiceMode ? "메모 남기기(선택)" : "전체 메모")
                    .font(isChoiceMode ? .subheadline.weight(.medium) : .headline)
                Spacer()
                if draft.isSavingDraft {
                    ProgressView().controlSize(.mini)
                } else if let status = draft.draftStatus {
                    Text(status)
                        .font(.caption2)
                        .foregroundStyle(draft.hasConflict ? .orange : .secondary)
                }
            }
            if item.state.isOpen {
                TextField("검토 의견(선택)", text: Binding(
                    get: { draft.note },
                    set: { draft.note = $0; draft.scheduleAutosave(item: item, model: model) }
                ), axis: .vertical)
                .lineLimit(2...5)
                .textFieldStyle(.roundedBorder)
            } else if !draft.note.isEmpty {
                Text(draft.note).foregroundStyle(.secondary)
            }
        }
    }

    private func decisionSummaryRow(_ decision: ReviewDecision, item: ReviewItem) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(ReviewWords.decision(decision.decision)) · 수정본 \(String(decision.revision)) · \(decision.deviceName)")
            if let selections = decision.selections, !selections.isEmpty {
                let labels = item.selectedOptionLabels(from: selections)
                if !labels.isEmpty {
                    Text("선택: \(labels.joined(separator: ", "))")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(PhoneTheme.tint)
                }
            }
            if !decision.note.isEmpty { Text(decision.note).foregroundStyle(.secondary).textSelection(.enabled) }
            if let date = decision.decidedAtDate { Text(date, format: .dateTime).font(.caption).foregroundStyle(.secondary) }
        }
    }

    // MARK: - 하단 플로팅 결정 도크

    private func floatingDecisionDock(_ item: ReviewItem) -> some View {
        let blockers = ReviewRules.approvalBlockers(
            for: item,
            checklist: draft.checklist,
            mediaDecisions: draft.mediaDecisions,
            selections: draft.selections
        )
        let dockShape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        let isCompactDock = detailSize.width > 0 && detailSize.width < 760

        return Group {
            if isCompactDock {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        dockStatusCluster(item, blockers: blockers)
                        Spacer(minLength: 8)
                        quickNoteButton(item)
                    }
                    HStack(spacing: 8) {
                        dockActionButtons(item, blockers: blockers, expandButtons: true)
                    }
                }
            } else {
                HStack(spacing: 12) {
                    dockStatusCluster(item, blockers: blockers)
                    quickNoteButton(item)
                    Spacer(minLength: 8)
                    dockActionButtons(item, blockers: blockers, expandButtons: false)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: PadLayout.dockMaxWidth)
        .background(.regularMaterial, in: dockShape)
        .overlay(dockShape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 1))
        .shadow(color: .black.opacity(0.08), radius: 12, y: 4)
        .overlay(alignment: .top) {
            if sending { ProgressView().offset(y: -16) }
        }
        .padding(.horizontal, PadLayout.canvasPadding)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private func dockStatusCluster(_ item: ReviewItem, blockers: [String]) -> some View {
        if isChoiceMode, let group = item.primaryChoiceGroup {
            let picked = selectedChoiceOption(in: group)
            let nonChoiceBlockers = blockers.filter { !$0.contains(group.title) }

            if let picked {
                PadStatusPill(text: picked.label, systemImage: "checkmark.circle.fill", color: Color(red: 0.09, green: 0.48, blue: 0.22))
            } else {
                PadStatusPill("후보를 먼저 골라주세요", systemImage: "hand.tap", color: .secondary)
            }

            if let firstBlocker = nonChoiceBlockers.first {
                Button {
                    showsInspector = true
                } label: {
                    PadStatusPill(text: firstBlocker, systemImage: "exclamationmark.circle.fill", color: .orange)
                }
                .buttonStyle(.plain)
            }
        } else if let firstBlocker = blockers.first {
            Button {
                showsInspector = true
            } label: {
                PadStatusPill(text: firstBlocker, systemImage: "exclamationmark.circle.fill", color: .orange)
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func dockActionButtons(_ item: ReviewItem, blockers: [String], expandButtons: Bool) -> some View {
        if isChoiceMode, let group = item.primaryChoiceGroup {
            let picked = selectedChoiceOption(in: group)

            Button {
                send(item, .hold, note: draft.note)
            } label: {
                Text("보류")
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: expandButtons ? .infinity : nil)
            }
            .buttonStyle(.bordered)
            .disabled(sending)

            Button {
                showsRevise = true
            } label: {
                Text("모두 별로 · 수정 요청")
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: expandButtons ? .infinity : nil)
            }
            .buttonStyle(.bordered)
            .disabled(sending)

            Button {
                send(item, .approve, note: draft.note)
            } label: {
                Text(picked.map { String(localized: "‘\($0.label)’ 채택") } ?? String(localized: "후보 채택"))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: expandButtons ? .infinity : nil)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(red: 0.09, green: 0.48, blue: 0.22))
            .disabled(sending || picked == nil || !blockers.isEmpty)
        } else {
            Button {
                send(item, .hold, note: draft.note)
            } label: {
                Text("보류")
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: expandButtons ? .infinity : nil)
            }
            .buttonStyle(.bordered)
            .disabled(sending)

            Button {
                showsRevise = true
            } label: {
                Text("수정 요청")
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: expandButtons ? .infinity : nil)
            }
            .buttonStyle(.bordered)
            .disabled(sending)

            Button {
                send(item, .approve, note: draft.note)
            } label: {
                Text("승인")
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: expandButtons ? .infinity : nil)
            }
            .buttonStyle(.borderedProminent)
            .disabled(sending || !blockers.isEmpty)
        }
    }

    private func quickNoteButton(_ item: ReviewItem) -> some View {
        let hasNote = !draft.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return Button {
            showsQuickNotePopover = true
        } label: {
            Label("메모", systemImage: hasNote ? "text.bubble.fill" : "text.bubble")
        }
        .buttonStyle(.bordered)
        .tint(hasNote ? PhoneTheme.tint : .secondary)
        .popover(isPresented: $showsQuickNotePopover) {
            NavigationStack {
                VStack(alignment: .leading, spacing: 12) {
                    TextEditor(text: Binding(
                        get: { draft.note },
                        set: { draft.note = $0; draft.scheduleAutosave(item: item, model: model) }
                    ))
                    .frame(minHeight: 140)
                    .padding(6)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))

                    HStack {
                        if draft.isSavingDraft {
                            ProgressView().controlSize(.mini)
                        } else if let status = draft.draftStatus {
                            Text(status).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("\(String(draft.note.utf8.count))/\(String(ReviewRules.maxNoteBytes))바이트")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding()
                .frame(minWidth: 340, minHeight: 240)
                .navigationTitle("메모 남기기(선택)")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("완료") { showsQuickNotePopover = false }
                    }
                }
            }
        }
    }

    // MARK: - 수정 요청 시트 & 전송

    private func reviseSheet(_ item: ReviewItem) -> some View {
        let canSubmit = ReviewRules.canRevise(
            note: draft.note,
            annotations: draft.annotations,
            checklist: draft.checklist,
            mediaDecisions: draft.mediaDecisions,
            item: item
        ) && ReviewRules.isValidNote(draft.note)

        return NavigationStack {
            Form {
                if isChoiceMode {
                    Section("빠른 입력") {
                        ScrollView(.horizontal) {
                            HStack(spacing: 8) {
                                ForEach([String(localized: "모두 부자연스러움"), String(localized: "다시 만들어 주세요")], id: \.self) { phrase in
                                    Button(phrase) {
                                        if draft.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                            draft.note = phrase
                                        } else {
                                            draft.note += "\n\(phrase)"
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                        }
                    }
                }
                Section {
                    TextEditor(text: $draft.note).frame(minHeight: 140)
                } header: {
                    Text("무엇을 고칠지")
                } footer: {
                    Text("세부 코멘트·체크 실패·첨부 수정 표시가 있으면 메모를 비워도 보낼 수 있습니다. \(String(draft.note.utf8.count))/\(String(ReviewRules.maxNoteBytes))바이트")
                }
            }
            .navigationTitle("수정 요청")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { showsRevise = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("보내기") {
                        showsRevise = false
                        send(item, .revise, note: draft.note)
                    }
                    .disabled(!canSubmit)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationSizing(.form)
    }

    private func send(_ item: ReviewItem, _ decision: ReviewDecisionKind, note: String = "") {
        sending = true
        Task {
            let outcome = await model.decide(
                item,
                decision,
                note: note,
                checklist: draft.checklist,
                annotations: draft.annotations,
                mediaDecisions: draft.mediaDecisions,
                selections: draft.selections
            )
            sending = false
            switch outcome {
            case .sent(let updated):
                draft.sync(with: updated, force: true)
            case .queued:
                notice = String(localized: "Mac에 닿지 못해 이 기기에 두었습니다. Mac에 연결되면 다시 보냅니다.")
            case .changed:
                notice = String(localized: "새 수정본이 왔습니다. 다시 확인한 뒤 답하세요.")
            case .closed:
                notice = String(localized: "이미 승인했거나 수정을 요청한 검토입니다.")
            case .verificationIncomplete(let detail):
                notice = detail
            case .draftConflict:
                notice = String(localized: "초안이 다른 기기에서 변경되었습니다. 최신 내용을 확인하세요.")
            case .notPaired:
                notice = String(localized: "이 기기는 Mac의 허용 목록에 없습니다. 다시 페어링하세요.")
            case .failed(let message):
                notice = message
            }
        }
    }

    private func stepMedia(_ delta: Int) {
        guard inspectableMedia.count > 1 else { return }
        let currentIdx = inspectableMedia.firstIndex(where: { $0.id == activeMedia?.id }) ?? 0
        let nextIdx = currentIdx + delta
        guard inspectableMedia.indices.contains(nextIdx) else { return }
        draft.selectMedia(inspectableMedia[nextIdx].id)
    }

    private func initializePresentationIfNeeded(for item: ReviewItem) {
        guard detailSize.width > 0 else { return }
        let key = "\(item.id)-\(item.revision)"
        guard initializedForKey != key else { return }
        initializedForKey = key

        let shouldDefaultCompare = isChoiceMode && (2...4).contains(visualCompareSlots.count)
        stageLayout = shouldDefaultCompare ? .compare : .single
        showsInspector = !isChoiceMode && detailSize.width >= 880
    }

    private func syncInlinePlaybackMode(for item: ReviewItem) {
        if stageLayout == .compare && canCompare {
            let ids = visualCompareSlots.filter { $0.media.kind == .video }.map(\.id)
            playbackStore.setInlineCompare(visibleIDs: ids)
        } else {
            playbackStore.setInlineSingle(mediaID: activeMedia?.id)
        }
    }
}
