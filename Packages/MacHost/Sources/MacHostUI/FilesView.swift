import AppKit
import MacHostKit
import QuickLook
import RDModels
import SwiftUI

enum FilesSortOrder: String, CaseIterable, Identifiable {
    case newest
    case name
    case size

    var id: String { rawValue }
    var title: String {
        switch self {
        case .newest: String(localized: "최신순")
        case .name: String(localized: "이름순")
        case .size: String(localized: "크기순")
        }
    }
}

/// 페어링한 iPhone으로 보낼 파일. 끌어 놓거나 골라서 넣고 검색·분류·퀵뷰로 탐색한다.
struct FilesView: View {
    @Environment(HostModel.self) private var model
    @Environment(ProjectsModel.self) private var projects: ProjectsModel?
    @Environment(\.showReviews) private var showReviews
    /// 새로 넣는 파일·링크가 들어갈 구역. nil이면 공통이다.
    @State private var area: ResourceProject?
    @State private var choosing = false
    @State private var isTargeted = false
    @State private var removal: [ResourceDescriptor] = []
    @State private var moveRequest: MoveRequest?

    private struct MoveRequest {
        let ids: [String]
        let project: ResourceProject?
    }
    @State private var showsLinkSheet = false
    @State private var promotionTarget: ResourceDescriptor?

    @State private var searchText = ""
    @State private var selectedCategory: ResourceCategory?
    @State private var filterAreaID: String?
    @State private var sortOrder: FilesSortOrder = .newest
    @State private var selectedIDs: Set<String> = []
    @State private var showsQuickView = true
    @State private var quickLookURL: URL?

    private var areaFilterChoices: [(id: String, title: String)] {
        ResourceDescriptor.areas(model.sharedFiles).map { ($0.id, $0.title) }
    }

    private var categoryCountsSource: [ResourceDescriptor] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.sharedFiles.filter { item in
            let matchesQuery = q.isEmpty
                || item.name.localizedCaseInsensitiveContains(q)
                || (item.link?.localizedCaseInsensitiveContains(q) == true)
                || (item.project?.name.localizedCaseInsensitiveContains(q) == true)
            let itemAreaID = item.project.map { "p:" + $0.id } ?? "common"
            let matchesArea = filterAreaID == nil || itemAreaID == filterAreaID
            return matchesQuery && matchesArea
        }
    }

    private var filteredFiles: [ResourceDescriptor] {
        let list = categoryCountsSource.filter { selectedCategory == nil || $0.category == selectedCategory }
        return list.sorted(by: compareDescriptors)
    }

    private var selectedFile: ResourceDescriptor? {
        guard !selectedIDs.isEmpty else { return filteredFiles.first }
        guard selectedIDs.count == 1 else { return nil }
        return filteredFiles.first { selectedIDs.contains($0.id) }
    }

    private var previewableURLs: [URL] {
        filteredFiles.compactMap { quickLookPreviewURL(for: $0) }
    }

    private func quickLookPreviewURL(for file: ResourceDescriptor) -> URL? {
        guard !file.isLink, let rawURL = model.sharedFileURL(for: file) else { return nil }
        guard let dir = ResourceLibrary.quickLookDirectory(for: file.id) else { return rawURL }
        let baseName = URL(fileURLWithPath: file.name.replacingOccurrences(of: "/", with: "_")).lastPathComponent
        let safeName = (baseName.isEmpty || baseName == "." || baseName == "..") ? "file" : baseName
        let linkURL = dir.appendingPathComponent(safeName, isDirectory: false)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let srcID = try? rawURL.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject,
               let dstID = try? linkURL.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject,
               srcID.isEqual(dstID) {
                return linkURL
            }
            try? FileManager.default.removeItem(at: linkURL)
            // QLPreviewView renders symlinks as a shortcut icon; use a hard link so Preview shows real file content.
            try FileManager.default.linkItem(at: rawURL, to: linkURL)
            return linkURL
        } catch {
            return rawURL
        }
    }

    private func compareDescriptors(_ a: ResourceDescriptor, _ b: ResourceDescriptor) -> Bool {
        switch sortOrder {
        case .newest:
            if a.publishedAt != b.publishedAt { return a.publishedAt > b.publishedAt }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        case .name:
            let cmp = a.name.localizedStandardCompare(b.name)
            return cmp == .orderedSame ? a.id < b.id : cmp == .orderedAscending
        case .size:
            if a.size != b.size { return a.size > b.size }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    var body: some View {
        Group {
            if model.sharedFiles.isEmpty {
                ContentUnavailableView {
                    Label("공유 항목 없음", systemImage: "doc.on.doc")
                } description: {
                    Text("파일이나 링크를 여기에 끌어 놓으세요. Mac에서 공유를 켜 두면 페어링한 iPhone의 RemoteDebug 앱에서 파일을 내려받거나 링크를 열 수 있습니다.")
                } actions: {
                    Button("파일 고르기…") { choosing = true }
                    Button("링크 보내기…") { showsLinkSheet = true }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                list
            }
        }
        .overlay {
            if isTargeted {
                RDTheme.cardShape
                    .strokeBorder(RDTheme.tint, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                    .padding(12)
                    .allowsHitTesting(false)
            }
        }
        .navigationTitle("파일")
        .onChange(of: areaFilterChoices.map(\.id)) { _, ids in
            if let filterAreaID, !ids.contains(filterAreaID) { self.filterAreaID = nil }
        }
        .onChange(of: filteredFiles.map(\.id)) { _, ids in
            selectedIDs.formIntersection(ids)
        }
        .toolbar {
            ToolbarItemGroup {
                if model.filesInProgress > 0 {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("파일 \(model.filesInProgress)개 보내는 중")
                }
                if choices.count > 1 {
                    HStack {
                        Text("보낼 프로젝트")
                        Picker("보낼 프로젝트", selection: $area) {
                            ForEach(choices, id: \.self) { choice in
                                Text(choice?.name ?? ResourceArea.shownCommonTitle).tag(choice)
                            }
                        }
                        .labelsHidden()
                    }
                    .help("새로 보내는 파일과 링크가 들어갈 프로젝트")
                }
                Button { choosing = true } label: {
                    Label("파일 보내기…", systemImage: "square.and.arrow.up")
                }
                .help("iPhone으로 보낼 파일 고르기")
                Button { showsLinkSheet = true } label: {
                    Label("링크 보내기…", systemImage: "link.badge.plus")
                }
                .help("웹 주소나 앱 링크를 iPhone으로 보내기")
                if !model.sharedFiles.isEmpty {
                    Button { showsQuickView.toggle() } label: {
                        Label("빠른 보기", systemImage: "sidebar.right")
                    }
                    .help("선택한 파일·링크 미리보기 패널 열기/닫기")
                }
            }
        }
        .searchable(text: $searchText, prompt: "파일·링크 검색")
        .quickLookPreview($quickLookURL, in: previewableURLs)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): share(urls)
            case .failure(let error):
                model.lastError = String(localized: "파일을 열지 못했습니다. 다시 선택해 주세요. \(error.localizedDescription)")
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !urls.isEmpty else { return false }
            share(urls)
            return true
        } isTargeted: { isTargeted = $0 }
        .sheet(isPresented: $showsLinkSheet) {
            LinkSheet { url, title in
                switch await model.shareLink(url, title: title, project: area) {
                case .success: return nil
                case .failure(let failure): return failure.message
                }
            }
        }
        .sheet(item: $promotionTarget) { file in
            let url = file.isLink ? nil : model.sharedFileURL(for: file)
            let media = url.map {
                [ReviewComposeSheet.MediaDraft(path: $0.path, displayName: file.name, label: file.name)]
            } ?? []
            let reviewLink = (file.isLink && file.link.map(ReviewRules.isValidReviewURL) == true) ? (file.link ?? "") : ""
            ReviewComposeSheet(
                initialTitle: file.name,
                initialReviewURL: reviewLink,
                initialProject: file.project,
                initialMedia: media
            ) { _ in
                showReviews()
            }
        }
        .confirmationDialog(
            "공유 목록에서 뺄까요?",
            isPresented: Binding(get: { !removal.isEmpty }, set: { if !$0 { removal = [] } }),
            titleVisibility: .visible, presenting: removal
        ) { items in
            Button("목록에서 빼기", role: .destructive) {
                Task { await model.unshareFiles(items.map(\.id)) }
            }
            Button("취소", role: .cancel) {}
        } message: { items in
            if items.count == 1, let item = items.first {
                if item.isLink {
                    Text("‘\(item.name)’ 링크가 공유 목록에서 빠집니다.")
                } else {
                    Text("‘\(item.name)’ 파일이 공유 목록에서 빠집니다. Mac의 원본과 iPhone에 이미 받은 사본은 그대로 남습니다.")
                }
            } else {
                Text("선택한 항목 \(items.count)개가 공유 목록에서 빠집니다. Mac의 원본과 iPhone에 이미 받은 사본은 그대로 남습니다.")
            }
        }
        .confirmationDialog(
            "선택 항목을 옮길까요?",
            isPresented: Binding(get: { moveRequest != nil }, set: { if !$0 { moveRequest = nil } }),
            titleVisibility: .visible, presenting: moveRequest
        ) { request in
            Button("옮기기") { Task { await model.moveSharedFiles(request.ids, to: request.project) } }
            Button("취소", role: .cancel) {}
        } message: { request in
            Text("선택한 항목 \(request.ids.count)개를 ‘\(request.project?.name ?? ResourceArea.shownCommonTitle)’(으)로 옮깁니다.")
        }
    }

    private var statusBar: some View {
        let bytes = model.sharedFiles.reduce(Int64.zero) { $0 + $1.size }
        let selection = filteredFiles.filter { selectedIDs.contains($0.id) }
        return HStack {
            Text("총 \(model.sharedFiles.count)개 · \(bytes.formatted(.byteCount(style: .file)))")
                .foregroundStyle(.secondary)
            Spacer()
            if selection.count > 1 {
                Text("\(selection.count)개 선택")
                if choices.count > 1 {
                    Menu("선택 항목 옮기기") {
                        ForEach(choices, id: \.self) { target in
                            Button(target?.name ?? ResourceArea.shownCommonTitle) {
                                moveRequest = MoveRequest(ids: selection.map(\.id), project: target)
                            }
                        }
                    }
                    .fixedSize()
                }
                Button("선택 항목 목록에서 빼기") { removal = selection }
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }

    private var filterBar: some View {
        let source = categoryCountsSource
        return HStack(spacing: 8) {
            Text("보기")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    categoryPill(nil, title: "전체", count: source.count, symbol: "tray.full")
                    ForEach(ResourceCategory.allCases) { cat in
                        let count = source.count { $0.category == cat }
                        if count > 0 || selectedCategory == cat {
                            categoryPill(cat, title: cat.macTitle, count: count, symbol: cat.macSymbol)
                        }
                    }
                }
            }
            Spacer(minLength: 8)
            if areaFilterChoices.count > 1 {
                Picker("프로젝트 필터", selection: $filterAreaID) {
                    Text("모든 프로젝트").tag(Optional<String>.none)
                    ForEach(areaFilterChoices, id: \.id) { choice in
                        Text(choice.title).tag(Optional(choice.id))
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 160)
            }
            Picker("정렬", selection: $sortOrder) {
                ForEach(FilesSortOrder.allCases) { order in
                    Text(order.title).tag(order)
                }
            }
            .labelsHidden()
            .frame(maxWidth: 110)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar, ignoresSafeAreaEdges: [])
    }

    private func categoryPill(_ category: ResourceCategory?, title: String, count: Int, symbol: String) -> some View {
        let active = selectedCategory == category
        return Button {
            selectedCategory = category
        } label: {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                Text("\(title) \(count)")
            }
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .foregroundStyle(active ? .white : .primary)
            .background(active ? RDTheme.tint : Color.secondary.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var list: some View {
        HSplitView {
            VStack(spacing: 0) {
                statusBar
                if !model.isRunning {
                    Label("공유가 꺼져 있습니다. Mac에서 공유를 켜 두면 iPhone에서 파일을 내려받고 링크를 열 수 있습니다.", systemImage: "pause.circle")
                        .foregroundStyle(.secondary)
                        .padding(8)
                }
                filterBar
                Divider()
                if filteredFiles.isEmpty {
                    ContentUnavailableView {
                        Label("조건에 맞는 항목 없음", systemImage: "magnifyingglass")
                    } description: {
                        Text("검색어나 분류·프로젝트 필터를 바꾸거나 초기화해 보세요.")
                    } actions: {
                        Button("필터 초기화") {
                            searchText = ""
                            selectedCategory = nil
                            filterAreaID = nil
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(selection: $selectedIDs) {
                        ForEach(ResourceDescriptor.areas(filteredFiles)) { section in
                            Section(section.title) {
                                ForEach(section.resources) { file in
                                    let localURL = file.isLink ? nil : model.sharedFileURL(for: file)
                                    FileRow(
                                        file: file,
                                        localURL: localURL,
                                        canPromote: Self.canPromoteToReview(file, hasLocalFile: localURL != nil),
                                        destinations: choices.filter { $0?.id != file.project?.id },
                                        quickLook: {
                                            selectedIDs = [file.id]
                                            if let previewURL = quickLookPreviewURL(for: file) ?? localURL {
                                                quickLookURL = previewURL
                                            } else if let raw = file.link, let url = URL(string: raw) {
                                                NSWorkspace.shared.open(url)
                                            }
                                        },
                                        promote: { promotionTarget = file },
                                        move: { target in Task { await model.moveSharedFile(file.id, to: target) } },
                                        remove: { removal = [file] }
                                    )
                                    .tag(file.id)
                                }
                            }
                        }
                    }
                }
            }
            .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)

            if showsQuickView, let file = selectedFile {
                let rawURL = file.isLink ? nil : model.sharedFileURL(for: file)
                FileQuickViewInspector(
                    file: file,
                    fileURL: rawURL,
                    previewURL: quickLookPreviewURL(for: file) ?? rawURL,
                    canPromote: Self.canPromoteToReview(file, hasLocalFile: rawURL != nil),
                    openQuickLook: { url in quickLookURL = url },
                    promote: { promotionTarget = file },
                    remove: { removal = [file] }
                )
                .frame(minWidth: 260, idealWidth: 310, maxWidth: 380, maxHeight: .infinity)
            }
        }
    }

    /// 고를 수 있는 구역: 연결한 프로젝트, 항목이 남아 있는 구역(연결을 끊은 프로젝트), 공통.
    private var choices: [ResourceProject?] {
        Self.areaChoices(connected: projects?.projects ?? [], files: model.sharedFiles, current: area)
    }

    static func areaChoices(connected: [ConnectedProject], files: [ResourceDescriptor], current: ResourceProject? = nil) -> [ResourceProject?] {
        var seen = Set<String>()
        var list: [ResourceProject] = []
        for project in connected.map(\.resourceArea) + ResourceDescriptor.areas(files).compactMap(\.project) + (current.map { [$0] } ?? [])
        where seen.insert(project.id).inserted {
            list.append(project)
        }
        return list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } + [nil]
    }

    private func share(_ urls: [URL]) {
        let destination = area
        let files = urls.filter(\.isFileURL)
        let links = urls.filter { !$0.isFileURL }
        Task {
            let scoped = files.filter { $0.startAccessingSecurityScopedResource() }
            defer { for url in scoped { url.stopAccessingSecurityScopedResource() } }
            let fileErrors = await model.shareFiles(files, project: destination) { existing in
                await Self.confirmConflict(existing, destination: destination)
            }
            let linkErrors = await model.shareLinks(links, project: destination)
            if !fileErrors.isEmpty && !linkErrors.isEmpty {
                model.lastError = (fileErrors + linkErrors).joined(separator: "\n")
            }
        }
    }

    private static func confirmConflict(_ existing: ResourceDescriptor, destination: ResourceProject?) async -> ResourceConflictPolicy? {
        let source = existing.project?.name ?? ResourceArea.shownCommonTitle
        let target = destination?.name ?? ResourceArea.shownCommonTitle
        let alert = NSAlert()
        alert.messageText = String(localized: "‘\(source)’에 ‘\(existing.name)’ 파일이 있습니다.")
        alert.informativeText = String(localized: "둘 다 유지하면 새 파일 이름에 번호를 붙여 ‘\(target)’에 추가합니다. 교체하면 기존 공유 항목이 새 파일로 바뀝니다.")
        alert.addButton(withTitle: String(localized: "둘 다 유지"))
        alert.addButton(withTitle: String(localized: "교체")).hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "취소")).keyEquivalent = "\u{1b}"
        let response: NSApplication.ModalResponse
        if let window = NSApp.keyWindow {
            response = await alert.beginSheetModal(for: window)
        } else {
            response = alert.runModal()
        }
        switch response {
        case .alertFirstButtonReturn: return .keepBoth
        case .alertSecondButtonReturn: return .replace
        default: return nil
        }
    }

    private static func canPromoteToReview(_ file: ResourceDescriptor, hasLocalFile: Bool) -> Bool {
        if file.isLink {
            guard let link = file.link, ReviewRules.isValidReviewURL(link) else { return false }
            return true
        }
        return hasLocalFile
    }
}

private struct FileRow: View {
    var file: ResourceDescriptor
    var localURL: URL?
    var canPromote: Bool
    /// 옮길 수 있는 다른 구역. nil은 공통이다.
    var destinations: [ResourceProject?]
    var quickLook: () -> Void
    var promote: () -> Void
    var move: (ResourceProject?) -> Void
    var remove: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if file.isLink {
                    Image(systemName: "link")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(RDTheme.tint)
                } else {
                    Image(nsImage: NSWorkspace.shared.icon(for: .init(filenameExtension: (file.name as NSString).pathExtension) ?? .data))
                        .resizable()
                }
            }
            .frame(width: 32, height: 32)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(file.link.map { "\($0) · \(file.publishedAt.formatted(date: .abbreviated, time: .shortened))" }
                     ?? "\(file.size.formatted(.byteCount(style: .file))) · \(file.publishedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if localURL != nil || file.isLink {
                Button(action: quickLook) {
                    Label(file.isLink ? "열기" : "빠른 보기", systemImage: file.isLink ? "arrow.up.right.square" : "eye")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help(file.isLink ? "링크 열기" : "빠른 보기")
                .accessibilityLabel(file.isLink ? "\(file.name) 열기" : "\(file.name) 빠른 보기")
            }
            if canPromote {
                Button(action: promote) {
                    Label("검토 요청으로 보내기…", systemImage: "checkmark.seal")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help("검토 요청으로 보내기")
                .accessibilityLabel("\(file.name) 검토 요청으로 보내기")
            }
            Button(role: .destructive, action: remove) {
                Label("목록에서 빼기", systemImage: "minus.circle")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .help("목록에서 빼기")
            .accessibilityLabel("\(file.name) 목록에서 빼기")
        }
        .padding(.vertical, 4)
        .contextMenu {
            if localURL != nil || file.isLink {
                Button(file.isLink ? "열기" : "빠른 보기", systemImage: file.isLink ? "arrow.up.right.square" : "eye", action: quickLook)
            }
            if canPromote {
                Button("검토 요청으로 보내기…", systemImage: "checkmark.seal", action: promote)
                Divider()
            }
            Button("SHA-256 복사") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(file.sha256, forType: .string)
            }
            if !destinations.isEmpty {
                Menu("프로젝트 옮기기") {
                    ForEach(destinations, id: \.self) { target in
                        Button(target?.name ?? ResourceArea.shownCommonTitle) { move(target) }
                    }
                }
            }
            Button("목록에서 빼기", role: .destructive, action: remove)
        }
    }
}

private struct FileQuickViewInspector: View {
    let file: ResourceDescriptor
    let fileURL: URL?
    let previewURL: URL?
    let canPromote: Bool
    let openQuickLook: (URL) -> Void
    let promote: () -> Void
    let remove: () -> Void

    @State private var copied = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(file.name)
                        .font(.headline)
                        .textSelection(.enabled)
                    HStack(spacing: 6) {
                        Text(file.category.macTitle)
                        if let project = file.project {
                            Text("· \(project.name)")
                        } else {
                            Text("· \(ResourceArea.shownCommonTitle)")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                if let fileURL {
                    let qlURL = previewURL ?? fileURL
                    MacQuickLookPreviewRepresentable(url: qlURL)
                        .id(qlURL)
                        .frame(minHeight: 240, maxHeight: 340)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.separator.opacity(0.4)))

                    HStack(spacing: 8) {
                        Button {
                            openQuickLook(qlURL)
                        } label: {
                            Label("빠른 보기", systemImage: "eye")
                        }
                        .buttonStyle(.borderedProminent)
                        Button("Finder에서 보기") {
                            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                        }
                    }
                    .controlSize(.small)
                } else if let raw = file.link, let url = URL(string: raw) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(raw)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                        HStack(spacing: 8) {
                            Button {
                                NSWorkspace.shared.open(url)
                            } label: {
                                Label(ReviewRules.isWebReviewURL(raw) ? "Safari에서 열기" : "앱에서 열기",
                                      systemImage: ReviewRules.isWebReviewURL(raw) ? "safari" : "arrow.up.forward.app")
                            }
                            .buttonStyle(.borderedProminent)
                            Button(copied ? "복사함" : "주소 복사") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(raw, forType: .string)
                                copied = true
                            }
                        }
                        .controlSize(.small)
                    }
                    .padding(10)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
                }

                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                    if !file.isLink {
                        GridRow {
                            Text("크기").foregroundStyle(.secondary)
                            Text(file.size.formatted(.byteCount(style: .file)))
                        }
                    }
                    GridRow {
                        Text("공유 등록 시각").foregroundStyle(.secondary)
                        Text(file.publishedAt.formatted(date: .abbreviated, time: .shortened))
                    }
                }
                .font(.caption)

                DisclosureGroup("자세한 정보") {
                    Text("SHA-256")
                    Text(file.sha256)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                .font(.caption)

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    if canPromote {
                        Button {
                            promote()
                        } label: {
                            Label("검토 요청으로 보내기…", systemImage: "checkmark.seal")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Button(role: .destructive, action: remove) {
                        Label("목록에서 빼기", systemImage: "minus.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(14)
        }
    }
}

private extension ResourceCategory {
    var macTitle: String {
        switch self {
        case .media: String(localized: "미디어")
        case .document: String(localized: "문서")
        case .link: String(localized: "링크")
        case .other: String(localized: "기타")
        }
    }

    var macSymbol: String {
        switch self {
        case .media: "play.rectangle.fill"
        case .document: "doc.text.fill"
        case .link: "link"
        case .other: "shippingbox.fill"
        }
    }
}

/// 링크 하나를 보내는 시트.
private struct LinkSheet: View {
    /// 실패하면 안내 문구를 돌려준다.
    var send: @MainActor (URL, String?) async -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var title = ""
    @State private var error: String?
    @State private var sending = false

    private var url: URL? { ResourceLibrary.normalizedLink(address) }

    var body: some View {
        Form {
            Section {
                TextField("주소", text: $address, prompt: Text("example.com 또는 앱 링크"))
                    .onChange(of: address) { error = nil }
                if let url {
                    if url.absoluteString != address {
                        Text(url.absoluteString).font(.caption).foregroundStyle(.secondary)
                    }
                } else if !address.isEmpty {
                    Text("example.com처럼 웹 주소를 입력하거나 앱 링크 전체를 붙여 넣으세요.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                TextField("이름(선택)", text: $title, prompt: Text("비우면 주소에서 만듭니다"))
            } footer: {
                Text("웹 주소는 iPhone의 Safari로, 앱 링크는 그 앱으로 열립니다. 같은 주소를 다시 보내면 이름과 프로젝트가 바뀝니다.")
                    .foregroundStyle(.secondary)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("취소") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("보내기") {
                    guard let url else { return }
                    sending = true
                    Task {
                        error = await send(url, title.isEmpty ? nil : title)
                        sending = false
                        if error == nil { dismiss() }
                    }
                }
                .disabled(url == nil || sending)
            }
        }
    }
}

extension ResourceArea {
    /// 화면에 보일 공통 구역 이름. `commonTitle`("공통")은 에이전트 입력과 비교하는 값이라 그대로 두고, 보일 때만 번역한다.
    static var shownCommonTitle: String { String(localized: "공통") }
}
