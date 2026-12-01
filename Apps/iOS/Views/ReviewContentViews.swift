import AVKit
import PDFKit
import PhoneClientKit
import QuickLook
import RDModels
import SwiftUI
import UIKit

/// iOS 검토 상세의 첨부 미디어 뷰어(동영상·오디오·이미지·PDF·텍스트/diff·웹 번들·일반 파일).
struct ReviewMediaViewerSection: View {
    let model: ClientModel
    let item: ReviewItem
    let media: ReviewMedia
    let revision: Int?
    @Bindable var draft: iOSReviewDraftState

    private var effectiveRevision: Int { revision ?? item.revision }
    private var mediaTaskID: String { "\(item.id)-\(media.id)-\(media.sha256)-\(effectiveRevision)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !isAvailableInSelectedRevision {
                ContentUnavailableView("이 수정본에는 파일이 보관되지 않았습니다", systemImage: "archivebox")
                    .frame(maxWidth: .infinity, minHeight: 180)
            } else {
                switch media.kind {
                case .video, .audio:
                    ReviewPlayableSection(model: model, item: item, media: media, revision: revision, draft: draft)
                case .image:
                    ReviewImageSection(model: model, item: item, media: media, revision: revision, draft: draft)
                case .document where media.isPDF:
                    ReviewPDFSection(model: model, item: item, media: media, revision: revision, draft: draft)
                case .document, .subtitle:
                    ReviewTextSection(model: model, item: item, media: media, revision: revision, draft: draft)
                case .webBundle:
                    ReviewBundleSection(model: model, item: item, media: media, revision: revision)
                case .file:
                    ReviewGenericFileSection(model: model, item: item, media: media, revision: revision)
                }
            }
            if item.state.isOpen {
                HStack {
                    Spacer()
                    Button("이 첨부에 코멘트") {
                        draft.beginAnnotation(mediaId: media.id, anchor: .media())
                    }
                    .font(.caption)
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

    @State private var player: AVPlayer?
    @State private var cues: [WebVTT.Cue] = []
    @State private var subtitleError: String?
    @State private var showsCaptions = true
    @State private var current: TimeInterval = 0
    @State private var observer: Any?

    private var taskKey: String { "\(item.id)-\(media.id)-\(media.sha256)-\(revision ?? item.revision)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            playerBox
            if item.state.isOpen && player != nil {
                HStack {
                    Text(WebVTT.format(current))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("현재 시점에 코멘트") {
                        draft.beginAnnotation(mediaId: media.id, anchor: .timecode(current))
                    }
                    .font(.subheadline)
                }
            }
            if !cues.isEmpty {
                Toggle("자막 겹쳐 보기", isOn: $showsCaptions)
                DisclosureGroup("자막 \(String(cues.count))줄") {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(cues) { cue in
                            Button { player?.seek(to: CMTime(seconds: cue.start, preferredTimescale: 600)) } label: {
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
            if let subtitleError { Text(subtitleError).font(.footnote).foregroundStyle(.orange) }
        }
        .task(id: taskKey) { await prepare() }
        .onChange(of: draft.pendingSeekTime) { _, seek in
            guard let seek, draft.pendingSeekMediaID == nil || draft.pendingSeekMediaID == media.id else { return }
            player?.seek(to: CMTime(seconds: seek, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            draft.pendingSeekTime = nil
            draft.pendingSeekMediaID = nil
        }
        .onDisappear { stopObserving(); player?.pause() }
    }

    @ViewBuilder
    private var playerBox: some View {
        let state = model.reviewMediaState(for: item, media: media, revision: revision)
        ZStack(alignment: .bottom) {
            if let player {
                VideoPlayer(player: player)
            } else {
                Color.black.opacity(0.85)
                switch state {
                case .downloading(let received, let total):
                    VStack(spacing: 8) {
                        ProgressView(value: Double(received), total: Double(max(total, 1))).tint(.white).frame(maxWidth: 220)
                        Text("받는 중 \(ByteCountFormatter.string(fromByteCount: received, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))")
                            .font(.caption).foregroundStyle(.white)
                    }
                case .failed(let msg):
                    VStack(spacing: 8) {
                        Text(msg).font(.footnote).foregroundStyle(.white).multilineTextAlignment(.center)
                        Button("다시 받기") { Task { await prepare(force: true) } }.buttonStyle(.borderedProminent)
                    }
                    .padding()
                default:
                    ProgressView().tint(.white)
                }
            }
            if showsCaptions, player != nil {
                let text = WebVTT.active(cues, at: current).map(\.text).joined(separator: "\n")
                if !text.isEmpty {
                    Text(text)
                        .font(.callout.weight(.semibold)).foregroundStyle(.white).multilineTextAlignment(.center)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
                        .padding(.bottom, 44)
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(height: media.kind == .video ? 260 : 120)
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func prepare(force: Bool = false) async {
        stopObserving()
        player?.pause()
        player = nil
        cues = []
        subtitleError = nil
        current = 0
        await model.loadReviewMedia(item, media, revision: revision)
        if case .ready(let url) = model.reviewMediaState(for: item, media: media, revision: revision) {
            let next = AVPlayer(url: url)
            player = next
            observer = next.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { time in
                MainActor.assumeIsolated {
                    if time.seconds.isFinite { current = time.seconds }
                }
            }
        }
        if let subtitle = item.subtitles(for: media).first {
            await model.loadReviewMedia(item, subtitle, revision: revision)
            if case .ready(let url) = model.reviewMediaState(for: item, media: subtitle, revision: revision) {
                do { cues = try WebVTT.parse(String(contentsOf: url, encoding: .utf8)) }
                catch { subtitleError = String(localized: "자막을 읽지 못했습니다(WEBVTT 파일이 아닙니다).") }
            }
        }
    }

    private func stopObserving() {
        if let observer, let player { player.removeTimeObserver(observer) }
        observer = nil
    }
}

// MARK: - 이미지 · 핀 · 비교

private struct ReviewImageSection: View {
    let model: ClientModel
    let item: ReviewItem
    let media: ReviewMedia
    let revision: Int?
    @Bindable var draft: iOSReviewDraftState

    @State private var zoomed = false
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
                if item.state.isOpen {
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
                Button { zoomed = true } label: {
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
        .fullScreenCover(isPresented: $zoomed) {
            NavigationStack {
                ZoomableImageView(url: readyURL(media, rev: revision))
                    .background(Color.black)
                    .navigationTitle(media.displayName)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("닫기") { zoomed = false } }
                    }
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
            .frame(height: 260)
            .frame(maxWidth: .infinity)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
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
    @State private var scale: CGFloat = 1
    @State private var base: CGFloat = 1

    var body: some View {
        if let url, let img = UIImage(contentsOfFile: url.path) {
            Image(uiImage: img)
                .resizable()
                .scaledToFit()
                .scaleEffect(scale)
                .gesture(MagnifyGesture()
                    .onChanged { scale = min(max(base * $0.magnification, 1), 6) }
                    .onEnded { _ in base = scale })
                .onTapGesture(count: 2) { scale = scale > 1 ? 1 : 2.5; base = scale }
        } else {
            ProgressView().tint(.white)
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

    @State private var currentPage = 1
    @State private var totalPages = 1
    private var taskKey: String { "\(item.id)-\(media.id)-\(media.sha256)-\(revision ?? item.revision)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if case .ready(let url) = model.reviewMediaState(for: item, media: media, revision: revision) {
                iOSPDFKitView(url: url, currentPage: $currentPage, totalPages: $totalPages, jumpPage: $draft.pendingJumpPage, mediaID: media.id, jumpMediaID: $draft.pendingJumpMediaID)
                    .frame(height: 440)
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
                .frame(maxHeight: 360)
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
                    .frame(maxHeight: 360)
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

    @State private var resolved: (rootURL: URL, entryURL: URL)?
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
                .frame(height: 440)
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
    @State private var quickLookURL: URL?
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
            if case .ready(let url) = model.reviewMediaState(for: item, media: media, revision: revision) {
                HStack(spacing: 12) {
                    Button("미리보기") { quickLookURL = url }
                        .buttonStyle(.borderedProminent)
                    ShareLink(item: url) { Label("공유", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.bordered)
                }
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
        .sheet(isPresented: Binding(get: { quickLookURL != nil }, set: { if !$0 { quickLookURL = nil } })) {
            if let quickLookURL {
                iOSQuickLookSheet(url: quickLookURL)
            }
        }
    }
}

private struct iOSQuickLookSheet: UIViewControllerRepresentable {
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
