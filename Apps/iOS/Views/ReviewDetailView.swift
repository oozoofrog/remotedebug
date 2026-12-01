import PhoneClientKit
import RDModels
import SwiftUI

/// 검토 상세(docs/protocol-addenda.md U.10): 첨부 뷰어·체크리스트·A/B 선택·세부 코멘트·동기화 초안·최종 결정.
struct ReviewDetailView: View {
    let model: ClientModel
    let reviewID: String

    @State private var draft = iOSReviewDraftState()
    @State private var showsRevise = false
    @State private var sending = false
    @State private var notice: String?

    private var item: ReviewItem? { model.reviews.first { $0.id == reviewID } }

    private var inspectableMedia: [ReviewMedia] {
        guard let item else { return [] }
        if let rev = draft.selectedRevision, let snap = item.revisionSnapshot(rev) {
            return snap.media.filter { $0.kind != .subtitle }
        }
        return item.media.filter { $0.kind != .subtitle }
    }

    private var activeMedia: ReviewMedia? {
        if let id = draft.selectedMediaID, let found = inspectableMedia.first(where: { $0.id == id }) {
            return found
        }
        return inspectableMedia.first
    }

    var body: some View {
        Group {
            if let item {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        header(item)
                        mediaAndRevisionControls(item)

                        if let media = activeMedia {
                            ReviewMediaViewerSection(
                                model: model,
                                item: item,
                                media: media,
                                revision: draft.selectedRevision,
                                draft: draft
                            )
                        }
                        if let raw = item.reviewUrl, let url = URL(string: raw) {
                            externalLinkSection(url: url)
                        }

                        details(item)
                        ReviewVerificationSections(model: model, item: item, draft: draft)
                        noteAndDraftStatus(item)
                    }
                    .padding()
                }
                .safeAreaInset(edge: .bottom) {
                    if item.state.isOpen { actionBar(item) }
                }
                .sheet(isPresented: $showsRevise) { reviseSheet(item) }
                .onAppear { draft.sync(with: item) }
                .onChange(of: item) { _, next in
                    draft.sync(with: next)
                }
            } else {
                ContentUnavailableView("검토 항목이 없습니다", systemImage: "checkmark.seal",
                                       description: Text("봇이 철회했거나 목록에서 빠졌습니다. 목록을 새로 받으세요."))
            }
        }
        .navigationTitle(item?.title ?? String(localized: "검토"))
        .navigationBarTitleDisplayMode(.inline)
        .alert("검토", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(notice ?? "")
        }
    }

    private func header(_ item: ReviewItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.title).font(.title3.bold()).textSelection(.enabled)
            HStack(spacing: 6) {
                ReviewStateBadge(state: item.state)
                if item.revision > 1 { Text("수정본 \(String(item.revision))").font(.caption).foregroundStyle(.secondary) }
                if let bot = item.sourceBot { Text(bot).font(.caption).foregroundStyle(.secondary) }
                if let project = item.project { Text(project.name).font(.caption).foregroundStyle(.secondary) }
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
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(inspectableMedia) { media in
                                let selected = activeMedia?.id == media.id
                                Button {
                                    draft.selectedMediaID = media.id
                                } label: {
                                    Label(media.displayName, systemImage: ReviewWords.symbol(media.kind))
                                        .font(.caption.weight(.medium))
                                        .padding(.horizontal, 10).padding(.vertical, 6)
                                        .background(selected ? PhoneTheme.tint.opacity(0.18) : Color.secondary.opacity(0.12), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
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

    private func externalLinkSection(url: URL) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ReviewExternalWebView(url: url, extraBlockedHosts: model.host.map { [$0.fqdn] } ?? [])
                .frame(height: 360)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            Link(destination: url) { Label("Safari에서 열기", systemImage: "safari") }.font(.footnote)
        }
    }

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
                decisionRow(decision)
                if let delivery = item.delivery, let text = ReviewWords.delivery(delivery) {
                    Text(text).font(.footnote).foregroundStyle(delivery.state == .failed ? .orange : .secondary)
                }
            }
        }
        if !item.history.isEmpty {
            DisclosureGroup("이전 답 \(item.history.count)개") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(item.history.enumerated()), id: \.offset) { _, decision in decisionRow(decision) }
                }
            }
        }
    }

    private func noteAndDraftStatus(_ item: ReviewItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("전체 메모").font(.headline)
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
                .lineLimit(2...5)
                .textFieldStyle(.roundedBorder)
            } else if !draft.note.isEmpty {
                Text(draft.note).foregroundStyle(.secondary)
            }
        }
    }

    private func decisionRow(_ decision: ReviewDecision) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(ReviewWords.decision(decision.decision)) · 수정본 \(String(decision.revision)) · \(decision.deviceName)")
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
        let canDirectRevise = ReviewRules.canRevise(
            note: draft.note,
            annotations: draft.annotations,
            checklist: draft.checklist,
            mediaDecisions: draft.mediaDecisions,
            item: item
        )

        return VStack(spacing: 6) {
            if !blockers.isEmpty, let first = blockers.first {
                Label(first, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            }
            HStack(spacing: 10) {
                Button { send(item, .hold, note: draft.note) } label: { Text("보류").frame(maxWidth: .infinity) }
                    .buttonStyle(.bordered)
                Button { showsRevise = true } label: { Text("수정 요청").frame(maxWidth: .infinity) }
                    .buttonStyle(.bordered)
                Button { send(item, .approve, note: draft.note) } label: { Text("승인").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!blockers.isEmpty)
            }
            .controlSize(.large)
            .disabled(sending)
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { if sending { ProgressView().offset(y: -18) } }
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
                notice = String(localized: "Mac에 닿지 못해 이 iPhone에 두었습니다. Mac에 연결되면 다시 보냅니다.")
            case .changed:
                notice = String(localized: "새 수정본이 왔습니다. 다시 확인한 뒤 답하세요.")
            case .closed:
                notice = String(localized: "이미 승인했거나 수정을 요청한 검토입니다.")
            case .verificationIncomplete(let detail):
                notice = detail
            case .draftConflict:
                notice = String(localized: "초안이 다른 기기에서 변경되었습니다. 최신 내용을 확인하세요.")
            case .notPaired:
                notice = String(localized: "이 iPhone은 Mac의 허용 목록에 없습니다. 다시 페어링하세요.")
            case .failed(let message):
                notice = message
            }
        }
    }
}
