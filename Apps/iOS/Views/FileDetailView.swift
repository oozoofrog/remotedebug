import AVFoundation
import PDFKit
import PhoneClientKit
import Photos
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
    var canOfferVPN: Bool = false
    var isVPNStarting: Bool = false
    var tunnelFailed: Bool = false
    var tunnelActive: Bool = false
    var tunnelAvailable: Bool = true

    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @Environment(\.mediaStreamModel) private var streamModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var quickLook: URL?
    @State private var confirmsDelete = false
    @State private var confirmsRemoteDelete = false
    @State private var remoteDeleteError: String?
    @State private var copied: String?
    /// 오디오·동영상 재생(스트리밍 또는 받은 파일). 지연 생성되는 List 칸이 아니라 이 화면이 들고 있어
    /// 칸이 화면 밖으로 스크롤돼도 이어진다.
    @State private var playback = MediaPlayback()
    @State private var isFullScreen = false
    /// 재생을 준비한 `mediaKey`.
    @State private var playbackKey: String?
    /// 진행 중인 다시 시도(Mac 목록 새로 받기 → 다시 연결). 화면을 떠나거나 파일이 바뀌면 취소한다.
    @State private var retryTask: Task<Void, Never>?
    /// 사용자가 "Mac에서 바로 재생"을 누른 `mediaKey`. 스트리밍은 누르기 전에는 시작하지 않는다.
    @State private var streamRequestedKey: String?
    /// 사진 앱에 저장한 결과 안내.
    @State private var photoNotice: String?
    @State private var isSavingToPhotos = false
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
                    .id(item.received)
                }
            }
            if let resource = streamResource {
                Section {
                    if streamRequestedKey == mediaKey {
                        StreamingMediaPreview(
                            resource: resource,
                            playback: playback,
                            isFullScreen: $isFullScreen,
                            retry: retryPlayback,
                            zoomNamespace: mediaZoom,
                            zoomSourceID: "file-media"
                        )
                    } else {
                        Button {
                            streamRequestedKey = mediaKey
                            startPlayback(force: true)
                        } label: {
                            Label("Mac에서 바로 재생", systemImage: "play.circle.fill")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                    }
                } header: {
                    Text("Mac에서 스트리밍")
                } footer: {
                    if streamRequestedKey != mediaKey {
                        Text(tunnelConnected
                             ? "받지 않고 Mac에서 바로 재생합니다. 재생하는 동안 Mac과 연결돼 있어야 합니다."
                             : (!tunnelAvailable
                                ? "이 기기에서는 VPN을 사용할 수 없어 Mac과 직접 연결돼 있을 때만 재생할 수 있습니다."
                                : "지금은 Mac에 연결돼 있지 않습니다. 아래에서 VPN을 켜거나 재생을 눌러 연결을 시도할 수 있습니다."))
                    }
                }
            }
            statusSection
            if item.received != nil, item.download != .downloading {
                Section("동작") {
                    receivedActions
                }
            }
            infoSection
            linksSection
        }
        .listStyle(.insetGrouped)
        .readableListMargins(maxWidth: 760)
        .navigationTitle(item.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            // 공유는 위쪽 단추 하나, 빠른 보기는 아래 "상태" 칸의 단추 하나로만 둔다.
            if let file = item.received?.url, item.download != .downloading {
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: file) {
                        Label("공유", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .quickLookPreview($quickLook)
        .confirmationDialog("이 기기에서 지울까요?", isPresented: $confirmsDelete, titleVisibility: .visible) {
            Button(item.resource == nil ? "지우기" : "기기 사본 지우기", role: .destructive) {
                // 사본은 다른 파일과 이름이 겹치면 `이름-2.확장자`로 저장되므로 실제 파일 이름으로 지운다.
                actions.deleteReceivedFile(item.received?.name ?? item.name)
                if item.resource == nil { dismiss() }
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text(item.resource == nil ? "Mac 목록에 이어진 파일이 아닙니다. 지우면 다시 받지 못할 수 있습니다." : "Mac 목록에 남아 있어 언제든 다시 받을 수 있습니다.")
        }
        .alert("사진에 저장", isPresented: Binding(get: { photoNotice != nil }, set: { if !$0 { photoNotice = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(photoNotice ?? "")
        }
        .confirmationDialog("Mac 공유 목록에서 삭제할까요?", isPresented: $confirmsRemoteDelete, titleVisibility: .visible) {
            Button("Mac에서 삭제", role: .destructive) {
                guard let resource = item.resource else { return }
                Task {
                    if let message = await actions.deleteSharedResource(resource.id) {
                        remoteDeleteError = message
                    } else if item.received == nil {
                        dismiss()
                    }
                }
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("'\(item.name)' 항목을 Mac의 공유 목록에서 삭제합니다. Mac의 원본 파일과 이 기기에 이미 받아 둔 사본은 유지됩니다.")
        }
        .alert("파일 삭제", isPresented: Binding(get: { remoteDeleteError != nil }, set: { if !$0 { remoteDeleteError = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(remoteDeleteError ?? "")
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
            // 화면을 떠났다 돌아오면 스트리밍을 다시 눌러야 시작한다.
            streamRequestedKey = nil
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
            // 스트리밍은 사용자가 "Mac에서 바로 재생"을 눌러야 시작한다(연결되지 않은 채 저절로 실패하지 않게).
            guard streamRequestedKey == targetKey else {
                isFullScreen = false
                playback.stop()
                return
            }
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

    private var needsMacTransferSection: Bool {
        if item.download != nil { return true }
        if item.received == nil { return true }
        return !item.isCurrent && item.resource != nil
    }

    @ViewBuilder
    private var statusSection: some View {
        if needsMacTransferSection {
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
                    downloadActionRow(title: "다시 받기")
                case nil:
                    if item.received == nil {
                        downloadActionRow(title: "받기")
                    } else if !item.isCurrent, item.resource != nil {
                        Label("Mac의 파일이 바뀌었습니다. 받아 둔 것은 이전 내용입니다.", systemImage: "arrow.triangle.2.circlepath")
                            .foregroundStyle(PhoneTheme.tint)
                        downloadActionRow(title: "새 내용 받기")
                    }
                }
                if !tunnelConnected, item.download != .downloading, item.resource != nil {
                    if canOfferVPN {
                        Button {
                            Task {
                                if tunnelFailed && tunnelActive {
                                    await actions.restartTunnel()
                                } else {
                                    await actions.connectTunnel()
                                }
                            }
                        } label: {
                            Label(
                                isVPNStarting
                                    ? String(localized: "VPN 켜는 중…")
                                    : (tunnelFailed ? String(localized: "다시 연결") : String(localized: "VPN 켜기")),
                                systemImage: "network"
                            )
                        }
                        .disabled(isVPNStarting)
                    } else if !tunnelAvailable {
                        Label("이 기기에서는 VPN을 사용할 수 없습니다. Mac과 같은 네트워크·케이블로 연결된 경우에만 받을 수 있습니다.", systemImage: "wifi.slash")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("받기")
            } footer: {
                if item.download == .downloading {
                    Text("앱을 닫아도 iOS가 계속 받습니다. 다만 앱이 멈춰 있는 동안에는 잠금 화면과 Dynamic Island의 퍼센트가 멈춘 것처럼 보일 수 있고, 다 받거나 앱을 다시 열면 실제 진행으로 바뀝니다.")
                } else if !tunnelConnected, canOfferVPN, item.resource != nil {
                    Text("지금은 Mac에 연결돼 있지 않습니다. 위에서 VPN을 켠 뒤 바로 받을 수 있습니다.")
                }
            }
        }
    }

    private func downloadActionRow(title: LocalizedStringKey) -> some View {
        Button {
            if let resource = item.resource { actions.downloadFile(resource) }
        } label: {
            Label(title, systemImage: "arrow.down.circle.fill")
                .font(.headline)
                .foregroundStyle(PhoneTheme.tint)
        }
    }

    @ViewBuilder
    private var receivedActions: some View {
        if let file = item.received?.url {
            Button {
                quickLook = file
            } label: {
                Label("빠른 보기", systemImage: "eye")
            }
            if let kind = photoKind {
                Button {
                    saveToPhotos(file, kind: kind)
                } label: {
                    Label(isSavingToPhotos ? "사진에 저장하는 중…" : "사진에 저장", systemImage: "photo.badge.plus")
                }
                .disabled(isSavingToPhotos)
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
            if item.resource != nil {
                Button(role: .destructive) {
                    confirmsRemoteDelete = true
                } label: {
                    Label("Mac에서 삭제", systemImage: "trash.slash")
                }
            }
        } else if item.resource != nil {
            Button(role: .destructive) {
                confirmsRemoteDelete = true
            } label: {
                Label("Mac에서 삭제", systemImage: "trash.slash")
            }
        }
    }

    /// 사진 앱에 저장할 수 있는 종류(이미지·동영상).
    private var photoKind: PHAssetResourceType? {
        guard let type = item.type else { return nil }
        if type.conforms(to: .image) { return .photo }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return .video }
        return nil
    }

    /// 받은 이미지·동영상의 사본을 사진 앱에 넣는다(추가 권한만 묻는다). 결과는 알림으로 보인다.
    private func saveToPhotos(_ file: URL, kind: PHAssetResourceType) {
        guard !isSavingToPhotos else { return }
        isSavingToPhotos = true
        Task {
            defer { isSavingToPhotos = false }
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                photoNotice = String(localized: "사진에 추가할 권한이 없습니다. 설정 앱의 RemoteDebug › 사진에서 ‘사진 추가’를 허용한 뒤 다시 시도하세요.")
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetCreationRequest.forAsset().addResource(with: kind, fileURL: file, options: nil)
                }
                photoNotice = String(localized: "사진 앱에 저장했습니다.")
            } catch {
                photoNotice = String(localized: "사진에 저장하지 못했습니다. 사진 앱이 받지 않는 형식일 수 있습니다. ‘공유’로 다른 앱에 보내 보세요.")
            }
        }
    }

    // MARK: 정보

    /// 누구나 읽는 정보만 바로 보이고, 개발자용 값(SHA-256, 형식 식별자, 파일 id, 바이트 수, 경로)은 "자세한 정보"에 접어 둔다.
    private var infoSection: some View {
        Section("정보") {
            LabeledContent("종류", value: item.type?.localizedDescription ?? String(localized: "알 수 없음"))
            LabeledContent("크기") {
                Text(item.size.formatted(.byteCount(style: .file)))
                    .monospacedDigit()
            }
            if let resource = item.resource {
                LabeledContent("Mac에서 보낸 시각", value: resource.publishedAt.formatted(date: .abbreviated, time: .shortened))
                if let project = resource.project { LabeledContent("프로젝트", value: project.name) }
            }
            if let received = item.received {
                LabeledContent("이 기기에 저장", value: received.modifiedAt?.formatted(date: .abbreviated, time: .shortened) ?? String(localized: "알 수 없음"))
                LabeledContent("저장 위치", value: DeviceCopy.filesLocation(name: received.name))
            }
            DisclosureGroup("자세한 정보") {
                LabeledContent("정확한 크기") {
                    Text("\(item.size.formatted())바이트").monospacedDigit()
                }
                if let identifier = item.type?.identifier {
                    LabeledContent("형식 식별자") { Text(identifier).font(.caption.monospaced()).textSelection(.enabled) }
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
                    copyButton(String(localized: "SHA-256 복사"), sha)
                }
                if let id = item.resource?.id {
                    LabeledContent("파일 id") { Text(id).font(.caption.monospaced()).textSelection(.enabled) }
                }
                if let path = item.received?.url.path {
                    copyButton(String(localized: "이 기기 안 경로 복사"), path)
                }
            }
        }
    }

    private var linksSection: some View {
        Section("복사") {
            copyButton(String(localized: "이름 복사"), item.name)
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

    /// 일반 텍스트·코드·JSON은 작은 썸네일에서 빈 흰 사각형처럼 보이므로 종류 아이콘을 쓴다.
    private var prefersTypeIcon: Bool {
        guard let type else { return false }
        return type.conforms(to: .plainText) || type.conforms(to: .sourceCode) || type.conforms(to: .json) || type.conforms(to: .propertyList)
    }

    var body: some View {
        Group {
            if let image, !prefersTypeIcon {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .background(Color(.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                    )
            } else {
                FileTypeIcon(type: type, size: size)
                    .background(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(PhoneTheme.tint.opacity(0.12)))
            }
        }
        .accessibilityHidden(true)
        .task(id: url) {
            guard let url, !prefersTypeIcon else { image = nil; return }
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
            Text("이 형식은 여기서 미리 볼 수 없습니다. 위의 ‘빠른 보기’를 누르거나 ‘공유’로 다른 앱에 보내세요.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

private struct ImagePreview: View {
    var url: URL
    var preferredHeight: CGFloat? = nil
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        PreviewImage(url: url, maxPixels: 4096) { preview in
            VStack(alignment: .leading, spacing: 8) {
                ZoomablePreview(image: preview.image)
                    .aspectRatio(preview.image.size.width / preview.image.size.height, contentMode: .fit)
                    .frame(maxHeight: preferredHeight ?? MediaHeight.image.value(compact: 360, for: sizeClass))
                    .frame(maxWidth: .infinity)
                Text("\(Int(preview.pixels.width)) × \(Int(preview.pixels.height)) 픽셀")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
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

    @State private var document: PDFDocument?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PDFKitView(document: document)
                .frame(height: preferredHeight ?? MediaHeight.document.value(compact: 420, for: sizeClass))
            if let count = document?.pageCount {
                Text("\(count)쪽")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: url) {
            if document?.documentURL != url { document = PDFDocument(url: url) }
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
        let label = HStack(spacing: 4) {
            Image(systemName: source == .streaming ? "dot.radiowaves.left.and.right" : "checkmark.circle.fill")
            Text(source == .streaming ? String(localized: "스트리밍") : String(localized: "저장됨"))
        }
        .font(.caption.weight(.medium))
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        switch style {
        case .standard:
            label
                .foregroundStyle(color)
                .lineLimit(1)
                .fixedSize()
                .background(color.opacity(0.12), in: Capsule())
        case .overlay:
            label
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize()
                .background(.black.opacity(0.55), in: Capsule())
        }
    }
}

/// 스트리밍 출처 및 적응형 대역폭(화질) 선택 배지.
/// 저장됨 또는 일반 스트림이면 기존 `MediaSourceBadge`와 동일하게 보이고,
/// 검토 동영상 ABR 스트림이면 현재 자동 해상도 표시와 수동 전환 메뉴를 제공한다.
struct MediaStreamQualityBadge: View {
    let playback: MediaPlayback
    let source: MediaPlayback.Source
    var style: MediaSourceBadge.Style = .overlay

    var body: some View {
        if source == .streaming, let adaptive = playback.adaptiveState, adaptive.hasVariants || adaptive.isPreparingAdaptive {
            if adaptive.hasVariants {
                Menu {
                    Section {
                        Text(statusSummary(adaptive))
                    }
                    Button {
                        playback.selectStreamQuality(.auto)
                    } label: {
                        if adaptive.selection == .auto {
                            Label("자동 (통신 상태 맞춤)", systemImage: "checkmark")
                        } else {
                            Text("자동 (통신 상태 맞춤)")
                        }
                    }
                    Divider()
                    ForEach(adaptive.variants.reversed()) { variant in
                        Button {
                            playback.selectStreamQuality(.tier(variant.id))
                        } label: {
                            let title = "\(variant.label) · \(variant.formattedBandwidth)"
                            if adaptive.selection == .tier(variant.id) {
                                Label(title, systemImage: "checkmark")
                            } else {
                                Text(title)
                            }
                        }
                    }
                    Divider()
                    Button {
                        playback.selectStreamQuality(.original)
                    } label: {
                        if adaptive.selection == .original {
                            Label("원본 파일 그대로", systemImage: "checkmark")
                        } else {
                            Text("원본 파일 그대로")
                        }
                    }
                } label: {
                    pillLabel(title: pillTitle(adaptive), interactive: true)
                }
                .accessibilityIdentifier("review.stream.quality")
                .accessibilityLabel(Text("스트림 화질 선택"))
            } else {
                pillLabel(title: String(localized: "스트리밍 · 자동 준비 중"), interactive: false)
            }
        } else {
            MediaSourceBadge(source: source, style: style)
        }
    }

    private func pillTitle(_ adaptive: StreamAdaptiveState) -> String {
        switch adaptive.selection {
        case .auto:
            if let active = adaptive.activeVariant {
                return String(localized: "자동 · \(active.label)")
            }
            return String(localized: "자동")
        case .original:
            return String(localized: "원본")
        case .tier(let id):
            let label = adaptive.variants.first(where: { $0.id == id })?.label ?? id.rawValue
            return label
        }
    }

    private func statusSummary(_ adaptive: StreamAdaptiveState) -> String {
        var parts: [String] = []
        if let active = adaptive.activeVariant {
            parts.append(String(localized: "현재 \(active.label)"))
        }
        if let bps = adaptive.estimatedBandwidthBps, bps > 0 {
            parts.append(ReviewStreamVariant.formatBitrate(bps))
        }
        if parts.isEmpty {
            return String(localized: "통신 상태에 맞춰 화질 자동 조절")
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func pillLabel(title: String, interactive: Bool) -> some View {
        let content = HStack(spacing: 4) {
            Image(systemName: "dot.radiowaves.left.and.right")
            Text(title)
            if interactive {
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .opacity(0.85)
            }
        }
        .font(.caption.weight(.medium))
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 8)
        .padding(.vertical, 3)

        switch style {
        case .standard:
            content
                .foregroundStyle(PhoneTheme.tint)
                .lineLimit(1)
                .fixedSize()
                .background(PhoneTheme.tint.opacity(0.12), in: Capsule())
        case .overlay:
            content
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize()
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
