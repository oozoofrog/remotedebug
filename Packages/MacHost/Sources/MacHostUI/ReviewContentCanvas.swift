import AppKit
import AVKit
import MacHostKit
import PDFKit
import Quartz
import RDModels
import SwiftUI

/// 선택한 첨부 파일·링크·리비전 비교·고정 코멘트를 표시하는 검토 캔버스.
struct ReviewContentCanvas: View {
    let stored: StoredReview
    @Bindable var editor: ReviewDraftEditor
    var extraBlockedHosts: [String] = []
    var onRequestInspector: () -> Void = {}

    @Environment(HostModel.self) private var model

    private var activeRevisionNumber: Int {
        editor.selectedRevision ?? stored.item.revision
    }

    private var primarySelectableMedia: [ReviewMedia] {
        if let rev = editor.selectedRevision, let snap = stored.item.revisionSnapshot(rev) {
            return snap.inspectableMedia
        }
        return stored.item.inspectableMedia
    }

    private var activeMedia: ReviewMedia? {
        if let id = editor.selectedMediaID, let found = primarySelectableMedia.first(where: { $0.id == id }) {
            return found
        }
        return primarySelectableMedia.first
    }

    private var activeMediaIndex: Int {
        guard let activeMedia else { return 0 }
        return primarySelectableMedia.firstIndex(where: { $0.id == activeMedia.id }) ?? 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            mediaSelectorBar

            if let media = activeMedia {
                let fileURL = model.reviewDesk.mediaURL(for: stored, media: media, revision: editor.selectedRevision)
                let subtitles = stored.item.subtitles(for: media)
                mediaHeaderBar(media: media, fileURL: fileURL)
                canvasBody(for: media, at: fileURL, subtitles: subtitles)
                if let raw = stored.item.reviewUrl, let url = URL(string: raw) {
                    linkOnlyCard(raw: raw, url: url)
                }
            } else if let raw = stored.item.reviewUrl, let url = URL(string: raw) {
                linkOnlyCard(raw: raw, url: url)
            } else {
                ContentUnavailableView("미리볼 수 있는 첨부가 없습니다", systemImage: "doc.questionmark")
                    .frame(maxWidth: .infinity, minHeight: 240)
            }
        }
        .sheet(isPresented: $editor.isGalleryPresented) {
            ReviewMacGallerySheet(
                stored: stored,
                mediaList: primarySelectableMedia,
                revision: editor.selectedRevision,
                editor: editor,
                extraBlockedHosts: extraBlockedHosts,
                onRequestInspector: onRequestInspector,
                onClose: { editor.isGalleryPresented = false }
            )
        }
    }

    @ViewBuilder
    private var mediaSelectorBar: some View {
        if primarySelectableMedia.count > 1 || !stored.item.revisions.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    if stored.item.effectiveMode == .choice, let choiceGroup = stored.item.primaryChoiceGroup {
                        let byID = Dictionary(uniqueKeysWithValues: primarySelectableMedia.map { ($0.id, $0) })
                        let pairs: [(option: ReviewOption, media: ReviewMedia)] = choiceGroup.options.compactMap { opt in
                            guard let mid = opt.mediaId, let media = byID[mid] else { return nil }
                            return (opt, media)
                        }
                        if !pairs.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(pairs, id: \.option.id) { pair in
                                        let viewing = activeMedia?.id == pair.media.id
                                        let picked = (editor.selections[choiceGroup.id] ?? []).contains(pair.option.id)
                                        Button {
                                            editor.selectMedia(pair.media.id)
                                        } label: {
                                            HStack(spacing: 5) {
                                                Image(systemName: picked ? "checkmark.circle.fill" : ReviewsView.symbol(pair.media.kind))
                                                    .foregroundStyle(picked ? .green : (viewing ? RDTheme.tint : .secondary))
                                                Text(pair.option.label)
                                                    .lineLimit(1)
                                            }
                                            .fontWeight(.medium)
                                            .padding(.horizontal, 11)
                                            .padding(.vertical, 5)
                                            .background(viewing ? RDTheme.tint.opacity(0.18) : Color.secondary.opacity(0.10), in: Capsule())
                                            .overlay(Capsule().strokeBorder(picked ? .green.opacity(0.75) : (viewing ? RDTheme.tint : .clear), lineWidth: 1.5))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        } else {
                            standardMediaPills
                        }
                    } else {
                        standardMediaPills
                    }

                    Spacer(minLength: 0)

                    if primarySelectableMedia.count > 1 {
                        HStack(spacing: 4) {
                            Button { stepMedia(-1) } label: { Image(systemName: "chevron.left") }
                                .buttonStyle(.borderless)
                                .disabled(activeMediaIndex <= 0)
                                .help("이전 첨부")
                            Text("\(activeMediaIndex + 1) / \(primarySelectableMedia.count)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Button { stepMedia(1) } label: { Image(systemName: "chevron.right") }
                                .buttonStyle(.borderless)
                                .disabled(activeMediaIndex >= primarySelectableMedia.count - 1)
                                .help("다음 첨부")
                        }
                    }

                    if !stored.item.revisions.isEmpty {
                        Menu {
                            Button("현재 수정본 r\(stored.item.revision)") {
                                editor.selectedRevision = nil
                            }
                            Divider()
                            ForEach(stored.item.revisions) { snap in
                                Button("수정본 r\(snap.revision)") {
                                    editor.selectedRevision = snap.revision
                                }
                            }
                        } label: {
                            Label(
                                editor.selectedRevision.map { "수정본 r\($0)" } ?? "현재 r\(stored.item.revision)",
                                systemImage: "clock.arrow.circlepath"
                            )
                            .font(.caption)
                        }
                    }
                }

                if stored.item.effectiveMode == .choice, let choiceGroup = stored.item.primaryChoiceGroup {
                    let refs = stored.item.referenceMedia(for: choiceGroup, in: primarySelectableMedia)
                    if !refs.isEmpty && primarySelectableMedia.contains(where: { stored.item.option(forMediaID: $0.id, in: choiceGroup) != nil }) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                Text("참고")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                ForEach(refs) { media in
                                    let selected = activeMedia?.id == media.id
                                    Button {
                                        editor.selectMedia(media.id)
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: ReviewsView.symbol(media.kind))
                                            Text(media.displayName)
                                        }
                                        .font(.caption)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 4)
                                        .background(selected ? RDTheme.tint.opacity(0.16) : Color.secondary.opacity(0.08), in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private var standardMediaPills: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(primarySelectableMedia) { media in
                    let selected = activeMedia?.id == media.id
                    let mediaVerdict = editor.mediaDecisions.first(where: { $0.mediaId == media.id })?.verdict
                    Button {
                        editor.selectMedia(media.id)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: ReviewsView.symbol(media.kind))
                            Text(media.displayName)
                                .lineLimit(1)
                            if let mediaVerdict {
                                Circle()
                                    .fill(verdictColor(mediaVerdict))
                                    .frame(width: 7, height: 7)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            selected ? RDTheme.tint.opacity(0.18) : Color.secondary.opacity(0.10),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func stepMedia(_ delta: Int) {
        let next = activeMediaIndex + delta
        guard primarySelectableMedia.indices.contains(next) else { return }
        editor.selectMedia(primarySelectableMedia[next].id)
    }

    private func mediaHeaderBar(media: ReviewMedia, fileURL: URL) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(media.displayName)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                HStack(spacing: 8) {
                    Text(ByteCountFormatter.string(fromByteCount: media.size, countStyle: .file))
                        .monospacedDigit()
                    if let dims = media.dimensions {
                        Text("\(dims.width)×\(dims.height)")
                            .monospacedDigit()
                    }
                    if let duration = media.durationSeconds {
                        Text(formatTimecode(duration))
                            .monospacedDigit()
                    }
                    if let pages = media.pageCount {
                        Text("\(pages)쪽")
                            .monospacedDigit()
                    }
                    if let lines = media.lineCount {
                        Text("\(lines)줄")
                            .monospacedDigit()
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)
            }

            HStack(spacing: 8) {
                if stored.item.effectiveMode == .choice,
                   stored.item.state.isOpen,
                   let choiceGroup = stored.item.primaryChoiceGroup,
                   let option = stored.item.option(forMediaID: media.id, in: choiceGroup) {
                    let picked = (editor.selections[choiceGroup.id] ?? []).contains(option.id)
                    Button {
                        editor.toggleOption(option.id, in: choiceGroup) {
                            editor.scheduleAutosave(for: stored, desk: model.reviewDesk)
                        }
                    } label: {
                        Label(picked ? "선택됨" : "이 후보 선택", systemImage: picked ? "checkmark.circle.fill" : "circle")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(picked ? .green : RDTheme.tint)
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                }
                Spacer(minLength: 0)
                Button {
                    editor.isGalleryPresented = true
                } label: {
                    Label("크게 보기", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                .font(.caption)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
                ShareLink(item: fileURL) {
                    Label("공유", systemImage: "square.and.arrow.up")
                        .labelStyle(.iconOnly)
                }
                .help("공유")
                .font(.caption)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                } label: {
                    Label("Finder에서 보기", systemImage: "folder")
                        .labelStyle(.iconOnly)
                }
                .help("Finder에서 보기")
                .font(.caption)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
                if stored.item.effectiveMode != .choice {
                    Button {
                        editor.beginAnnotation(mediaId: media.id, anchor: .media())
                        onRequestInspector()
                    } label: {
                        Label("코멘트", systemImage: "text.bubble")
                    }
                    .help("이 파일에 코멘트")
                    .font(.caption)
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder
    private func canvasBody(for media: ReviewMedia, at fileURL: URL, subtitles: [ReviewMedia]) -> some View {
        let revAvail = isFilePresentInSelectedRevision(media: media)
        if !revAvail || !FileManager.default.fileExists(atPath: fileURL.path) {
            ContentUnavailableView {
                Label("이 수정본에는 파일이 보관되지 않았습니다", systemImage: "archivebox")
            } description: {
                Text("직전 수정본(r\(max(1, stored.item.revision - 1))) 전체 첨부와 2~5단계 이전의 텍스트 첨부만 보관합니다.")
            } actions: {
                Button("현재 수정본 보기") { editor.selectedRevision = nil }
            }
            .frame(maxWidth: .infinity, minHeight: 260)
        } else {
            switch media.kind {
            case .video, .audio:
                MacPlayableMediaViewer(
                    stored: stored,
                    media: media,
                    fileURL: fileURL,
                    subtitleURLs: subtitles.map { model.reviewDesk.mediaURL(for: stored, media: $0, revision: editor.selectedRevision) },
                    editor: editor,
                    onRequestInspector: onRequestInspector
                )
            case .image:
                MacImageCanvasView(
                    stored: stored,
                    media: media,
                    fileURL: fileURL,
                    editor: editor,
                    onRequestInspector: onRequestInspector
                )
            case .document where media.isPDF:
                MacPDFCanvasView(
                    media: media,
                    fileURL: fileURL,
                    editor: editor,
                    onRequestInspector: onRequestInspector
                )
            case .document, .subtitle:
                MacTextDocumentCanvasView(
                    stored: stored,
                    media: media,
                    fileURL: fileURL,
                    editor: editor,
                    onRequestInspector: onRequestInspector
                )
            case .webBundle:
                MacWebBundleCanvasContainer(
                    stored: stored,
                    media: media,
                    revision: editor.selectedRevision,
                    extraBlockedHosts: extraBlockedHosts
                )
            case .file:
                MacGenericFileCanvasView(media: media, fileURL: fileURL)
            }
        }
    }

    private func linkOnlyCard(raw: String, url: URL) -> some View {
        let isWeb = ReviewRules.isWebReviewURL(raw)
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        return VStack(alignment: .leading, spacing: 10) {
            Label(isWeb ? "외부 웹 주소" : "앱 딥 링크", systemImage: isWeb ? "safari" : "arrow.up.forward.app")
                .font(.headline)
            Text(raw)
                .font(.callout.monospaced())
                .textSelection(.enabled)
            HStack(spacing: 8) {
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Label(isWeb ? "Safari에서 열기" : "앱에서 열기", systemImage: isWeb ? "arrow.up.right.square" : "arrow.up.forward.app")
                }
                .buttonStyle(.borderedProminent)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(raw, forType: .string)
                } label: {
                    Label("주소 복사", systemImage: "doc.on.doc")
                }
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
                        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                            ForEach(parts, id: \.0) { label, value in
                                GridRow {
                                    Text(label).font(.caption).foregroundStyle(.secondary)
                                    Text(value ?? "").font(.caption.monospaced()).textSelection(.enabled)
                                }
                            }
                            ForEach(Array(queryItems.enumerated()), id: \.offset) { _, item in
                                GridRow {
                                    Text("?\(item.name)").font(.caption).foregroundStyle(.secondary)
                                    Text(item.value ?? String(localized: "(값 없음)")).font(.caption.monospaced()).textSelection(.enabled)
                                }
                            }
                        }
                        .padding(.top, 4)
                    }
                    .font(.caption)
                }
            }
        }
        .rdCardSurface()
    }

    private func isFilePresentInSelectedRevision(media: ReviewMedia) -> Bool {
        guard let rev = editor.selectedRevision, let snap = stored.item.revisionSnapshot(rev) else {
            return true
        }
        return snap.availableMediaIds.contains(media.id)
    }

    private func verdictColor(_ verdict: ReviewDecisionKind) -> Color {
        switch verdict {
        case .approve: .green
        case .revise: .blue
        case .hold: .yellow
        }
    }
}

// MARK: - 동영상·오디오 뷰어

private struct MacPlayableMediaViewer: View {
    let stored: StoredReview
    let media: ReviewMedia
    let fileURL: URL
    let subtitleURLs: [URL]
    @Bindable var editor: ReviewDraftEditor
    var inGallery: Bool = false
    var onRequestInspector: () -> Void

    @State private var controller = MacReviewMediaPlayer()
    @State private var cues: [WebVTT.Cue] = []

    private var currentSubtitleText: String? {
        let active = WebVTT.active(cues, at: controller.currentTime)
        guard !active.isEmpty else { return nil }
        return active.map(\.text).joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let player = controller.player {
                let isVideo = media.kind == .video
                AVPlayerContainerView(
                    player: player,
                    showsFullScreenToggle: isVideo,
                    subtitle: isVideo ? currentSubtitleText : nil
                )
                .frame(minHeight: isVideo ? (inGallery ? 420 : 320) : 88, maxHeight: isVideo ? (inGallery ? 620 : 440) : 120)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(alignment: .bottom) {
                    if !isVideo {
                        ReviewPlayerSubtitle(text: currentSubtitleText)
                            .padding(.bottom, 42)
                    }
                }
            }
            HStack(spacing: 10) {
                Text("현재 위치: \(formatTimecode(controller.currentTime))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Toggle(isOn: Binding(
                    get: { controller.isLooping },
                    set: { next in
                        if next != controller.isLooping { controller.toggleLoop() }
                    }
                )) {
                    Label("반복 재생", systemImage: "repeat")
                }
                .toggleStyle(.button)
                .controlSize(.small)
                Spacer()
                if stored.item.effectiveMode != .choice {
                    Button("현재 시점에 코멘트") {
                        editor.beginAnnotation(mediaId: media.id, anchor: .timecode(controller.currentTime))
                        onRequestInspector()
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .task(id: "\(fileURL.path)-\(inGallery ? true : !editor.isGalleryPresented)") {
            guard inGallery || !editor.isGalleryPresented else {
                controller.teardown()
                return
            }
            setupPlayer()
        }
        .onChange(of: controller.isPlaying, initial: true) { _, playing in
            if inGallery || !editor.isGalleryPresented {
                editor.isMediaCurrentlyPlaying = playing
            }
        }
        .onChange(of: editor.pendingSeekTime) { _, seekTo in
            guard let seekTo, editor.pendingSeekMediaID == nil || editor.pendingSeekMediaID == media.id else { return }
            controller.seek(to: seekTo)
            editor.pendingSeekTime = nil
            editor.pendingSeekMediaID = nil
        }
        .onDisappear {
            controller.teardown()
        }
    }

    private func setupPlayer() {
        let shouldAutoplay = editor.shouldAutoplayOnMediaSwitch
        editor.shouldAutoplayOnMediaSwitch = false
        controller.load(
            url: fileURL,
            looping: editor.effectiveLooping(for: media),
            autoplay: shouldAutoplay
        ) { userLoop in
            editor.loopPlaybackOverride = userLoop
        }
        Task.detached {
            var loadedCues: [WebVTT.Cue] = []
            for sub in subtitleURLs {
                if let data = try? Data(contentsOf: sub), let text = String(data: data, encoding: .utf8),
                   let parsed = try? WebVTT.parse(text) {
                    loadedCues = parsed
                    break
                }
            }
            let result = loadedCues
            await MainActor.run { cues = result }
        }
    }
}

@MainActor
@Observable
final class MacReviewMediaPlayer {
    private(set) var player: AVPlayer?
    private(set) var currentTime: Double = 0
    private(set) var duration: Double?
    private(set) var isPlaying = false
    var isLooping = false

    @ObservationIgnored private var loadedURL: URL?
    @ObservationIgnored private var onUserToggleLoop: ((Bool) -> Void)?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    init() {}

    isolated deinit {
        teardown()
    }

    func load(url: URL, looping: Bool, autoplay: Bool, onUserToggleLoop: @escaping (Bool) -> Void) {
        self.onUserToggleLoop = onUserToggleLoop
        self.isLooping = looping
        if loadedURL == url, let existing = player {
            if autoplay { existing.play() }
            return
        }
        teardown()
        loadedURL = url
        self.isLooping = looping
        self.onUserToggleLoop = onUserToggleLoop

        let avPlayer = AVPlayer(url: url)
        self.player = avPlayer
        let token = ObjectIdentifier(avPlayer)
        let interval = CMTime(seconds: 0.2, preferredTimescale: 600)
        timeObserver = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.player.map(ObjectIdentifier.init) == token else { return }
                let sec = CMTimeGetSeconds(time)
                if sec.isFinite { self.currentTime = sec }
            }
        }
        observations.append(avPlayer.observe(\.timeControlStatus, options: [.initial, .new]) { @Sendable [weak self] p, _ in
            let playing = p.timeControlStatus != .paused
            Task { @MainActor [weak self] in
                guard let self, self.player.map(ObjectIdentifier.init) == token else { return }
                self.isPlaying = playing
            }
        })
        if let item = avPlayer.currentItem {
            observations.append(item.observe(\.status, options: [.initial, .new]) { @Sendable [weak self] it, _ in
                let sec = it.duration.seconds
                Task { @MainActor [weak self] in
                    guard let self, self.player.map(ObjectIdentifier.init) == token else { return }
                    self.duration = (sec.isFinite && sec > 0) ? sec : nil
                }
            })
            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self,
                          self.player.map(ObjectIdentifier.init) == token,
                          self.isLooping,
                          let p = self.player else { return }
                    self.currentTime = 0
                    p.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                        guard finished else { return }
                        Task { @MainActor [weak self] in
                            guard let self,
                                  self.player.map(ObjectIdentifier.init) == token,
                                  self.isLooping else { return }
                            self.player?.play()
                        }
                    }
                }
            }
        }
        if autoplay { avPlayer.play() }
    }

    func toggleLoop() {
        isLooping.toggle()
        onUserToggleLoop?(isLooping)
        if isLooping, let player, let duration, currentTime >= duration - 0.05, !isPlaying {
            currentTime = 0
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
            player.play()
        }
    }

    func seek(to seconds: Double) {
        guard let player, seconds.isFinite else { return }
        currentTime = max(0, seconds)
        player.seek(to: CMTime(seconds: max(0, seconds), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func teardown() {
        observations.forEach { $0.invalidate() }
        observations = []
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        loadedURL = nil
        currentTime = 0
        duration = nil
        isPlaying = false
    }
}

private struct AVPlayerContainerView: NSViewRepresentable {
    let player: AVPlayer
    let showsFullScreenToggle: Bool
    let subtitle: String?

    func makeCoordinator() -> NSHostingView<ReviewPlayerSubtitle> {
        NSHostingView(rootView: ReviewPlayerSubtitle(text: nil))
    }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = showsFullScreenToggle
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player {
            view.player = player
        }
        if view.showsFullScreenToggleButton != showsFullScreenToggle {
            view.showsFullScreenToggleButton = showsFullScreenToggle
        }
        let caption = context.coordinator
        guard showsFullScreenToggle else {
            caption.removeFromSuperview()
            return
        }
        if caption.rootView.text != subtitle {
            caption.rootView = ReviewPlayerSubtitle(text: subtitle)
        }
        if let overlay = view.contentOverlayView, caption.superview !== overlay {
            // Keep the review captions with the native player when AVKit moves it into full screen.
            caption.translatesAutoresizingMaskIntoConstraints = false
            overlay.addSubview(caption)
            NSLayoutConstraint.activate([
                caption.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
                caption.leadingAnchor.constraint(greaterThanOrEqualTo: overlay.leadingAnchor, constant: 12),
                caption.trailingAnchor.constraint(lessThanOrEqualTo: overlay.trailingAnchor, constant: -12),
                caption.bottomAnchor.constraint(equalTo: overlay.bottomAnchor, constant: -42)
            ])
        }
    }
}

private struct ReviewPlayerSubtitle: View {
    let text: String?

    var body: some View {
        if let text {
            Text(text)
                .font(.callout.weight(.medium))
                .multilineTextAlignment(.center)
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 8))
                .allowsHitTesting(false)
        }
    }
}

// MARK: - 이미지·핀 좌표·나란히 비교 뷰어

private struct MacImageCanvasView: View {
    let stored: StoredReview
    let media: ReviewMedia
    let fileURL: URL
    @Bindable var editor: ReviewDraftEditor
    var onRequestInspector: () -> Void

    @Environment(HostModel.self) private var model
    @State private var nsImage: NSImage?
    @State private var compareImage: NSImage?
    @State private var pinMode = false
    @State private var compareSelection: CompareTarget = .none

    enum CompareTarget: Hashable {
        case none
        case revision(Int)
        case media(String)
    }

    private var compareTargets: [(label: String, target: CompareTarget)] {
        var list: [(String, CompareTarget)] = []
        for snap in stored.item.revisions {
            if snap.availableMediaIds.contains(media.id),
               let prev = snap.media.first(where: { $0.id == media.id }), prev.kind == .image {
                list.append(("이전 수정본 r\(snap.revision)", .revision(snap.revision)))
            }
        }
        for other in stored.item.images where other.id != media.id {
            list.append(("비교: \(other.displayName)", .media(other.id)))
        }
        return list
    }

    private var pointAnnotations: [ReviewAnnotation] {
        editor.annotations.filter { $0.mediaId == media.id && $0.anchor.kind == .point }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Toggle(isOn: $pinMode) {
                    Label("클릭하여 좌표 코멘트 찍기", systemImage: "mappin.and.ellipse")
                }
                .toggleStyle(.button)
                Spacer()
                if !compareTargets.isEmpty {
                    Picker("비교", selection: $compareSelection) {
                        Text("단독 보기").tag(CompareTarget.none)
                        ForEach(compareTargets, id: \.target) { entry in
                            Text(entry.label).tag(entry.target)
                        }
                    }
                    .frame(maxWidth: 220)
                }
            }

            HStack(spacing: 12) {
                if case .revision(let rev) = compareSelection, let compareImage {
                    imagePane(title: "r\(rev)", image: compareImage, interactive: false)
                } else if case .media(let mid) = compareSelection, let compareImage {
                    let otherName = stored.item.media.first(where: { $0.id == mid })?.displayName ?? mid
                    imagePane(title: otherName, image: compareImage, interactive: false)
                }
                if let nsImage {
                    imagePane(title: compareSelection == .none ? nil : "현재", image: nsImage, interactive: true)
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 260)
                }
            }
        }
        .task(id: fileURL) {
            nsImage = await Task.detached { NSImage(contentsOf: fileURL) }.value
        }
        .task(id: compareSelection) {
            compareImage = await loadCompareImage()
        }
    }

    private func imagePane(title: String?, image: NSImage, interactive: Bool) -> some View {
        VStack(spacing: 4) {
            if let title {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                ZStack {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: geo.size.width, height: geo.size.height)

                    if interactive {
                        ForEach(Array(pointAnnotations.enumerated()), id: \.element.id) { idx, ann in
                            if let nx = ann.anchor.x, let ny = ann.anchor.y {
                                Text("\(idx + 1)")
                                    .font(.caption2.bold())
                                    .foregroundStyle(.white)
                                    .padding(5)
                                    .background(RDTheme.tint, in: Circle())
                                    .shadow(radius: 2)
                                    .position(x: nx * geo.size.width, y: ny * geo.size.height)
                                    .help(ann.body)
                            }
                        }
                        if pinMode {
                            Color.clear
                                .contentShape(Rectangle())
                                .gesture(DragGesture(minimumDistance: 0).onEnded { value in
                                    let x = min(max(value.location.x / max(1, geo.size.width), 0), 1)
                                    let y = min(max(value.location.y / max(1, geo.size.height), 0), 1)
                                    editor.beginAnnotation(mediaId: media.id, anchor: .point(x: x, y: y))
                                    pinMode = false
                                    onRequestInspector()
                                })
                        }
                    }
                }
            }
            .frame(minHeight: 280, maxHeight: 460)
            .background(.black.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private func loadCompareImage() async -> NSImage? {
        switch compareSelection {
        case .none:
            return nil
        case .revision(let rev):
            guard let snap = stored.item.revisionSnapshot(rev),
                  let m = snap.media.first(where: { $0.id == media.id }) else { return nil }
            let url = model.reviewDesk.mediaURL(for: stored, media: m, revision: rev)
            return await Task.detached { NSImage(contentsOf: url) }.value
        case .media(let mid):
            guard let m = stored.item.media.first(where: { $0.id == mid }) else { return nil }
            let url = model.reviewDesk.mediaURL(for: stored, media: m, revision: editor.selectedRevision)
            return await Task.detached { NSImage(contentsOf: url) }.value
        }
    }
}

// MARK: - PDF 뷰어

private struct MacPDFCanvasView: View {
    let media: ReviewMedia
    let fileURL: URL
    @Bindable var editor: ReviewDraftEditor
    var onRequestInspector: () -> Void

    @State private var currentPage = 1
    @State private var totalPages = 1

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            MacPDFKitRepresentable(url: fileURL, currentPage: $currentPage, totalPages: $totalPages, jumpPage: $editor.pendingJumpPage, jumpMediaID: media.id, pendingJumpMediaID: $editor.pendingJumpMediaID)
                .frame(minHeight: 420, maxHeight: 560)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.separator.opacity(0.4)))
            HStack {
                Text("\(currentPage) / \(max(1, totalPages))쪽")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Button("현재 쪽(\(currentPage))에 코멘트") {
                    editor.beginAnnotation(mediaId: media.id, anchor: .page(currentPage))
                    onRequestInspector()
                }
                .buttonStyle(.bordered)
            }
        }
    }
}

private struct MacPDFKitRepresentable: NSViewRepresentable {
    let url: URL
    @Binding var currentPage: Int
    @Binding var totalPages: Int
    @Binding var jumpPage: Int?
    let jumpMediaID: String
    @Binding var pendingJumpMediaID: String?

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> PDFView {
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

    func updateNSView(_ view: PDFView, context: Context) {
        if view.document?.documentURL != url, let doc = PDFDocument(url: url) {
            view.document = doc
            let count = doc.pageCount
            Task { @MainActor in totalPages = max(1, count) }
        }
        if let jumpPage, (pendingJumpMediaID == nil || pendingJumpMediaID == jumpMediaID),
           let doc = view.document,
           jumpPage >= 1, jumpPage <= doc.pageCount,
           let page = doc.page(at: jumpPage - 1) {
            view.go(to: page)
            Task { @MainActor in
                self.jumpPage = nil
                self.pendingJumpMediaID = nil
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: MacPDFKitRepresentable
        nonisolated(unsafe) private var token: (any NSObjectProtocol)?
        init(parent: MacPDFKitRepresentable) { self.parent = parent }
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

// MARK: - 텍스트·마크다운·JSON·코드·자막 & diff 뷰어

private struct MacTextDocumentCanvasView: View {
    let stored: StoredReview
    let media: ReviewMedia
    let fileURL: URL
    @Bindable var editor: ReviewDraftEditor
    var onRequestInspector: () -> Void

    @Environment(HostModel.self) private var model
    @State private var textContent = ""
    @State private var diffLines: [ReviewDiffLine] = []
    @State private var compareRevision: Int?
    @State private var loadError: String?

    private var diffableRevisions: [ReviewRevisionSnapshot] {
        stored.item.revisions.filter { snap in
            snap.availableMediaIds.contains(media.id)
                && snap.media.first(where: { $0.id == media.id })?.isTextDiffable == true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !diffableRevisions.isEmpty && editor.selectedRevision == nil {
                HStack {
                    Picker("변경 비교", selection: $compareRevision) {
                        Text("원문 보기").tag(Optional<Int>.none)
                        ForEach(diffableRevisions) { snap in
                            Text("수정본 r\(snap.revision)과 비교").tag(Optional(snap.revision))
                        }
                    }
                    .frame(maxWidth: 260)
                    Spacer()
                }
            }

            if let loadError {
                Label(loadError, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            } else if compareRevision != nil {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(diffLines) { line in
                            HStack(spacing: 8) {
                                Text(line.oldLine.map(String.init) ?? "")
                                    .frame(width: 34, alignment: .trailing)
                                    .foregroundStyle(.secondary)
                                Text(line.newLine.map(String.init) ?? "")
                                    .frame(width: 34, alignment: .trailing)
                                    .foregroundStyle(.secondary)
                                Text(diffPrefix(line.kind))
                                    .foregroundStyle(diffTextColor(line.kind))
                                Text(line.text)
                                    .textSelection(.enabled)
                                Spacer(minLength: 0)
                            }
                            .font(.system(.caption, design: .monospaced))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(diffBackground(line.kind))
                        }
                    }
                }
                .frame(minHeight: 320, maxHeight: 520)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
            } else {
                let lines = textContent.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
                                let lineNo = idx + 1
                                let hasNote = editor.annotations.contains { $0.mediaId == media.id && $0.anchor.lineStart == lineNo }
                                HStack(alignment: .top, spacing: 8) {
                                    Button {
                                        editor.beginAnnotation(mediaId: media.id, anchor: .line(lineNo))
                                        onRequestInspector()
                                    } label: {
                                        Text("\(lineNo)")
                                            .font(.system(.caption2, design: .monospaced))
                                            .foregroundStyle(hasNote ? RDTheme.tint : .secondary)
                                            .frame(width: 40, alignment: .trailing)
                                    }
                                    .buttonStyle(.plain)
                                    .help("\(lineNo)번 줄에 코멘트 달기")
                                    Text(line)
                                        .font(.system(.caption, design: .monospaced))
                                        .textSelection(.enabled)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 1)
                                .background(hasNote ? RDTheme.tint.opacity(0.10) : Color.clear)
                                .id(lineNo)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .frame(minHeight: 320, maxHeight: 520)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
                    .onChange(of: editor.pendingHighlightLine) { _, targetLine in
                        guard let targetLine, editor.pendingHighlightMediaID == nil || editor.pendingHighlightMediaID == media.id else { return }
                        withAnimation { proxy.scrollTo(targetLine, anchor: .center) }
                        editor.pendingHighlightLine = nil
                        editor.pendingHighlightMediaID = nil
                    }
                }
            }
        }
        .task(id: fileURL) {
            compareRevision = nil
            await loadText()
        }
        .task(id: compareRevision) {
            await loadDiffIfNeeded()
        }
    }

    private func loadText() async {
        loadError = nil
        do {
            let text = try await Task.detached { () -> String in
                let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
                let slice = data.count > (2 << 20) ? Data(data.prefix(2 << 20)) : data
                guard let decoded = String(data: slice, encoding: .utf8) else {
                    throw NSError(domain: "ReviewText", code: 1, userInfo: [NSLocalizedDescriptionKey: String(localized: "UTF-8 텍스트로 디코딩할 수 없습니다.")])
                }
                return decoded
            }.value
            textContent = text
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func loadDiffIfNeeded() async {
        guard let rev = compareRevision,
              let snap = stored.item.revisionSnapshot(rev),
              let oldMedia = snap.media.first(where: { $0.id == media.id }) else {
            diffLines = []
            return
        }
        let oldURL = model.reviewDesk.mediaURL(for: stored, media: oldMedia, revision: rev)
        let current = textContent
        let computed = await Task.detached { () -> [ReviewDiffLine] in
            let oldText = (try? Data(contentsOf: oldURL, options: .mappedIfSafe)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            return ReviewDiff.diff(old: oldText, new: current)
        }.value
        diffLines = computed
    }

    private func diffPrefix(_ kind: ReviewDiffLine.Kind) -> String {
        switch kind {
        case .context: " "
        case .removed: "-"
        case .added: "+"
        }
    }

    private func diffTextColor(_ kind: ReviewDiffLine.Kind) -> Color {
        switch kind {
        case .context: .secondary
        case .removed: .red
        case .added: .green
        }
    }

    private func diffBackground(_ kind: ReviewDiffLine.Kind) -> Color {
        switch kind {
        case .context: .clear
        case .removed: .red.opacity(0.10)
        case .added: .green.opacity(0.10)
        }
    }
}

// MARK: - 웹 번들 컨테이너 & 일반 첨부

private struct MacWebBundleCanvasContainer: View {
    let stored: StoredReview
    let media: ReviewMedia
    let revision: Int?
    let extraBlockedHosts: [String]

    @Environment(HostModel.self) private var model
    @State private var resolved: (root: URL, entry: URL)?
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "lock.shield")
                    .foregroundStyle(RDTheme.tint)
                Text("격리 미리보기 · 로컬·사설망·Tailscale 접속 차단됨")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let errorText {
                Label(errorText, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .padding()
            } else if let resolved {
                ReviewMacWebBundleView(rootURL: resolved.root, entryURL: resolved.entry, extraBlockedHosts: extraBlockedHosts)
                    .id(resolved.root)
                    .frame(minHeight: 380, maxHeight: 560)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.separator.opacity(0.4)))
            } else {
                ProgressView("웹 번들 준비 중…")
                    .frame(maxWidth: .infinity, minHeight: 280)
            }
        }
        .task(id: "\(stored.id)-\(media.sha256)-\(revision ?? stored.item.revision)") {
            errorText = nil
            resolved = nil
            do {
                let entryURL = try await model.reviewDesk.prepareWebBundle(for: stored, media: media, revision: revision)
                let rootURL = media.entryPoint == nil ? entryURL.deletingLastPathComponent() : model.reviewDesk.webBundleRoot(for: media)
                resolved = (rootURL, entryURL)
            } catch {
                errorText = error.localizedDescription
            }
        }
    }
}

private struct MacGenericFileCanvasView: View {
    let media: ReviewMedia
    let fileURL: URL

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            MacQuickLookPreviewRepresentable(url: fileURL)
                .frame(minHeight: 280, maxHeight: 420)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.separator.opacity(0.4)))
            HStack {
                Button("기본 앱으로 열기") { NSWorkspace.shared.open(fileURL) }
                Button("Finder에서 보기") { NSWorkspace.shared.activateFileViewerSelecting([fileURL]) }
                Spacer()
                Text(media.contentType).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
        }
    }
}

struct MacQuickLookPreviewRepresentable: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal)!
        view.autostarts = true
        view.previewItem = url as NSURL
        return view
    }

    func updateNSView(_ nsView: QLPreviewView, context: Context) {
        if (nsView.previewItem as? URL) != url {
            nsView.previewItem = url as NSURL
        }
    }
}

private func formatTimecode(_ seconds: Double) -> String {
    let total = max(0, Int(seconds.rounded()))
    let m = total / 60
    let s = total % 60
    return String(format: "%d:%02d", m, s)
}

/// Mac 검토 컨텐츠를 크게 보고 ←/→ 단추·키보드로 넘기며 반복 재생·후보 선택하는 모달 갤러리.
private struct ReviewMacGallerySheet: View {
    let stored: StoredReview
    let mediaList: [ReviewMedia]
    let revision: Int?
    @Bindable var editor: ReviewDraftEditor
    let extraBlockedHosts: [String]
    let onRequestInspector: () -> Void
    let onClose: () -> Void

    @Environment(HostModel.self) private var model

    private var currentIndex: Int {
        if let id = editor.selectedMediaID, let idx = mediaList.firstIndex(where: { $0.id == id }) {
            return idx
        }
        return 0
    }

    private var activeMedia: ReviewMedia? {
        mediaList.indices.contains(currentIndex) ? mediaList[currentIndex] : mediaList.first
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                if let media = activeMedia {
                    Text(media.displayName).font(.headline).lineLimit(1)
                }
                if mediaList.count > 1 {
                    Text("\(currentIndex + 1) / \(mediaList.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(.secondary.opacity(0.14), in: Capsule())
                }
                Spacer()
                if stored.item.effectiveMode == .choice,
                   stored.item.state.isOpen,
                   let choiceGroup = stored.item.primaryChoiceGroup,
                   let media = activeMedia,
                   let option = stored.item.option(forMediaID: media.id, in: choiceGroup) {
                    let picked = (editor.selections[choiceGroup.id] ?? []).contains(option.id)
                    Button {
                        editor.toggleOption(option.id, in: choiceGroup) {
                            editor.scheduleAutosave(for: stored, desk: model.reviewDesk)
                        }
                    } label: {
                        Label(picked ? "선택됨 — \(option.label)" : "이 후보 선택 — \(option.label)",
                              systemImage: picked ? "checkmark.circle.fill" : "circle")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(picked ? .green : RDTheme.tint)
                }
                if mediaList.count > 1 {
                    Button { step(-1) } label: { Image(systemName: "chevron.left") }
                        .disabled(currentIndex <= 0)
                        .keyboardShortcut(.leftArrow, modifiers: [])
                    Button { step(1) } label: { Image(systemName: "chevron.right") }
                        .disabled(currentIndex >= mediaList.count - 1)
                        .keyboardShortcut(.rightArrow, modifiers: [])
                }
                Button("닫기", action: onClose)
                    .keyboardShortcut(.escape, modifiers: [])
            }

            if let media = activeMedia {
                let fileURL = model.reviewDesk.mediaURL(for: stored, media: media, revision: revision)
                let subtitles = stored.item.subtitles(for: media)
                Group {
                    switch media.kind {
                    case .video, .audio:
                        MacPlayableMediaViewer(
                            stored: stored,
                            media: media,
                            fileURL: fileURL,
                            subtitleURLs: subtitles.map { model.reviewDesk.mediaURL(for: stored, media: $0, revision: revision) },
                            editor: editor,
                            inGallery: true,
                            onRequestInspector: onRequestInspector
                        )
                    case .image:
                        GalleryMacImageView(url: fileURL)
                    case .document where media.isPDF:
                        MacGenericFileCanvasView(media: media, fileURL: fileURL)
                    case .webBundle:
                        MacWebBundleCanvasContainer(
                            stored: stored,
                            media: media,
                            revision: revision,
                            extraBlockedHosts: extraBlockedHosts
                        )
                    default:
                        MacGenericFileCanvasView(media: media, fileURL: fileURL)
                    }
                }
                .id(media.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(16)
        .frame(minWidth: 780, idealWidth: 920, minHeight: 560, idealHeight: 680)
    }

    private func step(_ delta: Int) {
        let next = currentIndex + delta
        guard mediaList.indices.contains(next) else { return }
        editor.selectMedia(mediaList[next].id)
    }
}

private struct GalleryMacImageView: View {
    let url: URL
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(.black.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .task(id: url) {
            image = await Task.detached { NSImage(contentsOf: url) }.value
        }
    }
}
