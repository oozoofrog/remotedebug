import Foundation
import MacHostKit
import RDModels
import SwiftUI

/// 현재 선택된 검토 항목의 편집 중 초안·비교·점프 상태를 인스펙터와 캔버스 사이에 공유한다.
@MainActor
@Observable
final class ReviewDraftEditor {
    var reviewID: String?
    var revision = 1
    var baseVersion = 0
    var note = ""
    var checklist: [ReviewChecklistResult] = []
    var annotations: [ReviewAnnotation] = []
    var mediaDecisions: [ReviewMediaDecision] = []
    var selections: [String: [String]] = [:]

    var selectedMediaID: String?
    var selectedRevision: Int?
    var loopPlaybackOverride: Bool?
    var isMediaCurrentlyPlaying = false
    var shouldAutoplayOnMediaSwitch = false
    var isGalleryPresented = false
    var pendingSeekMediaID: String?
    var pendingSeekTime: Double?
    var pendingJumpMediaID: String?
    var pendingJumpPage: Int?
    var pendingHighlightMediaID: String?
    var pendingHighlightLine: Int?

    var draftAnnotationAnchor: ReviewAnchor = .general()
    var draftAnnotationMediaID: String?
    var draftAnnotationBody = ""

    var isDirty = false
    var isSavingDraft = false
    var isSubmittingDecision = false
    var draftStatus: String?
    var hasConflict = false
    @ObservationIgnored private var autosaveTask: Task<Void, Never>?

    func sync(with stored: StoredReview, force: Bool = false) {
        let item = stored.item
        let switchedReview = (reviewID != item.id || revision != item.revision)
        guard force || switchedReview || (!isDirty && (item.draft?.version ?? 0) > baseVersion) else {
            return
        }
        autosaveTask?.cancel()
        reviewID = item.id
        revision = item.revision
        if switchedReview {
            selectedMediaID = item.inspectableMedia.first?.id
            selectedRevision = nil
            loopPlaybackOverride = nil
            isMediaCurrentlyPlaying = false
            shouldAutoplayOnMediaSwitch = false
            isGalleryPresented = false
            draftAnnotationAnchor = .general()
            draftAnnotationMediaID = nil
            draftAnnotationBody = ""
        }
        if let draft = item.draft, draft.revision == item.revision {
            baseVersion = draft.version
            note = draft.note
            checklist = draft.checklist
            annotations = draft.annotations
            mediaDecisions = draft.mediaDecisions
            selections = draft.selections
        } else if let decision = item.decision, decision.revision == item.revision {
            baseVersion = 0
            note = decision.note
            checklist = decision.checklist ?? []
            annotations = decision.annotations ?? []
            mediaDecisions = decision.mediaDecisions ?? []
            selections = decision.selections ?? [:]
        } else {
            baseVersion = 0
            note = ""
            checklist = []
            annotations = []
            mediaDecisions = []
            selections = [:]
        }
        isDirty = false
        hasConflict = false
        draftStatus = nil
    }

    func beginAnnotation(mediaId: String?, anchor: ReviewAnchor) {
        draftAnnotationMediaID = mediaId
        draftAnnotationAnchor = anchor
    }

    func commitAnnotation(author: String = "Mac", scheduleSave: @escaping () -> Void) {
        let trimmed = draftAnnotationBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let entry = ReviewAnnotation(
            id: "ann_\(UUID().uuidString.prefix(8))",
            mediaId: draftAnnotationMediaID,
            anchor: draftAnnotationAnchor,
            body: trimmed,
            createdAt: RDTimestamp.string(Date()),
            authorDevice: author,
            revision: revision
        )
        annotations.append(entry)
        draftAnnotationBody = ""
        draftAnnotationAnchor = .general()
        draftAnnotationMediaID = nil
        scheduleSave()
    }

    func jump(to annotation: ReviewAnnotation) {
        if let mid = annotation.mediaId {
            selectedMediaID = mid
        }
        switch annotation.anchor.kind {
        case .timecode:
            pendingSeekMediaID = annotation.mediaId
            pendingSeekTime = annotation.anchor.seconds
        case .page:
            pendingJumpMediaID = annotation.mediaId
            pendingJumpPage = annotation.anchor.page
        case .line:
            pendingHighlightMediaID = annotation.mediaId
            pendingHighlightLine = annotation.anchor.lineStart
        case .point, .media, .general:
            break
        }
    }

    func checklistState(for id: String) -> ReviewChecklistState {
        checklist.first(where: { $0.id == id })?.state ?? .unchecked
    }

    func setChecklistState(_ state: ReviewChecklistState, for id: String, scheduleSave: @escaping () -> Void) {
        if let idx = checklist.firstIndex(where: { $0.id == id }) {
            checklist[idx].state = state
        } else {
            checklist.append(ReviewChecklistResult(id: id, state: state))
        }
        scheduleSave()
    }

    func toggleOption(_ optionID: String, in group: ReviewOptionGroup, scheduleSave: @escaping () -> Void) {
        var current = selections[group.id] ?? []
        if group.maxSelections <= 1 {
            current = current.contains(optionID) ? [] : [optionID]
        } else if let idx = current.firstIndex(of: optionID) {
            current.remove(at: idx)
        } else if current.count < group.maxSelections {
            current.append(optionID)
        }
        if current.isEmpty {
            selections.removeValue(forKey: group.id)
        } else {
            selections[group.id] = current
        }
        scheduleSave()
    }

    /// 15초 이하 짧은 클립은 기본 무한 반복 재생을 켜고, 사용자가 토글한 경우 그 선택을 우선한다.
    func effectiveLooping(for media: ReviewMedia) -> Bool {
        loopPlaybackOverride ?? ((media.durationSeconds ?? .infinity) <= 15)
    }

    /// 현재 재생 중이었다면 다른 후보·첨부로 옮겨도 자연스럽게 재생을 이어 간다.
    func selectMedia(_ mediaID: String) {
        guard selectedMediaID != mediaID else { return }
        shouldAutoplayOnMediaSwitch = isMediaCurrentlyPlaying
        selectedMediaID = mediaID
    }

    func mediaVerdict(for mediaID: String) -> ReviewDecisionKind? {
        mediaDecisions.first(where: { $0.mediaId == mediaID })?.verdict
    }

    func setMediaVerdict(_ verdict: ReviewDecisionKind?, for mediaID: String, scheduleSave: @escaping () -> Void) {
        mediaDecisions.removeAll { $0.mediaId == mediaID }
        if let verdict {
            mediaDecisions.append(ReviewMediaDecision(mediaId: mediaID, verdict: verdict))
        }
        scheduleSave()
    }

    func makeDraftRequest() -> ReviewDraftRequest {
        ReviewDraftRequest(
            revision: revision,
            baseVersion: baseVersion,
            note: note,
            checklist: checklist,
            annotations: annotations,
            mediaDecisions: mediaDecisions,
            selections: selections
        )
    }

    func scheduleAutosave(for stored: StoredReview, desk: ReviewDesk) {
        guard stored.item.state.isOpen else { return }
        isDirty = true
        autosaveTask?.cancel()
        autosaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard let self, !Task.isCancelled else { return }
            await self.flushDraftNow(for: stored, desk: desk)
        }
    }

    func flushDraftNow(for stored: StoredReview, desk: ReviewDesk) async {
        guard stored.item.state.isOpen, reviewID == stored.id else { return }
        autosaveTask?.cancel()
        isSavingDraft = true
        defer { isSavingDraft = false }
        do throws(ReviewDeskFailure) {
            let updated = try await desk.saveDraftLocally(id: stored.id, request: makeDraftRequest())
            if let v = updated.item.draft?.version {
                baseVersion = v
                draftStatus = "초안 저장됨 v\(v)"
            }
            isDirty = false
            hasConflict = false
        } catch {
            if error.code == "draft_conflict" {
                hasConflict = true
                draftStatus = error.message
            } else {
                draftStatus = error.message
            }
        }
    }
}

/// Mac 우측 검증 인스펙터: 체크리스트, A/B 선택, 코멘트, 첨부별 판정, 최종 결정.
struct ReviewInspectorView: View {
    let stored: StoredReview
    @Bindable var editor: ReviewDraftEditor
    var onError: (String) -> Void

    @Environment(HostModel.self) private var model
    @State private var showsPassedSystemChecks = false
    @State private var showsExtraHumanChecks = false
    @State private var showsMediaVerdicts = false
    @State private var showsAnnotations = false

    private var desk: ReviewDesk { model.reviewDesk }
    private var isEditable: Bool { stored.item.state.isOpen }
    private var isChoiceMode: Bool { stored.item.effectiveMode == .choice }

    private var nonOptionMedia: [ReviewMedia] {
        let bound = stored.item.optionBoundMediaIDs
        return stored.item.inspectableMedia.filter { !bound.contains($0.id) }
    }

    private func selectedChoiceOption(in group: ReviewOptionGroup) -> ReviewOption? {
        guard let selectedID = editor.selections[group.id]?.first else { return nil }
        return group.options.first { $0.id == selectedID }
    }

    private var approvalBlockers: [String] {
        ReviewRules.approvalBlockers(
            for: stored.item,
            checklist: editor.checklist,
            mediaDecisions: editor.mediaDecisions,
            selections: editor.selections
        )
    }

    private var canRevise: Bool {
        ReviewRules.canRevise(
            note: editor.note,
            annotations: editor.annotations,
            checklist: editor.checklist,
            mediaDecisions: editor.mediaDecisions,
            item: stored.item
        )
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if isChoiceMode {
                    optionGroupsSection
                    decisionSection
                    checklistSection
                    annotationsSection
                } else {
                    checklistSection
                    optionGroupsSection
                    mediaVerdictsSection
                    annotationsSection
                    decisionSection
                }
            }
            .padding(14)
        }
        .onAppear {
            if !editor.annotations.isEmpty { showsAnnotations = true }
            if !editor.mediaDecisions.isEmpty { showsMediaVerdicts = true }
        }
    }

    @ViewBuilder
    private var checklistSection: some View {
        let human = stored.item.humanChecklist
        let sysIssues = stored.item.systemCheckIssues
        let sysPassed = stored.item.systemChecklist.filter { $0.autoStatus != .fail && $0.autoStatus != .warn }

        if !human.isEmpty || !sysIssues.isEmpty || !sysPassed.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                if !human.isEmpty || !sysIssues.isEmpty {
                    Text("검증 체크리스트").font(.headline)
                }
                ForEach(sysIssues) { check in
                    systemCheckRow(check)
                        .padding(8)
                        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }
                if !human.isEmpty {
                    if isChoiceMode {
                        DisclosureGroup("추가 확인 항목 (\(human.count)개)", isExpanded: $showsExtraHumanChecks) {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(human) { humanCheckCard($0) }
                            }
                            .padding(.top, 4)
                        }
                        .font(.subheadline)
                    } else {
                        ForEach(human) { humanCheckCard($0) }
                    }
                }
                if !sysPassed.isEmpty {
                    DisclosureGroup("자동 점검 통과 (\(sysPassed.count)개)", isExpanded: $showsPassedSystemChecks) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(sysPassed) { check in
                                systemCheckRow(check)
                            }
                        }
                        .padding(.top, 4)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func systemCheckRow(_ check: ReviewChecklistItem) -> some View {
        HStack(alignment: .top, spacing: 6) {
            statusBadge(for: check)
            VStack(alignment: .leading, spacing: 2) {
                Text(check.title).font(.subheadline.weight(.medium))
                if let msg = check.autoMessage {
                    Text(msg).font(.caption).foregroundStyle(autoColor(check.autoStatus))
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func humanCheckCard(_ check: ReviewChecklistItem) -> some View {
        let currentState = editor.checklistState(for: check.id)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                statusBadge(for: check)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(check.title).font(.subheadline.weight(.medium))
                        if check.required {
                            Text("필수")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.red)
                        }
                    }
                    if let detail = check.detail {
                        Text(detail).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            if isEditable {
                HStack(spacing: 6) {
                    checkToggleButton(title: "통과", target: .passed, current: currentState, color: .green, id: check.id)
                    checkToggleButton(title: "실패", target: .failed, current: currentState, color: .red, id: check.id)
                    Spacer()
                }
            }
        }
        .padding(8)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
    }

    private func checkToggleButton(
        title: LocalizedStringKey,
        target: ReviewChecklistState,
        current: ReviewChecklistState,
        color: Color,
        id: String
    ) -> some View {
        let active = current == target
        return Button {
            let next: ReviewChecklistState = active ? .unchecked : target
            editor.setChecklistState(next, for: id) { editor.scheduleAutosave(for: stored, desk: desk) }
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .foregroundStyle(active ? .white : .primary)
                .background(active ? color : Color.secondary.opacity(0.16), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var optionGroupsSection: some View {
        if !stored.item.optionGroups.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("후보 선택").font(.headline)
                ForEach(stored.item.optionGroups) { group in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(group.title).font(.subheadline.weight(.semibold))
                            if group.required && !isChoiceMode { Text("필수").font(.caption2.weight(.semibold)).foregroundStyle(.red) }
                            Spacer()
                            if group.maxSelections > 1 {
                                Text("최대 \(group.maxSelections)개").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        ForEach(group.options) { option in
                            let chosen = (editor.selections[group.id] ?? []).contains(option.id)
                            Button {
                                if let mid = option.mediaId {
                                    editor.selectMedia(mid)
                                }
                                guard isEditable else { return }
                                editor.toggleOption(option.id, in: group) {
                                    editor.scheduleAutosave(for: stored, desk: desk)
                                }
                            } label: {
                                HStack {
                                    Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(chosen ? .green : .secondary)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(option.label).font(.subheadline.weight(chosen ? .semibold : .regular))
                                        if let desc = option.description {
                                            Text(desc).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                }
                                .padding(8)
                                .background(chosen ? Color.green.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .strokeBorder(chosen ? Color.green.opacity(0.6) : .clear, lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(8)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    @ViewBuilder
    private var mediaVerdictsSection: some View {
        if !isChoiceMode && nonOptionMedia.count > 1 {
            DisclosureGroup("첨부별 부분 판정 (선택)", isExpanded: $showsMediaVerdicts) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(nonOptionMedia) { media in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(media.displayName).font(.subheadline).lineLimit(1)
                            Picker("판정", selection: Binding<ReviewDecisionKind?>(
                                get: { editor.mediaVerdict(for: media.id) },
                                set: { editor.setMediaVerdict($0, for: media.id) { editor.scheduleAutosave(for: stored, desk: desk) } }
                            )) {
                                Text("미지정").tag(Optional<ReviewDecisionKind>.none)
                                Text("승인").tag(Optional(ReviewDecisionKind.approve))
                                Text("수정").tag(Optional(ReviewDecisionKind.revise))
                                Text("보류").tag(Optional(ReviewDecisionKind.hold))
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .disabled(!isEditable)
                        }
                        .padding(6)
                        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(.top, 4)
            }
            .font(.subheadline)
        }
    }

    @ViewBuilder
    private var annotationsSection: some View {
        if isChoiceMode {
            DisclosureGroup("세부 코멘트 (\(editor.annotations.count))", isExpanded: $showsAnnotations) {
                annotationsContent
                    .padding(.top, 4)
            }
            .font(.subheadline)
        } else {
            annotationsContent
        }
    }

    private var annotationsContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if !isChoiceMode {
                    Text("세부 코멘트 (\(editor.annotations.count))").font(.headline)
                }
                Spacer()
                if editor.draftAnnotationAnchor.kind != .general || editor.draftAnnotationMediaID != nil {
                    Button("위치 초기화") {
                        editor.beginAnnotation(mediaId: nil, anchor: .general())
                    }
                    .font(.caption)
                }
            }

            if isEditable {
                VStack(alignment: .leading, spacing: 6) {
                    Text(anchorSummary(mediaId: editor.draftAnnotationMediaID, anchor: editor.draftAnnotationAnchor))
                        .font(.caption)
                        .foregroundStyle(RDTheme.tint)
                    TextField("지적·피드백 내용", text: $editor.draftAnnotationBody, axis: .vertical)
                        .lineLimit(2...4)
                        .textFieldStyle(.roundedBorder)
                    Button("코멘트 추가") {
                        editor.commitAnnotation {
                            editor.scheduleAutosave(for: stored, desk: desk)
                        }
                    }
                    .disabled(editor.draftAnnotationBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(8)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
            }

            ForEach(editor.annotations) { ann in
                HStack(alignment: .top, spacing: 6) {
                    Button {
                        editor.jump(to: ann)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(anchorSummary(mediaId: ann.mediaId, anchor: ann.anchor))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(RDTheme.tint)
                            Text(ann.body)
                                .font(.subheadline)
                                .multilineTextAlignment(.leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    if isEditable {
                        Button(role: .destructive) {
                            editor.annotations.removeAll { $0.id == ann.id }
                            editor.scheduleAutosave(for: stored, desk: desk)
                        } label: {
                            Image(systemName: "xmark.circle")
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .padding(8)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private var decisionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(isChoiceMode ? "최종 결정" : "검토 의견 및 결정").font(.headline)
                Spacer()
                if editor.isSavingDraft {
                    ProgressView().controlSize(.mini)
                } else if let draftStatus = editor.draftStatus {
                    Text(draftStatus).font(.caption2).foregroundStyle(editor.hasConflict ? .red : .secondary)
                }
            }

            if editor.hasConflict {
                Button("최신 초안 다시 불러오기") {
                    editor.sync(with: stored, force: true)
                }
                .font(.caption)
            }

            TextField(
                isChoiceMode ? "메모 남기기(선택)" : "전체 메모(수정 요청 시 세부 코멘트가 없으면 필수)",
                text: Binding(
                    get: { editor.note },
                    set: {
                        editor.note = $0
                        editor.scheduleAutosave(for: stored, desk: desk)
                    }
                ),
                axis: .vertical
            )
            .lineLimit(isChoiceMode ? 1...3 : 3...6)
            .textFieldStyle(.roundedBorder)
            .disabled(!isEditable)

            if isChoiceMode && isEditable {
                HStack(spacing: 6) {
                    ForEach(["모두 부자연스러움", "다시 만들어 주세요"], id: \.self) { phrase in
                        Button(phrase) {
                            editor.note = editor.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? phrase
                                : "\(editor.note)\n\(phrase)"
                            editor.scheduleAutosave(for: stored, desk: desk)
                        }
                        .controlSize(.small)
                    }
                }
            }

            if isEditable {
                if isChoiceMode, let choiceGroup = stored.item.primaryChoiceGroup {
                    let picked = selectedChoiceOption(in: choiceGroup)
                    let nonChoiceBlockers = approvalBlockers.filter { !$0.contains(choiceGroup.title) }
                    if !nonChoiceBlockers.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(nonChoiceBlockers, id: \.self) { blocker in
                                Label(blocker, systemImage: "exclamationmark.circle")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }
                        .padding(8)
                        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    }
                    Button {
                        Task { await submit(.approve) }
                    } label: {
                        Text(picked.map { "‘\($0.label)’ 채택" } ?? "후보를 먼저 골라주세요")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .controlSize(.large)
                    .disabled(picked == nil || !approvalBlockers.isEmpty || editor.isSubmittingDecision)

                    HStack(spacing: 8) {
                        Button {
                            Task { await submit(.revise) }
                        } label: {
                            Text("모두 별로 · 수정 요청")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(!canRevise || editor.isSubmittingDecision)

                        Button {
                            Task { await submit(.hold) }
                        } label: {
                            Text("보류")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(editor.isSubmittingDecision)
                    }
                } else {
                    if !approvalBlockers.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(approvalBlockers, id: \.self) { blocker in
                                Label(blocker, systemImage: "exclamationmark.circle")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }
                        .padding(8)
                        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    }

                    HStack(spacing: 8) {
                        Button {
                            Task { await submit(.approve) }
                        } label: {
                            Text("승인")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                        .disabled(!approvalBlockers.isEmpty || editor.isSubmittingDecision)

                        Button {
                            Task { await submit(.revise) }
                        } label: {
                            Text("수정 요청")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.blue)
                        .disabled(!canRevise || editor.isSubmittingDecision)

                        Button {
                            Task { await submit(.hold) }
                        } label: {
                            Text("보류")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(editor.isSubmittingDecision)
                    }
                }
            }
        }
    }

    private func submit(_ kind: ReviewDecisionKind) async {
        editor.isSubmittingDecision = true
        defer { editor.isSubmittingDecision = false }
        let req = ReviewDecisionRequest(
            decision: kind,
            note: editor.note.trimmingCharacters(in: .whitespacesAndNewlines),
            revision: stored.item.revision,
            decisionId: UUID().uuidString,
            via: .mac,
            checklist: editor.checklist,
            annotations: editor.annotations,
            mediaDecisions: editor.mediaDecisions,
            selections: editor.selections
        )
        do throws(ReviewDeskFailure) {
            let updated = try await desk.decideLocally(id: stored.id, request: req)
            editor.sync(with: updated, force: true)
        } catch {
            onError(error.message)
        }
    }

    private func anchorSummary(mediaId: String?, anchor: ReviewAnchor) -> String {
        let targetName = mediaId.flatMap { id in stored.item.media.first(where: { $0.id == id })?.displayName } ?? mediaId
        let loc: String = switch anchor.kind {
        case .general: "전체"
        case .media: "첨부 전체"
        case .timecode: "시점 \(Int((anchor.seconds ?? 0).rounded()))초"
        case .line:
            if let start = anchor.lineStart, let end = anchor.lineEnd, end != start {
                "\(start)~\(end)줄"
            } else {
                "\(anchor.lineStart ?? 1)줄"
            }
        case .page: "\(anchor.page ?? 1)쪽"
        case .point: String(format: "좌표 (%.0f%%, %.0f%%)", (anchor.x ?? 0) * 100, (anchor.y ?? 0) * 100)
        }
        return targetName.map { "\($0) · \(loc)" } ?? loc
    }

    @ViewBuilder
    private func statusBadge(for item: ReviewChecklistItem) -> some View {
        if let auto = item.autoStatus {
            let symbol: String = switch auto {
            case .pass: "checkmark.seal.fill"
            case .fail: "xmark.octagon.fill"
            case .warn: "exclamationmark.triangle.fill"
            case .pending: "hourglass"
            }
            Image(systemName: symbol).foregroundStyle(autoColor(auto))
        } else {
            let state = editor.checklistState(for: item.id)
            let symbol: String = switch state {
            case .passed: "checkmark.circle.fill"
            case .failed: "xmark.circle.fill"
            case .unchecked: "circle"
            }
            let color: Color = switch state {
            case .passed: .green
            case .failed: .red
            case .unchecked: .secondary
            }
            Image(systemName: symbol).foregroundStyle(color)
        }
    }

    private func autoColor(_ status: ReviewAutoCheckStatus?) -> Color {
        switch status {
        case .pass: .green
        case .fail: .red
        case .warn: .orange
        case .pending, nil: .secondary
        }
    }
}
