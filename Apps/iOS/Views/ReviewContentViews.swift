import AVFoundation
import PDFKit
import PhoneClientKit
import QuickLook
import RDModels
import SwiftUI
import UIKit

/// 검토 첨부 리소스의 공유(Share Sheet)·파일 탭 보관·퀵뷰 상태.
@MainActor
@Observable
final class ReviewShareCoordinator {
    enum Anchor: Equatable {
        case detailToolbar
        case mediaFooter
        case gallery
    }

    struct ShareRequest: Equatable {
        let id = UUID()
        var items: [URL]
        var anchor: Anchor
    }

    var request: ShareRequest?
    var quickLookURL: URL?
    var activeOperation: String?
    var batchProgress: (completed: Int, total: Int)?
    var errorMessage: String?
    var toastMessage: String?
    private var toastTask: Task<Void, Never>?

    var isBusy: Bool { activeOperation != nil }

    func shareSingle(
        model: ClientModel,
        item: ReviewItem,
        media: ReviewMedia,
        revision: Int?,
        anchor: Anchor
    ) async {
        guard activeOperation == nil else { return }
        activeOperation = "single-\(media.id)"
        defer { activeOperation = nil }

        switch await model.prepareReviewMediaForShare(item, media, revision: revision) {
        case .success(let url):
            request = ShareRequest(items: [url], anchor: anchor)
        case .failure(.cancelled):
            break
        case .failure(.failed(let message)):
            errorMessage = message
        }
    }

    func shareAll(
        model: ClientModel,
        item: ReviewItem,
        mediaList: [ReviewMedia],
        revision: Int?,
        anchor: Anchor
    ) async {
        guard !mediaList.isEmpty, activeOperation == nil else { return }
        activeOperation = "all"
        batchProgress = (0, mediaList.count)
        defer {
            activeOperation = nil
            batchProgress = nil
        }

        let result = await model.prepareReviewResourcesForShare(
            item,
            mediaList: mediaList,
            revision: revision
        ) { [weak self] completed, total in
            self?.batchProgress = (completed, total)
        }

        if !result.urls.isEmpty {
            request = ShareRequest(items: result.urls, anchor: anchor)
            if !result.failed.isEmpty {
                showToast(String(localized: "\(String(result.urls.count))개 준비됨 · \(String(result.failed.count))개 실패"))
            }
        } else if let firstFailure = result.failed.first {
            errorMessage = firstFailure.message
        }
    }

    func saveToFiles(
        model: ClientModel,
        item: ReviewItem,
        media: ReviewMedia,
        revision: Int?
    ) async {
        guard activeOperation == nil else { return }
        activeOperation = "save-\(media.id)"
        defer { activeOperation = nil }

        switch await model.saveReviewMediaToFiles(item, media, revision: revision) {
        case .success(let saved):
            showToast(String(localized: "‘\(saved.name)’을(를) 파일 탭에 보관했습니다."))
        case .failure(.cancelled):
            break
        case .failure(.failed(let message)):
            errorMessage = message
        }
    }

    func openQuickLook(
        model: ClientModel,
        item: ReviewItem,
        media: ReviewMedia,
        revision: Int?
    ) async {
        if let staged = model.stagedReviewShareURL(for: item, media: media, revision: revision) {
            quickLookURL = staged
            return
        }
        guard activeOperation == nil else { return }
        activeOperation = "ql-\(media.id)"
        defer { activeOperation = nil }

        switch await model.prepareReviewMediaForShare(item, media, revision: revision) {
        case .success(let url):
            quickLookURL = url
        case .failure(.cancelled):
            break
        case .failure(.failed(let message)):
            errorMessage = message
        }
    }

    private func showToast(_ message: String) {
        toastTask?.cancel()
        toastMessage = message
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.8))
            guard !Task.isCancelled else { return }
            self?.toastMessage = nil
        }
    }
}

/// SwiftUI 버튼 위치에 `UIActivityViewController`를 iPad 팝오버 포함 안전하게 띄우는 앵커.
struct ActivityShareAnchor: UIViewControllerRepresentable {
    @Binding var request: ReviewShareCoordinator.ShareRequest?
    var anchor: ReviewShareCoordinator.Anchor

    func makeUIViewController(context: Context) -> AnchorViewController {
        let controller = AnchorViewController()
        controller.view.backgroundColor = .clear
        controller.view.isUserInteractionEnabled = false
        return controller
    }

    func updateUIViewController(_ uiViewController: AnchorViewController, context: Context) {
        guard let request, request.anchor == anchor, !request.items.isEmpty else { return }
        guard uiViewController.lastHandledRequestID != request.id,
              uiViewController.presentedActivity == nil else { return }

        uiViewController.lastHandledRequestID = request.id
        let items = request.items
        uiViewController.pendingPresentTask?.cancel()
        uiViewController.pendingPresentTask = Task { @MainActor [weak uiViewController] in
            if self.request?.id == request.id {
                self.request = nil
            }
            guard let host = uiViewController else { return }
            for _ in 0..<12 {
                let busy = host.presentedViewController != nil
                    || host.navigationController?.presentedViewController != nil
                    || host.transitionCoordinator != nil
                if !busy && host.view.window != nil { break }
                try? await Task.sleep(for: .milliseconds(50))
                if Task.isCancelled { return }
            }
            guard !Task.isCancelled,
                  host.view.window != nil,
                  host.presentedViewController == nil,
                  host.navigationController?.presentedViewController == nil,
                  host.presentedActivity == nil else { return }

            let activityVC = UIActivityViewController(activityItems: items, applicationActivities: nil)
            if let popover = activityVC.popoverPresentationController {
                popover.sourceView = host.view
                let bounds = host.view.bounds
                popover.sourceRect = bounds.isEmpty ? CGRect(x: 0, y: 0, width: 44, height: 44) : bounds
                popover.permittedArrowDirections = .any
            }
            activityVC.completionWithItemsHandler = { [weak host] _, _, _, _ in
                host?.presentedActivity = nil
            }
            host.presentedActivity = activityVC
            host.present(activityVC, animated: true)
        }
    }

    final class AnchorViewController: UIViewController {
        var lastHandledRequestID: UUID?
        weak var presentedActivity: UIActivityViewController?
        var pendingPresentTask: Task<Void, Never>?
    }
}

/// QuickLook 시트·저장 알림 배너·공유 오류 Alert를 공통 제공한다.
struct ReviewSharePresenter: ViewModifier {
    @Bindable var share: ReviewShareCoordinator

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let progress = share.batchProgress {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("첨부 준비 중 \(String(progress.completed))/\(String(progress.total))")
                            .font(.subheadline.weight(.medium))
                            .monospacedDigit()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
                    .padding(.top, 12)
                    .padding(.horizontal, 16)
                    .transition(.move(edge: .top).combined(with: .opacity))
                } else if let toast = share.toastMessage {
                    Label(toast, systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(.regularMaterial, in: Capsule())
                        .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
                        .padding(.top, 12)
                        .padding(.horizontal, 16)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .onTapGesture { share.toastMessage = nil }
                }
            }
            .animation(.easeInOut(duration: 0.2), value: share.toastMessage)
            .animation(.easeInOut(duration: 0.2), value: share.batchProgress?.completed)
            .sheet(isPresented: Binding(get: { share.quickLookURL != nil }, set: { if !$0 { share.quickLookURL = nil } })) {
                if let url = share.quickLookURL {
                    iOSQuickLookSheet(url: url)
                }
            }
            .alert(
                "공유",
                isPresented: Binding(get: { share.errorMessage != nil }, set: { if !$0 { share.errorMessage = nil } })
            ) {
                Button("확인", role: .cancel) {}
            } message: {
                Text(share.errorMessage ?? "")
            }
    }
}

/// iOS 검토 상세의 첨부 미디어 뷰어(동영상·오디오·이미지·PDF·텍스트/diff·웹 번들·일반 파일).
struct ReviewMediaViewerSection: View {
    let model: ClientModel
    let item: ReviewItem
    let media: ReviewMedia
    let revision: Int?
    @Bindable var draft: iOSReviewDraftState
    @Bindable var share: ReviewShareCoordinator
    var playbackStore: ReviewPlaybackStore
    var zoomNamespace: Namespace.ID? = nil
    var allowsFullScreen: Bool = true
    var preferredMediaHeight: CGFloat? = nil
    var showsInlineShareBar: Bool = true

    private var effectiveRevision: Int { revision ?? item.revision }
    private var mediaTaskID: String { "\(item.id)-\(media.id)-\(media.sha256)-\(effectiveRevision)" }

    private var metadataSummary: String {
        var parts: [String] = []
        if media.size > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: media.size, countStyle: .file))
        }
        if let dims = media.dimensions {
            parts.append("\(dims.width)×\(dims.height)")
        }
        if let duration = media.durationSeconds, duration > 0 {
            parts.append(WebVTT.format(duration))
        }
        if let pages = media.pageCount {
            parts.append(String(localized: "\(String(pages))쪽"))
        } else if let lines = media.lineCount {
            parts.append(String(localized: "\(String(lines))줄"))
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !isAvailableInSelectedRevision {
                ContentUnavailableView("이 수정본에는 파일이 보관되지 않았습니다", systemImage: "archivebox")
                    .frame(maxWidth: .infinity, minHeight: 180)
            } else {
                switch media.kind {
                case .video, .audio:
                    ReviewPlayableSection(
                        model: model,
                        item: item,
                        media: media,
                        revision: revision,
                        draft: draft,
                        playbackStore: playbackStore,
                        preferredHeight: preferredMediaHeight,
                        zoomNamespace: zoomNamespace
                    )
                case .image:
                    ReviewImageSection(
                        model: model,
                        item: item,
                        media: media,
                        revision: revision,
                        draft: draft,
                        preferredHeight: preferredMediaHeight,
                        zoomNamespace: zoomNamespace
                    )
                case .document where media.isPDF:
                    ReviewPDFSection(model: model, item: item, media: media, revision: revision, draft: draft, preferredHeight: preferredMediaHeight)
                case .document, .subtitle:
                    ReviewTextSection(model: model, item: item, media: media, revision: revision, draft: draft, preferredHeight: preferredMediaHeight)
                case .webBundle:
                    ReviewBundleSection(model: model, item: item, media: media, revision: revision, preferredHeight: preferredMediaHeight)
                case .file:
                    ReviewGenericFileSection(model: model, item: item, media: media, revision: revision)
                }
            }
            if isAvailableInSelectedRevision {
                let showsCommentButton = item.state.isOpen && item.effectiveMode != .choice
                if !metadataSummary.isEmpty || showsCommentButton {
                    HStack(spacing: 10) {
                        if !metadataSummary.isEmpty {
                            Text(metadataSummary)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        if showsCommentButton {
                            Button("이 첨부에 코멘트") {
                                draft.beginAnnotation(mediaId: media.id, anchor: .media())
                            }
                            .font(.caption)
                        }
                    }
                }
                if showsInlineShareBar {
                    ScrollView(.horizontal) {
                        HStack(spacing: 10) {
                            Button {
                                Task {
                                    await share.shareSingle(
                                        model: model,
                                        item: item,
                                        media: media,
                                        revision: revision,
                                        anchor: .mediaFooter
                                    )
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    if share.activeOperation == "single-\(media.id)" {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Image(systemName: "square.and.arrow.up")
                                    }
                                    Text("공유")
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(share.isBusy)
                            .background {
                                ActivityShareAnchor(request: $share.request, anchor: .mediaFooter)
                            }

                            Button {
                                Task {
                                    await share.saveToFiles(model: model, item: item, media: media, revision: revision)
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    if share.activeOperation == "save-\(media.id)" {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Image(systemName: "folder.badge.plus")
                                    }
                                    Text("파일 탭에 보관")
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(share.isBusy)

                            if media.kind != .webBundle && media.kind != .video && media.kind != .audio {
                                Button {
                                    Task {
                                        await share.openQuickLook(model: model, item: item, media: media, revision: revision)
                                    }
                                } label: {
                                    Label("빠른 보기", systemImage: "eye")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(share.isBusy)
                            }

                            if allowsFullScreen && item.inspectableMedia.count > 1
                                && media.kind != .video && media.kind != .image {
                                Button {
                                    draft.isFullScreenGallery = true
                                } label: {
                                    Label("전체 화면", systemImage: "arrow.up.left.and.arrow.down.right")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                }
            }
        }
        .id(mediaTaskID)
    }

    private var isAvailableInSelectedRevision: Bool {
        guard let rev = revision, rev != item.revision, let snap = item.revisionSnapshot(rev) else {
            return true
        }
        return snap.availableMediaIds.contains(media.id)
    }
}

// MARK: - 동영상 · 오디오

private struct ReviewPlayableSection: View {
    let model: ClientModel
    let item: ReviewItem
    let media: ReviewMedia
    let revision: Int?
    @Bindable var draft: iOSReviewDraftState
    var playbackStore: ReviewPlaybackStore
    var preferredHeight: CGFloat? = nil
    var zoomNamespace: Namespace.ID? = nil

    @Environment(\.horizontalSizeClass) private var sizeClass

    private var session: ReviewPlaybackStore.Session { playbackStore.session(for: media.id) }
    private var playback: MediaPlayback { session.playback }
    private var taskKey: String { "\(item.id)-\(media.id)-\(media.sha256)-\(revision ?? item.revision)" }
    private var current: TimeInterval { playback.current }
    private var saveState: ReviewMediaState? { model.reviewMediaState(for: item, media: media, revision: revision) }

    /// 이 iPhone에 저장된 파일로 재생 중이거나, 스트리밍하는 동안 저장을 마쳤다.
    private var isSaved: Bool {
        if playback.source == .local { return true }
        if case .ready = saveState { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if media.kind == .video {
                InlineVideoOverlayPlayer(
                    playback: playback,
                    source: isSaved ? .local : .streaming,
                    cues: session.cues,
                    showsCaptions: Binding(get: { session.showsCaptions }, set: { session.showsCaptions = $0 }),
                    isFullScreen: Binding(
                        get: { draft.isFullScreenGallery },
                        set: { opening in if opening { openGallery() } }
                    ),
                    fullScreenAccessibilityID: "review.video.fullscreen",
                    height: preferredHeight ?? MediaHeight.video.value(compact: 260, for: sizeClass),
                    zoomNamespace: zoomNamespace,
                    zoomSourceID: media.id,
                    retry: retry
                ) {
                    overlaySaveControl
                }
                if !isSaved, case .failed(let message) = saveState {
                    Text(message).font(.caption).foregroundStyle(.orange)
                }
            } else {
                sourceBar
                audioBox
            }
            if playback.player != nil, media.kind == .audio || (item.state.isOpen && item.effectiveMode != .choice) {
                HStack(spacing: 10) {
                    Text(WebVTT.format(current))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if media.kind == .audio {
                        Button {
                            playback.toggleLoop()
                        } label: {
                            Label("반복", systemImage: "repeat")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .foregroundStyle(playback.isLooping ? .white : .secondary)
                                .background(playback.isLooping ? PhoneTheme.pillFill : Color.secondary.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(playback.isLooping ? Text("켬") : Text("끔"))
                    }
                    Spacer()
                    if item.state.isOpen && item.effectiveMode != .choice {
                        Button("현재 시점에 코멘트") {
                            draft.beginAnnotation(mediaId: media.id, anchor: .timecode(current))
                        }
                        .font(.subheadline)
                    }
                }
            }
            if !session.cues.isEmpty {
                if media.kind == .audio {
                    Toggle("자막 겹쳐 보기", isOn: Binding(get: { session.showsCaptions }, set: { session.showsCaptions = $0 }))
                }
                DisclosureGroup("자막 \(String(session.cues.count))줄") {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(session.cues) { cue in
                            Button { playback.seek(to: cue.start) } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    Text("\(WebVTT.format(cue.start)) → \(WebVTT.format(cue.end))")
                                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    Text(cue.text).frame(maxWidth: .infinity, alignment: .leading)
                                        .fontWeight(cue.start <= current && current < cue.end ? .semibold : .regular)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            if let subtitleError = session.subtitleError { Text(subtitleError).font(.footnote).foregroundStyle(.orange) }
        }
        .task(id: taskKey) { await prepare() }
        .onChange(of: saveState) { _, state in
            // 저장을 마치면 같은 위치·재생 상태로 저장된 파일로 바꾸고 스트림과 VPN 임대를 놓는다.
            if case .ready(let url) = state {
                playbackStore.handleSavedURL(url, for: media.id, targetKey: taskKey)
            }
        }
        .onChange(of: draft.pendingSeekTime) { _, seek in
            applyPendingSeekIfNeeded(seek)
        }
    }

    private func openGallery() {
        playbackStore.enterFullScreen(mediaID: media.id)
        draft.isFullScreenGallery = true
    }

    /// 동영상 위의 저장 단추·진행. 저장했으면 보이지 않는다.
    @ViewBuilder
    private var overlaySaveControl: some View {
        if playback.player != nil, !isSaved {
            ReviewOverlaySaveControl(state: saveState, save: save)
        }
    }

    /// 오디오: 재생 출처(스트리밍·저장됨)와 저장 단추·진행.
    @ViewBuilder
    private var sourceBar: some View {
        if playback.player != nil {
            HStack(spacing: 8) {
                MediaSourceBadge(source: isSaved ? .local : .streaming)
                Spacer()
                if !isSaved {
                    switch saveState {
                    case .downloading(let received, let total):
                        ProgressView(value: Double(received), total: Double(max(total, 1)))
                            .frame(width: 80)
                        Text("저장 중 \(ByteCountFormatter.string(fromByteCount: received, countStyle: .file))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    case .failed:
                        Button("다시 저장", systemImage: "arrow.clockwise") { save() }
                            .font(.caption)
                    default:
                        Button("저장", systemImage: "arrow.down.circle") { save() }
                            .font(.caption)
                            .accessibilityHint(Text("이 첨부를 이 기기에 받아 SHA-256을 확인합니다."))
                    }
                }
            }
            if !isSaved, case .failed(let message) = saveState {
                Text(message).font(.caption).foregroundStyle(.orange)
            }
        }
    }

    /// 오디오 재생 단추·위치 막대와 겹쳐 보는 자막.
    private var audioBox: some View {
        ZStack(alignment: .bottom) {
            Color.secondary.opacity(0.08)
            if let failure = playback.failure {
                VStack(spacing: 8) {
                    Text(failure).font(.footnote).multilineTextAlignment(.center)
                    Button("다시 시도", action: retry).buttonStyle(.borderedProminent)
                }
                .padding()
                .frame(maxHeight: .infinity)
            } else if playback.player != nil {
                MediaTransportControls(playback: playback)
                    .padding(.horizontal, 12)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 10)
            } else {
                ProgressView().frame(maxHeight: .infinity)
            }
            if session.showsCaptions, playback.player != nil, playback.failure == nil {
                let text = WebVTT.active(session.cues, at: current).map(\.text).joined(separator: "\n")
                if !text.isEmpty {
                    Text(text)
                        .font(.callout.weight(.semibold)).foregroundStyle(.white).multilineTextAlignment(.center)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
                        .padding(.bottom, 70)
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(height: session.cues.isEmpty ? 90 : 140)
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func retry() {
        Task { await prepare(force: true) }
    }

    /// 저장된 파일이 있으면 그것을, 없으면 Mac에서 바로 스트리밍해 재생을 준비한다.
    /// 이미 준비된 세션이면 `AVPlayer`와 스트림 임대를 그대로 유지한다.
    private func prepare(force: Bool = false) async {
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
            force: force
        ) {
            let target = MediaStreamTarget.reviewMedia(reviewID: item.id, revision: apiRevision, media: media)
            return MediaStreamLoader.make(model: model, target: target)
        }
        if playbackStore.consumeAutoplayIfPending(for: media.id) {
            currentSession.playback.play()
        }
        applyPendingSeekIfNeeded(draft.pendingSeekTime)
        guard currentSession.subtitlesKey != taskKey else { return }
        currentSession.cues = []
        currentSession.subtitleError = nil
        if let subtitle = item.subtitles(for: media).first {
            await model.loadReviewMedia(item, subtitle, revision: revision)
            if case .ready(let url) = model.reviewMediaState(for: item, media: subtitle, revision: revision) {
                do { currentSession.cues = try WebVTT.parse(String(contentsOf: url, encoding: .utf8)) }
                catch { currentSession.subtitleError = String(localized: "자막을 읽지 못했습니다(WEBVTT 파일이 아닙니다).") }
            }
        }
        if !Task.isCancelled { currentSession.subtitlesKey = taskKey }
    }

    /// 최신 수정본이면 `nil`. `loadReviewMedia`가 API에 보내는 값과 같다.
    private var apiRevision: Int? {
        (revision == nil || revision == item.revision) ? nil : revision
    }

    private func applyPendingSeekIfNeeded(_ seek: TimeInterval?) {
        guard let seek, draft.pendingSeekMediaID == nil || draft.pendingSeekMediaID == media.id else { return }
        session.playback.seek(to: seek, precise: true)
        draft.pendingSeekTime = nil
        draft.pendingSeekMediaID = nil
    }

    /// 스트리밍은 그대로 두고 전체 파일을 받아 SHA-256을 확인한 뒤 캐시에 둔다.
    private func save() {
        Task { await model.loadReviewMedia(item, media, revision: revision) }
    }
}

/// 동영상 위에 놓는 저장 단추. 받는 중이면 진행 고리와 받은 크기, 실패하면 다시 저장.
private struct ReviewOverlaySaveControl: View {
    let state: ReviewMediaState?
    let save: () -> Void

    var body: some View {
        switch state {
        case .downloading(let received, let total):
            HStack(spacing: 6) {
                ZStack {
                    Circle().stroke(.white.opacity(0.3), lineWidth: 2.5)
                    Circle()
                        .trim(from: 0, to: min(1, Double(received) / Double(max(total, 1))))
                        .stroke(.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 18, height: 18)
                Text(ByteCountFormatter.string(fromByteCount: received, countStyle: .file))
                    .font(.caption2.monospacedDigit())
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .frame(minHeight: 44)
            .shadow(color: .black.opacity(0.5), radius: 2)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("저장 중 \(ByteCountFormatter.string(fromByteCount: received, countStyle: .file))"))
        case .failed:
            overlayButton(systemImage: "arrow.clockwise", label: "다시 저장")
        default:
            overlayButton(systemImage: "arrow.down.circle", label: "저장")
                .accessibilityHint(Text("이 첨부를 이 기기에 받아 SHA-256을 확인합니다."))
        }
    }

    private func overlayButton(systemImage: String, label: LocalizedStringKey) -> some View {
        Button(action: save) {
            Image(systemName: systemImage)
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.5), radius: 2)
        .accessibilityLabel(Text(label))
    }
}

// MARK: - 이미지 · 핀 · 비교

private struct ReviewImageSection: View {
    let model: ClientModel
    let item: ReviewItem
    let media: ReviewMedia
    let revision: Int?
    @Bindable var draft: iOSReviewDraftState
    var preferredHeight: CGFloat? = nil
    var zoomNamespace: Namespace.ID? = nil

    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var pinMode = false
    @State private var compareRevision: Int?

    private var pointAnnotations: [ReviewAnnotation] {
        draft.annotations.filter { $0.mediaId == media.id && $0.anchor.kind == .point }
    }

    private var comparableRevisions: [ReviewRevisionSnapshot] {
        item.revisions.filter { snap in
            snap.availableMediaIds.contains(media.id) && snap.media.contains { $0.id == media.id && $0.kind == .image }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if item.state.isOpen && item.effectiveMode != .choice {
                    Toggle(isOn: $pinMode) {
                        Label("좌표 코멘트 찍기", systemImage: "mappin.and.ellipse")
                    }
                    .toggleStyle(.button)
                    .font(.caption)
                }
                Spacer()
                if !comparableRevisions.isEmpty && revision == nil {
                    Picker("비교", selection: $compareRevision) {
                        Text("단독").tag(Optional<Int>.none)
                        ForEach(comparableRevisions) { snap in
                            Text("r\(snap.revision) 비교").tag(Optional(snap.revision))
                        }
                    }
                    .font(.caption)
                }
                Button { draft.isFullScreenGallery = true } label: {
                    Label("확대", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                .font(.caption)
            }

            if let rev = compareRevision, let oldMedia = item.revisionSnapshot(rev)?.media.first(where: { $0.id == media.id }) {
                HStack(spacing: 8) {
                    imageCard(title: "r\(rev)", target: oldMedia, targetRevision: rev, interactive: false)
                    imageCard(title: "현재", target: media, targetRevision: revision, interactive: true)
                }
            } else {
                imageCard(title: nil, target: media, targetRevision: revision, interactive: true)
            }
        }
    }

    private func imageCard(title: String?, target: ReviewMedia, targetRevision: Int?, interactive: Bool) -> some View {
        let taskKey = "\(item.id)-\(target.id)-\(target.sha256)-\(targetRevision ?? item.revision)"
        return VStack(spacing: 4) {
            if let title { Text(title).font(.caption).foregroundStyle(.secondary) }
            GeometryReader { geo in
                ZStack {
                    if let url = readyURL(target, rev: targetRevision), let img = UIImage(contentsOfFile: url.path) {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                            .frame(width: geo.size.width, height: geo.size.height)
                    } else if case .failed(let msg) = model.reviewMediaState(for: item, media: target, revision: targetRevision) {
                        Text(msg).font(.caption).foregroundStyle(.secondary).padding()
                    } else {
                        ProgressView()
                    }
                    if interactive {
                        ForEach(Array(pointAnnotations.enumerated()), id: \.element.id) { idx, ann in
                            if let nx = ann.anchor.x, let ny = ann.anchor.y {
                                Text("\(idx + 1)")
                                    .font(.caption2.bold())
                                    .foregroundStyle(.white)
                                    .padding(5)
                                    .background(PhoneTheme.tint, in: Circle())
                                    .position(x: nx * geo.size.width, y: ny * geo.size.height)
                            }
                        }
                        if pinMode {
                            Color.clear
                                .contentShape(Rectangle())
                                .gesture(DragGesture(minimumDistance: 0).onEnded { val in
                                    let x = min(max(val.location.x / max(1, geo.size.width), 0), 1)
                                    let y = min(max(val.location.y / max(1, geo.size.height), 0), 1)
                                    draft.beginAnnotation(mediaId: target.id, anchor: .point(x: x, y: y))
                                    pinMode = false
                                })
                        }
                    }
                }
            }
            .frame(height: preferredHeight ?? MediaHeight.image.value(compact: 260, for: sizeClass))
            .frame(maxWidth: .infinity)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .modifier(ZoomTransitionSourceModifier(id: interactive && compareRevision == nil ? target.id : nil, namespace: zoomNamespace))
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                guard interactive, !pinMode else { return }
                draft.isFullScreenGallery = true
            }
            .task(id: taskKey) { await model.loadReviewMedia(item, target, revision: targetRevision) }
        }
    }

    private func readyURL(_ m: ReviewMedia, rev: Int?) -> URL? {
        if case .ready(let url) = model.reviewMediaState(for: item, media: m, revision: rev) { return url }
        return nil
    }
}

private struct ZoomableImageView: View {
    let url: URL?
    var isActive: Bool = true
    var onZoomChanged: (Bool) -> Void = { _ in }
    var onSingleTap: () -> Void = {}

    @State private var scale: CGFloat = 1
    @State private var base: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var dragBase: CGSize = .zero

    private var panGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { val in
                guard scale > 1.01 else { return }
                offset = CGSize(width: dragBase.width + val.translation.width, height: dragBase.height + val.translation.height)
            }
            .onEnded { _ in dragBase = offset }
    }

    var body: some View {
        Group {
            if let url, let img = UIImage(contentsOfFile: url.path) {
                let imageView = Image(uiImage: img)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .offset(offset)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        let next: CGFloat = scale > 1.01 ? 1 : 2.5
                        withAnimation(.easeInOut(duration: 0.2)) {
                            scale = next
                            base = next
                            if next == 1 {
                                offset = .zero
                                dragBase = .zero
                            }
                        }
                    }
                    .onTapGesture {
                        onSingleTap()
                    }
                    .gesture(
                        MagnifyGesture()
                            .onChanged { scale = min(max(base * $0.magnification, 1), 6) }
                            .onEnded { _ in
                                base = scale
                                if scale <= 1.01 {
                                    scale = 1
                                    base = 1
                                    offset = .zero
                                    dragBase = .zero
                                }
                            }
                    )
                if scale > 1.01 {
                    imageView.gesture(panGesture)
                } else {
                    imageView
                }
            } else {
                ProgressView().tint(.white)
            }
        }
        .onChange(of: scale) { _, next in
            onZoomChanged(next > 1.01)
        }
        .onChange(of: isActive) { _, active in
            if !active {
                scale = 1
                base = 1
                offset = .zero
                dragBase = .zero
            }
        }
    }
}

// MARK: - PDF

private struct ReviewPDFSection: View {
    let model: ClientModel
    let item: ReviewItem
    let media: ReviewMedia
    let revision: Int?
    @Bindable var draft: iOSReviewDraftState
    var preferredHeight: CGFloat? = nil

    @State private var currentPage = 1
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var totalPages = 1
    private var taskKey: String { "\(item.id)-\(media.id)-\(media.sha256)-\(revision ?? item.revision)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if case .ready(let url) = model.reviewMediaState(for: item, media: media, revision: revision) {
                iOSPDFKitView(url: url, currentPage: $currentPage, totalPages: $totalPages, jumpPage: $draft.pendingJumpPage, mediaID: media.id, jumpMediaID: $draft.pendingJumpMediaID)
                    .frame(height: preferredHeight ?? MediaHeight.document.value(compact: 440, for: sizeClass))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                HStack {
                    Text("\(String(currentPage)) / \(String(max(1, totalPages)))쪽")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    if item.state.isOpen {
                        Button("현재 쪽(\(String(currentPage)))에 코멘트") {
                            draft.beginAnnotation(mediaId: media.id, anchor: .page(currentPage))
                        }
                        .font(.subheadline)
                    }
                }
            } else if case .failed(let msg) = model.reviewMediaState(for: item, media: media, revision: revision) {
                Label(msg, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else {
                ProgressView("PDF 불러오는 중…").frame(maxWidth: .infinity, minHeight: 200)
            }
        }
        .task(id: taskKey) { await model.loadReviewMedia(item, media, revision: revision) }
    }
}

private struct iOSPDFKitView: UIViewRepresentable {
    let url: URL
    @Binding var currentPage: Int
    @Binding var totalPages: Int
    @Binding var jumpPage: Int?
    let mediaID: String
    @Binding var jumpMediaID: String?

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        if let doc = PDFDocument(url: url) {
            view.document = doc
            let count = doc.pageCount
            Task { @MainActor in totalPages = max(1, count) }
        }
        context.coordinator.observe(view)
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        if view.document?.documentURL != url, let doc = PDFDocument(url: url) {
            view.document = doc
            let count = doc.pageCount
            Task { @MainActor in totalPages = max(1, count) }
        }
        if let jumpPage, (jumpMediaID == nil || jumpMediaID == mediaID),
           let doc = view.document, jumpPage >= 1, jumpPage <= doc.pageCount,
           let page = doc.page(at: jumpPage - 1) {
            view.go(to: page)
            Task { @MainActor in
                self.jumpPage = nil
                self.jumpMediaID = nil
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: iOSPDFKitView
        nonisolated(unsafe) private var token: (any NSObjectProtocol)?
        init(parent: iOSPDFKitView) { self.parent = parent }
        func observe(_ view: PDFView) {
            token = NotificationCenter.default.addObserver(forName: .PDFViewPageChanged, object: view, queue: .main) { [weak self, weak view] _ in
                MainActor.assumeIsolated {
                    guard let self, let view, let doc = view.document, let page = view.currentPage else { return }
                    let idx = doc.index(for: page)
                    if idx != NSNotFound { self.parent.currentPage = idx + 1 }
                }
            }
        }
        deinit {
            if let token { NotificationCenter.default.removeObserver(token) }
        }
    }
}

// MARK: - 텍스트 · 마크다운 · JSON · diff

private struct ReviewTextSection: View {
    let model: ClientModel
    let item: ReviewItem
    let media: ReviewMedia
    let revision: Int?
    @Bindable var draft: iOSReviewDraftState
    var preferredHeight: CGFloat? = nil

    @State private var text = ""
    @State private var diffLines: [ReviewDiffLine] = []
    @State private var compareRevision: Int?
    @State private var error: String?
    private var taskKey: String { "\(item.id)-\(media.id)-\(media.sha256)-\(revision ?? item.revision)" }

    private var diffableRevisions: [ReviewRevisionSnapshot] {
        item.revisions.filter { snap in
            snap.availableMediaIds.contains(media.id)
                && snap.media.contains { $0.id == media.id && $0.isTextDiffable }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !diffableRevisions.isEmpty && revision == nil {
                Picker("비교", selection: $compareRevision) {
                    Text("원문").tag(Optional<Int>.none)
                    ForEach(diffableRevisions) { snap in
                        Text("r\(snap.revision) 비교").tag(Optional(snap.revision))
                    }
                }
                .pickerStyle(.segmented)
            }

            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else if compareRevision != nil {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(diffLines) { line in
                            HStack(spacing: 6) {
                                Text(line.newLine.map(String.init) ?? line.oldLine.map(String.init) ?? "")
                                    .frame(width: 28, alignment: .trailing).foregroundStyle(.secondary)
                                Text(line.kind == .added ? "+" : line.kind == .removed ? "-" : " ")
                                    .foregroundStyle(line.kind == .added ? .green : line.kind == .removed ? .red : .secondary)
                                Text(line.text).textSelection(.enabled)
                                Spacer(minLength: 0)
                            }
                            .font(.system(.caption2, design: .monospaced))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(line.kind == .added ? Color.green.opacity(0.1) : line.kind == .removed ? Color.red.opacity(0.1) : .clear)
                        }
                    }
                }
                .frame(maxHeight: preferredHeight ?? 360)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            } else {
                let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
                                let lineNo = idx + 1
                                HStack(alignment: .top, spacing: 6) {
                                    Button {
                                        guard item.state.isOpen else { return }
                                        draft.beginAnnotation(mediaId: media.id, anchor: .line(lineNo))
                                    } label: {
                                        Text("\(lineNo)").frame(width: 30, alignment: .trailing).foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    Text(line).textSelection(.enabled)
                                    Spacer(minLength: 0)
                                }
                                .font(.system(.caption2, design: .monospaced))
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .id(lineNo)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .frame(maxHeight: preferredHeight ?? 360)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    .onChange(of: draft.pendingHighlightLine) { _, target in
                        guard let target, draft.pendingHighlightMediaID == nil || draft.pendingHighlightMediaID == media.id else { return }
                        withAnimation { proxy.scrollTo(target, anchor: .center) }
                        draft.pendingHighlightLine = nil
                        draft.pendingHighlightMediaID = nil
                    }
                }
            }
        }
        .task(id: taskKey) {
            error = nil
            compareRevision = nil
            do { text = try await model.loadTextContent(for: item, media: media, revision: revision) }
            catch { self.error = error.localizedDescription }
        }
        .task(id: compareRevision) {
            guard let rev = compareRevision,
                  let oldMedia = item.revisionSnapshot(rev)?.media.first(where: { $0.id == media.id }),
                  let oldText = try? await model.loadTextContent(for: item, media: oldMedia, revision: rev) else {
                diffLines = []
                return
            }
            let cur = text
            diffLines = await Task.detached { ReviewDiff.diff(old: oldText, new: cur) }.value
        }
    }
}

// MARK: - 웹 번들 · 일반 파일

private struct ReviewBundleSection: View {
    let model: ClientModel
    let item: ReviewItem
    let media: ReviewMedia
    let revision: Int?
    var preferredHeight: CGFloat? = nil

    @State private var resolved: (rootURL: URL, entryURL: URL)?
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var error: String?
    private var taskKey: String { "\(item.id)-\(media.id)-\(media.sha256)-\(revision ?? item.revision)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("격리 미리보기 · 로컬망 차단됨", systemImage: "lock.shield")
                .font(.caption)
                .foregroundStyle(PhoneTheme.tint)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else if let resolved {
                ReviewWebBundleView(
                    rootURL: resolved.rootURL,
                    entryURL: resolved.entryURL,
                    extraBlockedHosts: model.host.map { [$0.fqdn] } ?? []
                )
                .id(resolved.rootURL)
                .frame(height: preferredHeight ?? MediaHeight.document.value(compact: 440, for: sizeClass))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            } else {
                ProgressView("웹 번들 준비 중…").frame(maxWidth: .infinity, minHeight: 200)
            }
        }
        .task(id: taskKey) {
            error = nil
            resolved = nil
            do { resolved = try await model.prepareWebBundle(for: item, media: media, revision: revision) }
            catch { self.error = error.localizedDescription }
        }
    }
}

private struct ReviewGenericFileSection: View {
    let model: ClientModel
    let item: ReviewItem
    let media: ReviewMedia
    let revision: Int?
    private var taskKey: String { "\(item.id)-\(media.id)-\(media.sha256)-\(revision ?? item.revision)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "doc.fill").font(.title2).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(media.displayName).font(.subheadline.weight(.medium))
                    Text("\(ByteCountFormatter.string(fromByteCount: media.size, countStyle: .file)) · \(media.contentType)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if case .ready = model.reviewMediaState(for: item, media: media, revision: revision) {
                Label("미리보기 및 공유 준비됨", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if case .failed(let msg) = model.reviewMediaState(for: item, media: media, revision: revision) {
                Label(msg, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else {
                ProgressView("파일 받는 중…")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .task(id: taskKey) { await model.loadReviewMedia(item, media, revision: revision) }
    }
}

struct iOSQuickLookSheet: UIViewControllerRepresentable {
    let url: URL
    func makeCoordinator() -> Coordinator { Coordinator(url: url) }
    func makeUIViewController(context: Context) -> UINavigationController {
        let ql = QLPreviewController()
        ql.dataSource = context.coordinator
        return UINavigationController(rootViewController: ql)
    }
    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            url as NSURL
        }
    }
}

// MARK: - 전체 화면 좌우 스와이프 갤러리

/// 여러 검토 컨텐츠(동영상·이미지·오디오·문서·웹 번들)를 전체 화면에서 좌우 스와이프로 넘겨 보고 즉시 후보 선택·무한 반복 재생한다.
struct ReviewFullScreenGallery: View {
    let model: ClientModel
    let item: ReviewItem
    let mediaList: [ReviewMedia]
    let revision: Int?
    @Bindable var draft: iOSReviewDraftState
    var playbackStore: ReviewPlaybackStore
    var usesZoomTransition: Bool = false
    let onClose: () -> Void

    @State private var currentMediaID: String
    @State private var hud = VideoOverlayHUDState()
    @State private var orientationToken: UUID?
    @State private var isZoomedImage = false
    @State private var share = ReviewShareCoordinator()

    init(
        model: ClientModel,
        item: ReviewItem,
        mediaList: [ReviewMedia],
        revision: Int?,
        draft: iOSReviewDraftState,
        playbackStore: ReviewPlaybackStore,
        usesZoomTransition: Bool = false,
        onClose: @escaping () -> Void
    ) {
        self.model = model
        self.item = item
        self.mediaList = mediaList
        self.revision = revision
        self.draft = draft
        self.playbackStore = playbackStore
        self.usesZoomTransition = usesZoomTransition
        self.onClose = onClose
        let initial = draft.selectedMediaID.flatMap { id in mediaList.contains { $0.id == id } ? id : nil }
            ?? mediaList.first?.id
            ?? ""
        _currentMediaID = State(initialValue: initial)
    }

    private var currentIndex: Int {
        mediaList.firstIndex(where: { $0.id == currentMediaID }) ?? 0
    }

    private var currentMedia: ReviewMedia? {
        mediaList.first(where: { $0.id == currentMediaID }) ?? mediaList.first
    }

    private var activeChoicePair: (group: ReviewOptionGroup, option: ReviewOption)? {
        guard item.effectiveMode == .choice,
              let group = item.primaryChoiceGroup,
              let media = currentMedia,
              let option = item.option(forMediaID: media.id, in: group) else { return nil }
        return (group, option)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if mediaList.isEmpty {
                Button("닫기", action: close)
                    .buttonStyle(.borderedProminent)
            } else {
                let pager = TabView(selection: $currentMediaID) {
                    ForEach(mediaList) { media in
                        pageView(for: media)
                            .tag(media.id)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .ignoresSafeArea()

                if usesZoomTransition {
                    pager
                } else {
                    pager.simultaneousGesture(
                        DragGesture(minimumDistance: 45).onEnded { value in
                            guard !isZoomedImage,
                                  value.translation.height > 110,
                                  abs(value.translation.height) > abs(value.translation.width) * 1.6 else { return }
                            close()
                        }
                    )
                }
            }

            if hud.isVisible {
                VStack(spacing: 0) {
                    galleryTopBar
                    Spacer(minLength: 0)
                    galleryBottomBar
                }
                .transition(.opacity)
            }
        }
        .background { keyboardShortcuts }
        .modifier(ReviewSharePresenter(share: share))
        .hideSystemStatusBar()
        .persistentSystemOverlays(.hidden)
        .animation(.easeInOut(duration: 0.2), value: hud.isVisible)
        .onAppear {
            playbackStore.enterFullScreen(mediaID: currentMediaID)
            if orientationToken == nil {
                orientationToken = VideoOrientationLock.shared.beginFullscreen()
            }
        }
        .onDisappear {
            hud.cancel()
            playbackStore.exitFullScreen(activeMediaID: currentMediaID)
            releaseOrientation()
        }
        .onChange(of: currentMediaID) { _, nextID in
            isZoomedImage = false
            playbackStore.selectFullScreenMedia(nextID)
            draft.selectedMediaID = nextID
            if mediaList.first(where: { $0.id == nextID })?.kind != .video {
                hud.cancel()
                hud.isVisible = true
            }
        }
    }

    @ViewBuilder
    private func pageView(for media: ReviewMedia) -> some View {
        let isActive = currentMediaID == media.id
        switch media.kind {
        case .video:
            ReviewFullScreenVideoPage(
                model: model,
                item: item,
                media: media,
                revision: revision,
                draft: draft,
                playbackStore: playbackStore,
                isActive: isActive,
                hud: hud
            )
        case .image:
            ReviewFullScreenImagePage(
                model: model,
                item: item,
                media: media,
                revision: revision,
                isActive: isActive,
                isZoomed: $isZoomedImage,
                onSingleTap: {
                    hud.cancel()
                    hud.isVisible.toggle()
                }
            )
        case .audio:
            ReviewFullScreenAudioPage(
                model: model,
                item: item,
                media: media,
                revision: revision,
                draft: draft,
                playbackStore: playbackStore,
                isActive: isActive
            )
        default:
            ScrollView {
                ReviewMediaViewerSection(
                    model: model,
                    item: item,
                    media: media,
                    revision: revision,
                    draft: draft,
                    share: share,
                    playbackStore: playbackStore,
                    allowsFullScreen: false
                )
                .padding()
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .frame(maxWidth: 760)
                .padding(.horizontal, 16)
                .padding(.top, 72)
                .padding(.bottom, 100)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private var galleryTopBar: some View {
        HStack(spacing: 8) {
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .accessibilityIdentifier("media.fullscreen.close")
            .accessibilityLabel(Text("닫기"))

            if let media = currentMedia {
                Text(media.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }

            if mediaList.count > 1 {
                Text("\(String(currentIndex + 1)) / \(String(mediaList.count))")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.white.opacity(0.18), in: Capsule())
            }

            Spacer(minLength: 8)

            if let media = currentMedia, isAvailableInSelectedRevision(media) {
                Button {
                    Task {
                        await share.shareSingle(
                            model: model,
                            item: item,
                            media: media,
                            revision: revision,
                            anchor: .gallery
                        )
                    }
                } label: {
                    Group {
                        if share.activeOperation == "single-\(media.id)" {
                            ProgressView().tint(.white)
                        } else {
                            Image(systemName: "square.and.arrow.up")
                                .font(.body.weight(.semibold))
                        }
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .disabled(share.isBusy)
                .background {
                    ActivityShareAnchor(request: $share.request, anchor: .gallery)
                }
                .accessibilityIdentifier("media.fullscreen.share")
                .accessibilityLabel(Text("공유"))
            }

            if !VideoOrientationLock.shared.isPad {
                Button {
                    VideoOrientationLock.shared.toggleOrientation()
                } label: {
                    Image(systemName: "rotate.right")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .accessibilityIdentifier("media.fullscreen.rotate")
                .accessibilityLabel(Text("화면 회전"))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            LinearGradient(colors: [.black.opacity(0.72), .clear], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .top)
        )
    }

    private func isAvailableInSelectedRevision(_ media: ReviewMedia) -> Bool {
        guard let rev = revision, rev != item.revision, let snap = item.revisionSnapshot(rev) else {
            return true
        }
        return snap.availableMediaIds.contains(media.id)
    }

    @ViewBuilder
    private var galleryBottomBar: some View {
        let showsBottomChrome = activeChoicePair != nil || mediaList.count > 1
        if showsBottomChrome {
            VStack(spacing: 10) {
                if item.state.isOpen, let pair = activeChoicePair {
                    let chosen = (draft.selections[pair.group.id] ?? []).contains(pair.option.id)
                    Button {
                        draft.toggleOption(pair.option.id, in: pair.group) {
                            draft.scheduleAutosave(item: item, model: model)
                        }
                    } label: {
                        Label(
                            chosen ? String(localized: "선택됨 — \(pair.option.label)") : String(localized: "이 후보 선택 — \(pair.option.label)"),
                            systemImage: chosen ? "checkmark.circle.fill" : "circle"
                        )
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(chosen ? Color(red: 0.09, green: 0.48, blue: 0.22) : PhoneTheme.pillFill, in: Capsule())
                        .shadow(color: .black.opacity(0.4), radius: 4)
                    }
                    .buttonStyle(.plain)
                }

                if mediaList.count > 1 {
                    HStack(spacing: 16) {
                        Button { stepPage(-1) } label: {
                            Image(systemName: "chevron.left.circle.fill")
                                .font(.title2)
                                .foregroundStyle(.white.opacity(currentIndex > 0 ? 0.92 : 0.3))
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        .disabled(currentIndex <= 0)
                        .accessibilityLabel(Text("이전 첨부"))

                        HStack(spacing: 6) {
                            ForEach(Array(mediaList.enumerated()), id: \.element.id) { idx, media in
                                Circle()
                                    .fill(idx == currentIndex ? Color.white : Color.white.opacity(0.35))
                                    .frame(width: idx == currentIndex ? 8 : 6, height: idx == currentIndex ? 8 : 6)
                                    .onTapGesture {
                                        withAnimation(.easeInOut(duration: 0.2)) {
                                            currentMediaID = media.id
                                        }
                                    }
                            }
                        }

                        Button { stepPage(1) } label: {
                            Image(systemName: "chevron.right.circle.fill")
                                .font(.title2)
                                .foregroundStyle(.white.opacity(currentIndex < mediaList.count - 1 ? 0.92 : 0.3))
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        .disabled(currentIndex >= mediaList.count - 1)
                        .accessibilityLabel(Text("다음 첨부"))
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.bottom, currentMedia?.kind == .video ? 62 : 14)
            .padding(.top, 16)
            .background(
                LinearGradient(colors: [.clear, .black.opacity(0.68)], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea(edges: .bottom)
                    .allowsHitTesting(false)
            )
        }
    }

    private var keyboardShortcuts: some View {
        ZStack {
            Button("닫기", action: close)
                .keyboardShortcut(.escape, modifiers: [])
            Button("이전 첨부") { stepPage(-1) }
                .keyboardShortcut(.leftArrow, modifiers: .command)
            Button("다음 첨부") { stepPage(1) }
                .keyboardShortcut(.rightArrow, modifiers: .command)
            Button("재생 / 일시 정지") {
                guard let kind = currentMedia?.kind, kind == .video || kind == .audio,
                      let session = playbackStore.existingSession(for: currentMediaID) else { return }
                session.playback.togglePlay()
                if kind == .video {
                    hud.userInteracted(isPlaying: session.playback.isPlaying, isBlocked: isVideoBlocked(session.playback))
                }
            }
            .keyboardShortcut(.space, modifiers: [])
            Button("10초 뒤로") {
                guard currentMedia?.kind == .video, let session = playbackStore.existingSession(for: currentMediaID) else { return }
                skipActiveVideo(session.playback, delta: -MediaFullScreenPlayer<EmptyView>.skipInterval)
            }
            .keyboardShortcut(.leftArrow, modifiers: [])
            Button("10초 앞으로") {
                guard currentMedia?.kind == .video, let session = playbackStore.existingSession(for: currentMediaID) else { return }
                skipActiveVideo(session.playback, delta: MediaFullScreenPlayer<EmptyView>.skipInterval)
            }
            .keyboardShortcut(.rightArrow, modifiers: [])
            Button("반복 재생") {
                guard let kind = currentMedia?.kind, kind == .video || kind == .audio,
                      let session = playbackStore.existingSession(for: currentMediaID) else { return }
                session.playback.toggleLoop()
                if kind == .video {
                    hud.userInteracted(isPlaying: session.playback.isPlaying, isBlocked: isVideoBlocked(session.playback))
                }
            }
            .keyboardShortcut("l", modifiers: [])
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func isVideoBlocked(_ playback: MediaPlayback) -> Bool {
        playback.player == nil || playback.isBuffering || playback.failure != nil
    }

    private func skipActiveVideo(_ playback: MediaPlayback, delta: TimeInterval) {
        guard playback.player != nil else { return }
        var target = max(0, playback.current + delta)
        if let duration = playback.duration { target = min(target, duration) }
        playback.seek(to: target)
        hud.userInteracted(isPlaying: playback.isPlaying, isBlocked: isVideoBlocked(playback))
    }

    private func stepPage(_ delta: Int) {
        let next = currentIndex + delta
        guard mediaList.indices.contains(next) else { return }
        withAnimation(.easeInOut(duration: 0.2)) {
            currentMediaID = mediaList[next].id
        }
    }

    private func close() {
        hud.cancel()
        playbackStore.exitFullScreen(activeMediaID: currentMediaID)
        draft.selectedMediaID = currentMediaID
        releaseOrientation()
        onClose()
    }

    private func releaseOrientation() {
        guard let token = orientationToken else { return }
        orientationToken = nil
        VideoOrientationLock.shared.endFullscreen(token)
    }
}

private struct ReviewFullScreenVideoPage: View {
    let model: ClientModel
    let item: ReviewItem
    let media: ReviewMedia
    let revision: Int?
    @Bindable var draft: iOSReviewDraftState
    var playbackStore: ReviewPlaybackStore
    let isActive: Bool
    var hud: VideoOverlayHUDState

    @State private var gravity: AVLayerVideoGravity = .resizeAspect
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    private var session: ReviewPlaybackStore.Session { playbackStore.session(for: media.id) }
    private var playback: MediaPlayback { session.playback }
    private var targetKey: String { "\(item.id)-\(media.id)-\(media.sha256)-\(revision ?? item.revision)" }
    private var activeTaskKey: String { "\(targetKey)-\(isActive)" }
    private var saveState: ReviewMediaState? { model.reviewMediaState(for: item, media: media, revision: revision) }
    private var apiRevision: Int? { (revision == nil || revision == item.revision) ? nil : revision }

    private var isBlocked: Bool {
        playback.player == nil || playback.isBuffering || playback.failure != nil || voiceOverEnabled
    }

    var body: some View {
        ZStack {
            Color.black
            if let player = playback.player, playback.failure == nil {
                AVPlayerLayerView(player: player, videoGravity: gravity)
            } else if playback.failure == nil && isActive {
                ProgressView().tint(.white)
            }

            if session.showsCaptions, playback.failure == nil {
                VStack {
                    Spacer(minLength: 0)
                    VideoCaptionText(cues: session.cues, time: playback.current, font: .title3.weight(.semibold))
                }
                .padding(.horizontal, 24)
                .padding(.bottom, hud.isVisible ? 120 : 20)
                .allowsHitTesting(false)
            }

            if hud.isVisible, playback.failure == nil {
                ZStack {
                    HStack(spacing: 36) {
                        OverlayIconButton(systemImage: "gobackward.10", label: "10초 뒤로", size: 48, font: .title2) {
                            skip(-MediaFullScreenPlayer<EmptyView>.skipInterval)
                        }
                        .disabled(playback.player == nil)

                        OverlayPlayButton(playback: playback, size: 64) {
                            playback.togglePlay()
                            interacted()
                        }

                        OverlayIconButton(systemImage: "goforward.10", label: "10초 앞으로", size: 48, font: .title2) {
                            skip(MediaFullScreenPlayer<EmptyView>.skipInterval)
                        }
                        .disabled(playback.player == nil)
                    }

                    VStack {
                        Spacer(minLength: 0)
                        HStack(spacing: 4) {
                            VideoScrubBar(playback: playback, hud: hud, isBlocked: isBlocked)
                            RepeatToggleButton(playback: playback, interacted: interacted)
                            if !session.cues.isEmpty {
                                CaptionsToggleButton(
                                    showsCaptions: Binding(get: { session.showsCaptions }, set: { session.showsCaptions = $0 }),
                                    interacted: interacted
                                )
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.bottom, 12)
                    }
                }
            }

            if let failure = playback.failure {
                VideoErrorCard(message: failure) {
                    Task { await prepare(force: true) }
                }
            }
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            gravity = gravity == .resizeAspect ? .resizeAspectFill : .resizeAspect
            interacted()
        }
        .onTapGesture {
            guard playback.failure == nil else { return }
            hud.toggle(isPlaying: playback.isPlaying, isBlocked: isBlocked)
        }
        .task(id: activeTaskKey) {
            guard isActive else { return }
            await prepare()
            syncHUD()
        }
        .onChange(of: saveState) { _, state in
            if isActive, case .ready(let url) = state {
                playbackStore.handleSavedURL(url, for: media.id, targetKey: targetKey)
            }
        }
        .onChange(of: playback.isPlaying) { syncHUD() }
        .onChange(of: isBlocked) { syncHUD() }
    }

    private func prepare(force: Bool = false) async {
        let currentSession = session
        playbackStore.prepare(
            session: currentSession,
            targetKey: targetKey,
            localURL: model.cachedReviewMediaURL(for: item, media: media, revision: revision),
            looping: draft.effectiveLooping(for: media),
            onToggleLoop: { enabled in
                draft.loopPlaybackOverride = enabled
                playbackStore.setLoopAll(enabled)
            },
            force: force
        ) {
            let target = MediaStreamTarget.reviewMedia(reviewID: item.id, revision: apiRevision, media: media)
            return MediaStreamLoader.make(model: model, target: target)
        }
        if playbackStore.consumeAutoplayIfPending(for: media.id) {
            currentSession.playback.play()
        }

        guard currentSession.subtitlesKey != targetKey else { return }
        if let subtitle = item.subtitles(for: media).first {
            await model.loadReviewMedia(item, subtitle, revision: revision)
            if case .ready(let url) = model.reviewMediaState(for: item, media: subtitle, revision: revision),
               let parsed = try? WebVTT.parse(String(contentsOf: url, encoding: .utf8)) {
                currentSession.cues = parsed
            }
        }
        if !Task.isCancelled { currentSession.subtitlesKey = targetKey }
    }

    private func interacted() {
        hud.userInteracted(isPlaying: playback.isPlaying, isBlocked: isBlocked)
    }

    private func syncHUD() {
        guard isActive else { return }
        hud.updatePlayback(isPlaying: playback.isPlaying, isBlocked: isBlocked)
    }

    private func skip(_ delta: TimeInterval) {
        guard playback.player != nil else { return }
        var target = max(0, playback.current + delta)
        if let duration = playback.duration { target = min(target, duration) }
        playback.seek(to: target)
        interacted()
    }
}

private struct ReviewFullScreenImagePage: View {
    let model: ClientModel
    let item: ReviewItem
    let media: ReviewMedia
    let revision: Int?
    let isActive: Bool
    @Binding var isZoomed: Bool
    let onSingleTap: () -> Void

    private var taskKey: String { "\(item.id)-\(media.id)-\(media.sha256)-\(revision ?? item.revision)" }
    private var readyURL: URL? {
        if case .ready(let url) = model.reviewMediaState(for: item, media: media, revision: revision) { return url }
        return model.cachedReviewMediaURL(for: item, media: media, revision: revision)
    }

    var body: some View {
        ZStack {
            Color.black
            if let msg = failedMessage {
                Label(msg, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.white)
            } else {
                ZoomableImageView(
                    url: readyURL,
                    isActive: isActive,
                    onZoomChanged: { if isActive { isZoomed = $0 } },
                    onSingleTap: onSingleTap
                )
            }
        }
        .ignoresSafeArea()
        .task(id: taskKey) {
            await model.loadReviewMedia(item, media, revision: revision)
        }
    }

    private var failedMessage: String? {
        if case .failed(let msg) = model.reviewMediaState(for: item, media: media, revision: revision) { return msg }
        return nil
    }
}

private struct ReviewFullScreenAudioPage: View {
    let model: ClientModel
    let item: ReviewItem
    let media: ReviewMedia
    let revision: Int?
    @Bindable var draft: iOSReviewDraftState
    var playbackStore: ReviewPlaybackStore
    let isActive: Bool

    private var session: ReviewPlaybackStore.Session { playbackStore.session(for: media.id) }
    private var playback: MediaPlayback { session.playback }
    private var targetKey: String { "\(item.id)-\(media.id)-\(media.sha256)-\(revision ?? item.revision)" }
    private var activeTaskKey: String { "\(targetKey)-\(isActive)" }
    private var apiRevision: Int? { (revision == nil || revision == item.revision) ? nil : revision }

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "waveform")
                .font(.system(size: 56))
                .foregroundStyle(.white.opacity(0.85))
            Text(media.displayName)
                .font(.headline)
                .foregroundStyle(.white)
            if playback.player != nil {
                MediaTransportControls(playback: playback)
                    .padding(14)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .padding(.horizontal, 24)
            } else if isActive {
                ProgressView().tint(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: activeTaskKey) {
            guard isActive else { return }
            let currentSession = session
            playbackStore.prepare(
                session: currentSession,
                targetKey: targetKey,
                localURL: model.cachedReviewMediaURL(for: item, media: media, revision: revision),
                looping: draft.effectiveLooping(for: media),
                onToggleLoop: { enabled in
                    draft.loopPlaybackOverride = enabled
                    playbackStore.setLoopAll(enabled)
                }
            ) {
                let target = MediaStreamTarget.reviewMedia(reviewID: item.id, revision: apiRevision, media: media)
                return MediaStreamLoader.make(model: model, target: target)
            }
            if playbackStore.consumeAutoplayIfPending(for: media.id) {
                currentSession.playback.play()
            }
        }
    }
}
