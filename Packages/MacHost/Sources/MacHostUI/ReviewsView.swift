import AppKit
import MacHostKit
import RDModels
import SwiftUI

/// 봇이 올린 검토 요청과 iPhone에서 받은 답(docs/protocol-addenda.md U). 답은 iPhone에서만 정한다.
struct ReviewsView: View {
    @Environment(HostModel.self) private var model
    @State private var selection: String?
    @State private var showsClosed = false
    @State private var actionError: String?

    private var desk: ReviewDesk { model.reviewDesk }
    private var open: [StoredReview] { desk.reviews.filter { $0.item.state.isOpen }.sorted { ReviewItem.inboxOrder($0.item, $1.item) } }
    private var closed: [StoredReview] { desk.reviews.filter { !$0.item.state.isOpen }.sorted { ReviewItem.inboxOrder($0.item, $1.item) } }

    var body: some View {
        Group {
            if desk.reviews.isEmpty {
                ContentUnavailableView {
                    Label("검토 요청 없음", systemImage: "checkmark.seal")
                } description: {
                    Text("에이전트가 rd review나 MCP remotedebug_review_request로 초안을 올리면 여기와 iPhone의 검토 탭에 보입니다. 답은 iPhone에서 정합니다.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    list.frame(minWidth: 260, idealWidth: 320)
                    detail.frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .navigationTitle("검토")
        .alert("검토 요청을 처리하지 못했습니다", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
    }

    private var list: some View {
        List(selection: $selection) {
            Section("검수 대기") {
                if open.isEmpty { Text("대기 중인 검토가 없습니다.").foregroundStyle(.secondary) }
                ForEach(open) { row($0).tag($0.id) }
            }
            if !closed.isEmpty {
                Section(isExpanded: $showsClosed) {
                    ForEach(closed) { row($0).tag($0.id) }
                } header: {
                    Text("완료된 항목 \(closed.count)개")
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func row(_ stored: StoredReview) -> some View {
        VStack(alignment: .leading, spacing: 2) {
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
        parts.append(String(localized: "첨부 \(String(item.media.count))개"))
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var detail: some View {
        if let id = selection, let stored = desk.reviews.first(where: { $0.id == id }) {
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
                    media(stored)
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
            Text(verbatim: stored.id + (stored.item.itemId.map { " · " + $0 } ?? "")).font(.caption.monospaced()).foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }

    private func media(_ stored: StoredReview) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("첨부").font(.headline)
            if stored.item.media.isEmpty { Text("첨부 없음").foregroundStyle(.secondary) }
            ForEach(stored.item.media) { media in
                HStack {
                    Image(systemName: Self.symbol(media.kind))
                    Text(media.displayName)
                    if media.role == .thumbnail { Text("썸네일").font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: media.size, countStyle: .file)).foregroundStyle(.secondary).monospacedDigit()
                }
                .help(stored.mediaSources[media.id] ?? media.name)
            }
        }
    }

    static func symbol(_ kind: ReviewMediaKind) -> String {
        switch kind {
        case .video: "film"
        case .image: "photo"
        case .subtitle: "captions.bubble"
        }
    }

    @ViewBuilder private func answer(_ stored: StoredReview) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("답").font(.headline)
            if let decision = stored.item.decision {
                decisionRow(decision)
            } else {
                Text("iPhone의 답을 기다립니다.").foregroundStyle(.secondary)
            }
            if !stored.item.history.isEmpty {
                DisclosureGroup("이전 답 \(stored.item.history.count)개") {
                    ForEach(Array(stored.item.history.enumerated()), id: \.offset) { _, decision in decisionRow(decision) }
                }
            }
        }
    }

    private func decisionRow(_ decision: ReviewDecision) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(ReviewText.decision(decision.decision)) · 수정본 \(String(decision.revision)) · \(decision.deviceName)")
            if !decision.note.isEmpty { Text(decision.note).foregroundStyle(.secondary).textSelection(.enabled) }
            if let date = decision.decidedAtDate { Text(date, format: .dateTime).font(.caption).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder private func delivery(_ stored: StoredReview) -> some View {
        if stored.callbackUrl != nil || stored.decisionFile != nil {
            VStack(alignment: .leading, spacing: 4) {
                Text("봇에 전달").font(.headline)
                if let url = stored.callbackUrl {
                    Text(verbatim: url).font(.caption.monospaced()).textSelection(.enabled)
                    if stored.item.decision != nil, let delivery = stored.item.delivery {
                        Text(ReviewText.delivery(delivery)).foregroundStyle(delivery.state == .failed ? .red : .secondary)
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
            if stored.callbackUrl != nil && stored.item.decision != nil {
                Button("다시 전달") {
                    do throws(ReviewDeskFailure) { try desk.redeliver(stored.id) } catch { actionError = error.message }
                }
            }
            if stored.item.state != .withdrawn {
                Button("철회", role: .destructive) {
                    Task {
                        do throws(ReviewDeskFailure) { try await desk.withdraw(stored.id) } catch { actionError = error.message }
                    }
                }
                .help("iPhone 목록에서 빼고 답을 받지 않습니다.")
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
