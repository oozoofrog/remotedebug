import AVKit
import PDFKit
import PhoneClientKit
import QuickLook
import QuickLookThumbnailing
import RDModels
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// 파일 하나의 상세: 받기 진행, 종류별 미리보기, 문서 정보, 열기·공유·파일 앱 링크.
struct FileDetailView: View {
    var item: FileItem
    var actions: PhoneActions
    var tunnelConnected: Bool

    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @State private var quickLook: URL?
    @State private var confirmsDelete = false
    @State private var copied: String?

    var body: some View {
        List {
            Section {
                header
            }
            statusSection
            if let file = item.received?.url, item.download != .downloading {
                Section("미리보기") {
                    FilePreview(url: file, type: item.type)
                }
            }
            infoSection
            linksSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle(item.name)
        .navigationBarTitleDisplayMode(.inline)
        .quickLookPreview($quickLook)
        .confirmationDialog("이 iPhone에서 지울까요?", isPresented: $confirmsDelete, titleVisibility: .visible) {
            Button("지우기", role: .destructive) {
                actions.deleteReceivedFile(item.name)
                if item.resource == nil { dismiss() }
            }
        } message: {
            Text(item.resource == nil ? "이 파일은 Mac 목록에 없어 다시 받을 수 없습니다." : "Mac 목록에 남아 있어 다시 받을 수 있습니다.")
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
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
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
                Label("이 iPhone에서 지우기", systemImage: "trash")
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
                LabeledContent("이 iPhone에 저장", value: received.modifiedAt?.formatted(date: .abbreviated, time: .shortened) ?? String(localized: "알 수 없음"))
                LabeledContent("저장 위치", value: String(localized: "나의 iPhone › RemoteDebug › \(received.name)"))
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
                copyButton(String(localized: "iPhone 안 경로 복사"), path)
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
private struct FileThumbnail: View {
    var url: URL?
    var type: UTType?
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                FileTypeIcon(type: type, size: 64)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(PhoneTheme.tint.opacity(0.12)))
            }
        }
        .accessibilityHidden(true)
        .task(id: url) {
            guard let url else { image = nil; return }
            let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 64, height: 64), scale: 3, representationTypes: .thumbnail)
            image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).uiImage
        }
    }
}

/// 종류별 미리보기: 이미지, 동영상·소리, PDF, 텍스트·JSON. 그 밖에는 iOS 미리보기를 안내한다.
private struct FilePreview: View {
    var url: URL
    var type: UTType?

    var body: some View {
        if let type, type.conforms(to: .image) {
            ImagePreview(url: url)
        } else if let type, type.conforms(to: .audiovisualContent) {
            MediaPreview(url: url)
        } else if let type, type.conforms(to: .pdf) {
            PDFPreview(url: url)
        } else if let type, type.conforms(to: .text) || type.conforms(to: .json) || type.conforms(to: .propertyList) || type.conforms(to: .sourceCode) {
            TextPreview(url: url, isJSON: type.conforms(to: .json))
        } else {
            Text("이 형식은 여기서 미리 볼 수 없습니다. 위의 ‘열기’로 iOS 미리보기를 쓰거나 다른 앱으로 보내세요.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

private struct ImagePreview: View {
    var url: URL
    @State private var image: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 360)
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

private struct MediaPreview: View {
    var url: URL
    @State private var player: AVPlayer?
    @State private var info: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VideoPlayer(player: player)
                .frame(height: 240)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            if let info {
                Text(info)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: url) {
            player = AVPlayer(url: url)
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
        .onDisappear { player?.pause() }
    }
}

private struct PDFPreview: View {
    var url: URL

    var body: some View {
        let document = PDFDocument(url: url)
        VStack(alignment: .leading, spacing: 8) {
            PDFKitView(document: document)
                .frame(height: 420)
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
                .frame(maxHeight: 360)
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

// MARK: - 검토 상세(docs/protocol-addenda.md U.10)
// 프로젝트 파일을 Xcode로 고칠 수 있게 되면 ReviewDetailView.swift로 옮긴다.
/// 검토 상세(docs/protocol-addenda.md U.10): 동영상(자막 겹쳐 보기), 이미지, 웹 페이지, 요약·메타데이터와 아래의 승인·수정 요청·보류.
struct ReviewDetailView: View {
    let model: ClientModel
    let reviewID: String
    @State private var content: Content = .media
    @State private var showsRevise = false
    @State private var note = ""
    @State private var sending = false
    @State private var notice: String?

    enum Content: Hashable { case media, web }

    private var item: ReviewItem? { model.reviews.first { $0.id == reviewID } }

    var body: some View {
        Group {
            if let item {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        header(item)
                        if hasMedia(item) && item.reviewUrl != nil {
                            Picker("보기", selection: $content) {
                                Text("미디어").tag(Content.media)
                                Text("웹").tag(Content.web)
                            }
                            .pickerStyle(.segmented)
                        }
                        if content == .web || !hasMedia(item), let url = item.reviewUrl.flatMap(URL.init(string:)) {
                            ReviewWebSection(url: url)
                        } else {
                            if !item.videos.isEmpty { ReviewVideoSection(model: model, item: item) }
                            if !item.images.isEmpty { ReviewImageGallery(model: model, item: item) }
                        }
                        details(item)
                    }
                    .padding()
                }
                .safeAreaInset(edge: .bottom) {
                    if item.state.isOpen { actionBar(item) }
                }
                .sheet(isPresented: $showsRevise) { reviseSheet(item) }
            } else {
                ContentUnavailableView("검토 항목이 없습니다", systemImage: "checkmark.seal",
                                       description: Text("봇이 철회했거나 목록에서 빠졌습니다. 목록을 새로 받으세요."))
            }
        }
        .navigationTitle(item?.title ?? String(localized: "검토"))
        .navigationBarTitleDisplayMode(.inline)
        .alert("검토", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(notice ?? "")
        }
    }

    private func hasMedia(_ item: ReviewItem) -> Bool { !item.videos.isEmpty || !item.images.isEmpty }

    private func header(_ item: ReviewItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.title).font(.title3.bold()).textSelection(.enabled)
            HStack(spacing: 6) {
                ReviewStateBadge(state: item.state)
                if item.revision > 1 { Text("수정본 \(String(item.revision))").font(.caption).foregroundStyle(.secondary) }
                if let bot = item.sourceBot { Text(bot).font(.caption).foregroundStyle(.secondary) }
                if let project = item.project { Text(project.name).font(.caption).foregroundStyle(.secondary) }
            }
            if let queued = model.queuedDecision(for: item.id) {
                Label("Mac에 보내지 못한 답: \(ReviewWords.decision(queued.decision)). Mac에 닿으면 다시 보냅니다.", systemImage: "clock.arrow.circlepath")
                    .font(.footnote).foregroundStyle(.orange)
            }
            if let failure = model.reviewOutboxFailures[item.id] {
                Label(failure, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange)
            }
        }
    }

    @ViewBuilder private func details(_ item: ReviewItem) -> some View {
        if let summary = item.summary {
            VStack(alignment: .leading, spacing: 6) {
                Text("요약").font(.headline)
                Text(summary).textSelection(.enabled)
            }
        }
        if !item.metadata.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("정보").font(.headline)
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                    ForEach(Array(item.metadata.enumerated()), id: \.offset) { _, entry in
                        GridRow {
                            Text(entry.key).foregroundStyle(.secondary)
                            Text(entry.value).textSelection(.enabled)
                        }
                    }
                }
            }
        }
        if let decision = item.decision {
            VStack(alignment: .leading, spacing: 6) {
                Text("답").font(.headline)
                decisionRow(decision)
                if let delivery = item.delivery, let text = ReviewWords.delivery(delivery) {
                    Text(text).font(.footnote).foregroundStyle(delivery.state == .failed ? .orange : .secondary)
                }
            }
        }
        if !item.history.isEmpty {
            DisclosureGroup("이전 답 \(item.history.count)개") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(item.history.enumerated()), id: \.offset) { _, decision in decisionRow(decision) }
                }
            }
        }
    }

    private func decisionRow(_ decision: ReviewDecision) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(ReviewWords.decision(decision.decision)) · 수정본 \(String(decision.revision)) · \(decision.deviceName)")
            if !decision.note.isEmpty { Text(decision.note).foregroundStyle(.secondary).textSelection(.enabled) }
            if let date = decision.decidedAtDate { Text(date, format: .dateTime).font(.caption).foregroundStyle(.secondary) }
        }
    }

    private func actionBar(_ item: ReviewItem) -> some View {
        HStack(spacing: 10) {
            Button { send(item, .hold) } label: { Text("보류").frame(maxWidth: .infinity) }
                .buttonStyle(.bordered)
            Button { note = ""; showsRevise = true } label: { Text("수정 요청").frame(maxWidth: .infinity) }
                .buttonStyle(.bordered)
            Button { send(item, .approve) } label: { Text("승인").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent)
        }
        .controlSize(.large)
        .disabled(sending)
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { if sending { ProgressView().offset(y: -18) } }
    }

    private func reviseSheet(_ item: ReviewItem) -> some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $note).frame(minHeight: 160)
                } header: {
                    Text("무엇을 고칠지")
                } footer: {
                    Text("봇에게 그대로 전달됩니다. \(String(note.utf8.count))/\(String(ReviewRules.maxNoteBytes))바이트")
                }
            }
            .navigationTitle("수정 요청")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { showsRevise = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("보내기") {
                        showsRevise = false
                        send(item, .revise, note: note)
                    }
                    .disabled(note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !ReviewRules.isValidNote(note))
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func send(_ item: ReviewItem, _ decision: ReviewDecisionKind, note: String = "") {
        sending = true
        Task {
            let outcome = await model.decide(item, decision, note: note)
            sending = false
            switch outcome {
            case .sent: break
            case .queued: notice = String(localized: "Mac에 닿지 못해 이 iPhone에 두었습니다. Mac에 연결되면 다시 보냅니다.")
            case .changed: notice = String(localized: "새 수정본이 왔습니다. 다시 확인한 뒤 답하세요.")
            case .closed: notice = String(localized: "이미 승인했거나 수정을 요청한 검토입니다.")
            case .notPaired: notice = String(localized: "이 iPhone은 Mac의 허용 목록에 없습니다. 다시 페어링하세요.")
            case .failed(let message): notice = message
            }
        }
    }
}

// MARK: - 동영상

/// 동영상 고르기(본편·쇼츠), 재생, 자막 겹쳐 보기, 자막 전체 보기.
struct ReviewVideoSection: View {
    let model: ClientModel
    let item: ReviewItem
    @State private var selected: String?
    @State private var player: AVPlayer?
    @State private var playerURL: URL?
    @State private var cues: [WebVTT.Cue] = []
    @State private var subtitleError: String?
    @State private var showsCaptions = true
    @State private var current: TimeInterval = 0
    @State private var observer: Any?

    private var video: ReviewMedia? { item.videos.first { $0.id == selected } ?? item.videos.first }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if item.videos.count > 1 {
                Picker("동영상", selection: Binding(get: { video?.id ?? "" }, set: { selected = $0 })) {
                    ForEach(item.videos) { Text($0.displayName).tag($0.id) }
                }
                .pickerStyle(.segmented)
            } else if let video {
                Text(video.displayName).font(.headline)
            }
            if let video { playerArea(video) }
            if !cues.isEmpty {
                Toggle("자막 겹쳐 보기", isOn: $showsCaptions)
                DisclosureGroup("자막 \(cues.count)줄") {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(cues) { cue in
                            Button { player?.seek(to: CMTime(seconds: cue.start, preferredTimescale: 600)) } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    Text("\(WebVTT.format(cue.start)) → \(WebVTT.format(cue.end))")
                                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    Text(cue.text).frame(maxWidth: .infinity, alignment: .leading)
                                        .fontWeight(isActive(cue) ? .semibold : .regular)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            if let subtitleError { Text(subtitleError).font(.footnote).foregroundStyle(.orange) }
        }
        .task(id: video?.id) { await prepare() }
        .onDisappear { stopObserving(); player?.pause() }
    }

    private func isActive(_ cue: WebVTT.Cue) -> Bool { cue.start <= current && current < cue.end }

    @ViewBuilder private func playerArea(_ video: ReviewMedia) -> some View {
        let state = model.reviewMedia[ReviewMediaState.key(reviewID: item.id, mediaID: video.id)]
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
                    .frame(maxHeight: .infinity)
                case .failed(let message):
                    VStack(spacing: 8) {
                        Text(message).font(.footnote).foregroundStyle(.white).multilineTextAlignment(.center)
                        Button("다시 받기") { Task { await model.loadReviewMedia(item, video); await prepare() } }.buttonStyle(.borderedProminent)
                    }
                    .padding().frame(maxHeight: .infinity)
                default:
                    ProgressView().tint(.white).frame(maxHeight: .infinity)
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
        .aspectRatio(aspect(video), contentMode: .fit)
        .frame(maxHeight: 520)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    /// 이름표에 9:16이 있으면 세로, 아니면 16:9.
    private func aspect(_ video: ReviewMedia) -> CGFloat {
        video.displayName.contains("9:16") ? 9.0 / 16.0 : 16.0 / 9.0
    }

    private func prepare() async {
        guard let video else { return }
        stopObserving()
        player?.pause()
        player = nil
        cues = []
        subtitleError = nil
        current = 0
        await model.loadReviewMedia(item, video)
        if case .ready(let url) = model.reviewMedia[ReviewMediaState.key(reviewID: item.id, mediaID: video.id)] {
            let next = AVPlayer(url: url)
            playerURL = url
            player = next
            observer = next.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { time in
                MainActor.assumeIsolated { current = time.seconds }
            }
        }
        if let subtitle = item.subtitles(for: video).first {
            await model.loadReviewMedia(item, subtitle)
            if case .ready(let url) = model.reviewMedia[ReviewMediaState.key(reviewID: item.id, mediaID: subtitle.id)] {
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

// MARK: - 이미지

/// 썸네일과 이미지 모음. 누르면 확대해 본다.
struct ReviewImageGallery: View {
    let model: ClientModel
    let item: ReviewItem
    @State private var zoomed: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("이미지 \(item.images.count)개").font(.headline)
            ScrollView(.horizontal) {
                HStack(spacing: 10) {
                    ForEach(item.images) { media in
                        Button { zoomed = media.id } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                image(media).frame(width: 200, height: 120).clipShape(RoundedRectangle(cornerRadius: 6))
                                Text(media.displayName).font(.caption).lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                        .task { await model.loadReviewMedia(item, media) }
                    }
                }
            }
        }
        .fullScreenCover(item: Binding(get: { zoomed.map(ZoomTarget.init) }, set: { zoomed = $0?.id })) { target in
            ReviewImagePager(model: model, item: item, start: target.id) { zoomed = nil }
        }
    }

    struct ZoomTarget: Identifiable { let id: String }

    @ViewBuilder func image(_ media: ReviewMedia) -> some View {
        if case .ready(let url) = model.reviewMedia[ReviewMediaState.key(reviewID: item.id, mediaID: media.id)],
           let image = UIImage(contentsOfFile: url.path) {
            Image(uiImage: image).resizable().scaledToFill()
        } else if case .failed(let message) = model.reviewMedia[ReviewMediaState.key(reviewID: item.id, mediaID: media.id)] {
            Text(message).font(.caption).padding(6).frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.secondary.opacity(0.12))
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.secondary.opacity(0.12))
        }
    }
}

/// 이미지를 넘겨 보며 두 손가락으로 확대한다.
struct ReviewImagePager: View {
    let model: ClientModel
    let item: ReviewItem
    let close: () -> Void
    @State private var selection: String

    init(model: ClientModel, item: ReviewItem, start: String, close: @escaping () -> Void) {
        self.model = model
        self.item = item
        self.close = close
        _selection = State(initialValue: start)
    }

    var body: some View {
        NavigationStack {
            TabView(selection: $selection) {
                ForEach(item.images) { media in
                    ZoomableImage(url: readyURL(media)).tag(media.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .automatic))
            .background(Color.black)
            .navigationTitle(item.images.first { $0.id == selection }?.displayName ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("닫기", action: close) } }
        }
    }

    private func readyURL(_ media: ReviewMedia) -> URL? {
        if case .ready(let url) = model.reviewMedia[ReviewMediaState.key(reviewID: item.id, mediaID: media.id)] { return url }
        return nil
    }
}

struct ZoomableImage: View {
    let url: URL?
    @State private var scale: CGFloat = 1
    @State private var base: CGFloat = 1

    var body: some View {
        if let url, let image = UIImage(contentsOfFile: url.path) {
            Image(uiImage: image).resizable().scaledToFit()
                .scaleEffect(scale)
                .gesture(MagnifyGesture()
                    .onChanged { scale = min(max(base * $0.magnification, 1), 6) }
                    .onEnded { _ in base = scale })
                .onTapGesture(count: 2) { scale = scale > 1 ? 1 : 2.5; base = scale }
                .accessibilityLabel("이미지")
        } else {
            ProgressView().tint(.white)
        }
    }
}

// MARK: - 웹

/// 검토 웹 페이지. 쿠키·캐시를 남기지 않는다.
struct ReviewWebSection: View {
    let url: URL
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ReviewWebView(url: url)
                .frame(height: 520)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            Link(destination: url) { Label("Safari에서 열기", systemImage: "safari") }.font(.footnote)
        }
    }
}

struct ReviewWebView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.load(URLRequest(url: url))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        if view.url == nil { view.load(URLRequest(url: url)) }
    }
}
