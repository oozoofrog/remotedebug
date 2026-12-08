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

struct FileEntry: Identifiable {
    enum Payload {
        case file(FileItem)
        case link(ResourceDescriptor)
    }

    let payload: Payload
    let resource: ResourceDescriptor?

    init(file: FileItem) {
        self.payload = .file(file)
        self.resource = file.resource
    }

    init(link: ResourceDescriptor) {
        self.payload = .link(link)
        self.resource = link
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

    var category: ResourceCategory {
        switch payload {
        case .file(let item): ResourceCategory.classify(fileName: item.name, isLink: false)
        case .link: .link
        }
    }

    var areaID: String {
        if let project = resource?.project { return "p:" + project.id }
        return resource == nil ? "local" : "common"
    }

    var areaTitle: String {
        if resource == nil { return String(localized: "이 기기에만 있는 파일") }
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
    /// 받아 둔 사본(이름이 같은 파일).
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
        return received.size == resource.size && received.sha256 == resource.sha256.lowercased()
    }

    enum Route: Hashable {
        case file(String)
        case link(String)
    }
}

extension PhoneViewState {
    var fileItems: [FileItem] {
        var items = resources.filter { !$0.isLink }.map { r in
            FileItem(resource: r, received: receivedFiles.first { $0.name == r.name },
                     download: fileDownloads[r.id], progress: fileProgress[r.id])
        }
        let names = Set(resources.filter { !$0.isLink }.map(\.name))
        items += receivedFiles.filter { !names.contains($0.name) }.map { FileItem(received: $0) }
        return items
    }
}

/// Mac에서 받은 파일 영역. 검색·범주 필터·목록/격자 전환·한 번 탭 퀵뷰를 지원한다.
struct FilesScreen: View {
    var state: PhoneViewState
    var actions: PhoneActions
    var selectedRoute: Binding<FileItem.Route?>? = nil
    @Environment(\.openURL) private var openURL
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// "더 보기"로 펼친 칸.
    @State private var expanded: Set<String> = []
    /// 좁은 화면에서 열린 상세 경로.
    @State private var path: [FileItem.Route] = []
    /// 넓은 화면(iPad)에서 오른쪽에 보이는 항목.
    @State private var localSelection: FileItem.Route?
    private var selectionBinding: Binding<FileItem.Route?> { selectedRoute ?? $localSelection }

    @State private var searchText = ""
    @State private var selectedCategory: ResourceCategory?
    @State private var selectedAreaID: String?
    @State private var downloadedOnly = false
    @State private var sortOrder: FilesSortOrder = .newest
    @State private var layoutMode: FilesLayoutMode = .list
    @State private var quickLookURL: URL?

    private var items: [FileItem] { state.fileItems }

    private var allEntries: [FileEntry] {
        let fileEntries = items.map { FileEntry(file: $0) }
        let linkEntries = state.resources.filter(\.isLink).map { FileEntry(link: $0) }
        return fileEntries + linkEntries
    }

    private var hasActiveFilter: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || selectedCategory != nil
            || selectedAreaID != nil
            || downloadedOnly
    }

    private var availableAreas: [(id: String, title: String)] {
        var seen = Set<String>()
        var result: [(id: String, title: String)] = []
        for entry in allEntries where seen.insert(entry.areaID).inserted {
            result.append((entry.areaID, entry.areaTitle))
        }
        return result.sorted { a, b in
            if a.id == "local" { return false }
            if b.id == "local" { return true }
            if a.id == "common" { return false }
            if b.id == "common" { return true }
            return a.title.localizedStandardCompare(b.title) == .orderedAscending
        }
    }

    /// 범주별 개수(검색·구역·받은 파일 필터까지 반영, 범주 필터만 제외).
    private var baseEntriesForCategoryCounts: [FileEntry] {
        allEntries.filter { entry in
            entry.matches(searchText)
                && (selectedAreaID == nil || entry.areaID == selectedAreaID)
                && (!downloadedOnly || entry.quickLookURL != nil)
        }
    }

    private var filteredEntries: [FileEntry] {
        let base = baseEntriesForCategoryCounts.filter { entry in
            selectedCategory == nil || entry.category == selectedCategory
        }
        return base.sorted(by: compareEntries)
    }

    private var quickLookURLs: [URL] {
        filteredEntries.compactMap(\.quickLookURL)
    }

    private func compareEntries(_ a: FileEntry, _ b: FileEntry) -> Bool {
        switch sortOrder {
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

    /// 칸마다 최근 `RowLimit.standard`개만 보이고 나머지는 "더 보기"로 펼친다(검색·필터가 켜지면 모두 보인다).
    @ViewBuilder private func capped<Item: Identifiable, Row: View>(_ key: String, _ rows: [Item], @ViewBuilder row: @escaping (Item) -> Row) -> some View {
        let open = hasActiveFilter || expanded.contains(key)
        ForEach(RowLimit.visible(rows, expanded: open)) { row($0) }
        if !hasActiveFilter, rows.count > RowLimit.standard {
            Button {
                if open { expanded.remove(key) } else { expanded.insert(key) }
            } label: {
                Label(open ? String(localized: "접기") : String(localized: "\(String(RowLimit.hidden(rows.count, expanded: false)))개 더 보기"),
                      systemImage: open ? "chevron.up" : "chevron.down")
                    .font(.subheadline)
            }
        }
    }

    var body: some View {
        let chrome = FilesListChrome(
            state: state,
            actions: actions,
            searchText: $searchText,
            sortOrder: $sortOrder,
            layoutMode: $layoutMode,
            downloadedOnly: $downloadedOnly
        )
        Group {
            if sizeClass == .regular && layoutMode == .grid && !allEntries.isEmpty {
                // iPad 격자 모드: 전체 폭 캔버스 + push 상세.
                NavigationStack(path: $path) {
                    ScrollView { gridContent }
                        .modifier(chrome)
                        .navigationDestination(for: FileItem.Route.self) { destination($0) }
                }
            } else if sizeClass == .regular {
                // iPad: 왼쪽 목록, 오른쪽 상세.
                NavigationSplitView {
                    List(selection: selectionBinding) { listContent }
                        .listStyle(.sidebar)
                        .modifier(chrome)
                        .navigationSplitViewColumnWidth(min: 330, ideal: 365, max: 430)
                } detail: {
                    NavigationStack {
                        if let current = selectionBinding.wrappedValue {
                            destination(current)
                                .id(current)
                        } else if allEntries.isEmpty {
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
                        if layoutMode == .grid && !allEntries.isEmpty {
                            ScrollView { gridContent }
                                .modifier(chrome)
                        } else {
                            List { listContent }
                                .listStyle(.insetGrouped)
                                .modifier(chrome)
                        }
                    }
                    .navigationDestination(for: FileItem.Route.self) { destination($0) }
                }
            }
        }
        .quickLookPreview($quickLookURL, in: quickLookURLs)
        .onAppear { ensureSplitSelection() }
        .onChange(of: allEntries.map(\.route)) { _, _ in
            ensureSplitSelection()
        }
        .onChange(of: layoutMode) { _, newMode in
            guard sizeClass == .regular else { return }
            if newMode == .grid {
                path = []
            } else {
                if let last = path.last { selectionBinding.wrappedValue = last }
                path = []
                ensureSplitSelection()
            }
        }
        .onChange(of: path) { _, newPath in
            guard sizeClass != .regular || layoutMode == .grid else { return }
            let target = newPath.last
            if selectionBinding.wrappedValue != target { selectionBinding.wrappedValue = target }
        }
        .onChange(of: selectionBinding.wrappedValue) { _, newSelection in
            guard sizeClass == .regular, layoutMode != .grid else { return }
            let expected = newSelection.map { [$0] } ?? []
            if path != expected { path = expected }
        }
        .onChange(of: sizeClass) { _, newClass in
            // Slide Over·Split View 전환 시 보던 파일·링크를 이어서 보인다.
            if newClass == .regular {
                if layoutMode == .list {
                    selectionBinding.wrappedValue = path.last ?? selectionBinding.wrappedValue
                    path = []
                    ensureSplitSelection()
                } else if path.isEmpty, let current = selectionBinding.wrappedValue {
                    path = [current]
                }
            } else {
                let expected = selectionBinding.wrappedValue.map { [$0] } ?? []
                if path != expected { path = expected }
            }
        }
    }

    private func ensureSplitSelection() {
        guard sizeClass == .regular, layoutMode != .grid else { return }
        let validRoutes = Set(allEntries.map(\.route))
        if let current = selectionBinding.wrappedValue, validRoutes.contains(current) { return }
        selectionBinding.wrappedValue = filteredEntries.first?.route ?? allEntries.first?.route
    }

    @ViewBuilder private var filterBar: some View {
        let countsSource = baseEntriesForCategoryCounts
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    categoryChip(nil, title: String(localized: "전체"), count: countsSource.count, symbol: "tray.full")
                    ForEach(ResourceCategory.allCases) { cat in
                        let count = countsSource.count { $0.category == cat }
                        if count > 0 || selectedCategory == cat {
                            categoryChip(cat, title: cat.title, count: count, symbol: cat.symbol)
                        }
                    }
                    if availableAreas.count > 1 {
                        Menu {
                            Button(selectedAreaID == nil ? "✓ 전체 구역" : "전체 구역") {
                                selectedAreaID = nil
                            }
                            Divider()
                            ForEach(availableAreas, id: \.id) { area in
                                Button(selectedAreaID == area.id ? "✓ \(area.title)" : area.title) {
                                    selectedAreaID = area.id
                                }
                            }
                        } label: {
                            let activeTitle = availableAreas.first { $0.id == selectedAreaID }?.title ?? String(localized: "전체 구역")
                            Label(activeTitle, systemImage: "folder.badge.gearshape")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .foregroundStyle(selectedAreaID != nil ? .white : .primary)
                                .background(selectedAreaID != nil ? PhoneTheme.pillFill : Color.secondary.opacity(0.12), in: Capsule())
                        }
                    }
                    if downloadedOnly {
                        Button {
                            downloadedOnly = false
                        } label: {
                            Label("받은 파일만 ✕", systemImage: "checkmark.circle.fill")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .foregroundStyle(.white)
                                .background(PhoneTheme.pillFill, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func categoryChip(_ category: ResourceCategory?, title: String, count: Int, symbol: String) -> some View {
        let active = selectedCategory == category
        return Button {
            selectedCategory = category
        } label: {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                Text("\(title) \(String(count))")
            }
            .font(.caption.weight(.medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .foregroundStyle(active ? .white : .primary)
            .background(active ? PhoneTheme.pillFill : Color.secondary.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func resetFilters() {
        searchText = ""
        selectedCategory = nil
        selectedAreaID = nil
        downloadedOnly = false
    }

    @ViewBuilder private func destination(_ route: FileItem.Route) -> some View {
        switch route {
        case .file(let id):
            if let item = items.first(where: { $0.id == id }) {
                FileDetailView(item: item, actions: actions, tunnelConnected: state.tunnel == .connected || state.directConnected)
            } else {
                ContentUnavailableView("파일이 목록에서 빠졌습니다", systemImage: "doc.questionmark")
            }
        case .link(let id):
            if let link = state.resources.first(where: { $0.id == id }) {
                LinkDetailView(resource: link)
            } else {
                ContentUnavailableView("링크가 목록에서 빠졌습니다", systemImage: "link")
            }
        }
    }

    @ViewBuilder private var listContent: some View {
        if state.host == nil && items.filter({ $0.resource == nil }).isEmpty {
            ContentUnavailableView {
                Label("페어링한 Mac 없음", systemImage: "laptopcomputer.slash")
            } description: {
                Text("빌드 탭에서 Mac과 페어링하면 Mac이 보낸 파일을 받을 수 있습니다.")
            }
        } else {
            if !allEntries.isEmpty {
                Section {
                    filterBar
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                        .listRowBackground(Color.clear)
                }
            }

            let downloading = filteredEntries.filter(\.isDownloading)
            if !downloading.isEmpty {
                Section("받는 중") {
                    ForEach(downloading) { entry in
                        if case .file(let item) = entry.payload {
                            fileRow(item)
                        }
                    }
                }
            }

            if filteredEntries.isEmpty && !allEntries.isEmpty {
                Section {
                    emptyFilteredView
                }
            } else if sortOrder != .newest || selectedCategory != nil {
                let regular = filteredEntries.filter { !$0.isDownloading }
                if !regular.isEmpty {
                    Section {
                        capped("filtered", regular) { entryRow($0, showArea: true) }
                    } header: {
                        Text(selectedCategory?.title ?? String(localized: "모든 항목"))
                    }
                }
            } else {
                let macEntries = filteredEntries.filter { $0.resource != nil && !$0.isDownloading }
                let macResources = macEntries.compactMap(\.resource)
                let areas = ResourceDescriptor.areas(macResources)
                if areas.contains(where: { $0.project != nil }) {
                    ForEach(areas) { area in
                        let ids = Set(area.resources.map(\.id))
                        let sectionLinks = macEntries.compactMap { entry -> ResourceDescriptor? in
                            guard case .link(let r) = entry.payload, ids.contains(r.id) else { return nil }
                            return r
                        }
                        let sectionFiles = macEntries.compactMap { entry -> FileItem? in
                            guard case .file(let f) = entry.payload, let rid = f.resource?.id, ids.contains(rid) else { return nil }
                            return f
                        }
                        if !sectionLinks.isEmpty || !sectionFiles.isEmpty {
                            Section {
                                capped("links:" + area.id, sectionLinks) { linkRow($0) }
                                capped("files:" + area.id, sectionFiles) { fileRow($0) }
                            } header: {
                                Text(area.title)
                            } footer: {
                                if state.tunnel != .connected && !state.directConnected, area.id == areas.last?.id {
                                    Text("받으려면 RemoteDebug VPN을 켜야 합니다.")
                                }
                            }
                        }
                    }
                } else {
                    let links = macEntries.compactMap { entry -> ResourceDescriptor? in
                        if case .link(let r) = entry.payload { return r }
                        return nil
                    }
                    if !links.isEmpty {
                        Section("링크") {
                            capped("links", links) { linkRow($0) }
                        }
                    }
                    let fromMac = macEntries.compactMap { entry -> FileItem? in
                        if case .file(let f) = entry.payload { return f }
                        return nil
                    }
                    if !fromMac.isEmpty || (!hasActiveFilter && downloading.isEmpty && links.isEmpty && state.host != nil) {
                        Section {
                            if fromMac.isEmpty && downloading.isEmpty && links.isEmpty {
                                Text("Mac 앱의 보낸 파일 화면에 파일을 끌어 놓으면 여기에 나타납니다.")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            capped("files", fromMac) { fileRow($0) }
                        } header: {
                            Text("Mac에서 보낸 파일")
                        } footer: {
                            if state.tunnel != .connected && !state.directConnected {
                                Text("받으려면 RemoteDebug VPN을 켜야 합니다.")
                            }
                        }
                    }
                }

                let local = filteredEntries.compactMap { entry -> FileItem? in
                    guard entry.resource == nil, case .file(let f) = entry.payload else { return nil }
                    return f
                }
                if !local.isEmpty {
                    Section {
                        capped("local", local) { item in
                            fileRow(item)
                                .swipeActions {
                                    Button("지우기", role: .destructive) { actions.deleteReceivedFile(item.name) }
                                }
                        }
                    } header: {
                        Text("이 기기에만 있는 파일")
                    } footer: {
                        Text("Mac 목록에서 빠졌거나 파일 앱에서 넣은 파일입니다.")
                    }
                }
            }
        }
    }

    private var gridContent: some View {
        let columns = [GridItem(.adaptive(minimum: sizeClass == .regular ? 188 : 152), spacing: sizeClass == .regular ? 16 : 12)]
        return VStack(alignment: .leading, spacing: 14) {
            filterBar
            if filteredEntries.isEmpty {
                emptyFilteredView
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
            } else {
                LazyVGrid(columns: columns, spacing: sizeClass == .regular ? 16 : 12) {
                    ForEach(filteredEntries) { entry in
                        gridCard(entry)
                    }
                }
            }
        }
        .padding()
    }

    private func gridCard(_ entry: FileEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            switch entry.payload {
            case .file(let item):
                Button {
                    if let url = item.received?.url, item.download != .downloading {
                        quickLookURL = url
                    } else {
                        openRoute(entry.route)
                    }
                } label: {
                    ZStack(alignment: .topTrailing) {
                        FileThumbnail(url: item.received?.url, type: item.type, size: 128, cornerRadius: 10)
                            .frame(maxWidth: .infinity)
                        if item.received != nil || (item.download != nil && item.download != .downloading) {
                            FileStatusBadge(item: item)
                                .padding(6)
                                .background(.ultraThinMaterial, in: Circle())
                                .padding(6)
                        }
                    }
                }
                .buttonStyle(.plain)

                HStack(spacing: 4) {
                    Button {
                        openRoute(entry.route)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Text(item.size.formatted(.byteCount(style: .file)))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    if item.received == nil && !item.isDownloading {
                        Button {
                            if let r = item.resource { actions.downloadFile(r) }
                        } label: {
                            Image(systemName: "arrow.down.circle")
                                .font(.subheadline)
                                .foregroundStyle(PhoneTheme.tint)
                        }
                        .buttonStyle(.plain)
                    }
                }
            case .link(let link):
                Button {
                    openRoute(entry.route)
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(PhoneTheme.tint.opacity(0.10))
                                .frame(height: 128)
                            Image(systemName: LinkDetailView.isWeb(link.link) ? "safari" : "arrow.up.forward.app")
                                .font(.system(size: 36))
                                .foregroundStyle(PhoneTheme.tint)
                        }
                        Text(link.name)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Text(link.link ?? "")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(10)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contextMenu { entryContextMenu(entry) }
    }

    private func openRoute(_ route: FileItem.Route) {
        if sizeClass == .regular && layoutMode != .grid {
            selectionBinding.wrappedValue = route
        } else {
            path = [route]
        }
    }

    private var emptyFilteredView: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("조건에 맞는 항목이 없습니다")
                .font(.subheadline.weight(.medium))
            if hasActiveFilter {
                Button("필터 초기화", action: resetFilters)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
    }

    @ViewBuilder
    private func entryRow(_ entry: FileEntry, showArea: Bool) -> some View {
        switch entry.payload {
        case .file(let item):
            fileRow(item, areaCaption: showArea ? entry.areaTitle : nil)
        case .link(let link):
            linkRow(link, areaCaption: showArea ? entry.areaTitle : nil)
        }
    }

    @ViewBuilder
    private func entryContextMenu(_ entry: FileEntry) -> some View {
        switch entry.payload {
        case .file(let item):
            if let url = item.received?.url, item.download != .downloading {
                Button { quickLookURL = url } label: { Label("빠른 보기", systemImage: "eye") }
                ShareLink(item: url) { Label("공유", systemImage: "square.and.arrow.up") }
                if let appURL = FilesAppLink.url(for: url.deletingLastPathComponent()) {
                    Button { openURL(appURL) } label: { Label("파일 앱에서 보기", systemImage: "folder") }
                }
            } else if let r = item.resource {
                Button { actions.downloadFile(r) } label: { Label("받기", systemImage: "arrow.down.circle") }
            }
            Button { openRoute(entry.route) } label: { Label("상세 보기", systemImage: "info.circle") }
        case .link(let link):
            if let url = link.link.flatMap(URL.init(string:)) {
                Button { openURL(url) } label: { Label("열기", systemImage: "arrow.up.right.square") }
            }
            Button { openRoute(entry.route) } label: { Label("상세 보기", systemImage: "info.circle") }
        }
    }
}

/// 파일 목록의 공통 꾸밈: 검색·보기 전환·정렬·당겨서 새로 고침·제목·파일 앱 단추.
private struct FilesListChrome: ViewModifier {
    var state: PhoneViewState
    var actions: PhoneActions
    @Binding var searchText: String
    @Binding var sortOrder: FilesSortOrder
    @Binding var layoutMode: FilesLayoutMode
    @Binding var downloadedOnly: Bool
    @Environment(\.openURL) private var openURL
    @Environment(\.openSettingsAction) private var openSettingsAction

    func body(content: Content) -> some View {
        content
            .searchable(text: $searchText, prompt: "파일·링크 검색")
            .refreshable {
                if state.host != nil { await actions.refresh() }
            }
            .navigationTitle("파일")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        layoutMode = layoutMode == .list ? .grid : .list
                    } label: {
                        Label(
                            layoutMode == .list ? String(localized: "격자 보기") : String(localized: "목록 보기"),
                            systemImage: layoutMode == .list ? "square.grid.2x2" : "list.bullet"
                        )
                    }
                    Menu {
                        Picker("정렬", selection: $sortOrder) {
                            ForEach(FilesSortOrder.allCases) { order in
                                Text(order.title).tag(order)
                            }
                        }
                        Toggle("받은 파일만 보기", isOn: $downloadedOnly)
                        if let url = FilesAppLink.documents {
                            Divider()
                            Button {
                                openURL(url)
                            } label: {
                                Label("파일 앱에서 보기", systemImage: "folder")
                            }
                        }
                    } label: {
                        Label("정렬·필터", systemImage: "line.3.horizontal.decrease.circle")
                    }
                    if let openSettingsAction {
                        Button { openSettingsAction() } label: {
                            Label("설정", systemImage: "gearshape")
                        }
                    }
                }
            }
    }
}

extension FilesScreen {
    private func linkRow(_ link: ResourceDescriptor, areaCaption: String? = nil) -> some View {
        HStack(spacing: 10) {
            NavigationLink(value: FileItem.Route.link(link.id)) {
                LinkRow(resource: link, areaCaption: areaCaption)
            }
            if let url = link.link.flatMap(URL.init(string:)) {
                Button {
                    openURL(url)
                } label: {
                    Image(systemName: "arrow.up.right.square")
                        .font(.body)
                        .foregroundStyle(PhoneTheme.tint)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("열기"))
            }
        }
        .swipeActions {
            if let url = link.link.flatMap(URL.init(string:)) {
                Button("열기") { openURL(url) }.tint(PhoneTheme.tint)
            }
        }
    }

    private func fileRow(_ item: FileItem, areaCaption: String? = nil) -> some View {
        HStack(spacing: 10) {
            NavigationLink(value: FileItem.Route.file(item.id)) {
                FileListRow(item: item, areaCaption: areaCaption)
            }
            if let url = item.received?.url, item.download != .downloading {
                Button {
                    quickLookURL = url
                } label: {
                    Image(systemName: "eye")
                        .font(.body)
                        .foregroundStyle(PhoneTheme.tint)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("빠른 보기"))
            } else if item.received == nil && !item.isDownloading {
                Button {
                    if let r = item.resource { actions.downloadFile(r) }
                } label: {
                    Image(systemName: "arrow.down.circle")
                        .font(.body)
                        .foregroundStyle(PhoneTheme.tint)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("받기"))
            }
        }
        .contextMenu {
            entryContextMenu(FileEntry(file: item))
        }
        .swipeActions {
            if let url = item.received?.url, item.download != .downloading {
                Button("빠른 보기") { quickLookURL = url }.tint(PhoneTheme.tint)
            } else if item.received == nil {
                Button("받기") { if let r = item.resource { actions.downloadFile(r) } }
                    .tint(PhoneTheme.tint)
            }
        }
    }
}

struct LinkRow: View {
    var resource: ResourceDescriptor
    var areaCaption: String? = nil

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: LinkDetailView.isWeb(resource.link) ? "safari" : "arrow.up.forward.app")
                .font(.system(size: 19))
                .foregroundStyle(PhoneTheme.tint)
                .frame(width: 36, height: 36)
                .background(PhoneTheme.tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(resource.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 4) {
                    if let areaCaption {
                        Text(areaCaption)
                            .foregroundStyle(PhoneTheme.tint)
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

    var body: some View {
        HStack(spacing: 12) {
            FileThumbnail(url: item.received?.url, type: item.type, size: 40, cornerRadius: 8)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let progress = item.progress, item.isDownloading {
                    ProgressView(value: progress.fraction)
                        .tint(PhoneTheme.tint)
                    Text("\(Int(progress.fraction * 100))% · \(progress.received.formatted(.byteCount(style: .file))) / \(progress.total.formatted(.byteCount(style: .file)))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    Text(([item.size.formatted(.byteCount(style: .file)), item.type?.localizedDescription ?? String(localized: "파일")] + (areaCaption.map { [$0] } ?? [])).joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            FileStatusBadge(item: item, showNotDownloaded: false)
        }
        .accessibilityElement(children: .combine)
    }
}

struct FileStatusBadge: View {
    var item: FileItem
    var showNotDownloaded = true

    var body: some View {
        Group {
            switch item.download {
            case .downloading:
                EmptyView()
            case .failed:
                Label("실패", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            case nil:
                if item.received == nil {
                    if showNotDownloaded {
                        Label("받기 전", systemImage: "arrow.down.circle").foregroundStyle(.secondary)
                    } else {
                        EmptyView()
                    }
                } else if item.isCurrent {
                    Label("받음", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Label("새 내용", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(PhoneTheme.tint)
                }
            }
        }
        .labelStyle(.iconOnly)
        .font(.title3)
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

