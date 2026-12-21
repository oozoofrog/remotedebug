import PhoneClientKit
import QuickLook
import RDModels
import SwiftUI
import UniformTypeIdentifiers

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

enum FilesLayoutMode: String {
    case list
    case grid
}

/// 파일 탭의 탐색 상태. iPhone 화면(`FilesScreen`)과 iPad 화면(`PadFilesWorkspace`)이 함께 써서
/// Split View·Slide Over로 화면이 바뀌어도 검색·필터·정렬·보기 방식이 그대로 남는다.
@MainActor
@Observable
final class FilesBrowserState {
    static let layoutKey = "files.layoutMode"

    var searchText = ""
    var selectedCategory: ResourceCategory?
    var selectedAreaID: String?
    var downloadedOnly = false
    var sortOrder: FilesSortOrder = .newest
    /// 목록·격자. 앱을 다시 열어도 남는다(`setLayout`).
    private(set) var layoutMode: FilesLayoutMode
    /// "더 보기"로 펼친 칸.
    var expanded: Set<String> = []
    /// 여러 파일을 고르는 중이다.
    var isSelecting = false
    /// 고른 파일(`FileItem.id`).
    var selection: Set<String> = []
    /// 사용자가 닫은 실패 안내. 같은 안내는 다시 시도하기 전까지 다시 띄우지 않는다.
    var dismissedProblem: String?

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.layoutMode = defaults.string(forKey: Self.layoutKey).flatMap(FilesLayoutMode.init(rawValue:)) ?? .list
    }

    func setLayout(_ mode: FilesLayoutMode) {
        guard mode != layoutMode else { return }
        layoutMode = mode
        defaults.set(mode.rawValue, forKey: Self.layoutKey)
    }

    func toggleLayout() {
        setLayout(layoutMode == .list ? .grid : .list)
    }

    var hasActiveFilter: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || selectedCategory != nil
            || selectedAreaID != nil
            || downloadedOnly
    }

    func resetFilters() {
        searchText = ""
        selectedCategory = nil
        selectedAreaID = nil
        downloadedOnly = false
    }

    func toggleSelection(_ id: String) {
        if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
    }

    func endSelecting() {
        isSelecting = false
        selection = []
    }
}

struct FileEntry: Identifiable {
    enum Payload {
        case file(FileItem)
        case link(ResourceDescriptor)
    }

    let payload: Payload
    let resource: ResourceDescriptor?
    /// Mac 목록에 이어지지 않은 파일의 칸 이름.
    let localTitle: String

    init(file: FileItem, localTitle: String = String(localized: "이 기기에만 있는 파일")) {
        self.payload = .file(file)
        self.resource = file.resource
        self.localTitle = localTitle
    }

    init(link: ResourceDescriptor) {
        self.payload = .link(link)
        self.resource = link
        self.localTitle = ""
    }

    var id: String {
        switch payload {
        case .file(let item): "f:" + item.id
        case .link(let res): "l:" + res.id
        }
    }

    var route: FileItem.Route {
        switch payload {
        case .file(let item): .file(item.id)
        case .link(let res): .link(res.id)
        }
    }

    var name: String {
        switch payload {
        case .file(let item): item.name
        case .link(let res): res.name
        }
    }

    var isLink: Bool {
        if case .link = payload { return true }
        return false
    }

    var fileItem: FileItem? {
        if case .file(let item) = payload { return item }
        return nil
    }

    var category: ResourceCategory {
        switch payload {
        case .file(let item): ResourceCategory.classify(fileName: item.name, isLink: false)
        case .link: .link
        }
    }

    /// 같은 이름의 프로젝트(예: 다른 워크트리/빌드 경로)가 중복 섹션으로 쪼개지지 않도록 표시 이름 기준으로 묶는다.
    static func projectAreaID(for name: String) -> String {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "n:" + normalized
    }

    var areaID: String {
        if let project = resource?.project { return Self.projectAreaID(for: project.name) }
        return resource == nil ? "local" : "common"
    }

    var areaTitle: String {
        if resource == nil { return localTitle }
        return resource?.project?.name ?? String(localized: "공통")
    }

    var sortDate: Date {
        switch payload {
        case .file(let item): item.resource?.publishedAt ?? item.received?.modifiedAt ?? .distantPast
        case .link(let res): res.publishedAt
        }
    }

    var size: Int64 {
        switch payload {
        case .file(let item): item.size
        case .link: 0
        }
    }

    var quickLookURL: URL? {
        guard case .file(let item) = payload, item.download != .downloading else { return nil }
        return item.received?.url
    }

    var isDownloading: Bool {
        if case .file(let item) = payload { return item.isDownloading }
        return false
    }

    func matches(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if name.localizedCaseInsensitiveContains(trimmed) { return true }
        if areaTitle.localizedCaseInsensitiveContains(trimmed) { return true }
        if case .link(let res) = payload, let raw = res.link, raw.localizedCaseInsensitiveContains(trimmed) { return true }
        return false
    }
}

extension ResourceCategory {
    var title: String {
        switch self {
        case .media: String(localized: "미디어")
        case .document: String(localized: "문서")
        case .link: String(localized: "링크")
        case .other: String(localized: "기타")
        }
    }

    var symbol: String {
        switch self {
        case .media: "play.rectangle.fill"
        case .document: "doc.text.fill"
        case .link: "link"
        case .other: "shippingbox.fill"
        }
    }
}

/// 파일 하나: Mac 목록의 항목과 이 iPhone에 받아 둔 사본을 묶는다.
struct FileItem: Identifiable {
    /// Mac 목록의 항목. 이 iPhone에만 있는 파일이면 nil.
    var resource: ResourceDescriptor?
    /// 받아 둔 사본. 다른 파일과 이름이 겹쳐 `이름-2.확장자`로 저장됐을 수 있으므로, 지울 때는 `received.name`을 쓴다.
    var received: ReceivedFile?
    var download: FileDownloadState?
    var progress: FileTransferProgress?

    var id: String { resource?.id ?? "local:" + name }
    var name: String { resource?.name ?? received?.name ?? "" }
    var size: Int64 { resource?.size ?? received?.size ?? 0 }
    var type: UTType? { UTType(filenameExtension: (name as NSString).pathExtension) }
    var isDownloading: Bool { download == .downloading }

    /// 받아 둔 사본이 Mac 목록과 같은 내용인지.
    var isCurrent: Bool {
        guard let resource, let received else { return received != nil }
        return received.hasContent(of: resource)
    }

    /// 받아 둔 사본이 있지만 Mac의 파일이 그 뒤에 바뀌었다.
    var isOutdated: Bool { resource != nil && received != nil && !isCurrent }

    var isFailed: Bool {
        if case .failed = download { return true }
        return false
    }

    /// 줄·카드 옆에 바로 보이는 동작 하나.
    enum PrimaryAction {
        case cancel(resourceID: String)
        case retry(ResourceDescriptor)
        case update(ResourceDescriptor)
        case quickLook(URL)
        case download(ResourceDescriptor)
    }

    var primaryAction: PrimaryAction? {
        if isDownloading { return resource.map { .cancel(resourceID: $0.id) } }
        if isFailed, let resource { return .retry(resource) }
        if let received {
            if let resource, !isCurrent { return .update(resource) }
            return .quickLook(received.url)
        }
        return resource.map { .download($0) }
    }

    /// 지금 받을 수 있는 항목(받지 않았거나, 새 내용이 있거나, 받다가 실패했다).
    var downloadable: ResourceDescriptor? {
        guard let resource, !isDownloading, received == nil || !isCurrent || isFailed else { return nil }
        return resource
    }

    enum Route: Hashable {
        case file(String)
        case link(String)
    }
}

extension PhoneViewState {
    /// Mac 목록의 파일과 받아 둔 사본을 잇는다. 사본은 받을 때 기록한 항목 id로 찾고, 예전 기록만 이름으로 찾는다.
    /// 사용자가 파일 앱에서 넣은 같은 이름의 파일은 Mac 파일의 사본으로 보지 않고 따로 보인다.
    var fileItems: [FileItem] {
        let matches = ReceivedFileMatches(resources: resources, files: receivedFiles)
        var items = resources.filter { !$0.isLink }.map { r in
            FileItem(resource: r, received: matches.copies[r.id], download: fileDownloads[r.id], progress: fileProgress[r.id])
        }
        items += matches.unmatched.map { FileItem(received: $0) }
        return items
    }

    /// Mac 목록에 이어지지 않은 파일의 칸 이름. 목록을 한 번도 받지 못했으면 "Mac에 없다"고 말하지 않는다.
    var localFilesTitle: String {
        awaitsFirstFileList ? String(localized: "받은 파일 (Mac 연결 대기 중)") : String(localized: "이 기기에만 있는 파일")
    }

    var localFilesFooter: String {
        awaitsFirstFileList
            ? String(localized: "Mac에 연결되면 Mac 목록과 다시 맞춰 봅니다.")
            : String(localized: "Mac 목록에 없거나 파일 앱에서 넣은 파일입니다.")
    }
}

/// 검색·필터·정렬을 적용한 파일 탭의 내용. 화면을 그릴 때 한 번 만든다.
@MainActor
struct FilesListing {
    let items: [FileItem]
    let all: [FileEntry]
    /// 검색·프로젝트·받은 파일 필터까지 적용한 것(범주별 개수에 쓴다).
    let base: [FileEntry]
    let filtered: [FileEntry]
    let areas: [(id: String, title: String)]
    /// 이 기기의 RemoteDebug 폴더에 있는 파일의 전체 크기.
    let storedBytes: Int64

    init(state: PhoneViewState, browser: FilesBrowserState) {
        let items = state.fileItems
        let localTitle = state.localFilesTitle
        let all = items.map { FileEntry(file: $0, localTitle: localTitle) } + state.resources.filter(\.isLink).map { FileEntry(link: $0) }
        let base = all.filter { entry in
            entry.matches(browser.searchText)
                && (browser.selectedAreaID == nil || entry.areaID == browser.selectedAreaID)
                && (!browser.downloadedOnly || entry.quickLookURL != nil)
        }
        let order = browser.sortOrder
        self.items = items
        self.all = all
        self.base = base
        self.filtered = base
            .filter { browser.selectedCategory == nil || $0.category == browser.selectedCategory }
            .sorted { Self.precedes($0, $1, order: order) }
        self.storedBytes = state.receivedFiles.reduce(0) { $0 + $1.size }

        var seen = Set<String>()
        var areas: [(id: String, title: String)] = []
        for entry in all where seen.insert(entry.areaID).inserted {
            areas.append((entry.areaID, entry.areaTitle))
        }
        self.areas = areas.sorted { a, b in
            if a.id == "local" { return false }
            if b.id == "local" { return true }
            if a.id == "common" { return false }
            if b.id == "common" { return true }
            return a.title.localizedStandardCompare(b.title) == .orderedAscending
        }
    }

    var quickLookURLs: [URL] { filtered.compactMap(\.quickLookURL) }
    var routes: [FileItem.Route] { all.map(\.route) }
    /// 지금 보이는 파일(링크는 고를 수 없다).
    var selectableItems: [FileItem] { filtered.compactMap(\.fileItem) }

    func item(id: String) -> FileItem? { items.first { $0.id == id } }
    func entry(for route: FileItem.Route) -> FileEntry? { all.first { $0.route == route } }

    private static func precedes(_ a: FileEntry, _ b: FileEntry, order: FilesSortOrder) -> Bool {
        switch order {
        case .newest:
            if a.sortDate != b.sortDate { return a.sortDate > b.sortDate }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        case .name:
            let cmp = a.name.localizedStandardCompare(b.name)
            return cmp == .orderedSame ? a.id < b.id : cmp == .orderedAscending
        case .size:
            if a.size != b.size { return a.size > b.size }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
}

/// 줄·카드·메뉴가 부르는 동작. 화면마다 상세를 여는 방법이 달라 화면이 만들어 넘긴다.
@MainActor
struct FilesInteraction {
    var actions: PhoneActions
    var quickLook: (URL) -> Void
    var openDetail: (FileItem.Route) -> Void
    /// 지우기 전에 확인을 띄운다.
    var requestDelete: ([FileItem]) -> Void
    /// Mac 공유 목록에서 삭제하기 전에 확인을 띄운다.
    var requestRemoteDelete: ([ResourceDescriptor]) -> Void = { _ in }
    /// 링크를 연다. 열 앱이 없으면 화면이 알린다.
    var openLink: (URL) -> Void
}

// MARK: - 상태 안내

/// 파일 탭 위쪽에 보일 상태 하나.
enum FilesStatus: Equatable {
    case loading
    case problem(String)
    /// Mac에 연결되지 않았다.
    case offline(lastChecked: Date?)
    /// Mac에 연결됐지만 저장해 둔 목록을 보이는 중이다.
    case stale(lastChecked: Date)

    init?(state: PhoneViewState, dismissedProblem: String?) {
        guard state.host != nil else { return nil }
        if state.isRefreshing {
            self = .loading
        } else if let problem = state.filesProblem, problem != dismissedProblem {
            self = .problem(problem)
        } else if !state.isHostReachable {
            self = .offline(lastChecked: state.resourcesLoadedAt)
        } else if state.resourcesFromCache, let lastChecked = state.resourcesLoadedAt {
            self = .stale(lastChecked: lastChecked)
        } else {
            return nil
        }
    }
}

/// "VPN 켜기"/"다시 연결"과 "다시 시도".
struct FilesRecoveryButtons: View {
    var state: PhoneViewState
    var actions: PhoneActions
    var browser: FilesBrowserState

    private var isTunnelFailed: Bool {
        if case .failed = state.tunnel { return true }
        return false
    }

    var body: some View {
        HStack(spacing: 8) {
            if state.canOfferVPN {
                Button {
                    browser.dismissedProblem = nil
                    Task {
                        if isTunnelFailed && state.tunnelActive {
                            await actions.restartTunnel()
                        } else {
                            await actions.connectTunnel()
                        }
                    }
                } label: {
                    Label(
                        state.isVPNStarting
                            ? String(localized: "VPN 켜는 중…")
                            : (isTunnelFailed ? String(localized: "다시 연결") : String(localized: "VPN 켜기")),
                        systemImage: "network"
                    )
                }
                .buttonStyle(.borderedProminent)
                .disabled(state.isVPNStarting)
            }
            Button {
                browser.dismissedProblem = nil
                Task { await actions.refresh() }
            } label: {
                Label("다시 시도", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .disabled(state.isRefreshing)
        }
        .controlSize(.small)
    }
}

/// 목록·격자 위쪽의 상태 안내: 받는 중, 실패(닫을 수 있다), Mac에 연결되지 않음·마지막 확인 시각.
struct FilesStatusBanner: View {
    var status: FilesStatus
    var state: PhoneViewState
    var actions: PhoneActions
    var browser: FilesBrowserState

    private var color: Color {
        switch status {
        case .loading: PhoneTheme.tint
        case .problem: .orange
        case .offline, .stale: .secondary
        }
    }

    private var symbol: String {
        switch status {
        case .loading: "arrow.triangle.2.circlepath"
        case .problem: "exclamationmark.triangle.fill"
        case .offline: "wifi.slash"
        case .stale: "clock.arrow.circlepath"
        }
    }

    private static func stamp(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    private var title: String {
        switch status {
        case .loading:
            return String(localized: "Mac에서 목록을 받는 중…")
        case .problem(let message):
            if !state.tunnelAvailable && message == ClientModel.tunnelFailedMessage {
                return String(localized: "이 기기에서는 VPN을 사용할 수 없어 Mac에 연결하지 못했습니다.")
            }
            return state.displayErrorMessage(for: message, code: message == state.refreshError ? state.refreshErrorCode : nil)
        case .offline(let lastChecked):
            return lastChecked.map { String(localized: "Mac에 연결되지 않음 · 마지막 확인: \(Self.stamp($0))") } ?? String(localized: "Mac에 연결되지 않음")
        case .stale(let lastChecked):
            return String(localized: "마지막 확인: \(Self.stamp(lastChecked))")
        }
    }

    private var problemLastCheckedLine: String? {
        guard case .problem = status, let lastChecked = state.resourcesLoadedAt else { return nil }
        return String(localized: "마지막 확인: \(Self.stamp(lastChecked))")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                if status == .loading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: symbol).foregroundStyle(color)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                    if let line = problemLastCheckedLine {
                        Text(line)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if case .problem(let message) = status {
                    Button {
                        browser.dismissedProblem = message
                        actions.clearError()
                        actions.clearFilesError()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text("안내 닫기"))
                }
            }
            if status != .loading {
                FilesRecoveryButtons(state: state, actions: actions, browser: browser)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// 보일 항목이 하나도 없을 때: 페어링 전, 받는 중, 연결되지 않음·실패, 정말 비어 있음을 가려 보인다.
struct FilesEmptyState: View {
    var state: PhoneViewState
    var actions: PhoneActions
    var browser: FilesBrowserState

    private enum Kind {
        case unpaired
        case loading
        case unreachable(String?)
        case empty
    }

    private var kind: Kind {
        guard state.host != nil else { return .unpaired }
        let problem = state.filesProblem
        // 이번 실행에서 Mac이 빈 목록을 줬다.
        if state.resourcesLoadedAt != nil, !state.resourcesFromCache, problem == nil { return .empty }
        if state.isRefreshing { return .loading }
        if problem != nil || !state.isHostReachable || state.resourcesLoadedAt == nil { return .unreachable(problem) }
        return .empty
    }

    private var unreachableDescription: String {
        var lines: [String] = []
        if case .unreachable(let problem) = kind {
            lines.append(problem ?? (state.isHostReachable
                ? String(localized: "Mac이 목록을 보내지 않았습니다. 잠시 뒤 다시 시도하세요.")
                : String(localized: "Mac에 연결되지 않았습니다. VPN을 켜거나 Mac과 같은 Wi-Fi에 연결한 뒤 다시 시도하세요.")))
        }
        if let lastChecked = state.resourcesLoadedAt {
            lines.append(String(localized: "마지막 확인: \(lastChecked.formatted(date: .abbreviated, time: .shortened))"))
        }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        switch kind {
        case .unpaired:
            ContentUnavailableView {
                Label("페어링한 Mac 없음", systemImage: "laptopcomputer.slash")
            } description: {
                Text("Mac과 페어링하면 Mac이 보낸 파일과 링크를 여기서 받을 수 있습니다.")
            } actions: {
                Button("빌드 탭에서 페어링하기") { actions.openBuilds() }
                    .buttonStyle(.borderedProminent)
            }
        case .loading:
            VStack(spacing: 12) {
                ProgressView()
                Text("Mac에서 파일 목록을 받는 중…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
        case .unreachable:
            ContentUnavailableView {
                Label("Mac의 파일 목록을 확인하지 못했습니다", systemImage: "wifi.exclamationmark")
            } description: {
                Text(unreachableDescription)
            } actions: {
                FilesRecoveryButtons(state: state, actions: actions, browser: browser)
            }
        case .empty:
            ContentUnavailableView {
                Label("Mac이 보낸 파일이 없습니다", systemImage: "tray")
            } description: {
                Text("Mac 앱의 보낸 파일 화면에 파일을 끌어 놓으면 여기에 나타납니다.")
            }
        }
    }
}

// MARK: - 필터

/// 범주·프로젝트·받은 파일만 필터와 이 기기에 저장된 크기.
/// 1행은 프로젝트·받은 파일만, 2행은 범주 칩으로 나누고 모든 칩은 한 줄 고정을 강제해 좁은 iPad 사이드바에서도 세로로 꺾이지 않게 한다.
struct FilesFilterBar: View {
    var listing: FilesListing
    @Bindable var browser: FilesBrowserState

    private var showsControlRow: Bool {
        listing.areas.count > 1 || listing.storedBytes > 0 || browser.downloadedOnly
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsControlRow {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        if listing.areas.count > 1 {
                            Menu {
                                Picker("프로젝트", selection: $browser.selectedAreaID) {
                                    Text("전체 프로젝트").tag(String?.none)
                                    ForEach(listing.areas, id: \.id) { area in
                                        Text(area.title).tag(String?.some(area.id))
                                    }
                                }
                            } label: {
                                let activeTitle = listing.areas.first { $0.id == browser.selectedAreaID }?.title ?? String(localized: "프로젝트")
                                HStack(spacing: 4) {
                                    Image(systemName: "folder")
                                    Text(activeTitle)
                                        .lineLimit(1)
                                    Image(systemName: "chevron.down")
                                        .font(.caption2.weight(.semibold))
                                }
                                .modifier(FilterChipStyle(active: browser.selectedAreaID != nil))
                            }
                            .accessibilityLabel(Text("프로젝트 필터"))
                        }
                        if listing.storedBytes > 0 || browser.downloadedOnly {
                            chip(String(localized: "받은 파일만"), count: nil, symbol: browser.downloadedOnly ? "checkmark.circle.fill" : "arrow.down.circle",
                                 active: browser.downloadedOnly) {
                                browser.downloadedOnly.toggle()
                            }
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    chip(String(localized: "전체"), count: listing.base.count, symbol: "tray.full", active: browser.selectedCategory == nil) {
                        browser.selectedCategory = nil
                    }
                    ForEach(ResourceCategory.allCases) { category in
                        let count = listing.base.count { $0.category == category }
                        if count > 0 || browser.selectedCategory == category {
                            chip(category.title, count: count, symbol: category.symbol, active: browser.selectedCategory == category) {
                                browser.selectedCategory = category
                            }
                        }
                    }
                }
            }
            .scrollIndicators(.hidden)
            if listing.storedBytes > 0 {
                Text("이 기기에 저장됨 · \(listing.storedBytes.formatted(.byteCount(style: .file)))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .monospacedDigit()
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func chip(_ title: String, count: Int?, symbol: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                Text(verbatim: count.map { "\(title) \($0)" } ?? title)
            }
            .modifier(FilterChipStyle(active: active))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

private struct FilterChipStyle: ViewModifier {
    var active: Bool

    func body(content: Content) -> some View {
        content
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .foregroundStyle(active ? .white : .primary)
            .background(active ? PhoneTheme.pillFill : Color.secondary.opacity(0.12), in: Capsule())
    }
}

/// 검색·필터에 맞는 항목이 없다.
struct FilesNoMatchView: View {
    var browser: FilesBrowserState

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("조건에 맞는 항목이 없습니다")
                .font(.subheadline.weight(.medium))
            if browser.hasActiveFilter {
                Button("필터 초기화") { browser.resetFilters() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
    }
}

// MARK: - 목록의 칸

/// 최신순으로 볼 때만 칸마다 최근 `RowLimit.standard`개를 보이고 나머지는 "N개 더 보기" 하나로 펼친다.
/// 이름순·크기순이거나 검색·필터가 켜져 있으면 모두 보인다(잘린 목록은 정렬 결과가 아니다).
struct FilesCappedRows<Row: View>: View {
    var key: String
    var entries: [FileEntry]
    var browser: FilesBrowserState
    @ViewBuilder var row: (FileEntry) -> Row

    var body: some View {
        let limited = browser.sortOrder == .newest && !browser.hasActiveFilter && entries.count > RowLimit.standard
        let open = !limited || browser.expanded.contains(key)
        ForEach(RowLimit.visible(entries, expanded: open)) { row($0) }
        if limited {
            Button {
                if open { browser.expanded.remove(key) } else { browser.expanded.insert(key) }
            } label: {
                Label(open ? String(localized: "접기") : String(localized: "\(String(RowLimit.hidden(entries.count, expanded: false)))개 더 보기"),
                      systemImage: open ? "chevron.up" : "chevron.down")
                    .font(.subheadline)
            }
        }
    }
}

/// 격자 보기에서도 목록과 같은 프로젝트 묶음·순서를 유지한다.
struct FilesGridSection: Identifiable {
    var id: String
    var title: String
    var entries: [FileEntry]
    var showsAreaCaption: Bool
}

extension FilesListing {
    /// 같은 프로젝트 이름(경로가 다른 워크트리 등)은 하나의 섹션으로 합쳐 중복 헤더를 막는다.
    static func macProjectSections(from entries: [FileEntry]) -> [(id: String, title: String, entries: [FileEntry])] {
        var order: [String] = []
        var grouped: [String: (title: String, entries: [FileEntry])] = [:]
        var common: [FileEntry] = []
        for entry in entries {
            guard let project = entry.resource?.project else {
                common.append(entry)
                continue
            }
            let key = FileEntry.projectAreaID(for: project.name)
            if grouped[key] == nil {
                order.append(key)
                grouped[key] = (title: project.name, entries: [])
            }
            grouped[key]?.entries.append(entry)
        }
        var sections = order.compactMap { key -> (id: String, title: String, entries: [FileEntry])? in
            guard let bucket = grouped[key] else { return nil }
            let sorted = bucket.entries.filter(\.isLink) + bucket.entries.filter { !$0.isLink }
            return (id: key, title: bucket.title, entries: sorted)
        }
        sections.sort { a, b in
            let cmp = a.title.localizedStandardCompare(b.title)
            return cmp == .orderedSame ? a.id < b.id : cmp == .orderedAscending
        }
        if !common.isEmpty {
            let sorted = common.filter(\.isLink) + common.filter { !$0.isLink }
            sections.append((id: "common", title: String(localized: "공통"), entries: sorted))
        }
        return sections
    }

    func gridSections(state: PhoneViewState, browser: FilesBrowserState) -> [FilesGridSection] {
        var result: [FilesGridSection] = []
        let downloading = filtered.filter(\.isDownloading)
        if !downloading.isEmpty {
            result.append(FilesGridSection(id: "downloading", title: String(localized: "받는 중"), entries: downloading, showsAreaCaption: false))
        }
        if browser.sortOrder != .newest || browser.selectedCategory != nil {
            let regular = filtered.filter { !$0.isDownloading }
            if !regular.isEmpty {
                result.append(FilesGridSection(
                    id: "flat",
                    title: browser.selectedCategory?.title ?? String(localized: "모든 항목"),
                    entries: regular,
                    showsAreaCaption: true
                ))
            }
            return result
        }
        let mac = filtered.filter { $0.resource != nil && !$0.isDownloading }
        if mac.contains(where: { $0.resource?.project != nil }) {
            for section in Self.macProjectSections(from: mac) {
                result.append(FilesGridSection(id: "area:" + section.id, title: section.title, entries: section.entries, showsAreaCaption: false))
            }
        } else {
            let links = mac.filter(\.isLink)
            if !links.isEmpty {
                result.append(FilesGridSection(id: "links", title: String(localized: "링크"), entries: links, showsAreaCaption: false))
            }
            let files = mac.filter { !$0.isLink }
            if !files.isEmpty {
                result.append(FilesGridSection(id: "files", title: String(localized: "Mac에서 보낸 파일"), entries: files, showsAreaCaption: false))
            }
        }
        let local = filtered.filter { $0.resource == nil && !$0.isDownloading }
        if !local.isEmpty {
            result.append(FilesGridSection(id: "local", title: state.localFilesTitle, entries: local, showsAreaCaption: false))
        }
        return result
    }
}

/// 목록 보기의 내용: 상태 안내, 필터, 받는 중, 프로젝트별 칸, 이 기기에만 있는 파일.
/// `List` 안에 넣는다. 줄은 화면이 그린다(iPhone은 밀어 넣기, iPad는 선택).
struct FilesListSections<Row: View>: View {
    var state: PhoneViewState
    var actions: PhoneActions
    var listing: FilesListing
    var browser: FilesBrowserState
    /// 줄 하나. 두 번째 값이 `true`면 줄에 프로젝트 이름도 적는다(칸이 프로젝트별로 나뉘지 않을 때).
    @ViewBuilder var row: (FileEntry, Bool) -> Row

    var body: some View {
        if listing.all.isEmpty {
            Section {
                FilesEmptyState(state: state, actions: actions, browser: browser)
                    .listRowBackground(Color.clear)
            }
        } else {
            Section {
                if let status = FilesStatus(state: state, dismissedProblem: browser.dismissedProblem) {
                    FilesStatusBanner(status: status, state: state, actions: actions, browser: browser)
                }
                FilesFilterBar(listing: listing, browser: browser)
            }
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)

            let downloading = listing.filtered.filter(\.isDownloading)
            if !downloading.isEmpty {
                Section("받는 중") {
                    ForEach(downloading) { row($0, false) }
                }
            }

            if listing.filtered.isEmpty {
                Section { FilesNoMatchView(browser: browser) }
            } else if browser.sortOrder != .newest || browser.selectedCategory != nil {
                // 정렬·범주로 볼 때는 프로젝트를 섞어 한 칸에 모두 보인다.
                let regular = listing.filtered.filter { !$0.isDownloading }
                if !regular.isEmpty {
                    Section {
                        ForEach(regular) { row($0, true) }
                    } header: {
                        Text(browser.selectedCategory?.title ?? String(localized: "모든 항목"))
                    }
                }
            } else {
                macSections
                let local = listing.filtered.filter { $0.resource == nil && !$0.isDownloading }
                if !local.isEmpty {
                    Section {
                        FilesCappedRows(key: "local", entries: local, browser: browser) { row($0, false) }
                    } header: {
                        Text(state.localFilesTitle)
                    } footer: {
                        Text(state.localFilesFooter)
                    }
                }
            }
        }
    }

    @ViewBuilder private var macSections: some View {
        let mac = listing.filtered.filter { $0.resource != nil && !$0.isDownloading }
        if mac.contains(where: { $0.resource?.project != nil }) {
            ForEach(FilesListing.macProjectSections(from: mac), id: \.id) { section in
                Section {
                    FilesCappedRows(key: "area:" + section.id, entries: section.entries, browser: browser) { row($0, false) }
                } header: {
                    Text(section.title)
                }
            }
        } else {
            let links = mac.filter(\.isLink)
            if !links.isEmpty {
                Section("링크") {
                    FilesCappedRows(key: "links", entries: links, browser: browser) { row($0, false) }
                }
            }
            let files = mac.filter { !$0.isLink }
            if !files.isEmpty {
                Section("Mac에서 보낸 파일") {
                    FilesCappedRows(key: "files", entries: files, browser: browser) { row($0, false) }
                }
            }
        }
    }
}

// MARK: - 줄과 카드의 동작

/// 줄·카드 옆의 동작 단추 하나: 받기, 새 내용 받기, 다시 받기, 받기 취소, 빠른 보기.
struct FileQuickActionButton: View {
    enum Style {
        /// 목록 줄: 새 내용 받기·다시 받기는 글자로 보인다.
        case row
        /// 격자 카드: 아이콘만 보이고 이름은 손쉬운 사용으로 읽는다.
        case card
    }

    var item: FileItem
    var interaction: FilesInteraction
    var style: Style = .row
    var isSelected = false

    private var iconStyle: AnyShapeStyle { isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(PhoneTheme.tint) }

    var body: some View {
        switch item.primaryAction {
        case .cancel(let resourceID):
            icon("xmark.circle.fill", label: String(localized: "받기 취소"), style: isSelected ? AnyShapeStyle(.secondary) : AnyShapeStyle(.secondary)) {
                interaction.actions.cancelDownload(resourceID)
            }
        case .retry(let resource):
            titled(String(localized: "다시 받기"), symbol: "arrow.clockwise") { interaction.actions.downloadFile(resource) }
        case .update(let resource):
            titled(String(localized: "새 내용 받기"), symbol: "arrow.triangle.2.circlepath") { interaction.actions.downloadFile(resource) }
        case .quickLook(let url):
            icon("eye", label: String(localized: "빠른 보기"), style: iconStyle) { interaction.quickLook(url) }
        case .download(let resource):
            icon("arrow.down.circle", label: String(localized: "받기"), style: iconStyle) { interaction.actions.downloadFile(resource) }
        case nil:
            EmptyView()
        }
    }

    private func icon(_ symbol: String, label: String, style: AnyShapeStyle = AnyShapeStyle(PhoneTheme.tint), action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body)
                .foregroundStyle(style)
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text(label))
    }

    @ViewBuilder
    private func titled(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        switch style {
        case .row:
            Button(title, action: action)
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(isSelected ? .primary : PhoneTheme.tint)
        case .card:
            icon(symbol, label: title, style: iconStyle, action: action)
        }
    }
}

/// 파일 줄을 옆으로 밀었을 때의 동작. 지우기는 확인을 거친다(Mac 목록에 남아 있는 파일도 지울 수 있다).
struct FileSwipeActions: View {
    var item: FileItem
    var interaction: FilesInteraction

    var body: some View {
        if item.received != nil, !item.isDownloading {
            Button {
                interaction.requestDelete([item])
            } label: {
                Label("지우기", systemImage: "trash")
            }
            .tint(.red)
        } else if let resource = item.resource, !item.isDownloading {
            Button {
                interaction.requestRemoteDelete([resource])
            } label: {
                Label("Mac에서 삭제", systemImage: "trash")
            }
            .tint(.red)
        }
        switch item.primaryAction {
        case .cancel(let resourceID):
            Button("받기 취소") { interaction.actions.cancelDownload(resourceID) }.tint(.gray)
        case .retry(let resource):
            Button("다시 받기") { interaction.actions.downloadFile(resource) }.tint(PhoneTheme.tint)
        case .update(let resource):
            Button("새 내용 받기") { interaction.actions.downloadFile(resource) }.tint(PhoneTheme.tint)
        case .download(let resource):
            Button("받기") { interaction.actions.downloadFile(resource) }.tint(PhoneTheme.tint)
        case .quickLook, nil:
            EmptyView()
        }
        if let url = item.received?.url, !item.isDownloading {
            Button("빠른 보기") { interaction.quickLook(url) }.tint(.indigo)
        }
    }
}

/// 파일의 길게 누르기 메뉴.
struct FileContextMenu: View {
    var item: FileItem
    var route: FileItem.Route
    var interaction: FilesInteraction

    var body: some View {
        if let url = item.received?.url, !item.isDownloading {
            Button { interaction.quickLook(url) } label: { Label("빠른 보기", systemImage: "eye") }
            ShareLink(item: url) { Label("공유", systemImage: "square.and.arrow.up") }
            if let appURL = FilesAppLink.url(for: url.deletingLastPathComponent()) {
                Button { interaction.openLink(appURL) } label: { Label("파일 앱에서 보기", systemImage: "folder") }
            }
        }
        switch item.primaryAction {
        case .cancel(let resourceID):
            Button { interaction.actions.cancelDownload(resourceID) } label: { Label("받기 취소", systemImage: "xmark.circle") }
        case .retry(let resource):
            Button { interaction.actions.downloadFile(resource) } label: { Label("다시 받기", systemImage: "arrow.clockwise") }
        case .update(let resource):
            Button { interaction.actions.downloadFile(resource) } label: { Label("새 내용 받기", systemImage: "arrow.triangle.2.circlepath") }
        case .download(let resource):
            Button { interaction.actions.downloadFile(resource) } label: { Label("받기", systemImage: "arrow.down.circle") }
        case .quickLook, nil:
            EmptyView()
        }
        Button { interaction.openDetail(route) } label: { Label("상세 보기", systemImage: "info.circle") }
        if (item.received != nil && !item.isDownloading) || item.resource != nil {
            Divider()
        }
        if item.received != nil, !item.isDownloading {
            Button(role: .destructive) { interaction.requestDelete([item]) } label: { Label("이 기기에서 지우기", systemImage: "trash") }
        }
        if let resource = item.resource {
            Button(role: .destructive) { interaction.requestRemoteDelete([resource]) } label: { Label("Mac에서 삭제", systemImage: "trash.slash") }
        }
    }
}

/// 링크의 길게 누르기 메뉴.
struct LinkContextMenu: View {
    var link: ResourceDescriptor
    var interaction: FilesInteraction

    var body: some View {
        if let url = link.link.flatMap(URL.init(string:)) {
            Button { interaction.openLink(url) } label: { Label("열기", systemImage: "arrow.up.right.square") }
            ShareLink(item: url) { Label("공유", systemImage: "square.and.arrow.up") }
        }
        Button { interaction.openDetail(.link(link.id)) } label: { Label("상세 보기", systemImage: "info.circle") }
        Divider()
        Button(role: .destructive) { interaction.requestRemoteDelete([link]) } label: { Label("Mac에서 삭제", systemImage: "trash") }
    }
}

/// 링크 줄 옆의 "열기" 단추.
struct LinkOpenButton: View {
    var link: ResourceDescriptor
    var interaction: FilesInteraction
    var isSelected = false

    var body: some View {
        if let url = link.link.flatMap(URL.init(string:)) {
            Button {
                interaction.openLink(url)
            } label: {
                Image(systemName: "arrow.up.right.square")
                    .font(.body)
                    .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(PhoneTheme.tint))
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text("열기"))
        }
    }
}

/// 여러 파일을 고를 때의 표시.
struct FileSelectionMark: View {
    var isSelected: Bool

    var body: some View {
        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
            .font(.title3)
            .foregroundStyle(isSelected ? PhoneTheme.tint : Color.secondary)
            .accessibilityLabel(isSelected ? Text("선택됨") : Text("선택 안 됨"))
    }
}

/// 고른 파일에 한 번에 하는 일: 선택 받기, 기기 사본 지우기.
struct FilesSelectionBar: View {
    var listing: FilesListing
    var browser: FilesBrowserState
    var interaction: FilesInteraction

    private var selected: [FileItem] { listing.items.filter { browser.selection.contains($0.id) } }

    var body: some View {
        let selected = self.selected
        let downloadable = selected.compactMap(\.downloadable)
        let deletable = selected.filter { $0.received != nil && !$0.isDownloading }
        let remoteDeletable = selected.compactMap(\.resource)
        let hasUnlisted = deletable.contains { $0.resource == nil }
        let deleteTitle = hasUnlisted ? String(localized: "선택 항목 지우기") : String(localized: "기기 사본 지우기")
        let selectable = listing.selectableItems
        let allSelected = !selectable.isEmpty && selectable.allSatisfy { browser.selection.contains($0.id) }
        VStack(spacing: 8) {
            HStack {
                Text("\(String(selected.count))개 선택")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button(allSelected ? String(localized: "선택 해제") : String(localized: "모두 선택")) {
                    browser.selection = allSelected ? [] : Set(selectable.map(\.id))
                }
                .font(.subheadline)
                .disabled(selectable.isEmpty)
            }
            HStack(spacing: 10) {
                Button {
                    downloadable.forEach(interaction.actions.downloadFile)
                    browser.endSelecting()
                } label: {
                    Label("선택 받기", systemImage: "arrow.down.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(downloadable.isEmpty)

                if !deletable.isEmpty || remoteDeletable.isEmpty {
                    Button(role: .destructive) {
                        interaction.requestDelete(deletable)
                    } label: {
                        Label(deleteTitle, systemImage: "trash")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .disabled(deletable.isEmpty)
                }

                if !remoteDeletable.isEmpty {
                    Button(role: .destructive) {
                        interaction.requestRemoteDelete(remoteDeletable)
                    } label: {
                        Label("Mac에서 삭제", systemImage: "trash.slash")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }
}

// MARK: - 지우기 확인

/// 지우기 전에 확인할 파일들.
struct FileDeleteRequest: Identifiable {
    let id = UUID()
    /// 받아 둔 사본이 있는 파일.
    var items: [FileItem]

    /// 지울 파일의 이름(Documents 안의 실제 이름).
    var fileNames: [String] { items.compactMap { $0.received?.name } }
    /// Mac 목록에 없어 다시 받을 수 없는 파일 수.
    var unlistedCount: Int { items.filter { $0.resource == nil }.count }
}

private struct FileDeleteConfirmation: ViewModifier {
    @Binding var request: FileDeleteRequest?
    /// Mac의 목록을 받은 적이 있다. 없으면 "Mac 목록에 없다"고 단정하지 않는다.
    var listKnown: Bool
    var perform: (FileDeleteRequest) -> Void

    private func title(_ request: FileDeleteRequest) -> String {
        request.items.count == 1
            ? String(localized: "이 기기에서 지울까요?")
            : String(localized: "파일 \(String(request.items.count))개를 이 기기에서 지울까요?")
    }

    private func message(_ request: FileDeleteRequest) -> String {
        let unlisted = request.unlistedCount
        if unlisted == 0 { return String(localized: "Mac 목록에 남아 있어 언제든 다시 받을 수 있습니다.") }
        if !listKnown { return String(localized: "Mac에 연결하지 못해 Mac 목록에 남아 있는지 확인하지 못했습니다. 지우면 다시 받지 못할 수 있습니다.") }
        if unlisted == request.items.count { return String(localized: "Mac 목록에 없는 파일입니다. 지우면 다시 받을 수 없습니다.") }
        return String(localized: "이 중 \(String(unlisted))개는 Mac 목록에 없어 지우면 다시 받을 수 없습니다.")
    }

    func body(content: Content) -> some View {
        content.confirmationDialog(
            request.map(title) ?? "",
            isPresented: Binding(get: { request != nil }, set: { if !$0 { request = nil } }),
            titleVisibility: .visible,
            presenting: request
        ) { pending in
            Button(pending.unlistedCount == 0 ? String(localized: "기기 사본 지우기") : String(localized: "지우기"), role: .destructive) {
                perform(pending)
            }
            Button("취소", role: .cancel) {}
        } message: { pending in
            Text(message(pending))
        }
    }
}

extension View {
    /// 받아 둔 파일을 지우기 전에 확인한다. 다시 받을 수 있는지에 따라 문구가 달라진다.
    func fileDeleteConfirmation(_ request: Binding<FileDeleteRequest?>, listKnown: Bool, perform: @escaping (FileDeleteRequest) -> Void) -> some View {
        modifier(FileDeleteConfirmation(request: request, listKnown: listKnown, perform: perform))
    }

    /// 링크를 열 앱이 없을 때 알린다.
    func linkOpenFailureAlert(_ isPresented: Binding<Bool>) -> some View {
        alert("링크를 열 수 없습니다", isPresented: isPresented) {
            Button("확인", role: .cancel) {}
        } message: {
            Text("이 링크를 지원하는 앱이 이 기기에 설치돼 있는지 확인하세요.")
        }
    }

    /// Mac 공유 목록에서 파일·링크를 삭제하기 전에 확인한다.
    func remoteResourceDeleteDialogs(
        items: Binding<[ResourceDescriptor]>,
        error: Binding<String?>,
        actions: PhoneActions,
        onComplete: @escaping () -> Void = {}
    ) -> some View {
        confirmationDialog(
            items.wrappedValue.count == 1
                ? String(localized: "Mac 공유 목록에서 삭제할까요?")
                : String(localized: "항목 \(String(items.wrappedValue.count))개를 Mac 공유 목록에서 삭제할까요?"),
            isPresented: Binding(get: { !items.wrappedValue.isEmpty }, set: { if !$0 { items.wrappedValue = [] } }),
            titleVisibility: .visible,
            presenting: items.wrappedValue
        ) { targets in
            Button("Mac에서 삭제", role: .destructive) {
                Task {
                    var firstError: String?
                    for target in targets {
                        if let message = await actions.deleteSharedResource(target.id), firstError == nil {
                            firstError = message
                        }
                    }
                    if let firstError { error.wrappedValue = firstError }
                    onComplete()
                }
            }
            Button("취소", role: .cancel) {}
        } message: { targets in
            if targets.count == 1, let first = targets.first {
                Text("'\(first.name)' 항목을 Mac의 공유 목록에서 삭제합니다. Mac의 원본 파일과 이 기기에 이미 받아 둔 사본은 유지됩니다.")
            } else {
                Text("선택한 \(String(targets.count))개 항목을 Mac의 공유 목록에서 삭제합니다. Mac의 원본 파일과 이 기기에 이미 받아 둔 사본은 유지됩니다.")
            }
        }
        .alert("파일 삭제", isPresented: Binding(get: { error.wrappedValue != nil }, set: { if !$0 { error.wrappedValue = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(error.wrappedValue ?? "")
        }
    }
}

// MARK: - 격자 카드

/// 격자 카드의 파일 내용: 썸네일, 이름, 상태(받는 중이면 진행 막대·퍼센트·취소), 바로 하는 동작.
/// 카드를 누르면 `onTap`(iPhone은 상세, iPad는 선택)을 부른다. 빠른 보기는 따로 눈 모양 단추로 연다.
struct FileGridCardContent: View {
    var item: FileItem
    /// 여러 파일을 고르는 중이면 고른 상태, 아니면 nil.
    var selectionMark: Bool?
    var areaCaption: String? = nil
    var interaction: FilesInteraction
    var onTap: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: onTap) {
                VStack(alignment: .leading, spacing: 6) {
                    ZStack(alignment: .topTrailing) {
                        FileThumbnail(url: item.received?.url, type: item.type, size: 128, cornerRadius: 10)
                            .frame(maxWidth: .infinity)
                        if let selectionMark {
                            FileSelectionMark(isSelected: selectionMark)
                                .padding(4)
                                .background(.ultraThinMaterial, in: Circle())
                                .padding(6)
                        }
                    }
                    Text(item.name)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let areaCaption {
                        Text(areaCaption)
                            .font(.caption2)
                            .foregroundStyle(PhoneTheme.tint)
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if item.isDownloading {
                VStack(alignment: .leading, spacing: 4) {
                    if let progress = item.progress {
                        ProgressView(value: progress.fraction)
                            .tint(PhoneTheme.tint)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                    }
                    HStack(spacing: 4) {
                        Text("받는 중 \(String(Int((item.progress?.fraction ?? 0) * 100)))%")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        if selectionMark == nil {
                            FileQuickActionButton(item: item, interaction: interaction, style: .card)
                        }
                    }
                }
            } else {
                HStack(spacing: 4) {
                    FileStatusPill(item: item)
                    Text(item.size.formatted(.byteCount(style: .file)))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Spacer(minLength: 0)
                    if selectionMark == nil {
                        FileQuickActionButton(item: item, interaction: interaction, style: .card)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// 격자 카드의 링크 내용.
struct LinkGridCardContent: View {
    var link: ResourceDescriptor
    var isMarked = false
    var isSelecting = false
    var areaCaption: String? = nil
    var interaction: FilesInteraction
    var onTap: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: onTap) {
                VStack(alignment: .leading, spacing: 6) {
                    ZStack(alignment: .topTrailing) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(PhoneTheme.tint.opacity(0.10))
                                .frame(height: 128)
                            Image(systemName: LinkDetailView.isWeb(link.link) ? "safari" : "arrow.up.forward.app")
                                .font(.system(size: 36))
                                .foregroundStyle(PhoneTheme.tint)
                        }
                        if isMarked {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(PhoneTheme.tint)
                                .padding(6)
                        }
                    }
                    Text(link.name)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let areaCaption {
                        Text(areaCaption)
                            .font(.caption2)
                            .foregroundStyle(PhoneTheme.tint)
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isSelecting)

            HStack(spacing: 6) {
                Text(link.link ?? "")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                if !isSelecting {
                    LinkOpenButton(link: link, interaction: interaction)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

// MARK: - iPhone 화면

/// Mac에서 받은 파일 영역. 줄·카드를 누르면 상세가 열리고, 받은 파일은 눈 모양 단추로 바로 미리 본다.
struct FilesScreen: View {
    var state: PhoneViewState
    var actions: PhoneActions
    @Bindable var browser: FilesBrowserState
    var selectedRoute: Binding<FileItem.Route?>? = nil
    @Environment(\.openURL) private var openURL
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// 좁은 화면에서 열린 상세 경로.
    @State private var path: [FileItem.Route] = []
    /// 넓은 화면(iPad)에서 오른쪽에 보이는 항목.
    @State private var localSelection: FileItem.Route?
    private var selectionBinding: Binding<FileItem.Route?> { selectedRoute ?? $localSelection }

    @State private var quickLookURL: URL?
    @State private var deleteRequest: FileDeleteRequest?
    @State private var remoteDeleteRequest: [ResourceDescriptor] = []
    @State private var remoteDeleteError: String?
    @State private var linkOpenFailed = false

    private var usesSplitList: Bool { sizeClass == .regular && browser.layoutMode != .grid }

    private var interaction: FilesInteraction {
        FilesInteraction(
            actions: actions,
            quickLook: { quickLookURL = $0 },
            openDetail: openRoute,
            requestDelete: { items in
                let deletable = items.filter { $0.received != nil }
                if !deletable.isEmpty { deleteRequest = FileDeleteRequest(items: deletable) }
            },
            requestRemoteDelete: { resources in
                if !resources.isEmpty { remoteDeleteRequest = resources }
            },
            openLink: { url in
                openURL(url) { accepted in
                    if !accepted { linkOpenFailed = true }
                }
            }
        )
    }

    var body: some View {
        let listing = FilesListing(state: state, browser: browser)
        let chrome = FilesListChrome(state: state, actions: actions, listing: listing, browser: browser)
        Group {
            if sizeClass == .regular && browser.layoutMode == .grid && !listing.all.isEmpty {
                // iPad 격자 모드: 전체 폭 캔버스 + push 상세.
                NavigationStack(path: $path) {
                    ScrollView { gridContent(listing) }
                        .modifier(chrome)
                        .navigationDestination(for: FileItem.Route.self) { destination($0, listing: listing) }
                }
            } else if sizeClass == .regular {
                // iPad: 왼쪽 목록, 오른쪽 상세.
                NavigationSplitView {
                    List(selection: selectionBinding) { listContent(listing) }
                        .listStyle(.sidebar)
                        .modifier(chrome)
                        .navigationSplitViewColumnWidth(min: 330, ideal: 365, max: 430)
                } detail: {
                    NavigationStack {
                        if let current = selectionBinding.wrappedValue {
                            destination(current, listing: listing)
                                .id(current)
                        } else if listing.all.isEmpty {
                            ContentUnavailableView("표시할 파일이 없습니다", systemImage: "folder",
                                                   description: Text("Mac에서 파일이나 링크를 보내면 여기에 나타납니다."))
                        } else {
                            ContentUnavailableView("파일을 고르세요", systemImage: "doc.on.doc",
                                                   description: Text("왼쪽 목록에서 파일이나 링크를 고르면 여기에 보입니다."))
                        }
                    }
                }
                .navigationSplitViewStyle(.balanced)
            } else {
                NavigationStack(path: $path) {
                    Group {
                        if browser.layoutMode == .grid && !listing.all.isEmpty {
                            ScrollView { gridContent(listing) }
                                .modifier(chrome)
                        } else {
                            List { listContent(listing) }
                                .listStyle(.insetGrouped)
                                .modifier(chrome)
                        }
                    }
                    .navigationDestination(for: FileItem.Route.self) { destination($0, listing: listing) }
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if browser.isSelecting {
                FilesSelectionBar(listing: listing, browser: browser, interaction: interaction)
            }
        }
        .quickLookPreview($quickLookURL, in: listing.quickLookURLs)
        .fileDeleteConfirmation($deleteRequest, listKnown: state.resourcesLoadedAt != nil) { request in
            request.fileNames.forEach(actions.deleteReceivedFile)
            browser.endSelecting()
        }
        .remoteResourceDeleteDialogs(items: $remoteDeleteRequest, error: $remoteDeleteError, actions: actions) {
            browser.endSelecting()
        }
        .linkOpenFailureAlert($linkOpenFailed)
        .onAppear {
            ensureSplitSelection(listing)
            // 알림으로 고른 항목이 있으면 좁은 화면에서도 바로 상세를 연다.
            if !usesSplitList, path.isEmpty, let target = selectionBinding.wrappedValue, listing.routes.contains(target) {
                path = [target]
            }
        }
        .onChange(of: listing.routes) { _, _ in
            ensureSplitSelection(listing)
        }
        .onChange(of: browser.layoutMode) { _, newMode in
            guard sizeClass == .regular else { return }
            if newMode == .grid {
                path = []
            } else {
                if let last = path.last { selectionBinding.wrappedValue = last }
                path = []
                ensureSplitSelection(listing)
            }
        }
        .onChange(of: path) { _, newPath in
            guard !usesSplitList else { return }
            let target = newPath.last
            if selectionBinding.wrappedValue != target { selectionBinding.wrappedValue = target }
        }
        .onChange(of: selectionBinding.wrappedValue) { _, newSelection in
            // 넓은 목록은 선택이 곧 상세다. 좁은 화면·격자에서는 밖에서 고른 항목(알림)을 상세로 밀어 넣는다.
            let expected = newSelection.map { [$0] } ?? []
            if usesSplitList {
                if path != expected { path = expected }
            } else if let newSelection, path.last != newSelection {
                path = [newSelection]
            }
        }
        .onChange(of: sizeClass) { _, newClass in
            // Slide Over·Split View 전환 시 보던 파일·링크를 이어서 보인다.
            if newClass == .regular {
                if browser.layoutMode == .list {
                    selectionBinding.wrappedValue = path.last ?? selectionBinding.wrappedValue
                    path = []
                    ensureSplitSelection(listing)
                } else if path.isEmpty, let current = selectionBinding.wrappedValue {
                    path = [current]
                }
            } else {
                let expected = selectionBinding.wrappedValue.map { [$0] } ?? []
                if path != expected { path = expected }
            }
        }
    }

    private func ensureSplitSelection(_ listing: FilesListing) {
        guard usesSplitList else { return }
        let validRoutes = Set(listing.routes)
        if let current = selectionBinding.wrappedValue, validRoutes.contains(current) { return }
        selectionBinding.wrappedValue = listing.filtered.first?.route ?? listing.all.first?.route
    }

    private func openRoute(_ route: FileItem.Route) {
        if usesSplitList {
            selectionBinding.wrappedValue = route
        } else {
            path = [route]
        }
    }

    private var isTunnelFailed: Bool {
        if case .failed = state.tunnel { return true }
        return false
    }

    @ViewBuilder private func destination(_ route: FileItem.Route, listing: FilesListing) -> some View {
        switch route {
        case .file(let id):
            if let item = listing.item(id: id) {
                FileDetailView(
                    item: item,
                    actions: actions,
                    tunnelConnected: state.isHostReachable,
                    canOfferVPN: state.canOfferVPN,
                    isVPNStarting: state.isVPNStarting,
                    tunnelFailed: isTunnelFailed,
                    tunnelActive: state.tunnelActive,
                    tunnelAvailable: state.tunnelAvailable
                )
            } else {
                ContentUnavailableView("파일이 목록에서 빠졌습니다", systemImage: "doc.questionmark")
            }
        case .link(let id):
            if let link = state.resources.first(where: { $0.id == id }) {
                LinkDetailView(resource: link, deleteFromMac: { await actions.deleteSharedResource(link.id) })
            } else {
                ContentUnavailableView("링크가 목록에서 빠졌습니다", systemImage: "link")
            }
        }
    }

    private func listContent(_ listing: FilesListing) -> some View {
        FilesListSections(state: state, actions: actions, listing: listing, browser: browser) { entry, showArea in
            switch entry.payload {
            case .file(let item): fileRow(item, areaCaption: showArea ? entry.areaTitle : nil)
            case .link(let link): linkRow(link, areaCaption: showArea ? entry.areaTitle : nil)
            }
        }
    }

    private func gridContent(_ listing: FilesListing) -> some View {
        let columns = [GridItem(.adaptive(minimum: sizeClass == .regular ? 188 : 152), spacing: sizeClass == .regular ? 16 : 12)]
        let sections = listing.gridSections(state: state, browser: browser)
        return VStack(alignment: .leading, spacing: 14) {
            if let status = FilesStatus(state: state, dismissedProblem: browser.dismissedProblem) {
                FilesStatusBanner(status: status, state: state, actions: actions, browser: browser)
            }
            FilesFilterBar(listing: listing, browser: browser)
            if sections.isEmpty {
                FilesNoMatchView(browser: browser)
                    .padding(.vertical, 32)
            } else {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(sections) { section in
                        VStack(alignment: .leading, spacing: 10) {
                            Text(section.title)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                            LazyVGrid(columns: columns, spacing: sizeClass == .regular ? 16 : 12) {
                                ForEach(section.entries) { entry in
                                    gridCard(entry, areaCaption: section.showsAreaCaption ? entry.areaTitle : nil)
                                }
                            }
                        }
                    }
                }
            }
        }
        .padding()
    }

    @ViewBuilder
    private func gridCard(_ entry: FileEntry, areaCaption: String? = nil) -> some View {
        Group {
            switch entry.payload {
            case .file(let item):
                FileGridCardContent(
                    item: item,
                    selectionMark: browser.isSelecting ? browser.selection.contains(item.id) : nil,
                    areaCaption: areaCaption,
                    interaction: interaction
                ) {
                    if browser.isSelecting { browser.toggleSelection(item.id) } else { openRoute(entry.route) }
                }
                .contextMenu {
                    if !browser.isSelecting { FileContextMenu(item: item, route: entry.route, interaction: interaction) }
                }
            case .link(let link):
                LinkGridCardContent(link: link, isSelecting: browser.isSelecting, areaCaption: areaCaption, interaction: interaction) {
                    if !browser.isSelecting { openRoute(entry.route) }
                }
                .opacity(browser.isSelecting ? 0.4 : 1)
                .contextMenu {
                    if !browser.isSelecting { LinkContextMenu(link: link, interaction: interaction) }
                }
            }
        }
        .padding(10)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    @ViewBuilder
    private func linkRow(_ link: ResourceDescriptor, areaCaption: String? = nil) -> some View {
        if browser.isSelecting {
            // 링크는 받거나 지울 것이 없어 고를 수 없다.
            LinkRow(resource: link, areaCaption: areaCaption)
                .opacity(0.4)
        } else {
            HStack(spacing: 10) {
                Button {
                    openRoute(.link(link.id))
                } label: {
                    LinkRow(resource: link, areaCaption: areaCaption)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                LinkOpenButton(link: link, interaction: interaction)
            }
            .contextMenu { LinkContextMenu(link: link, interaction: interaction) }
            .swipeActions {
                if let url = link.link.flatMap(URL.init(string:)) {
                    Button("열기") { interaction.openLink(url) }.tint(PhoneTheme.tint)
                }
            }
        }
    }

    @ViewBuilder
    private func fileRow(_ item: FileItem, areaCaption: String? = nil) -> some View {
        if browser.isSelecting {
            Button {
                browser.toggleSelection(item.id)
            } label: {
                HStack(spacing: 10) {
                    FileSelectionMark(isSelected: browser.selection.contains(item.id))
                    FileListRow(item: item, areaCaption: areaCaption)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            HStack(spacing: 10) {
                Button {
                    openRoute(.file(item.id))
                } label: {
                    FileListRow(item: item, areaCaption: areaCaption)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                FileQuickActionButton(item: item, interaction: interaction)
            }
            .contextMenu { FileContextMenu(item: item, route: .file(item.id), interaction: interaction) }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                FileSwipeActions(item: item, interaction: interaction)
            }
        }
    }
}

/// 파일 목록의 공통 꾸밈: 검색·선택·보기 전환·정렬·당겨서 새로 고침·제목·파일 앱 단추.
private struct FilesListChrome: ViewModifier {
    var state: PhoneViewState
    var actions: PhoneActions
    var listing: FilesListing
    @Bindable var browser: FilesBrowserState
    @Environment(\.openSettingsAction) private var openSettingsAction

    func body(content: Content) -> some View {
        content
            .searchable(text: $browser.searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "파일·링크 검색")
            .refreshable {
                browser.dismissedProblem = nil
                if state.host != nil { await actions.refresh() }
            }
            .navigationTitle("파일")
            .toolbar {
                if !listing.items.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(browser.isSelecting ? String(localized: "완료") : String(localized: "선택")) {
                            if browser.isSelecting { browser.endSelecting() } else { browser.isSelecting = true }
                        }
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        browser.toggleLayout()
                    } label: {
                        Label(
                            browser.layoutMode == .list ? String(localized: "격자 보기") : String(localized: "목록 보기"),
                            systemImage: browser.layoutMode == .list ? "square.grid.2x2" : "list.bullet"
                        )
                    }
                    FilesSortMenu(browser: browser)
                    if let openSettingsAction {
                        Button { openSettingsAction() } label: {
                            Label("설정", systemImage: "gearshape")
                        }
                    }
                }
            }
    }
}

/// 정렬과 파일 앱으로 가는 메뉴.
struct FilesSortMenu: View {
    @Bindable var browser: FilesBrowserState
    @Environment(\.openURL) private var openURL

    var body: some View {
        Menu {
            Picker("정렬", selection: $browser.sortOrder) {
                ForEach(FilesSortOrder.allCases) { order in
                    Text(order.title).tag(order)
                }
            }
            if let url = FilesAppLink.documents {
                Divider()
                Button {
                    openURL(url)
                } label: {
                    Label("파일 앱에서 보기", systemImage: "folder")
                }
            }
        } label: {
            Label("정렬", systemImage: "arrow.up.arrow.down.circle")
        }
    }
}

struct LinkRow: View {
    var resource: ResourceDescriptor
    var areaCaption: String? = nil
    var isSelected = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: LinkDetailView.isWeb(resource.link) ? "safari" : "arrow.up.forward.app")
                .font(.system(size: 19))
                .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(PhoneTheme.tint))
                .frame(width: 36, height: 36)
                .background(
                    isSelected ? Color.primary.opacity(0.14) : PhoneTheme.tint.opacity(0.10),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(resource.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 4) {
                    if let areaCaption {
                        Text(areaCaption)
                            .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(PhoneTheme.tint))
                        Text("·").foregroundStyle(.secondary)
                    }
                    Text(resource.link ?? "")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.caption)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct FileListRow: View {
    var item: FileItem
    var areaCaption: String? = nil
    var isSelected = false

    var body: some View {
        HStack(spacing: 10) {
            FileThumbnail(url: item.received?.url, type: item.type, size: 40, cornerRadius: 8)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let progress = item.progress, item.isDownloading {
                    ProgressView(value: progress.fraction)
                        .tint(isSelected ? .primary : PhoneTheme.tint)
                    Text("받는 중 \(String(Int(progress.fraction * 100)))% · \(progress.received.formatted(.byteCount(style: .file))) / \(progress.total.formatted(.byteCount(style: .file)))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 6) {
                        FileStatusPill(item: item, isSelected: isSelected)
                        Text(([item.size.formatted(.byteCount(style: .file)), item.type?.localizedDescription ?? String(localized: "파일")] + (areaCaption.map { [$0] } ?? [])).joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

/// 파일의 상태를 아이콘과 짧은 글자로 보인다: 받음, 새 내용, 실패, 받는 중.
struct FileStatusPill: View {
    var item: FileItem
    /// 아직 받지 않은 파일에도 "받기 전"을 보인다.
    var showNotDownloaded = false
    var isSelected = false

    private struct Appearance {
        var title: String
        var symbol: String
        var color: Color
    }

    private var appearance: Appearance? {
        switch item.download {
        case .downloading:
            return Appearance(title: String(localized: "받는 중"), symbol: "arrow.down.circle", color: PhoneTheme.tint)
        case .failed:
            return Appearance(title: String(localized: "실패"), symbol: "exclamationmark.triangle.fill", color: .orange)
        case nil:
            if item.received == nil {
                return showNotDownloaded ? Appearance(title: String(localized: "받기 전"), symbol: "arrow.down.circle", color: .secondary) : nil
            }
            if item.isCurrent {
                return Appearance(title: String(localized: "받음"), symbol: "checkmark.circle.fill", color: .green)
            }
            return Appearance(title: String(localized: "새 내용"), symbol: "arrow.triangle.2.circlepath", color: PhoneTheme.tint)
        }
    }

    var body: some View {
        if let appearance {
            HStack(spacing: 3) {
                Image(systemName: appearance.symbol)
                Text(appearance.title)
            }
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(appearance.color))
            .background(isSelected ? Color.primary.opacity(0.14) : appearance.color.opacity(0.14), in: Capsule())
        }
    }
}

struct FileTypeIcon: View {
    var type: UTType?
    var size: CGFloat = 32

    static func symbol(for type: UTType?) -> String {
        guard let type else { return "doc" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return "film" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .json) || type.conforms(to: .sourceCode) || type.conforms(to: .propertyList) { return "curlybraces" }
        if type.conforms(to: .database) || ["sqlite", "db", "realm"].contains(type.preferredFilenameExtension ?? "") { return "cylinder.split.1x2" }
        if type.conforms(to: .archive) { return "doc.zipper" }
        if type.conforms(to: .text) { return "doc.text" }
        return "doc"
    }

    var body: some View {
        Image(systemName: Self.symbol(for: type))
            .font(.system(size: size * 0.6))
            .foregroundStyle(PhoneTheme.tint)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// 파일 앱에서 이 앱의 폴더나 파일을 여는 주소(`shareddocuments://`).
enum FilesAppLink {
    static var documents: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first.flatMap(url(for:))
    }

    static func url(for file: URL) -> URL? {
        URL(string: "shareddocuments://" + file.path(percentEncoded: true))
    }
}
