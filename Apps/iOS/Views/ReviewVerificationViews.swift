import Foundation
import PhoneClientKit
import RDModels
import SwiftUI

/// iOS 검토 화면의 체크리스트·후보 선택·코멘트·부분 판정 편집 상태와 자동 초안 저장.
@MainActor
@Observable
final class iOSReviewDraftState {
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
    var isFullScreenGallery = false
    var handoffMediaID: String?
    var handoffTime: TimeInterval?
    var handoffWasPlaying = false

    var pendingSeekMediaID: String?
    var pendingSeekTime: Double?
    var pendingJumpMediaID: String?
    var pendingJumpPage: Int?
    var pendingHighlightMediaID: String?
    var pendingHighlightLine: Int?

    var isAnnotationSheetShown = false
    var draftAnnotationAnchor: ReviewAnchor = .general()
    var draftAnnotationMediaID: String?
    var draftAnnotationBody = ""

    var isDirty = false
    var isSavingDraft = false
    var draftStatus: String?
    var hasConflict = false
    @ObservationIgnored private var autosaveTask: Task<Void, Never>?

    func sync(with item: ReviewItem, force: Bool = false) {
        let switched = (reviewID != item.id || revision != item.revision)
        guard force || switched || (!isDirty && (item.draft?.version ?? 0) > baseVersion) else { return }
        autosaveTask?.cancel()
        reviewID = item.id
        revision = item.revision
        if switched {
            selectedMediaID = item.inspectableMedia.first?.id
            selectedRevision = nil
            loopPlaybackOverride = nil
            isMediaCurrentlyPlaying = false
            shouldAutoplayOnMediaSwitch = false
            isFullScreenGallery = false
            handoffMediaID = nil
            handoffTime = nil
            handoffWasPlaying = false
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

    func checklistState(for id: String) -> ReviewChecklistState {
        checklist.first(where: { $0.id == id })?.state ?? .unchecked
    }

    func setChecklistState(_ state: ReviewChecklistState, for id: String, schedule: () -> Void) {
        if let idx = checklist.firstIndex(where: { $0.id == id }) {
            checklist[idx].state = state
        } else {
            checklist.append(ReviewChecklistResult(id: id, state: state))
        }
        schedule()
    }

    func toggleOption(_ optionID: String, in group: ReviewOptionGroup, schedule: () -> Void) {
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
        schedule()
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

    func setMediaVerdict(_ verdict: ReviewDecisionKind?, for mediaID: String, schedule: () -> Void) {
        mediaDecisions.removeAll { $0.mediaId == mediaID }
        if let verdict {
            mediaDecisions.append(ReviewMediaDecision(mediaId: mediaID, verdict: verdict))
        }
        schedule()
    }

    func beginAnnotation(mediaId: String?, anchor: ReviewAnchor) {
        draftAnnotationMediaID = mediaId
        draftAnnotationAnchor = anchor
        draftAnnotationBody = ""
        isAnnotationSheetShown = true
    }

    func commitAnnotation(author: String, schedule: () -> Void) {
        let trimmed = draftAnnotationBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        annotations.append(ReviewAnnotation(
            id: "ann_\(UUID().uuidString.prefix(8))",
            mediaId: draftAnnotationMediaID,
            anchor: draftAnnotationAnchor,
            body: trimmed,
            createdAt: RDTimestamp.string(Date()),
            authorDevice: author,
            revision: revision
        ))
        draftAnnotationBody = ""
        isAnnotationSheetShown = false
        schedule()
    }

    func jump(to ann: ReviewAnnotation) {
        if let mid = ann.mediaId { selectedMediaID = mid }
        switch ann.anchor.kind {
        case .timecode:
            pendingSeekMediaID = ann.mediaId
            pendingSeekTime = ann.anchor.seconds
        case .page:
            pendingJumpMediaID = ann.mediaId
            pendingJumpPage = ann.anchor.page
        case .line:
            pendingHighlightMediaID = ann.mediaId
            pendingHighlightLine = ann.anchor.lineStart
        case .point, .media, .general:
            break
        }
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

    func scheduleAutosave(item: ReviewItem, model: ClientModel) {
        guard item.state.isOpen else { return }
        isDirty = true
        autosaveTask?.cancel()
        autosaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard let self, !Task.isCancelled else { return }
            await self.flushNow(item: item, model: model)
        }
    }

    func flushNow(item: ReviewItem, model: ClientModel) async {
        guard item.state.isOpen, reviewID == item.id else { return }
        autosaveTask?.cancel()
        isSavingDraft = true
        defer { isSavingDraft = false }
        let outcome = await model.saveReviewDraft(item, request: makeDraftRequest())
        switch outcome {
        case .saved(let updated):
            if let v = updated.draft?.version {
                baseVersion = v
                draftStatus = String(localized: "초안 저장됨 v\(String(v))")
            }
            isDirty = false
            hasConflict = false
        case .queued:
            draftStatus = String(localized: "오프라인 초안 저장됨")
        case .conflict(let latest):
            hasConflict = true
            draftStatus = String(localized: "다른 기기에서 초안이 먼저 바뀌었습니다.")
            if let latest { sync(with: latest, force: true) }
        case .changed, .closed:
            hasConflict = false
        case .notPaired:
            draftStatus = String(localized: "페어링 상태를 확인하세요.")
        case .failed(let msg):
            draftStatus = msg
        }
    }
}

/// iOS 검토 상세의 체크리스트·후보 선택·코멘트·부분 판정 UI.
struct ReviewVerificationSections: View {
    let model: ClientModel
    let item: ReviewItem
    @Bindable var draft: iOSReviewDraftState
    var hidesPrimaryChoiceGroup: Bool = false

    @State private var showsPassedSystemChecks = false
    @State private var showsExtraHumanChecks = false
    @State private var showsMediaVerdicts = false
    @State private var showsAnnotations = false

    private var isEditable: Bool { item.state.isOpen }
    private var isChoiceMode: Bool { item.effectiveMode == .choice }

    private var visibleOptionGroups: [ReviewOptionGroup] {
        guard hidesPrimaryChoiceGroup, let primaryID = item.primaryChoiceGroup?.id else {
            return item.optionGroups
        }
        return item.optionGroups.filter { $0.id != primaryID }
    }

    private var nonOptionMedia: [ReviewMedia] {
        let bound = item.optionBoundMediaIDs
        return item.inspectableMedia.filter { !bound.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if !item.checklist.isEmpty { checklistSection }
            if !visibleOptionGroups.isEmpty { optionGroupsSection }
            if !isChoiceMode && nonOptionMedia.count > 1 { mediaVerdictsSection }
            annotationsSection
        }
        .onAppear {
            if !draft.annotations.isEmpty { showsAnnotations = true }
            if !draft.mediaDecisions.isEmpty { showsMediaVerdicts = true }
        }
        .sheet(isPresented: $draft.isAnnotationSheetShown) {
            NavigationStack {
                Form {
                    Section {
                        Text(anchorDescription(mediaId: draft.draftAnnotationMediaID, anchor: draft.draftAnnotationAnchor))
                            .font(.footnote)
                            .foregroundStyle(PhoneTheme.tint)
                        TextEditor(text: $draft.draftAnnotationBody)
                            .frame(minHeight: 120)
                    } header: {
                        Text("코멘트 내용")
                    }
                }
                .navigationTitle("세부 코멘트 추가")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("취소") { draft.isAnnotationSheetShown = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("추가") {
                            draft.commitAnnotation(author: model.deviceName) {
                                draft.scheduleAutosave(item: item, model: model)
                            }
                        }
                        .disabled(draft.draftAnnotationBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .presentationSizing(.form)
        }
    }

    @ViewBuilder
    private var checklistSection: some View {
        let human = item.humanChecklist
        let sysIssues = item.systemCheckIssues
        let sysPassed = item.systemChecklist.filter { $0.autoStatus != .fail && $0.autoStatus != .warn }

        VStack(alignment: .leading, spacing: 8) {
            if !human.isEmpty || !sysIssues.isEmpty {
                Text("검증 체크리스트").font(.headline)
            }
            if !sysIssues.isEmpty {
                ForEach(sysIssues) { entry in
                    systemCheckRow(entry)
                        .padding(10)
                        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }
            }
            if !human.isEmpty {
                if isChoiceMode {
                    DisclosureGroup("추가 확인 항목 (\(String(human.count))개)", isExpanded: $showsExtraHumanChecks) {
                        VStack(alignment: .leading, spacing: 8) {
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
                DisclosureGroup("자동 점검 통과 (\(String(sysPassed.count))개)", isExpanded: $showsPassedSystemChecks) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(sysPassed) { entry in
                            systemCheckRow(entry)
                        }
                    }
                    .padding(.top, 4)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    private func systemCheckRow(_ entry: ReviewChecklistItem) -> some View {
        HStack(alignment: .top, spacing: 8) {
            badge(for: entry)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title).font(.subheadline.weight(.medium))
                if let msg = entry.autoMessage {
                    Text(msg).font(.caption).foregroundStyle(autoColor(entry.autoStatus))
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func humanCheckCard(_ entry: ReviewChecklistItem) -> some View {
        let currentState = draft.checklistState(for: entry.id)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                badge(for: entry)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(entry.title).font(.subheadline.weight(.medium))
                        if entry.required {
                            Text("필수").font(.caption2.weight(.semibold)).foregroundStyle(.red)
                        }
                    }
                    if let detail = entry.detail {
                        Text(detail).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if isEditable {
                HStack(spacing: 8) {
                    checkToggleButton(title: "통과", target: .passed, current: currentState, color: .green, id: entry.id)
                    checkToggleButton(title: "실패", target: .failed, current: currentState, color: .red, id: entry.id)
                    Spacer()
                }
            }
        }
        .padding(10)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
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
            draft.setChecklistState(next, for: id) { draft.scheduleAutosave(item: item, model: model) }
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .foregroundStyle(active ? .white : .primary)
                .background(active ? color : Color.secondary.opacity(0.14), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var optionGroupsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("후보 선택").font(.headline)
            ForEach(visibleOptionGroups) { group in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(group.title).font(.subheadline.weight(.semibold))
                        if group.required { Text("필수").font(.caption2.weight(.semibold)).foregroundStyle(.red) }
                        Spacer()
                        Text("최대 \(String(group.maxSelections))개").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(group.options) { option in
                        let chosen = (draft.selections[group.id] ?? []).contains(option.id)
                        Button {
                            guard isEditable else { return }
                            draft.toggleOption(option.id, in: group) { draft.scheduleAutosave(item: item, model: model) }
                            if let mid = option.mediaId { draft.selectMedia(mid) }
                        } label: {
                            HStack {
                                Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(chosen ? PhoneTheme.tint : .secondary)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(option.label).font(.subheadline)
                                    if let desc = option.description {
                                        Text(desc).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                            }
                            .padding(8)
                            .background(chosen ? PhoneTheme.tint.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                        .disabled(!isEditable)
                    }
                }
                .padding(10)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private var mediaVerdictsSection: some View {
        DisclosureGroup("첨부별 부분 판정 (선택)", isExpanded: $showsMediaVerdicts) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(nonOptionMedia) { media in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(media.displayName).font(.subheadline).lineLimit(1)
                        Picker("판정", selection: Binding<ReviewDecisionKind?>(
                            get: { draft.mediaVerdict(for: media.id) },
                            set: { draft.setMediaVerdict($0, for: media.id) { draft.scheduleAutosave(item: item, model: model) } }
                        )) {
                            Text("미지정").tag(Optional<ReviewDecisionKind>.none)
                            Text("승인").tag(Optional(ReviewDecisionKind.approve))
                            Text("수정").tag(Optional(ReviewDecisionKind.revise))
                            Text("보류").tag(Optional(ReviewDecisionKind.hold))
                        }
                        .pickerStyle(.segmented)
                        .disabled(!isEditable)
                    }
                    .padding(8)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }
            }
            .padding(.top, 4)
        }
        .font(.subheadline)
    }

    @ViewBuilder
    private var annotationsSection: some View {
        if isChoiceMode {
            DisclosureGroup("세부 코멘트 (\(String(draft.annotations.count)))", isExpanded: $showsAnnotations) {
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
                    Text("세부 코멘트 (\(String(draft.annotations.count)))").font(.headline)
                }
                Spacer()
                if isEditable {
                    Button {
                        draft.beginAnnotation(mediaId: nil, anchor: .general())
                    } label: {
                        Label("추가", systemImage: "plus.circle")
                    }
                    .font(.subheadline)
                }
            }
            if draft.annotations.isEmpty {
                Text("영상 재생 중·이미지 좌표·문서 줄·PDF 쪽에서 바로 코멘트를 남길 수 있습니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(draft.annotations) { ann in
                HStack(alignment: .top, spacing: 8) {
                    Button {
                        draft.jump(to: ann)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(anchorDescription(mediaId: ann.mediaId, anchor: ann.anchor))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(PhoneTheme.tint)
                            Text(ann.body)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    if isEditable {
                        Button(role: .destructive) {
                            draft.annotations.removeAll { $0.id == ann.id }
                            draft.scheduleAutosave(item: item, model: model)
                        } label: {
                            Image(systemName: "trash").font(.caption)
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .padding(10)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    func anchorDescription(mediaId: String?, anchor: ReviewAnchor) -> String {
        let mediaName = mediaId.flatMap { id in item.media.first(where: { $0.id == id })?.displayName } ?? mediaId
        let loc: String = switch anchor.kind {
        case .general: String(localized: "전체")
        case .media: String(localized: "첨부 전체")
        case .timecode: String(localized: "시점 \(String(Int((anchor.seconds ?? 0).rounded())))초")
        case .line:
            if let s = anchor.lineStart, let e = anchor.lineEnd, e != s {
                String(localized: "\(String(s))~\(String(e))줄")
            } else {
                String(localized: "\(String(anchor.lineStart ?? 1))줄")
            }
        case .page: String(localized: "\(String(anchor.page ?? 1))쪽")
        case .point: String(format: "%.0f%%, %.0f%%", (anchor.x ?? 0) * 100, (anchor.y ?? 0) * 100)
        }
        return mediaName.map { "\($0) · \(loc)" } ?? loc
    }

    @ViewBuilder
    private func badge(for entry: ReviewChecklistItem) -> some View {
        if let auto = entry.autoStatus {
            let sym: String = switch auto {
            case .pass: "checkmark.seal.fill"
            case .fail: "xmark.octagon.fill"
            case .warn: "exclamationmark.triangle.fill"
            case .pending: "hourglass"
            }
            Image(systemName: sym).foregroundStyle(autoColor(auto))
        } else {
            let st = draft.checklistState(for: entry.id)
            let sym: String = switch st {
            case .passed: "checkmark.circle.fill"
            case .failed: "xmark.circle.fill"
            case .unchecked: "circle"
            }
            let color: Color = switch st {
            case .passed: .green
            case .failed: .red
            case .unchecked: .secondary
            }
            Image(systemName: sym).foregroundStyle(color)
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
