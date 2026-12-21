import PhoneClientKit
import RDModels
import SwiftUI
import UIKit

/// 검토 상세(docs/protocol-addenda.md U.10): 첨부 뷰어·체크리스트·A/B 선택·세부 코멘트·동기화 초안·최종 결정.
struct ReviewDetailView: View {
    let model: ClientModel
    let reviewID: String

    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var draft = iOSReviewDraftState()
    @State private var share = ReviewShareCoordinator()
    @State private var playbackStore = ReviewPlaybackStore()
    @Namespace private var mediaZoom
    @State private var detailWidth: CGFloat = 0
    @State private var showsInspector = true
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
    private var usesSideInspector: Bool { sizeClass == .regular && detailWidth >= 800 }

    private func selectedChoiceOption(in group: ReviewOptionGroup) -> ReviewOption? {
        guard let selectedID = draft.selections[group.id]?.first else { return nil }
        return group.options.first { $0.id == selectedID }
    }

    private func headerSubtitle(_ item: ReviewItem) -> String {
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
                Group {
                    if usesSideInspector && showsInspector {
                        HStack(spacing: 0) {
                            ScrollView {
                                mediaCanvas(item)
                                    .padding()
                            }
                            .frame(maxWidth: .infinity)
                            .scrollEdgeEffectStyle(.soft, for: .bottom)

                            Divider()

                            ScrollView {
                                VStack(alignment: .leading, spacing: 18) {
                                    inspectorSections(item)
                                }
                                .padding()
                            }
                            .scrollEdgeEffectStyle(.soft, for: .bottom)
                            .safeAreaInset(edge: .bottom) {
                                if item.state.isOpen { actionBar(item) }
                            }
                            .frame(width: 350)
                        }
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 20) {
                                mediaCanvas(item)
                                inspectorSections(item)
                            }
                            .frame(maxWidth: usesSideInspector ? 960 : 740, alignment: .leading)
                            .padding()
                            .frame(maxWidth: .infinity)
                        }
                        .scrollEdgeEffectStyle(.soft, for: .bottom)
                        .safeAreaInset(edge: .bottom) {
                            if item.state.isOpen { actionBar(item) }
                        }
                    }
                }
                .background { detailKeyboardShortcuts }
                .overlay(alignment: .topTrailing) {
                    ActivityShareAnchor(request: $share.request, anchor: .detailToolbar)
                        .frame(width: 44, height: 44)
                        .padding(.trailing, usesSideInspector ? 58 : 10)
                        .allowsHitTesting(false)
                }
                .modifier(ReviewSharePresenter(share: share))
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
                    playbackStore.setInlineSingle(mediaID: activeMedia?.id)
                }
                .onChange(of: item) { _, next in
                    draft.sync(with: next)
                    playbackStore.syncContext(reviewID: next.id, revision: draft.selectedRevision ?? next.revision)
                    playbackStore.setInlineSingle(mediaID: activeMedia?.id)
                }
                .onChange(of: draft.selectedRevision) { _, rev in
                    playbackStore.syncContext(reviewID: item.id, revision: rev ?? item.revision)
                    playbackStore.setInlineSingle(mediaID: activeMedia?.id)
                }
                .onChange(of: draft.selectedMediaID) { _, _ in
                    guard !draft.isFullScreenGallery else { return }
                    playbackStore.setInlineSingle(mediaID: activeMedia?.id)
                }
                .onDisappear {
                    if !draft.isFullScreenGallery {
                        playbackStore.stopAll()
                    }
                }
            } else {
                ContentUnavailableView("검토 항목이 없습니다", systemImage: "checkmark.seal",
                                       description: Text("봇이 철회했거나 목록에서 빠졌습니다. 목록을 새로 받으세요."))
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { detailWidth = $0 }
        .navigationTitle(item?.title ?? String(localized: "검토"))
        .navigationSubtitle(item.map { sizeClass == .regular ? headerSubtitle($0) : "" } ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { detailToolbar }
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

    @ToolbarContentBuilder
    private var detailToolbar: some ToolbarContent {
        if let item {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !inspectableMedia.isEmpty {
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
                        Label("더 보기", systemImage: "ellipsis.circle")
                    }
                    .disabled(share.isBusy)
                } else if item.state != .withdrawn {
                    Button(role: .destructive) {
                        confirmsWithdraw = true
                    } label: {
                        Label("검토 취소", systemImage: "xmark.circle")
                    }
                }

                if usesSideInspector && !inspectableMedia.isEmpty {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showsInspector.toggle()
                        }
                    } label: {
                        Label(
                            showsInspector ? String(localized: "인스펙터 가리기") : String(localized: "인스펙터 보기"),
                            systemImage: "sidebar.right"
                        )
                    }
                    .keyboardShortcut("i", modifiers: .command)
                }
            }
        }
    }

    private var detailKeyboardShortcuts: some View {
        ZStack {
            Button("이전 첨부") { stepMedia(-1) }
                .keyboardShortcut("[", modifiers: .command)
            Button("다음 첨부") { stepMedia(1) }
                .keyboardShortcut("]", modifiers: .command)
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func stepMedia(_ delta: Int) {
        guard inspectableMedia.count > 1 else { return }
        let currentIdx = inspectableMedia.firstIndex(where: { $0.id == activeMedia?.id }) ?? 0
        let nextIdx = currentIdx + delta
        guard inspectableMedia.indices.contains(nextIdx) else { return }
        draft.selectMedia(inspectableMedia[nextIdx].id)
    }

    @ViewBuilder
    private func mediaCanvas(_ item: ReviewItem) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            header(item)
            if isChoiceMode, let summary = item.summary {
                Text(summary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            mediaAndRevisionControls(item)

            if let media = activeMedia {
                ReviewMediaViewerSection(
                    model: model,
                    item: item,
                    media: media,
                    revision: draft.selectedRevision,
                    draft: draft,
                    share: share,
                    playbackStore: playbackStore,
                    zoomNamespace: mediaZoom
                )
                if isChoiceMode,
                   item.state.isOpen,
                   let choiceGroup = item.primaryChoiceGroup,
                   let activeOption = item.option(forMediaID: media.id, in: choiceGroup) {
                    inlineCandidatePickButton(option: activeOption, in: choiceGroup, item: item)
                }
            }

            if let raw = item.reviewUrl, let url = URL(string: raw) {
                ReviewLinkCard(
                    raw: raw,
                    url: url,
                    extraBlockedHosts: model.host.map { [$0.fqdn] } ?? []
                )
            }
        }
    }

    @ViewBuilder
    private func inspectorSections(_ item: ReviewItem) -> some View {
        if isChoiceMode, let choiceGroup = item.primaryChoiceGroup {
            choiceQuestionSection(choiceGroup, item: item)
        }
        if isChoiceMode {
            choiceSecondarySections(item)
        } else {
            details(item)
            ReviewVerificationSections(model: model, item: item, draft: draft)
            noteAndDraftStatus(item)
        }
    }

    private func header(_ item: ReviewItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if sizeClass != .regular {
                Text(item.title).font(.title3.bold()).textSelection(.enabled)
            }
            HStack(spacing: 6) {
                ReviewStateBadge(state: item.state)
                if sizeClass != .regular {
                    if item.revision > 1 { Text("수정본 \(String(item.revision))").font(.caption).foregroundStyle(.secondary) }
                    if let bot = item.sourceBot { Text(bot).font(.caption).foregroundStyle(.secondary) }
                    if let project = item.project { Text(project.name).font(.caption).foregroundStyle(.secondary) }
                }
            }
            if let queued = model.queuedDecision(for: item.id) {
                Label("Mac에 보내지 못한 답: \(ReviewWords.decision(queued.decision)). Mac에 닿으면 다시 보냅니다.", systemImage: "clock.arrow.circlepath")
                    .font(.footnote).foregroundStyle(.orange)
            }
            if let failure = model.reviewOutboxFailures[item.id] {
                Label(failure, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange)
            }
        }
    }

    @ViewBuilder
    private func mediaAndRevisionControls(_ item: ReviewItem) -> some View {
        if inspectableMedia.count > 1 || !item.revisions.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                if inspectableMedia.count > 1 {
                    if isChoiceMode, let choiceGroup = item.primaryChoiceGroup {
                        let mediaByID = Dictionary(uniqueKeysWithValues: inspectableMedia.map { ($0.id, $0) })
                        let candidatePairs: [(option: ReviewOption, media: ReviewMedia)] = choiceGroup.options.compactMap { opt in
                            guard let mid = opt.mediaId, let media = mediaByID[mid] else { return nil }
                            return (opt, media)
                        }
                        let referenceList = item.referenceMedia(for: choiceGroup, in: inspectableMedia)
                        if !candidatePairs.isEmpty {
                            ScrollView(.horizontal) {
                                HStack(spacing: 8) {
                                    ForEach(candidatePairs, id: \.option.id) { pair in
                                        let viewing = activeMedia?.id == pair.media.id
                                        let picked = (draft.selections[choiceGroup.id] ?? []).contains(pair.option.id)
                                        Button {
                                            draft.selectMedia(pair.media.id)
                                        } label: {
                                            HStack(spacing: 5) {
                                                Image(systemName: picked ? "checkmark.circle.fill" : ReviewWords.symbol(pair.media.kind))
                                                    .foregroundStyle(picked ? .green : (viewing ? PhoneTheme.tint : .secondary))
                                                Text(pair.option.label)
                                                    .lineLimit(1)
                                            }
                                            .font(.caption.weight(.semibold))
                                            .padding(.horizontal, 12).padding(.vertical, 7)
                                            .background(viewing ? PhoneTheme.tint.opacity(0.18) : Color.secondary.opacity(0.10), in: Capsule())
                                            .overlay(
                                                Capsule().strokeBorder(picked ? .green.opacity(0.75) : (viewing ? PhoneTheme.tint : .clear), lineWidth: 1.5)
                                            )
                                        }
                                        .buttonStyle(.plain)
                                        .contextMenu { attachmentContextMenu(for: pair.media, item: item) }
                                    }
                                }
                            }
                            .scrollIndicators(.hidden)
                        }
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
                                            .padding(.horizontal, 10).padding(.vertical, 5)
                                            .background(selected ? PhoneTheme.tint.opacity(0.16) : Color.secondary.opacity(0.08), in: Capsule())
                                        }
                                        .buttonStyle(.plain)
                                        .contextMenu { attachmentContextMenu(for: media, item: item) }
                                    }
                                }
                            }
                            .scrollIndicators(.hidden)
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
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .padding(.horizontal, 10).padding(.vertical, 6)
                                        .background(selected ? PhoneTheme.tint.opacity(0.18) : Color.secondary.opacity(0.12), in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                    .contextMenu { attachmentContextMenu(for: media, item: item) }
                                }
                            }
                        }
                        .scrollIndicators(.hidden)
                    }
                }
                if !item.revisions.isEmpty {
                    HStack {
                        Text("수정본 보기").font(.caption).foregroundStyle(.secondary)
                        Picker("수정본", selection: $draft.selectedRevision) {
                            Text("현재 r\(item.revision)").tag(Optional<Int>.none)
                            ForEach(item.revisions) { snap in
                                Text("r\(snap.revision)").tag(Optional(snap.revision))
                            }
                        }
                        .pickerStyle(.menu)
                        Spacer()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func attachmentContextMenu(for media: ReviewMedia, item: ReviewItem) -> some View {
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
        .controlSize(.regular)
    }

    private func choiceQuestionSection(_ group: ReviewOptionGroup, item: ReviewItem) -> some View {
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
                        HStack(spacing: 12) {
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
                        .padding(12)
                        .background(
                            chosen ? Color.green.opacity(0.12) : Color.secondary.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(chosen ? Color.green.opacity(0.7) : .clear, lineWidth: 1.5)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder
    private func choiceSecondarySections(_ item: ReviewItem) -> some View {
        noteAndDraftStatus(item)
        ReviewVerificationSections(model: model, item: item, draft: draft, hidesPrimaryChoiceGroup: true)
        if !item.metadata.isEmpty || item.decision != nil || !item.history.isEmpty {
            DisclosureGroup("상세 정보") {
                VStack(alignment: .leading, spacing: 14) {
                    if !item.metadata.isEmpty {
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
                    if let decision = item.decision {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("답").font(.subheadline.weight(.semibold))
                            decisionRow(decision, item: item)
                            if let delivery = item.delivery, let text = ReviewWords.delivery(delivery) {
                                Text(text).font(.footnote).foregroundStyle(delivery.state == .failed ? .orange : .secondary)
                            }
                        }
                    }
                    if !item.history.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("이전 답 \(item.history.count)개").font(.subheadline.weight(.semibold))
                            ForEach(Array(item.history.enumerated()), id: \.offset) { _, dec in decisionRow(dec, item: item) }
                        }
                    }
                }
                .padding(.top, 6)
            }
            .font(.subheadline)
        }
    }

    // 링크 카드는 `ReviewLinkCard`에서 처리한다(https 웹 미리보기 + http·커스텀 딥 링크 열기·주소 분해).

    @ViewBuilder private func details(_ item: ReviewItem) -> some View {
        if let summary = item.summary {
            VStack(alignment: .leading, spacing: 6) {
                Text("요약").font(.headline)
                Text(summary).textSelection(.enabled)
            }
        }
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
            }
        }
        if let decision = item.decision {
            VStack(alignment: .leading, spacing: 6) {
                Text("답").font(.headline)
                decisionRow(decision, item: item)
                if let delivery = item.delivery, let text = ReviewWords.delivery(delivery) {
                    Text(text).font(.footnote).foregroundStyle(delivery.state == .failed ? .orange : .secondary)
                }
            }
        }
        if !item.history.isEmpty {
            DisclosureGroup("이전 답 \(item.history.count)개") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(item.history.enumerated()), id: \.offset) { _, decision in decisionRow(decision, item: item) }
                }
            }
        }
    }

    private func noteAndDraftStatus(_ item: ReviewItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(isChoiceMode ? "메모 남기기(선택)" : "전체 메모")
                    .font(isChoiceMode ? .subheadline.weight(.medium) : .headline)
                Spacer()
                if draft.isSavingDraft {
                    ProgressView().controlSize(.mini)
                } else if let status = draft.draftStatus {
                    Text(status).font(.caption2).foregroundStyle(draft.hasConflict ? .orange : .secondary)
                }
            }
            if item.state.isOpen {
                TextField("검토 의견(선택)", text: Binding(
                    get: { draft.note },
                    set: { draft.note = $0; draft.scheduleAutosave(item: item, model: model) }
                ), axis: .vertical)
                .lineLimit(isChoiceMode ? 1...3 : 2...5)
                .textFieldStyle(.roundedBorder)
            } else if !draft.note.isEmpty {
                Text(draft.note).foregroundStyle(.secondary)
            }
        }
    }

    private func decisionRow(_ decision: ReviewDecision, item: ReviewItem) -> some View {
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

    private func actionBar(_ item: ReviewItem) -> some View {
        let blockers = ReviewRules.approvalBlockers(
            for: item,
            checklist: draft.checklist,
            mediaDecisions: draft.mediaDecisions,
            selections: draft.selections
        )
        let isSide = usesSideInspector && showsInspector

        return VStack(spacing: 8) {
            if isChoiceMode, let choiceGroup = item.primaryChoiceGroup {
                let picked = selectedChoiceOption(in: choiceGroup)
                let nonChoiceBlockers = blockers.filter { !$0.contains(choiceGroup.title) }
                if !nonChoiceBlockers.isEmpty, let first = nonChoiceBlockers.first {
                    Label(first, systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
                choicePrimaryButton(
                    item: item,
                    picked: picked,
                    isReady: picked != nil && blockers.isEmpty,
                    isSide: isSide
                )

                HStack(spacing: isSide ? 8 : 10) {
                    Button { showsRevise = true } label: {
                        Text("모두 별로 · 수정 요청")
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)

                    Button { send(item, .hold, note: draft.note) } label: {
                        Text("보류")
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }
                .disabled(sending)
            } else {
                if !blockers.isEmpty, let first = blockers.first {
                    Label(first, systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
                HStack(spacing: isSide ? 8 : 10) {
                    Button { send(item, .hold, note: draft.note) } label: {
                        Text("보류")
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button { showsRevise = true } label: {
                        Text("수정 요청")
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button { send(item, .approve, note: draft.note) } label: {
                        Text("승인")
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!blockers.isEmpty)
                }
                .controlSize(isSide ? .regular : .large)
                .disabled(sending)
            }
        }
        .frame(maxWidth: isSide ? .infinity : 740)
        .padding(.horizontal)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(.regularMaterial)
        .overlay(alignment: .top) { Divider() }
        .overlay(alignment: .top) { if sending { ProgressView().offset(y: -18) } }
    }

    @ViewBuilder
    private func choicePrimaryButton(
        item: ReviewItem,
        picked: ReviewOption?,
        isReady: Bool,
        isSide: Bool
    ) -> some View {
        let title = picked.map { String(localized: "‘\($0.label)’ 채택") } ?? String(localized: "후보를 먼저 골라주세요")
        if isReady {
            Button {
                send(item, .approve, note: draft.note)
            } label: {
                Text(title)
                    .font(isSide ? .subheadline.weight(.semibold) : .headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(isSide ? .regular : .large)
            .disabled(sending)
        } else {
            Button {} label: {
                Text(title)
                    .font(isSide ? .subheadline.weight(.semibold) : .headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(isSide ? .regular : .large)
            .disabled(true)
        }
    }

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
}

/// 검토 링크 카드: `https://`는 임시 웹 미리보기와 함께, `http://`·커스텀 앱 딥 링크(`앱스킴://…`)는 웹 뷰 없이 열기·복사·공유·주소 구성 분해로 보여 준다.
struct ReviewLinkCard: View {
    let raw: String
    let url: URL
    let extraBlockedHosts: [String]

    @Environment(\.openURL) private var openURL
    @State private var openFailed = false
    @State private var copied = false

    private var isHTTPS: Bool { ReviewRules.isHTTPSReviewURL(raw) }
    private var isWeb: Bool { ReviewRules.isWebReviewURL(raw) }
    private var components: URLComponents? { URLComponents(url: url, resolvingAgainstBaseURL: false) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if isHTTPS {
                ReviewExternalWebView(url: url, extraBlockedHosts: extraBlockedHosts)
                    .frame(height: 360)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                Label(isWeb ? "외부 웹 주소" : "앱 딥 링크", systemImage: isWeb ? "safari" : "arrow.up.forward.app")
                    .font(.headline)
                Text(raw)
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            HStack(spacing: 10) {
                Button {
                    openFailed = false
                    openURL(url) { accepted in openFailed = !accepted }
                } label: {
                    Label(isWeb ? "Safari에서 열기" : "앱에서 열기", systemImage: isWeb ? "safari" : "arrow.up.forward.app")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                ShareLink(item: url) {
                    Label("공유", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    UIPasteboard.general.string = raw
                    copied = true
                } label: {
                    Label(copied ? "복사함" : "주소 복사", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if openFailed {
                Label("이 주소를 열 수 있는 앱이 없습니다. 그 스킴을 쓰는 앱이 설치돼 있는지 확인하세요.", systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }

            if let components {
                let parts: [(String, String?)] = [
                    (String(localized: "스킴"), components.scheme),
                    (String(localized: "호스트"), components.host),
                    (String(localized: "포트"), components.port.map(String.init)),
                    (String(localized: "경로"), components.path.isEmpty ? nil : components.path),
                    (String(localized: "프래그먼트"), components.fragment),
                ].filter { $0.1?.isEmpty == false }
                let queryItems = components.queryItems ?? []
                if !parts.isEmpty || !queryItems.isEmpty {
                    DisclosureGroup("주소 구성") {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(parts, id: \.0) { label, value in
                                LabeledContent(label) {
                                    Text(value ?? "")
                                        .font(.caption.monospaced())
                                        .textSelection(.enabled)
                                }
                            }
                            ForEach(Array(queryItems.enumerated()), id: \.offset) { _, item in
                                LabeledContent("?\(item.name)") {
                                    Text(item.value ?? String(localized: "(값 없음)"))
                                        .font(.caption.monospaced())
                                        .textSelection(.enabled)
                                }
                            }
                        }
                        .font(.caption)
                        .padding(.top, 4)
                    }
                    .font(.caption)
                }
            }
        }
        .padding(isHTTPS ? 0 : 12)
        .background(isHTTPS ? Color.clear : Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }
}
