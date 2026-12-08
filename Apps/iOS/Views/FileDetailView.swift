import AVFoundation
import PDFKit
import PhoneClientKit
import QuickLook
import QuickLookThumbnailing
import RDModels
import SwiftUI
import UniformTypeIdentifiers

/// 파일 하나의 상세: 받기 진행, 종류별 미리보기, 문서 정보, 열기·공유·파일 앱 링크.
struct FileDetailView: View {
    var item: FileItem
    var actions: PhoneActions
    var tunnelConnected: Bool

    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @Environment(\.mediaStreamModel) private var streamModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var quickLook: URL?
    @State private var confirmsDelete = false
    @State private var copied: String?
    /// 오디오·동영상 재생(스트리밍 또는 받은 파일). 지연 생성되는 List 칸이 아니라 이 화면이 들고 있어
    /// 칸이 화면 밖으로 스크롤돼도 이어진다.
    @State private var playback = MediaPlayback()
    @State private var isFullScreen = false
    /// 재생을 준비한 `mediaKey`.
    @State private var playbackKey: String?
    /// 진행 중인 다시 시도(Mac 목록 새로 받기 → 다시 연결). 화면을 떠나거나 파일이 바뀌면 취소한다.
    @State private var retryTask: Task<Void, Never>?
    @Namespace private var mediaZoom

    /// 받지 않은 오디오·동영상이면 스트리밍할 대상.
    private var streamResource: ResourceDescriptor? {
        guard item.received == nil, let resource = item.resource, streamModel != nil,
              MediaStreamType.isStreamable(fileName: resource.name) else { return nil }
        return resource
    }

    /// 받아 둔 오디오·동영상 파일.
    private var localMediaURL: URL? {
        guard let received = item.received, item.download != .downloading,
              let type = item.type, type.conforms(to: .audiovisualContent) else { return nil }
        return received.url
    }

    /// 재생할 대상. 바뀌면 재생을 새로 준비한다.
    private var mediaKey: String? {
        if let resource = streamResource { return Self.streamKey(id: resource.id, sha256: resource.sha256) }
        if let url = localMediaURL { return "local#\(url.path)#\(item.received?.sha256 ?? "")" }
        return nil
    }

    private static func streamKey(id: String, sha256: String) -> String {
        "stream#\(id)#\(sha256.lowercased())"
    }

    var body: some View {
        List {
            Section {
                header
            }
            statusSection
            if let resource = streamResource {
                Section("미리보기") {
                    StreamingMediaPreview(
                        resource: resource,
                        playback: playback,
                        isFullScreen: $isFullScreen,
                        retry: retryPlayback,
                        zoomNamespace: mediaZoom,
                        zoomSourceID: "file-media"
                    )
                }
            }
            if let file = item.received?.url, item.download != .downloading {
                Section("미리보기") {
                    FilePreview(
                        url: file,
                        type: item.type,
                        playback: playback,
                        isFullScreen: $isFullScreen,
                        retry: retryPlayback,
                        zoomNamespace: mediaZoom,
                        zoomSourceID: "file-media"
                    )
                }
            }
            infoSection
            linksSection
        }
        .listStyle(.insetGrouped)
        .readableListMargins(maxWidth: 760)
        .navigationTitle(item.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let file = item.received?.url, item.download != .downloading {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { quickLook = file } label: {
                        Label("빠른 보기", systemImage: "eye")
                    }
                    ShareLink(item: file) {
                        Label("공유", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .quickLookPreview($quickLook)
        .confirmationDialog("이 기기에서 지울까요?", isPresented: $confirmsDelete, titleVisibility: .visible) {
            Button("지우기", role: .destructive) {
                actions.deleteReceivedFile(item.name)
                if item.resource == nil { dismiss() }
            }
        } message: {
            Text(item.resource == nil ? "이 파일은 Mac 목록에 없어 다시 받을 수 없습니다." : "Mac 목록에 남아 있어 다시 받을 수 있습니다.")
        }
        .task(id: mediaKey) {
            // 전체 화면에서 돌아올 때는 재생을 그대로 이어 간다. 받기를 마쳤거나 파일이 바뀌면 멈추거나 새로 연결한다.
            guard playbackKey != mediaKey || (mediaKey != nil && playback.player == nil) else { return }
            startPlayback()
        }
        .onDisappear {
            // 전체 화면 덮개를 띄울 때도 불린다. 그때는 재생과 스트림을 그대로 둔다.
            // 덮개가 열린 채 이 화면이 빠지면 `MediaPlayback`의 deinit이 재생을 멈추고 임대를 놓는다.
            guard !isFullScreen else { return }
            retryTask?.cancel()
            retryTask = nil
            playback.stop()
            playbackKey = nil
        }
        .onChange(of: item.id) {
            retryTask?.cancel()
            retryTask = nil
        }
        .fullScreenCover(isPresented: $isFullScreen) {
            MediaFullScreenPlayer(
                playback: playback,
                title: item.name,
                source: playback.source ?? .local,
                showsCaptions: .constant(false),
                usesZoomTransition: true,
                retry: retryPlayback,
                onClose: { isFullScreen = false }
            )
            .navigationTransition(.zoom(sourceID: "file-media", in: mediaZoom))
        }
    }

    /// 지금 `mediaKey`로 재생을 준비한다. 다른 대상으로 바뀌었을 때만 전체 화면을 닫는다.
    /// 같은 대상을 다시 시도할 때는 전체 화면을 그대로 두고 새 재생을 붙인다.
    private func startPlayback(force: Bool = false) {
        let previousKey = playbackKey
        playbackKey = mediaKey
        let isSameTarget = previousKey == mediaKey
        if let resource = streamResource, let streamModel, let targetKey = mediaKey {
            if !isSameTarget { isFullScreen = false }
            playback.ensureStream(targetKey: targetKey, force: force) {
                MediaStreamLoader.make(model: streamModel, target: .resource(resource))
            }
        } else if let url = localMediaURL, let targetKey = mediaKey {
            // 스트리밍하던 것과 같은 파일(id와 SHA-256이 같다)을 다 받았으면 위치와 재생 상태를 이어 저장된 파일로 바꾼다.
            if playback.source == .streaming, let resource = item.resource, let sha256 = item.received?.sha256,
               previousKey == Self.streamKey(id: resource.id, sha256: sha256) {
                playback.switchToLocal(url, targetKey: targetKey)
            } else {
                if !isSameTarget { isFullScreen = false }
                playback.ensureLocal(url, targetKey: targetKey, force: force)
            }
        } else {
            isFullScreen = false
            playback.stop()
        }
    }

    /// 실패 뒤 다시 시도. 스트리밍이면 Mac 목록을 새로 받아(파일이 바뀌었을 수 있다) 다시 연결한다.
    /// 새로 받는 사이에 대상이 바뀌면 `.task(id: mediaKey)`가 새로 준비하므로 여기서는 그만둔다.
    private func retryPlayback() {
        retryTask?.cancel()
        let key = mediaKey
        let refreshes = streamResource != nil
        retryTask = Task {
            if refreshes { await actions.refresh() }
            guard !Task.isCancelled, mediaKey == key else { return }
            startPlayback(force: true)
        }
    }

    // MARK: 머리

    private var header: some View {
        HStack(spacing: 14) {
            FileThumbnail(url: item.received?.url, type: item.type)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name)
                    .font(.headline)
                    .lineLimit(3)
                    .textSelection(.enabled)
                Text(item.type?.localizedDescription ?? String(localized: "파일"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(item.size.formatted(.byteCount(style: .file)))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: 상태와 동작

    @ViewBuilder
    private var statusSection: some View {
        Section {
            switch item.download {
            case .downloading:
                if let progress = item.progress {
                    TransferProgressView(progress: progress)
                }
                Button(role: .destructive) {
                    if let id = item.resource?.id { actions.cancelDownload(id) }
                } label: {
                    Label("받기 취소", systemImage: "xmark.circle")
                }
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                downloadButton(title: "다시 받기")
            case nil:
                if item.received == nil {
                    downloadButton(title: "받기")
                } else {
                    if !item.isCurrent, item.resource != nil {
                        Label("Mac의 파일이 바뀌었습니다. 받아 둔 것은 이전 내용입니다.", systemImage: "arrow.triangle.2.circlepath")
                            .foregroundStyle(PhoneTheme.tint)
                        downloadButton(title: "새 내용 받기")
                    }
                    receivedActions
                }
            }
        } header: {
            Text("상태")
        } footer: {
            if item.download == .downloading {
                Text("앱을 닫아도 iOS가 계속 받습니다. 진행은 잠금 화면과 Dynamic Island에도 보입니다.")
            } else if item.resource != nil, item.received == nil || !item.isCurrent, !tunnelConnected {
                Text("받으려면 RemoteDebug VPN을 켜야 합니다.")
            }
        }
    }

    private func downloadButton(title: LocalizedStringKey) -> some View {
        Button {
            if let resource = item.resource { actions.downloadFile(resource) }
        } label: {
            Label(title, systemImage: "arrow.down.circle.fill")
                .font(.headline)
                .labelStyle(.titleAndIcon)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .frame(maxWidth: sizeClass == .regular ? 320 : .infinity)
        .frame(maxWidth: .infinity)
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
    }

    @ViewBuilder
    private var receivedActions: some View {
        if let file = item.received?.url {
            Button {
                quickLook = file
            } label: {
                Label("열기", systemImage: "eye")
            }
            ShareLink(item: file) {
                Label("다른 앱으로 보내기", systemImage: "square.and.arrow.up")
            }
            if let link = FilesAppLink.url(for: file.deletingLastPathComponent()) {
                Button {
                    openURL(link)
                } label: {
                    Label("파일 앱에서 보기", systemImage: "folder")
                }
            }
            Button(role: .destructive) {
                confirmsDelete = true
            } label: {
                Label("이 기기에서 지우기", systemImage: "trash")
            }
        }
    }

    // MARK: 정보

    private var infoSection: some View {
        Section("정보") {
            LabeledContent("종류", value: item.type?.localizedDescription ?? String(localized: "알 수 없음"))
            if let identifier = item.type?.identifier {
                LabeledContent("형식 식별자") { Text(identifier).font(.caption.monospaced()).textSelection(.enabled) }
            }
            LabeledContent("크기") {
                Text("\(item.size.formatted(.byteCount(style: .file))) (\(item.size.formatted())바이트)")
                    .monospacedDigit()
            }
            if let resource = item.resource {
                LabeledContent("Mac에서 보낸 시각", value: resource.publishedAt.formatted(date: .abbreviated, time: .shortened))
                if let project = resource.project { LabeledContent("구역", value: project.name) }
            }
            if let received = item.received {
                LabeledContent("이 기기에 저장", value: received.modifiedAt?.formatted(date: .abbreviated, time: .shortened) ?? String(localized: "알 수 없음"))
                LabeledContent("저장 위치", value: DeviceCopy.filesLocation(name: received.name))
            }
            if let sha = item.resource?.sha256 ?? item.received?.sha256 {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("SHA-256")
                        Spacer()
                        if item.received != nil, item.resource != nil {
                            Label(item.isCurrent ? "Mac과 같음" : "Mac과 다름", systemImage: item.isCurrent ? "checkmark.seal.fill" : "xmark.seal")
                                .font(.caption)
                                .foregroundStyle(item.isCurrent ? .green : .orange)
                        }
                    }
                    Text(sha)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            if let id = item.resource?.id {
                LabeledContent("파일 id") { Text(id).font(.caption.monospaced()).textSelection(.enabled) }
            }
        }
    }

    private var linksSection: some View {
        Section("복사") {
            copyButton(String(localized: "이름 복사"), item.name)
            if let sha = item.resource?.sha256 ?? item.received?.sha256 {
                copyButton(String(localized: "SHA-256 복사"), sha)
            }
            if let path = item.received?.url.path {
                copyButton(String(localized: "이 기기 안 경로 복사"), path)
            }
        }
    }

    private func copyButton(_ title: String, _ value: String) -> some View {
        Button {
            UIPasteboard.general.string = value
            copied = title
        } label: {
            Label(copied == title ? String(localized: "복사함") : title, systemImage: copied == title ? "checkmark" : "doc.on.doc")
        }
    }
}

/// 받는 중: 진행 막대, 바이트, 속도, 남은 시간.
struct TransferProgressView: View {
    var progress: FileTransferProgress

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("\(Int(progress.fraction * 100))%")
                        .font(.title2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(PhoneTheme.tint)
                    Spacer()
                    Text("\(progress.received.formatted(.byteCount(style: .file))) / \(progress.total.formatted(.byteCount(style: .file)))")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                ProgressView(value: progress.fraction)
                    .tint(PhoneTheme.tint)
                HStack {
                    if let speed = progress.bytesPerSecond(now: context.date) {
                        Text("\(Int64(speed).formatted(.byteCount(style: .file)))/초")
                    }
                    Spacer()
                    if let remaining = progress.remainingSeconds(now: context.date) {
                        Text("남은 시간 \(Duration.seconds(remaining).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2)))")
                    }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
        .accessibilityElement(children: .combine)
    }
}

/// 받은 파일의 썸네일. 없으면 종류 아이콘.
struct FileThumbnail: View {
    var url: URL?
    var type: UTType?
    var size: CGFloat = 64
    var cornerRadius: CGFloat = 12
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            } else {
                FileTypeIcon(type: type, size: size)
                    .background(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(PhoneTheme.tint.opacity(0.12)))
            }
        }
        .accessibilityHidden(true)
        .task(id: url) {
            guard let url else { image = nil; return }
            let targetSize = CGSize(width: size, height: size)
            let request = QLThumbnailGenerator.Request(fileAt: url, size: targetSize, scale: 3, representationTypes: .thumbnail)
            image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).uiImage
        }
    }
}

/// 종류별 미리보기: 이미지, 동영상·소리, PDF, 텍스트·JSON. 그 밖에는 iOS 미리보기를 안내한다.
struct FilePreview: View {
    var url: URL
    var type: UTType?
    let playback: MediaPlayback
    @Binding var isFullScreen: Bool
    let retry: () -> Void
    var preferredMediaHeight: CGFloat? = nil
    var zoomNamespace: Namespace.ID? = nil
    var zoomSourceID: String? = nil

    var body: some View {
        if let type, type.conforms(to: .image) {
            ImagePreview(url: url, preferredHeight: preferredMediaHeight)
        } else if let type, type.conforms(to: .audiovisualContent) {
            MediaPreview(
                url: url,
                isVideo: !type.conforms(to: .audio),
                playback: playback,
                isFullScreen: $isFullScreen,
                retry: retry,
                preferredHeight: preferredMediaHeight,
                zoomNamespace: zoomNamespace,
                zoomSourceID: zoomSourceID
            )
        } else if let type, type.conforms(to: .pdf) {
            PDFPreview(url: url, preferredHeight: preferredMediaHeight)
        } else if let type, type.conforms(to: .text) || type.conforms(to: .json) || type.conforms(to: .propertyList) || type.conforms(to: .sourceCode) {
            TextPreview(url: url, isJSON: type.conforms(to: .json), preferredHeight: preferredMediaHeight)
        } else {
            Text("이 형식은 여기서 미리 볼 수 없습니다. 위의 ‘열기’로 iOS 미리보기를 쓰거나 다른 앱으로 보내세요.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

private struct ImagePreview: View {
    var url: URL
    var preferredHeight: CGFloat? = nil
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var image: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: preferredHeight ?? MediaHeight.image.value(compact: 360, for: sizeClass))
                    .frame(maxWidth: .infinity)
                Text("\(Int(image.size.width * image.scale)) × \(Int(image.size.height * image.scale)) 픽셀")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .task(id: url) {
            image = await Task.detached { UIImage(contentsOfFile: url.path)?.preparingThumbnail(of: CGSize(width: 1600, height: 1600)) ?? UIImage(contentsOfFile: url.path) }.value
        }
    }
}

/// 받아 둔 오디오·동영상. 재생(`MediaPlayback`)은 `FileDetailView`가 들고 있다.
private struct MediaPreview: View {
    var url: URL
    var isVideo: Bool
    let playback: MediaPlayback
    @Binding var isFullScreen: Bool
    let retry: () -> Void
    var preferredHeight: CGFloat? = nil
    var zoomNamespace: Namespace.ID? = nil
    var zoomSourceID: String? = nil
    @State private var info: String?
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isVideo {
                InlineVideoOverlayPlayer(
                    playback: playback,
                    source: .local,
                    isFullScreen: $isFullScreen,
                    fullScreenAccessibilityID: "file.video.fullscreen",
                    height: preferredHeight ?? MediaHeight.video.value(compact: 240, for: sizeClass),
                    zoomNamespace: zoomNamespace,
                    zoomSourceID: zoomSourceID,
                    retry: retry
                )
            } else if let failure = playback.failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                Button("다시 시도", action: retry)
                    .buttonStyle(.bordered)
            } else {
                MediaTransportControls(playback: playback)
            }
            if let info {
                Text(info)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .task(id: url) {
            let asset = AVURLAsset(url: url)
            var parts: [String] = []
            if let duration = try? await asset.load(.duration), duration.seconds.isFinite {
                let length = Duration.seconds(duration.seconds).formatted(.time(pattern: duration.seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
                parts.append(String(localized: "길이 \(length)"))
            }
            if let track = try? await asset.loadTracks(withMediaType: .video).first,
               let size = try? await track.load(.naturalSize) {
                parts.append("\(Int(abs(size.width))) × \(Int(abs(size.height)))")
            }
            info = parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
    }
}

private struct PDFPreview: View {
    var url: URL
    var preferredHeight: CGFloat? = nil
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        let document = PDFDocument(url: url)
        VStack(alignment: .leading, spacing: 8) {
            PDFKitView(document: document)
                .frame(height: preferredHeight ?? MediaHeight.document.value(compact: 420, for: sizeClass))
            if let count = document?.pageCount {
                Text("\(count)쪽")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct PDFKitView: UIViewRepresentable {
    var document: PDFDocument?

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.document = document
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        if view.document !== document { view.document = document }
    }
}

private struct TextPreview: View {
    var url: URL
    var isJSON: Bool
    var preferredHeight: CGFloat? = nil
    @State private var text: String?
    @State private var summary: String?

    nonisolated static let limit = 64 * 1024

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let text {
                ScrollView([.vertical, .horizontal]) {
                    Text(text)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: preferredHeight ?? 360)
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
            if let summary {
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: url) {
            let isJSON = self.isJSON
            let result = await Task.detached { () -> (String, String) in
                guard let handle = try? FileHandle(forReadingFrom: url) else { return (String(localized: "읽지 못했습니다."), "") }
                defer { try? handle.close() }
                let data = (try? handle.read(upToCount: Self.limit + 1)) ?? Data()
                let truncated = data.count > Self.limit
                let body = data.prefix(Self.limit)
                if isJSON, !truncated, let object = try? JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed]),
                   let pretty = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
                    let text = String(decoding: pretty, as: UTF8.self)
                    let count = String(text.split(separator: "\n").count)
                    return (text, String(localized: "JSON · \(count)줄(정리해서 보임)"))
                }
                let text = String(decoding: body, as: UTF8.self)
                let lines = String(text.split(separator: "\n", omittingEmptySubsequences: false).count)
                let summary = truncated ? String(localized: "앞 64KB만 보임 · \(lines)줄")
                    : isJSON ? String(localized: "\(lines)줄 · JSON 형식이 아님") : String(localized: "\(lines)줄")
                return (text, summary)
            }.value
            text = result.0
            summary = result.1.isEmpty ? nil : result.1
        }
    }
}


// MARK: - 스트리밍 재생

extension EnvironmentValues {
    /// 받지 않은 오디오·동영상을 스트리밍할 때 쓰는 모델. 없으면 스트리밍 미리보기를 숨긴다.
    @Entry var mediaStreamModel: ClientModel? = nil
}

/// 아직 받지 않은 오디오·동영상 파일을 Mac에서 범위 요청으로 받아 바로 재생한다.
struct StreamingMediaPreview: View {
    let resource: ResourceDescriptor
    let playback: MediaPlayback
    @Binding var isFullScreen: Bool
    let retry: () -> Void
    var preferredMediaHeight: CGFloat? = nil
    var zoomNamespace: Namespace.ID? = nil
    var zoomSourceID: String? = nil

    private var isVideo: Bool { MediaStreamType.isStreamableVideo(fileName: resource.name) }
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isVideo {
                InlineVideoOverlayPlayer(
                    playback: playback,
                    source: .streaming,
                    isFullScreen: $isFullScreen,
                    fullScreenAccessibilityID: "file.video.fullscreen",
                    height: preferredMediaHeight ?? MediaHeight.video.value(compact: 240, for: sizeClass),
                    zoomNamespace: zoomNamespace,
                    zoomSourceID: zoomSourceID,
                    retry: retry
                )
            } else {
                MediaSourceBadge(source: .streaming)
                if let failure = playback.failure {
                    Label(failure, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                    Button("다시 시도", action: retry)
                        .buttonStyle(.bordered)
                } else {
                    MediaTransportControls(playback: playback)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

/// 재생 출처 표시: Mac에서 스트리밍 중인지, 이 iPhone에 저장된 파일인지.
struct MediaSourceBadge: View {
    enum Style {
        /// 목록 바탕 위.
        case standard
        /// 동영상 위. 어두운 바탕에 흰 글자.
        case overlay
    }

    let source: MediaPlayback.Source
    var style: Style = .standard

    private var color: Color { source == .streaming ? PhoneTheme.tint : .green }

    var body: some View {
        let label = Label(source == .streaming ? "스트리밍" : "저장됨",
                          systemImage: source == .streaming ? "dot.radiowaves.left.and.right" : "checkmark.circle.fill")
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
        switch style {
        case .standard:
            label
                .foregroundStyle(color)
                .background(color.opacity(0.12), in: Capsule())
        case .overlay:
            label
                .foregroundStyle(.white)
                .background(.black.opacity(0.55), in: Capsule())
        }
    }
}

/// 오디오 재생 단추, 위치 막대, 현재 시각과 전체 길이.
struct MediaTransportControls: View {
    let playback: MediaPlayback
    @State private var scrubbing: TimeInterval?

    var body: some View {
        HStack(spacing: 12) {
            Button {
                playback.togglePlay()
            } label: {
                ZStack {
                    if playback.isBuffering {
                        ProgressView()
                    } else {
                        Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title2)
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(playback.player == nil)
            .accessibilityLabel(playback.isPlaying ? Text("일시 정지") : Text("재생"))

            VStack(spacing: 2) {
                Slider(
                    value: Binding(get: { scrubbing ?? playback.current }, set: { scrubbing = $0 }),
                    in: 0...max(playback.duration ?? 0, 0.1),
                    onEditingChanged: { editing in
                        guard !editing, let target = scrubbing else { return }
                        playback.seek(to: target)
                        scrubbing = nil
                    }
                )
                .disabled(playback.duration == nil)
                .accessibilityLabel(Text("재생 위치"))
                HStack {
                    Text(Self.label(scrubbing ?? playback.current))
                    Spacer()
                    Text(playback.duration.map(Self.label) ?? "--:--")
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }

            Button {
                playback.toggleLoop()
            } label: {
                Image(systemName: "repeat")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(playback.isLooping ? PhoneTheme.tint : .secondary)
                    .frame(width: 34, height: 34)
                    .background(playback.isLooping ? PhoneTheme.tint.opacity(0.15) : Color.clear, in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("반복 재생"))
            .accessibilityValue(playback.isLooping ? Text("켬") : Text("끔"))
        }
    }

    /// `75` → `1:15`, 한 시간을 넘으면 `1:01:15`.
    static func label(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds.isFinite ? seconds : 0))
        let h = total / 3600, m = total / 60 % 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}
