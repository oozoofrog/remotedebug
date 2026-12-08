import PhoneClientKit
import QuickLook
import RDModels
import SwiftUI
import UIKit

/// iPad 전용 파일 탐색기: 목록 모드(좌측 사이드바 + 우측 캔버스 미리보기) 및 격자 모드(전체 폭 카드 격자 + 빠른 인스펙터).
struct PadFilesWorkspace: View {
    var state: PhoneViewState
    var actions: PhoneActions
    @Binding var selectedRoute: FileItem.Route?

    @Environment(\.openURL) private var openURL
    @Environment(\.openSettingsAction) private var openSettingsAction
    @State private var expanded: Set<String> = []
    @State private var gridPushPath: [FileItem.Route] = []
    @State private var showsGridInspector = false
    @State private var showsListInspector = false
    @State private var workspaceWidth: CGFloat = 0
    @State private var searchText = ""
    @State private var selectedCategory: ResourceCategory?
    @State private var selectedAreaID: String?
    @State private var downloadedOnly = false
    @State private var sortOrder: FilesSortOrder = .newest
    @State private var layoutMode: FilesLayoutMode = .list
    @State private var quickLookURL: URL?

    private var items: [FileItem] { state.fileItems }

    private var allEntries: [FileEntry] {
        items.map { FileEntry(file: $0) } + state.resources.filter(\.isLink).map { FileEntry(link: $0) }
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

    private var baseEntriesForCategoryCounts: [FileEntry] {
        allEntries.filter { entry in
            entry.matches(searchText)
                && (selectedAreaID == nil || entry.areaID == selectedAreaID)
                && (!downloadedOnly || entry.quickLookURL != nil)
        }
    }

    private var filteredEntries: [FileEntry] {
        baseEntriesForCategoryCounts
            .filter { selectedCategory == nil || $0.category == selectedCategory }
            .sorted(by: compareEntries)
    }

    private var quickLookURLs: [URL] {
        filteredEntries.compactMap(\.quickLookURL)
    }

    private var selectedGridEntry: FileEntry? {
        guard let selectedRoute else { return nil }
        return allEntries.first { $0.route == selectedRoute }
    }

    private var selectedFileItem: FileItem? {
        guard case .file(let id) = selectedRoute else { return nil }
        return items.first { $0.id == id }
    }

    private var usesDockedGridInspector: Bool { workspaceWidth >= 760 }
    private var usesDockedListInspector: Bool { workspaceWidth >= 1020 }

    var body: some View {
        NavigationStack(path: $gridPushPath) {
            Group {
                if layoutMode == .grid && !allEntries.isEmpty {
                    HStack(spacing: 0) {
                        ScrollView {
                            gridContent
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padCanvasBackground()
                        .refreshable { if state.host != nil { await actions.refresh() } }

                        if showsGridInspector && usesDockedGridInspector, selectedGridEntry != nil {
                            Divider()
                            gridQuickInspector
                                .frame(width: 330)
                                .background(Color(.systemGroupedBackground))
                        }
                    }
                } else {
                    HStack(spacing: 0) {
                        VStack(spacing: 0) {
                            inlineSearchField(prompt: "파일·링크 검색")
                                .padding(.horizontal, 12)
                                .padding(.top, 8)
                                .padding(.bottom, 6)
                            Divider()
                            List(selection: $selectedRoute) { listContent }
                                .listStyle(.insetGrouped)
                                .refreshable { if state.host != nil { await actions.refresh() } }
                        }
                        .frame(width: 300)
                        .background(Color(.systemGroupedBackground))

                        Divider()

                        Group {
                            if let selectedRoute {
                                destination(selectedRoute, embedded: true)
                                    .id(selectedRoute)
                            } else if allEntries.isEmpty {
                                ContentUnavailableView(
                                    "표시할 파일이 없습니다",
                                    systemImage: "folder",
                                    description: Text("Mac에서 파일이나 링크를 보내면 여기에 나타납니다.")
                                )
                            } else {
                                ContentUnavailableView(
                                    "파일을 고르세요",
                                    systemImage: "doc.on.doc",
                                    description: Text("왼쪽 목록에서 파일이나 링크를 고르면 여기에 보입니다.")
                                )
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padCanvasBackground()

                        if showsListInspector && usesDockedListInspector, let item = selectedFileItem {
                            Divider()
                            PadFileInfoInspectorView(item: item)
                                .frame(width: 310)
                                .background(Color(.systemGroupedBackground))
                        }
                    }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { workspaceWidth = $0 }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarItems }
            .sheet(isPresented: Binding(
                get: { layoutMode == .grid && !allEntries.isEmpty && showsGridInspector && !usesDockedGridInspector && selectedGridEntry != nil },
                set: { if !$0 { showsGridInspector = false } }
            )) {
                NavigationStack {
                    gridQuickInspector
                        .navigationTitle("정보")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("닫기") { showsGridInspector = false }
                            }
                        }
                }
                .presentationSizing(.form)
            }
            .sheet(isPresented: Binding(
                get: { (layoutMode != .grid || allEntries.isEmpty) && showsListInspector && !usesDockedListInspector && selectedFileItem != nil },
                set: { if !$0 { showsListInspector = false } }
            )) {
                NavigationStack {
                    Group {
                        if let item = selectedFileItem {
                            PadFileInfoInspectorView(item: item)
                        }
                    }
                    .navigationTitle("정보")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("닫기") { showsListInspector = false }
                        }
                    }
                }
                .presentationSizing(.form)
            }
            .navigationDestination(for: FileItem.Route.self) { destination($0) }
        }
        .quickLookPreview($quickLookURL, in: quickLookURLs)
        .onAppear { ensureSplitSelection() }
        .onDisappear {
            showsGridInspector = false
            showsListInspector = false
        }
        .onChange(of: allEntries.map(\.route)) { _, _ in
            ensureSplitSelection()
        }
        .onChange(of: layoutMode) { _, mode in
            showsGridInspector = false
            showsListInspector = false
            if mode == .grid {
                gridPushPath = []
            } else {
                if let last = gridPushPath.last { selectedRoute = last }
                gridPushPath = []
                ensureSplitSelection()
            }
        }
        .onChange(of: gridPushPath) { _, path in
            if !path.isEmpty { showsGridInspector = false }
        }
    }

    // MARK: - 툴바 & 필터 바

    private func inlineSearchField(prompt: LocalizedStringKey) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            TextField(prompt, text: $searchText)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Text("파일")
                .font(.headline)
        }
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

            if (layoutMode != .grid || allEntries.isEmpty), selectedFileItem != nil {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showsListInspector.toggle()
                    }
                } label: {
                    Label(showsListInspector ? String(localized: "정보 가리기") : String(localized: "정보"), systemImage: "info.circle")
                }
                .keyboardShortcut("i", modifiers: .command)
            }

            if let openSettingsAction {
                Button { openSettingsAction() } label: {
                    Label("설정", systemImage: "gearshape")
                }
            }
        }
    }

    @ViewBuilder
    private var filterBar: some View {
        let countsSource = baseEntriesForCategoryCounts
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

    // MARK: - 목록 모드 콘텐츠

    @ViewBuilder
    private var listContent: some View {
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
                Section { emptyFilteredView }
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

    // MARK: - 격자 모드 & 인스펙터

    private var gridContent: some View {
        let columns = [GridItem(.adaptive(minimum: 188), spacing: 16)]
        return VStack(alignment: .leading, spacing: 14) {
            inlineSearchField(prompt: "파일·링크 검색")
            filterBar
            if filteredEntries.isEmpty {
                emptyFilteredView
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
            } else {
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(filteredEntries) { entry in
                        gridCard(entry)
                    }
                }
            }
        }
        .padding(PadLayout.canvasPadding)
    }

    private func gridCard(_ entry: FileEntry) -> some View {
        let isSelected = selectedRoute == entry.route && showsGridInspector

        return PadSurfaceCard(
            padding: 10,
            cornerRadius: 14,
            accentBorder: isSelected ? PhoneTheme.tint : nil,
            borderWidth: 2,
            tintFill: isSelected ? PhoneTheme.tint.opacity(0.06) : nil
        ) {
            VStack(alignment: .leading, spacing: 8) {
                switch entry.payload {
                case .file(let item):
                    Button {
                        selectedRoute = entry.route
                        showsGridInspector = true
                    } label: {
                        ZStack(alignment: .topTrailing) {
                            FileThumbnail(url: item.received?.url, type: item.type, size: 128, cornerRadius: 10)
                                .frame(maxWidth: .infinity)
                            HStack(spacing: 4) {
                                if isSelected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(PhoneTheme.tint)
                                        .padding(4)
                                        .background(.ultraThinMaterial, in: Circle())
                                }
                                if item.received != nil || (item.download != nil && item.download != .downloading) {
                                    FileStatusBadge(item: item)
                                        .padding(6)
                                        .background(.ultraThinMaterial, in: Circle())
                                }
                            }
                            .padding(6)
                        }
                    }
                    .buttonStyle(.plain)
                    .simultaneousGesture(TapGesture(count: 2).onEnded {
                        if let url = item.received?.url, item.download != .downloading {
                            quickLookURL = url
                        } else {
                            gridPushPath = [entry.route]
                        }
                    })

                    HStack(spacing: 4) {
                        Button {
                            selectedRoute = entry.route
                            showsGridInspector = true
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
                            .accessibilityLabel("받기")
                        }
                    }

                case .link(let link):
                    Button {
                        selectedRoute = entry.route
                        showsGridInspector = true
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            ZStack(alignment: .topTrailing) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(PhoneTheme.tint.opacity(0.10))
                                        .frame(height: 128)
                                    Image(systemName: LinkDetailView.isWeb(link.link) ? "safari" : "arrow.up.forward.app")
                                        .font(.system(size: 36))
                                        .foregroundStyle(PhoneTheme.tint)
                                }
                                if isSelected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(PhoneTheme.tint)
                                        .padding(6)
                                }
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
        }
        .contextMenu { entryContextMenu(entry) }
    }

    @ViewBuilder
    private var gridQuickInspector: some View {
        if let entry = selectedGridEntry {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch entry.payload {
                    case .file(let item):
                        HStack(spacing: 12) {
                            FileThumbnail(url: item.received?.url, type: item.type, size: 60, cornerRadius: 10)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.name).font(.headline).lineLimit(3)
                                Text(item.size.formatted(.byteCount(style: .file)))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if let progress = item.progress, item.isDownloading {
                            TransferProgressView(progress: progress)
                            Button(role: .destructive) {
                                if let id = item.resource?.id { actions.cancelDownload(id) }
                            } label: {
                                Label("받기 취소", systemImage: "xmark.circle").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                        } else if let url = item.received?.url {
                            VStack(spacing: 8) {
                                Button {
                                    gridPushPath = [entry.route]
                                } label: {
                                    Label("크게 보기", systemImage: "arrow.up.left.and.arrow.down.right")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)

                                Button {
                                    quickLookURL = url
                                } label: {
                                    Label("빠른 보기", systemImage: "eye").frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)

                                ShareLink(item: url) {
                                    Label("공유", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                            }
                        } else if let resource = item.resource {
                            VStack(spacing: 8) {
                                Button {
                                    actions.downloadFile(resource)
                                } label: {
                                    Label("받기", systemImage: "arrow.down.circle.fill").frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)

                                Button {
                                    gridPushPath = [entry.route]
                                } label: {
                                    Label("상세 보기", systemImage: "info.circle").frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                            }
                        }

                        Divider()

                        VStack(alignment: .leading, spacing: 6) {
                            LabeledContent("구역", value: entry.areaTitle)
                            LabeledContent("종류", value: item.type?.localizedDescription ?? String(localized: "파일"))
                            if let date = item.resource?.publishedAt ?? item.received?.modifiedAt {
                                LabeledContent("시각", value: date.formatted(date: .abbreviated, time: .shortened))
                            }
                            if let sha = item.resource?.sha256 ?? item.received?.sha256 {
                                Text("SHA-256").font(.caption).foregroundStyle(.secondary)
                                Text(sha).font(.caption2.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }
                        .font(.subheadline)

                    case .link(let link):
                        VStack(alignment: .leading, spacing: 8) {
                            Text(link.name).font(.headline)
                            Text(link.link ?? "").font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        VStack(spacing: 8) {
                            if let url = link.link.flatMap(URL.init(string:)) {
                                Button { openURL(url) } label: {
                                    Label(LinkDetailView.isWeb(link.link) ? "Safari에서 열기" : "앱에서 열기", systemImage: LinkDetailView.isWeb(link.link) ? "safari" : "arrow.up.forward.app")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)
                                ShareLink(item: url) {
                                    Label("공유", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                            }
                            Button {
                                gridPushPath = [entry.route]
                            } label: {
                                Label("상세 보기", systemImage: "info.circle").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
                .padding(16)
            }
        } else {
            ContentUnavailableView("항목을 고르세요", systemImage: "doc.on.doc")
        }
    }

    // MARK: - 공통 도우미

    @ViewBuilder
    private func destination(_ route: FileItem.Route, embedded: Bool = false) -> some View {
        switch route {
        case .file(let id):
            if let item = items.first(where: { $0.id == id }) {
                PadFileCanvasView(
                    item: item,
                    actions: actions,
                    tunnelConnected: state.tunnel == .connected || state.directConnected,
                    managesOwnInspector: !embedded
                )
            } else {
                ContentUnavailableView("파일이 목록에서 빠졌습니다", systemImage: "doc.questionmark")
            }
        case .link(let id):
            if let link = state.resources.first(where: { $0.id == id }) {
                PadLinkCanvasView(resource: link)
            } else {
                ContentUnavailableView("링크가 목록에서 빠졌습니다", systemImage: "link")
            }
        }
    }

    @ViewBuilder
    private func capped<Item: Identifiable, Row: View>(_ key: String, _ rows: [Item], @ViewBuilder row: @escaping (Item) -> Row) -> some View {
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

    @ViewBuilder
    private func entryRow(_ entry: FileEntry, showArea: Bool) -> some View {
        switch entry.payload {
        case .file(let item):
            fileRow(item, areaCaption: showArea ? entry.areaTitle : nil)
        case .link(let link):
            linkRow(link, areaCaption: showArea ? entry.areaTitle : nil)
        }
    }

    private func linkRow(_ link: ResourceDescriptor, areaCaption: String? = nil) -> some View {
        HStack(spacing: 10) {
            LinkRow(resource: link, areaCaption: areaCaption)
            Spacer(minLength: 4)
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
        .tag(FileItem.Route.link(link.id))
        .swipeActions {
            if let url = link.link.flatMap(URL.init(string:)) {
                Button("열기") { openURL(url) }.tint(PhoneTheme.tint)
            }
        }
    }

    private func fileRow(_ item: FileItem, areaCaption: String? = nil) -> some View {
        HStack(spacing: 10) {
            FileListRow(item: item, areaCaption: areaCaption)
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
        .tag(FileItem.Route.file(item.id))
        .contextMenu { entryContextMenu(FileEntry(file: item)) }
        .swipeActions {
            if let url = item.received?.url, item.download != .downloading {
                Button("빠른 보기") { quickLookURL = url }.tint(PhoneTheme.tint)
            } else if item.received == nil {
                Button("받기") { if let r = item.resource { actions.downloadFile(r) } }
                    .tint(PhoneTheme.tint)
            }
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
            Button {
                if layoutMode == .grid {
                    gridPushPath = [entry.route]
                } else {
                    selectedRoute = entry.route
                }
            } label: { Label("상세 보기", systemImage: "info.circle") }
        case .link(let link):
            if let url = link.link.flatMap(URL.init(string:)) {
                Button { openURL(url) } label: { Label("열기", systemImage: "arrow.up.right.square") }
            }
            Button {
                if layoutMode == .grid {
                    gridPushPath = [entry.route]
                } else {
                    selectedRoute = entry.route
                }
            } label: { Label("상세 보기", systemImage: "info.circle") }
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
                Button("필터 초기화") {
                    searchText = ""
                    selectedCategory = nil
                    selectedAreaID = nil
                    downloadedOnly = false
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
    }

    private func ensureSplitSelection() {
        guard layoutMode != .grid else { return }
        let validRoutes = Set(allEntries.map(\.route))
        if let current = selectedRoute, validRoutes.contains(current) { return }
        selectedRoute = filteredEntries.first?.route ?? allEntries.first?.route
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
}
