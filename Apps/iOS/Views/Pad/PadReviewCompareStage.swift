import AVFoundation
import PhoneClientKit
import RDModels
import SwiftUI
import UIKit

/// 여러 후보(동영상·이미지)를 iPad 무대에 나란히 띄워 동시에 재생·비교하고 원탭으로 채택하는 뷰.
struct PadReviewCompareStage: View {
    struct CandidateSlot: Identifiable {
        let option: ReviewOption?
        let media: ReviewMedia
        var id: String { media.id }
        var title: String { option?.label ?? media.displayName }
    }

    let model: ClientModel
    let item: ReviewItem
    let candidates: [CandidateSlot]
    let referenceMedia: [ReviewMedia]
    let choiceGroup: ReviewOptionGroup?
    let revision: Int?
    let stageHeight: CGFloat
    @Bindable var draft: iOSReviewDraftState
    @Bindable var share: ReviewShareCoordinator
    var playbackStore: ReviewPlaybackStore
    var zoomNamespace: Namespace.ID
    let onOpenSingle: (String) -> Void

    @State private var pinnedMediaIDs: [String] = []
    @State private var stageWidth: CGFloat = 0

    private var displayedSlots: [CandidateSlot] {
        guard candidates.count > 4 else { return candidates }
        let pinnedSet = Set(pinnedMediaIDs)
        let filtered = candidates.filter { pinnedSet.contains($0.id) }
        return filtered.isEmpty ? Array(candidates.prefix(3)) : filtered
    }

    private var displayedVideoSlots: [CandidateSlot] {
        displayedSlots.filter { $0.media.kind == .video }
    }

    private var displayedVideoIDs: [String] {
        displayedVideoSlots.map(\.id)
    }

    private var columnCount: Int {
        if displayedSlots.count == 3 && stageWidth >= 780 {
            return 3
        }
        return stageWidth >= 520 ? 2 : 1
    }

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 14, alignment: .top), count: columnCount)
    }

    private var mediaFrameHeight: CGFloat {
        let base: CGFloat = stageHeight > 0 ? stageHeight * 0.46 : 300
        return min(360, max(210, base))
    }

    private var effectiveLoopBinding: Bool {
        if let override = draft.loopPlaybackOverride { return override }
        if let first = displayedVideoSlots.first?.media {
            return draft.effectiveLooping(for: first)
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if candidates.count > 4 {
                pinSelectorBar
            }

            if !displayedVideoSlots.isEmpty {
                masterVideoBar
            }

            LazyVGrid(columns: columns, spacing: 14) {
                ForEach(displayedSlots) { slot in
                    PadCompareCandidateCard(
                        model: model,
                        item: item,
                        slot: slot,
                        choiceGroup: choiceGroup,
                        revision: revision,
                        frameHeight: mediaFrameHeight,
                        playbackStore: playbackStore,
                        zoomNamespace: zoomNamespace,
                        draft: draft,
                        share: share,
                        onOpenSingle: { onOpenSingle(slot.media.id) }
                    )
                }
            }

            if !referenceMedia.isEmpty {
                referenceStrip
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { stageWidth = $0 }
        .onAppear { syncSlots() }
        .onChange(of: candidates.map(\.id)) { _, _ in syncSlots() }
        .onChange(of: pinnedMediaIDs) { _, _ in syncAudioAndPlaybacks() }
    }

    // MARK: - 4개 초과 후보 핀 선택 스트립

    private var pinSelectorBar: some View {
        PadSurfaceCard(padding: 12, cornerRadius: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("비교 슬롯 (최대 3개)", systemImage: "rectangle.split.3x1")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(String(displayedSlots.count))/\(String(candidates.count))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(candidates) { slot in
                            let pinned = pinnedMediaIDs.contains(slot.id)
                            let picked = isPicked(slot)
                            Button {
                                togglePin(slot.id)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: picked ? "checkmark.circle.fill" : (pinned ? "pin.fill" : "pin"))
                                        .foregroundStyle(picked ? .green : (pinned ? PhoneTheme.tint : .secondary))
                                    Text(slot.title)
                                        .lineLimit(1)
                                }
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    pinned ? PhoneTheme.tint.opacity(0.16) : Color.secondary.opacity(0.10),
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule().strokeBorder(picked ? Color.green.opacity(0.75) : (pinned ? PhoneTheme.tint : .clear), lineWidth: 1.5)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
    }

    // MARK: - 동기화 동영상 컨트롤 바

    private var masterVideoBar: some View {
        let videoIDs = displayedVideoIDs
        let playing = playbackStore.anyPlaying(for: videoIDs)
        let activeAudioSlot = displayedVideoSlots.first { $0.id == playbackStore.activeAudioMediaID }

        return PadSurfaceCard(padding: 12, cornerRadius: 12) {
            HStack(spacing: 10) {
                Button {
                    playbackStore.togglePlayAll(for: videoIDs)
                } label: {
                    Label(playing ? "모두 일시 정지" : "모두 재생", systemImage: playing ? "pause.fill" : "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button {
                    playbackStore.restartAll(for: videoIDs)
                } label: {
                    Label("처음부터", systemImage: "backward.end.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    let next = !effectiveLoopBinding
                    draft.loopPlaybackOverride = next
                    playbackStore.setLoopAll(next)
                } label: {
                    Label("반복", systemImage: "repeat")
                }
                .buttonStyle(.bordered)
                .tint(effectiveLoopBinding ? PhoneTheme.tint : .secondary)
                .controlSize(.small)

                Spacer(minLength: 8)

                if let activeAudioSlot {
                    PadStatusPill(
                        text: String(localized: "소리: \(activeAudioSlot.title)"),
                        systemImage: "speaker.wave.2.fill",
                        color: PhoneTheme.tint
                    )
                } else {
                    PadStatusPill("모두 음소거", systemImage: "speaker.slash.fill", color: .secondary)
                }
            }
        }
    }

    // MARK: - 참고 첨부 스트립

    private var referenceStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("참고 자료", systemImage: "doc.on.doc")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(referenceMedia) { media in
                        Button {
                            onOpenSingle(media.id)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: ReviewWords.symbol(media.kind))
                                Text(media.displayName)
                            }
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color.secondary.opacity(0.10), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
    }

    // MARK: - 상태 동기화

    private func isPicked(_ slot: CandidateSlot) -> Bool {
        guard let choiceGroup, let option = slot.option else { return false }
        return (draft.selections[choiceGroup.id] ?? []).contains(option.id)
    }

    private func togglePin(_ id: String) {
        if let idx = pinnedMediaIDs.firstIndex(of: id) {
            guard pinnedMediaIDs.count > 2 else { return }
            pinnedMediaIDs.remove(at: idx)
        } else {
            if pinnedMediaIDs.count >= 3 {
                pinnedMediaIDs.removeFirst()
            }
            pinnedMediaIDs.append(id)
        }
    }

    private func syncSlots() {
        let valid = Set(candidates.map(\.id))
        pinnedMediaIDs = pinnedMediaIDs.filter { valid.contains($0) }
        if pinnedMediaIDs.isEmpty {
            pinnedMediaIDs = Array(candidates.prefix(3).map(\.id))
        }
        syncAudioAndPlaybacks()
    }

    private func syncAudioAndPlaybacks() {
        guard !draft.isFullScreenGallery else { return }
        playbackStore.setInlineCompare(visibleIDs: displayedVideoIDs)
    }
}

// MARK: - 후보 카드 1개

private struct PadCompareCandidateCard: View {
    let model: ClientModel
    let item: ReviewItem
    let slot: PadReviewCompareStage.CandidateSlot
    let choiceGroup: ReviewOptionGroup?
    let revision: Int?
    let frameHeight: CGFloat
    var playbackStore: ReviewPlaybackStore
    var zoomNamespace: Namespace.ID
    @Bindable var draft: iOSReviewDraftState
    @Bindable var share: ReviewShareCoordinator
    let onOpenSingle: () -> Void

    private var media: ReviewMedia { slot.media }
    private var session: ReviewPlaybackStore.Session { playbackStore.session(for: media.id) }
    private var playback: MediaPlayback { session.playback }
    private var saveState: ReviewMediaState? { model.reviewMediaState(for: item, media: media, revision: revision) }
    private var taskKey: String { "\(item.id)-\(media.id)-\(media.sha256)-\(revision ?? item.revision)" }
    private var apiRevision: Int? { (revision == nil || revision == item.revision) ? nil : revision }

    private var isPicked: Bool {
        guard let choiceGroup, let option = slot.option else { return false }
        return (draft.selections[choiceGroup.id] ?? []).contains(option.id)
    }

    private var isSaved: Bool {
        if media.kind == .video && playback.source == .local { return true }
        if case .ready = saveState { return true }
        return false
    }

    private var isAudioActive: Bool {
        playbackStore.activeAudioMediaID == media.id
    }

    var body: some View {
        PadSurfaceCard(
            padding: 12,
            cornerRadius: 14,
            accentBorder: isPicked ? Color(red: 0.09, green: 0.48, blue: 0.22) : nil,
            borderWidth: 2,
            tintFill: isPicked ? Color.green.opacity(0.08) : nil
        ) {
            VStack(alignment: .leading, spacing: 10) {
                cardHeader
                mediaStage
                cardFooter
            }
        }
        .contextMenu {
            Button {
                Task {
                    await share.shareSingle(
                        model: model,
                        item: item,
                        media: media,
                        revision: revision,
                        anchor: .detailToolbar
                    )
                }
            } label: {
                Label("공유", systemImage: "square.and.arrow.up")
            }
            Button {
                Task {
                    await share.saveToFiles(model: model, item: item, media: media, revision: revision)
                }
            } label: {
                Label("파일 탭에 보관", systemImage: "folder.badge.plus")
            }
            if media.kind != .webBundle {
                Button {
                    Task {
                        await share.openQuickLook(model: model, item: item, media: media, revision: revision)
                    }
                } label: {
                    Label("빠른 보기", systemImage: "eye")
                }
            }
            Button {
                onOpenSingle()
            } label: {
                Label("단독으로 보기", systemImage: "rectangle")
            }
        }
        .task(id: taskKey) {
            await prepareMedia()
        }
        .onChange(of: saveState) { _, next in
            guard case .ready(let url) = next else { return }
            if media.kind == .video {
                playbackStore.handleSavedURL(url, for: media.id, targetKey: taskKey)
            }
        }
    }

    private var cardHeader: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(slot.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                if let desc = slot.option?.description, !desc.isEmpty {
                    Text(desc)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if isPicked {
                PadStatusPill("선택됨", systemImage: "checkmark.circle.fill", color: Color(red: 0.09, green: 0.48, blue: 0.22), prominent: true)
            }
            if media.kind == .video {
                Button {
                    playbackStore.toggleAudio(for: media.id)
                } label: {
                    Image(systemName: isAudioActive ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isAudioActive ? PhoneTheme.tint : .secondary)
                        .frame(width: 30, height: 30)
                        .background(isAudioActive ? PhoneTheme.tint.opacity(0.14) : Color.secondary.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isAudioActive ? Text("음소거") : Text("이 후보 소리 켜기"))
            }
            Button {
                openFullscreen()
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 30)
                    .background(Color.secondary.opacity(0.12), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("전체 화면으로 확대")
        }
    }

    @ViewBuilder
    private var mediaStage: some View {
        ZStack {
            Color.black.opacity(media.kind == .video ? 1 : 0.06)

            if media.kind == .video {
                if let failure = playback.failure {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(failure)
                            .font(.caption)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                        Button("다시 시도") {
                            Task { await prepareMedia(force: true) }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(12)
                } else if let player = playback.player {
                    AVPlayerLayerView(player: player)
                        .contentShape(Rectangle())
                        .onTapGesture { playback.togglePlay() }
                } else {
                    ProgressView().tint(.white)
                }
            } else {
                if case .ready(let url) = saveState {
                    PreviewImage(url: url, maxPixels: 1400) { preview in
                        Image(uiImage: preview.image)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) { openFullscreen() }
                    }
                } else if case .failed(let msg) = saveState {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding()
                } else {
                    ProgressView()
                }
            }
        }
        .overlay(alignment: .topLeading) {
            if media.kind == .video {
                MediaStreamQualityBadge(playback: playback, source: isSaved ? .local : .streaming, style: .overlay)
                    .padding(8)
            }
        }
        .overlay(alignment: .bottom) {
            if media.kind == .video && playback.failure == nil {
                VStack(spacing: 6) {
                    let activeCue = WebVTT.active(session.cues, at: playback.current).map(\.text).joined(separator: "\n")
                    if !activeCue.isEmpty {
                        Text(activeCue)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
                    }
                    HStack {
                        Button {
                            playback.togglePlay()
                        } label: {
                            Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 28, height: 28)
                                .background(.black.opacity(0.55), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(playback.player == nil)

                        Spacer()

                        Text(verbatim: "\(MediaTransportControls.label(playback.current)) / \(playback.duration.map(MediaTransportControls.label) ?? "--:--")")
                            .font(.caption2.monospacedDigit())
                            .lineLimit(1)
                            .fixedSize()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.black.opacity(0.55), in: Capsule())
                    }
                }
                .padding(8)
            }
        }
        .frame(height: frameHeight)
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .matchedTransitionSource(id: media.id, in: zoomNamespace)
    }

    @ViewBuilder
    private var cardFooter: some View {
        HStack(spacing: 8) {
            if item.state.isOpen, let choiceGroup, let option = slot.option {
                Button {
                    draft.selectMedia(media.id)
                    draft.toggleOption(option.id, in: choiceGroup) {
                        draft.scheduleAutosave(item: item, model: model)
                    }
                } label: {
                    Label(
                        isPicked ? "선택된 후보" : "이 후보 선택",
                        systemImage: isPicked ? "checkmark.circle.fill" : "circle"
                    )
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(isPicked ? Color(red: 0.09, green: 0.48, blue: 0.22) : PhoneTheme.pillFill)
                .controlSize(.regular)
            } else {
                Button {
                    onOpenSingle()
                } label: {
                    Label("단독으로 보기", systemImage: "rectangle")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private func openFullscreen() {
        draft.selectMedia(media.id)
        playbackStore.enterFullScreen(mediaID: media.id)
        draft.isFullScreenGallery = true
    }

    private func prepareMedia(force: Bool = false) async {
        if media.kind == .video {
            let currentSession = session
            playbackStore.prepare(
                session: currentSession,
                targetKey: taskKey,
                localURL: model.cachedReviewMediaURL(for: item, media: media, revision: revision),
                looping: draft.effectiveLooping(for: media),
                onToggleLoop: { enabled in
                    draft.loopPlaybackOverride = enabled
                    playbackStore.setLoopAll(enabled)
                },
                force: force,
                adaptiveVideo: MediaPlayback.AdaptiveReviewContext(model: model, reviewID: item.id, revision: apiRevision, media: media)
            ) {
                let target = MediaStreamTarget.reviewMedia(reviewID: item.id, revision: apiRevision, media: media)
                return MediaStreamLoader.make(model: model, target: target)
            }
            guard currentSession.subtitlesKey != taskKey else { return }
            if let subtitle = item.subtitles(for: media).first {
                await model.loadReviewMedia(item, subtitle, revision: revision)
                if case .ready(let url) = model.reviewMediaState(for: item, media: subtitle, revision: revision) {
                    currentSession.cues = (try? WebVTT.parse(String(contentsOf: url, encoding: .utf8))) ?? []
                }
            }
            if !Task.isCancelled { currentSession.subtitlesKey = taskKey }
        } else {
            await model.loadReviewMedia(item, media, revision: revision)
        }
    }
}
