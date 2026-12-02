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

    private var displayedMediaList: [ReviewMedia] {
        if let rev = editor.selectedRevision, let snap = stored.item.revisionSnapshot(rev) {
            return snap.media
        }
        return stored.item.media
    }

    private var primarySelectableMedia: [ReviewMedia] {
        displayedMediaList.filter { $0.kind != .subtitle }
    }

    private var activeMedia: ReviewMedia? {
        if let id = editor.selectedMediaID, let found = primarySelectableMedia.first(where: { $0.id == id }) {
            return found
        }
        return primarySelectableMedia.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            mediaSelectorBar

            if let media = activeMedia {
                let fileURL = model.reviewDesk.mediaURL(for: stored, media: media, revision: editor.selectedRevision)
                let subtitles = stored.item.subtitles(for: media)
                mediaHeaderBar(media: media, fileURL: fileURL)
                canvasBody(for: media, at: fileURL, subtitles: subtitles)
            } else if let raw = stored.item.reviewUrl, let url = URL(string: raw) {
                linkOnlyCard(url: url)
            } else {
                ContentUnavailableView("미리볼 수 있는 첨부가 없습니다", systemImage: "doc.questionmark")
                    .frame(maxWidth: .infinity, minHeight: 240)
            }
        }
    }

    @ViewBuilder
    private var mediaSelectorBar: some View {
        if primarySelectableMedia.count > 1 || !stored.item.revisions.isEmpty {
            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(primarySelectableMedia) { media in
                            let selected = activeMedia?.id == media.id
                            let mediaVerdict = editor.mediaDecisions.first(where: { $0.mediaId == media.id })?.verdict
                            Button {
                                editor.selectedMediaID = media.id
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: ReviewsView.symbol(media.kind))
                                    Text(media.displayName)
                                        .lineLimit(1)
                                    if media.role == .thumbnail {
                                        Text("썸네일")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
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
                Spacer(minLength: 0)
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
        }
    }

    private func mediaHeaderBar(media: ReviewMedia, fileURL: URL) -> some View {
        HStack(spacing: 10) {
            Text(media.displayName)
                .font(.headline)
                .lineLimit(1)
            Text(ByteCountFormatter.string(fromByteCount: media.size, countStyle: .file))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            if let dims = media.dimensions {
                Text("\(dims.width)×\(dims.height)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if let duration = media.durationSeconds {
                Text(formatTimecode(duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if let pages = media.pageCount {
                Text("\(pages)쪽")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if let lines = media.lineCount {
                Text("\(lines)줄")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Finder에서 보기") {
                NSWorkspace.shared.activateFileViewerSelecting([fileURL])
            }
            .font(.caption)
            Button("이 파일에 코멘트") {
                editor.beginAnnotation(mediaId: media.id, anchor: .media())
                onRequestInspector()
            }
            .font(.caption)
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

    private func linkOnlyCard(url: URL) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("외부 웹 주소 검토", systemImage: "safari")
                .font(.headline)
            Text(url.absoluteString)
                .font(.callout.monospaced())
                .textSelection(.enabled)
            Link(destination: url) {
                Label("Safari에서 열기", systemImage: "arrow.up.right.square")
            }
            .buttonStyle(.borderedProminent)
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
    var onRequestInspector: () -> Void

    @State private var player: AVPlayer?
    @State private var currentTime: Double = 0
    @State private var cues: [WebVTT.Cue] = []
    @State private var timeObserver: Any?

    private var currentSubtitleText: String? {
        let active = WebVTT.active(cues, at: currentTime)
        guard !active.isEmpty else { return nil }
        return active.map(\.text).joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let player {
                let isVideo = media.kind == .video
                AVPlayerContainerView(
                    player: player,
                    showsFullScreenToggle: isVideo,
                    subtitle: isVideo ? currentSubtitleText : nil
                )
                .frame(minHeight: isVideo ? 320 : 88, maxHeight: isVideo ? 440 : 120)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(alignment: .bottom) {
                    if !isVideo {
                        ReviewPlayerSubtitle(text: currentSubtitleText)
                            .padding(.bottom, 42)
                    }
                }
            }
            HStack {
                Text("현재 위치: \(formatTimecode(currentTime))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Button("현재 시점에 코멘트") {
                    editor.beginAnnotation(mediaId: media.id, anchor: .timecode(currentTime))
                    onRequestInspector()
                }
                .buttonStyle(.bordered)
            }
        }
        .task(id: fileURL) {
            setupPlayer()
        }
        .onChange(of: editor.pendingSeekTime) { _, seekTo in
            guard let seekTo, editor.pendingSeekMediaID == nil || editor.pendingSeekMediaID == media.id else { return }
            let target = CMTime(seconds: seekTo, preferredTimescale: 600)
            player?.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            editor.pendingSeekTime = nil
            editor.pendingSeekMediaID = nil
        }
        .onDisappear {
            teardownPlayer()
        }
    }

    private func setupPlayer() {
        teardownPlayer()
        let avPlayer = AVPlayer(url: fileURL)
        self.player = avPlayer
        let interval = CMTime(seconds: 0.2, preferredTimescale: 600)
        timeObserver = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [self] time in
            MainActor.assumeIsolated {
                let sec = CMTimeGetSeconds(time)
                if sec.isFinite { currentTime = sec }
            }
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

    private func teardownPlayer() {
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        player?.pause()
        player = nil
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

private struct MacQuickLookPreviewRepresentable: NSViewRepresentable {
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
