import PhoneClientKit
import RDModels
import SwiftUI
import UIKit

/// 검토 탭(docs/protocol-addenda.md U.10). 대기·보류는 위에 펼쳐 두고, 완료된 항목은 접어 둔다.
struct ReviewInboxScreen: View {
    let model: ClientModel
    /// 알림으로 연 검토 id. 상세를 띄우고 비운다.
    @Binding var openReview: String?
    @State private var path: [String] = []
    /// 넓은 화면(iPad)에서 오른쪽에 보이는 검토 id.
    @State private var selection: String?
    @State private var showsDone = false
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var openItems: [ReviewItem] { model.reviews.filter { $0.state.isOpen } }
    private var doneItems: [ReviewItem] { model.reviews.filter { !$0.state.isOpen && $0.state != .withdrawn } }
    /// 현재 연결된 Mac용이지만 목록에 없는 대기 답(아직 목록을 받지 못했거나 철회 직전).
    private var orphanQueued: [PendingReviewDecision] {
        model.activeHostPendingDecisions.filter { entry in !model.reviews.contains { $0.id == entry.reviewId } }
    }

    var body: some View {
        Group {
            if sizeClass == .regular {
                // iPad: 왼쪽 목록, 오른쪽 상세.
                NavigationSplitView {
                    List(selection: $selection) { listContent }
                        .listStyle(.sidebar)
                        .navigationTitle("검토")
                        .refreshable { await model.refreshReviews() }
                } detail: {
                    NavigationStack {
                        if let selection {
                            ReviewDetailView(model: model, reviewID: selection)
                                .id(selection)
                        } else {
                            ContentUnavailableView("검토 항목을 고르세요", systemImage: "checkmark.seal",
                                                   description: Text("왼쪽 목록에서 항목을 고르면 여기에 보입니다."))
                        }
                    }
                }
            } else {
                NavigationStack(path: $path) {
                    List { listContent }
                        .listStyle(.sidebar)
                        .navigationTitle("검토")
                        .navigationDestination(for: String.self) { id in
                            ReviewDetailView(model: model, reviewID: id)
                        }
                        .refreshable { await model.refreshReviews() }
                }
            }
        }
        .task {
            // 탭이 보이는 동안 대기 중인 검토·초안이 있으면 10초마다 새로 받는다.
            await model.refreshReviews()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                if !openItems.isEmpty || model.hasActiveHostPendingReviews {
                    await model.refreshReviews()
                }
            }
        }
        .onChange(of: openReview, initial: true) { _, id in
            guard let id else { return }
            openReview = nil
            path = [id]
            selection = id
        }
        .onChange(of: path) { _, newPath in
            guard sizeClass != .regular else { return }
            let target = newPath.last
            if selection != target { selection = target }
        }
        .onChange(of: selection) { _, newSelection in
            guard sizeClass == .regular else { return }
            let expected = newSelection.map { [$0] } ?? []
            if path != expected { path = expected }
        }
        .onChange(of: sizeClass) { _, newClass in
            // Slide Over·창 크기 변경으로 모양이 바뀌어도 보던 항목을 이어서 보인다.
            if newClass == .regular {
                selection = path.last
            } else {
                let expected = selection.map { [$0] } ?? []
                if path != expected { path = expected }
            }
        }
    }

    @ViewBuilder private var listContent: some View {
        if let error = model.reviewError {
            Section {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
        }
        Section {
            if openItems.isEmpty && orphanQueued.isEmpty {
                Text("검수할 항목이 없습니다.").foregroundStyle(.secondary)
            }
            ForEach(openItems) { item in
                NavigationLink(value: item.id) { ReviewRow(model: model, item: item) }
            }
            ForEach(orphanQueued) { entry in
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.title.isEmpty ? entry.reviewId : entry.title).lineLimit(1)
                    Label("전송 대기: \(ReviewWords.decision(entry.decision))", systemImage: "clock.arrow.circlepath")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        } header: {
            Text("검수 대기")
        }
        if !doneItems.isEmpty {
            Section(isExpanded: $showsDone) {
                ForEach(doneItems) { item in
                    NavigationLink(value: item.id) { ReviewRow(model: model, item: item) }
                }
            } header: {
                Text("완료된 항목 \(doneItems.count)개")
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
        let attachments = item.media.filter { $0.kind != .subtitle }.count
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
               case .ready(let url) = model.reviewMediaState(for: item, media: thumb),
               let image = UIImage(contentsOfFile: url.path) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                let firstKind = item.media.first(where: { $0.kind != .subtitle })?.kind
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
