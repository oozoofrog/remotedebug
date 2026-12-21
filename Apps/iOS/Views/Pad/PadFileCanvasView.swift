import PhoneClientKit
import Photos
import QuickLook
import RDModels
import SwiftUI
import UIKit

/// iPad 전용 파일 캔버스: `.insetGrouped` 단일 리스트 대신 전체 폭 미리보기 무대와 접을 수 있는 우측 정보 인스펙터.
struct PadFileCanvasView: View {
    var item: FileItem
    var actions: PhoneActions
    var tunnelConnected: Bool
    var canOfferVPN: Bool = false
    var isVPNStarting: Bool = false
    var tunnelFailed: Bool = false
    var tunnelActive: Bool = false
    var tunnelAvailable: Bool = true
    var managesOwnInspector: Bool = true

    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @Environment(\.mediaStreamModel) private var streamModel
    @State private var quickLook: URL?
    @State private var confirmsDelete = false
    @State private var confirmsRemoteDelete = false
    @State private var remoteDeleteError: String?
    @State private var showsInspector = false
    @State private var canvasHeight: CGFloat = 0
    @State private var playback = MediaPlayback()
    @State private var isFullScreen = false
    @State private var playbackKey: String?
    @State private var retryTask: Task<Void, Never>?
    @State private var streamRequestedKey: String?
    @State private var photoNotice: String?
    @State private var isSavingToPhotos = false
    @Namespace private var mediaZoom

    private var streamResource: ResourceDescriptor? {
        guard item.received == nil, let resource = item.resource, streamModel != nil,
              MediaStreamType.isStreamable(fileName: resource.name) else { return nil }
        return resource
    }

    private var localMediaURL: URL? {
        guard let received = item.received, item.download != .downloading,
              let type = item.type, type.conforms(to: .audiovisualContent) else { return nil }
        return received.url
    }

    private var mediaKey: String? {
        if let resource = streamResource { return Self.streamKey(id: resource.id, sha256: resource.sha256) }
        if let url = localMediaURL { return "local#\(url.path)#\(item.received?.sha256 ?? "")" }
        return nil
    }

    private static func streamKey(id: String, sha256: String) -> String {
        "stream#\(id)#\(sha256.lowercased())"
    }

    private var stageMediaHeight: CGFloat {
        guard canvasHeight > 0 else { return 520 }
        return min(680, max(360, canvasHeight - 230))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: PadLayout.cardSpacing) {
                headerAndActionBar
                transferAndUpdateBanners

                if let resource = streamResource {
                    PadSurfaceCard(padding: 16, cornerRadius: 16) {
                        if streamRequestedKey == mediaKey {
                            StreamingMediaPreview(
                                resource: resource,
                                playback: playback,
                                isFullScreen: $isFullScreen,
                                retry: retryPlayback,
                                preferredMediaHeight: stageMediaHeight,
                                zoomNamespace: mediaZoom,
                                zoomSourceID: "file-media"
                            )
                        } else {
                            ContentUnavailableView {
                                Label("Mac에서 바로 재생", systemImage: "play.circle.fill")
                            } description: {
                                Text(tunnelConnected
                                     ? "받지 않고 Mac에서 바로 재생합니다. 재생하는 동안 Mac과 연결돼 있어야 합니다."
                                     : "지금은 Mac에 연결돼 있지 않습니다. 재생을 누르면 연결을 시도합니다.")
                            } actions: {
                                Button {
                                    streamRequestedKey = mediaKey
                                    startPlayback(force: true)
                                } label: {
                                    Label("Mac에서 바로 재생", systemImage: "play.circle.fill")
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.large)
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                } else if let file = item.received?.url, item.download != .downloading {
                    PadSurfaceCard(padding: 16, cornerRadius: 16) {
                        FilePreview(
                            url: file,
                            type: item.type,
                            playback: playback,
                            isFullScreen: $isFullScreen,
                            retry: retryPlayback,
                            preferredMediaHeight: stageMediaHeight,
                            zoomNamespace: mediaZoom,
                            zoomSourceID: "file-media"
                        )
                        .id(item.received)
                    }
                } else if item.download == nil && item.received == nil {
                    PadSurfaceCard(padding: 28, cornerRadius: 16) {
                        ContentUnavailableView {
                            Label("아직 받지 않은 파일", systemImage: FileTypeIcon.symbol(for: item.type))
                        } description: {
                            Text(tunnelConnected
                                ? "위의 ‘받기’ 단추를 누르면 이 iPad에 내려받아 미리 보고 공유할 수 있습니다."
                                : (canOfferVPN
                                   ? "지금은 Mac에 연결돼 있지 않습니다. 아래에서 VPN을 켠 뒤 바로 받을 수 있습니다."
                                   : "이 기기에서는 VPN을 사용할 수 없습니다. Mac과 같은 네트워크·케이블로 연결된 경우에만 받을 수 있습니다."))
                        } actions: {
                            HStack(spacing: 10) {
                                if !tunnelConnected, canOfferVPN {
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
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.large)
                                    .disabled(isVPNStarting)
                                }
                                if let resource = item.resource {
                                    Button {
                                        actions.downloadFile(resource)
                                    } label: {
                                        Label("받기", systemImage: "arrow.down.circle.fill")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.large)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            .frame(maxWidth: 1120, alignment: .leading)
            .padding(PadLayout.canvasPadding)
            .frame(maxWidth: .infinity)
        }
        .padCanvasBackground()
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { canvasHeight = $0 }
        .modifier(PadFileOwnInspectorModifier(
            enabled: managesOwnInspector,
            item: item,
            showsInspector: $showsInspector,
            quickLook: $quickLook
        ))
        .quickLookPreview($quickLook)
        .confirmationDialog("이 기기에서 지울까요?", isPresented: $confirmsDelete, titleVisibility: .visible) {
            Button(item.resource == nil ? "지우기" : "기기 사본 지우기", role: .destructive) {
                actions.deleteReceivedFile(item.received?.name ?? item.name)
                if item.resource == nil { dismiss() }
            }
        } message: {
            Text(item.resource == nil ? "이 파일은 Mac 목록에 없어 다시 받을 수 없습니다." : "Mac 목록에 남아 있어 다시 받을 수 있습니다.")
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
        .alert("사진 앱", isPresented: Binding(get: { photoNotice != nil }, set: { if !$0 { photoNotice = nil } })) {
            Button("확인", role: .cancel) { photoNotice = nil }
        } message: {
            Text(photoNotice ?? "")
        }
        .task(id: mediaKey) {
            guard playbackKey != mediaKey || (mediaKey != nil && playback.player == nil) else { return }
            startPlayback()
        }
        .onDisappear {
            guard !isFullScreen else { return }
            showsInspector = false
            retryTask?.cancel()
            retryTask = nil
            streamRequestedKey = nil
            playback.stop()
            playbackKey = nil
        }
        .onChange(of: item.id) {
            retryTask?.cancel()
            retryTask = nil
            streamRequestedKey = nil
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

    // MARK: - 상단 헤더 · 동작 바

    private var headerAndActionBar: some View {
        PadSurfaceCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 14) {
                    FileThumbnail(url: item.received?.url, type: item.type, size: 56, cornerRadius: 12)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.name)
                            .font(.headline)
                            .lineLimit(2)
                            .textSelection(.enabled)
                        HStack(spacing: 6) {
                            Text(item.type?.localizedDescription ?? String(localized: "파일"))
                            Text("·")
                            Text(item.size.formatted(.byteCount(style: .file)))
                                .monospacedDigit()
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if item.received != nil {
                        PadStatusPill(
                            item.isCurrent || item.resource == nil ? "저장됨" : "이전 버전",
                            systemImage: item.isCurrent || item.resource == nil ? "checkmark.circle.fill" : "arrow.triangle.2.circlepath",
                            color: item.isCurrent || item.resource == nil ? .green : PhoneTheme.tint
                        )
                    }
                }

                Divider()

                ScrollView(.horizontal) {
                    primaryActions
                        .lineLimit(1)
                }
                .scrollIndicators(.hidden)
            }
        }
    }

    @ViewBuilder
    private var primaryActions: some View {
        switch item.download {
        case .downloading:
            Button(role: .destructive) {
                if let id = item.resource?.id { actions.cancelDownload(id) }
            } label: {
                Label("받기 취소", systemImage: "xmark.circle")
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(.bordered)
        case .failed:
            Button {
                if let resource = item.resource { actions.downloadFile(resource) }
            } label: {
                Label("다시 받기", systemImage: "arrow.down.circle.fill")
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(.borderedProminent)
        case nil:
            if item.received == nil {
                Button {
                    if let resource = item.resource { actions.downloadFile(resource) }
                } label: {
                    Label("받기", systemImage: "arrow.down.circle.fill")
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.borderedProminent)
            } else if let file = item.received?.url {
                HStack(spacing: 8) {
                    if !item.isCurrent, let resource = item.resource {
                        Button {
                            actions.downloadFile(resource)
                        } label: {
                            Label("새 내용 받기", systemImage: "arrow.down.circle.fill")
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Button {
                        quickLook = file
                    } label: {
                        Label("빠른 보기", systemImage: "eye")
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.bordered)

                    ShareLink(item: file) {
                        Label("공유", systemImage: "square.and.arrow.up")
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.bordered)

                    if let kind = photoKind {
                        Button {
                            saveToPhotos(file, kind: kind)
                        } label: {
                            Label(isSavingToPhotos ? "저장 중…" : "사진에 저장", systemImage: "photo.badge.plus")
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isSavingToPhotos)
                    }

                    if let link = FilesAppLink.url(for: file.deletingLastPathComponent()) {
                        Button {
                            openURL(link)
                        } label: {
                            Label("파일 앱", systemImage: "folder")
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .buttonStyle(.bordered)
                    }

                    Button(role: .destructive) {
                        confirmsDelete = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("이 기기에서 지우기")

                    if item.resource != nil {
                        Button(role: .destructive) {
                            confirmsRemoteDelete = true
                        } label: {
                            Label("Mac에서 삭제", systemImage: "trash.slash")
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            } else if item.resource != nil {
                Button(role: .destructive) {
                    confirmsRemoteDelete = true
                } label: {
                    Label("Mac에서 삭제", systemImage: "trash.slash")
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    @ViewBuilder
    private var transferAndUpdateBanners: some View {
        if item.download == .downloading, let progress = item.progress {
            PadSurfaceCard(accentBorder: PhoneTheme.tint.opacity(0.6), borderWidth: 1.5) {
                VStack(alignment: .leading, spacing: 8) {
                    TransferProgressView(progress: progress)
                    Text("앱을 닫아도 iOS가 계속 받습니다. 다만 앱이 멈춰 있는 동안에는 잠금 화면과 Dynamic Island의 퍼센트가 멈춘 것처럼 보일 수 있고, 다 받거나 앱을 다시 열면 실제 진행으로 바뀝니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } else if case .failed(let message) = item.download {
            PadSurfaceCard(accentBorder: .orange.opacity(0.6), borderWidth: 1.5) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        } else if item.received != nil && !item.isCurrent && item.resource != nil {
            PadSurfaceCard(accentBorder: PhoneTheme.tint.opacity(0.6), borderWidth: 1.5) {
                Label("Mac의 파일이 바뀌었습니다. 받아 둔 것은 이전 내용입니다.", systemImage: "arrow.triangle.2.circlepath")
                    .foregroundStyle(PhoneTheme.tint)
            }
        }
    }

    private var photoKind: PHAssetResourceType? {
        guard let type = item.type else { return nil }
        if type.conforms(to: .image) { return .photo }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return .video }
        return nil
    }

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

    // MARK: - 미디어 재생 수명 주기

    private func startPlayback(force: Bool = false) {
        let previousKey = playbackKey
        playbackKey = mediaKey
        let isSameTarget = previousKey == mediaKey
        if let resource = streamResource, let streamModel, let targetKey = mediaKey {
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
}

/// iPad 전용 링크 상세 캔버스: 링크 히어로 카드 + 구성 분해 카드 + 메타데이터.
struct PadLinkCanvasView: View {
    var resource: ResourceDescriptor
    var deleteFromMac: (@MainActor @Sendable () async -> String?)? = nil
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @State private var openFailed = false
    @State private var copied = false
    @State private var confirmsRemoteDelete = false
    @State private var remoteDeleteError: String?

    private var url: URL? { resource.link.flatMap(URL.init(string:)) }
    private var components: URLComponents? { url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: PadLayout.cardSpacing) {
                PadSurfaceCard {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 12) {
                            Image(systemName: LinkDetailView.isWeb(resource.link) ? "safari" : "arrow.up.forward.app")
                                .font(.title2)
                                .foregroundStyle(PhoneTheme.tint)
                                .frame(width: 48, height: 48)
                                .background(PhoneTheme.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(resource.name).font(.headline)
                                Text(resource.link ?? "")
                                    .font(.callout.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }

                        ScrollView(.horizontal) {
                            HStack(spacing: 10) {
                                if let url {
                                    Button {
                                        openFailed = false
                                        openURL(url) { accepted in openFailed = !accepted }
                                    } label: {
                                        Label(
                                            LinkDetailView.isWeb(resource.link) ? "Safari에서 열기" : "앱에서 열기",
                                            systemImage: LinkDetailView.isWeb(resource.link) ? "safari" : "arrow.up.forward.app"
                                        )
                                        .fixedSize(horizontal: true, vertical: false)
                                    }
                                    .buttonStyle(.borderedProminent)

                                    ShareLink(item: url) {
                                        Label("공유", systemImage: "square.and.arrow.up")
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                    .buttonStyle(.bordered)
                                }

                                Button {
                                    UIPasteboard.general.string = resource.link
                                    copied = true
                                } label: {
                                    Label(copied ? "복사함" : "주소 복사", systemImage: copied ? "checkmark" : "doc.on.doc")
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                                .buttonStyle(.bordered)

                                if deleteFromMac != nil {
                                    Button(role: .destructive) {
                                        confirmsRemoteDelete = true
                                    } label: {
                                        Label("Mac에서 삭제", systemImage: "trash")
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                            .lineLimit(1)
                        }
                        .scrollIndicators(.hidden)

                        if openFailed {
                            Label("이 주소를 열 수 있는 앱이 없습니다. 이 링크를 지원하는 앱이 설치돼 있는지 확인하세요.", systemImage: "exclamationmark.triangle.fill")
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        } else if !LinkDetailView.isWeb(resource.link) {
                            Text("앱 링크는 이 링크를 지원하는 앱이 설치돼 있어야 열립니다.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                PadSurfaceCard {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("정보").font(.headline)
                        LabeledContent("Mac에서 보낸 시각", value: resource.publishedAt.formatted(date: .abbreviated, time: .shortened))
                        if let project = resource.project { LabeledContent("프로젝트", value: project.name) }
                        DisclosureGroup("자세한 정보") {
                            VStack(alignment: .leading, spacing: 8) {
                                if let components {
                                    partRow("스킴", components.scheme)
                                    partRow("호스트", components.host)
                                    if let port = components.port { partRow("포트", String(port)) }
                                    partRow("경로", components.path.isEmpty ? nil : components.path)
                                    partRow("프래그먼트", components.fragment)
                                    if let items = components.queryItems, !items.isEmpty {
                                        Divider()
                                        Text("쿼리 \(items.count)개").font(.subheadline.weight(.semibold))
                                        ForEach(Array(items.enumerated()), id: \.offset) { _, q in
                                            LabeledContent(q.name) {
                                                Text(q.value ?? String(localized: "(값 없음)"))
                                                    .font(.callout.monospaced())
                                                    .textSelection(.enabled)
                                            }
                                        }
                                    }
                                    Divider()
                                }
                                LabeledContent("주소 길이", value: String(localized: "\(String((resource.link ?? "").count))자"))
                                LabeledContent("링크 id") {
                                    Text(resource.id).font(.caption.monospaced()).textSelection(.enabled)
                                }
                            }
                            .padding(.top, 6)
                        }
                    }
                    .font(.subheadline)
                }
            }
            .frame(maxWidth: 960, alignment: .leading)
            .padding(PadLayout.canvasPadding)
            .frame(maxWidth: .infinity)
        }
        .padCanvasBackground()
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Mac 공유 목록에서 삭제할까요?", isPresented: $confirmsRemoteDelete, titleVisibility: .visible) {
            Button("Mac에서 삭제", role: .destructive) {
                guard let deleteFromMac else { return }
                Task {
                    if let message = await deleteFromMac() {
                        remoteDeleteError = message
                    } else {
                        dismiss()
                    }
                }
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("'\(resource.name)' 링크를 Mac의 공유 목록에서 삭제합니다.")
        }
        .alert("파일 삭제", isPresented: Binding(get: { remoteDeleteError != nil }, set: { if !$0 { remoteDeleteError = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(remoteDeleteError ?? "")
        }
    }

    @ViewBuilder
    private func partRow(_ title: LocalizedStringKey, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            LabeledContent(title) {
                Text(value)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
            }
            .font(.subheadline)
        }
    }
}

private struct PadFileOwnInspectorModifier: ViewModifier {
    var enabled: Bool
    var item: FileItem
    @Binding var showsInspector: Bool
    @Binding var quickLook: URL?

    func body(content: Content) -> some View {
        if enabled {
            content
                .inspector(isPresented: $showsInspector) {
                    PadFileInfoInspectorView(item: item)
                        .inspectorColumnWidth(min: 290, ideal: 320, max: 360)
                }
                .navigationTitle("")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        if let file = item.received?.url, item.download != .downloading {
                            Button { quickLook = file } label: {
                                Label("빠른 보기", systemImage: "eye")
                            }
                            ShareLink(item: file) {
                                Label("공유", systemImage: "square.and.arrow.up")
                            }
                        }
                        Button {
                            showsInspector.toggle()
                        } label: {
                            Label(showsInspector ? String(localized: "정보 가리기") : String(localized: "정보"), systemImage: "info.circle")
                        }
                        .keyboardShortcut("i", modifiers: .command)
                    }
                }
        } else {
            content
        }
    }
}

/// iPad 파일 상세 우측(또는 시트) 정보 인스펙터.
struct PadFileInfoInspectorView: View {
    var item: FileItem
    @State private var copied: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("정보").font(.headline)
                    LabeledContent("종류", value: item.type?.localizedDescription ?? String(localized: "알 수 없음"))
                    LabeledContent("크기") {
                        Text(item.size.formatted(.byteCount(style: .file)))
                            .monospacedDigit()
                    }
                    if let resource = item.resource {
                        LabeledContent("Mac에서 보낸 시각", value: resource.publishedAt.formatted(date: .abbreviated, time: .shortened))
                        if let project = resource.project {
                            LabeledContent("프로젝트", value: project.name)
                        }
                    }
                    if let received = item.received {
                        LabeledContent("이 기기에 저장", value: received.modifiedAt?.formatted(date: .abbreviated, time: .shortened) ?? String(localized: "알 수 없음"))
                        LabeledContent("저장 위치", value: DeviceCopy.filesLocation(name: received.name))
                    }
                    copyButton(String(localized: "이름 복사"), item.name)
                }
                .font(.subheadline)

                DisclosureGroup("자세한 정보") {
                    VStack(alignment: .leading, spacing: 10) {
                        LabeledContent("정확한 크기") {
                            Text("\(item.size.formatted())바이트")
                                .monospacedDigit()
                        }
                        if let identifier = item.type?.identifier {
                            LabeledContent("형식 식별자") {
                                Text(identifier)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                            }
                        }
                        if let id = item.resource?.id {
                            LabeledContent("파일 id") {
                                Text(id).font(.caption.monospaced()).textSelection(.enabled)
                            }
                        }
                        if let sha = item.resource?.sha256 ?? item.received?.sha256 {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("SHA-256").font(.subheadline.weight(.semibold))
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
                        if let path = item.received?.url.path {
                            copyButton(String(localized: "이 기기 안 경로 복사"), path)
                        }
                    }
                    .font(.subheadline)
                    .padding(.top, 6)
                }
            }
            .padding(16)
        }
    }

    private func copyButton(_ title: String, _ value: String) -> some View {
        Button {
            UIPasteboard.general.string = value
            copied = title
        } label: {
            Label(copied == title ? String(localized: "복사함") : title, systemImage: copied == title ? "checkmark" : "doc.on.doc")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.bordered)
    }
}
