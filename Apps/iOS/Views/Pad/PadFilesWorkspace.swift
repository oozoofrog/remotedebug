import PhoneClientKit
import QuickLook
import RDModels
import SwiftUI
import UIKit

/// iPad 전용 파일 탐색기: 목록 모드(좌측 사이드바 + 우측 캔버스 미리보기) 및 격자 모드(전체 폭 카드 격자 + 빠른 인스펙터).
struct PadFilesWorkspace: View {
    var state: PhoneViewState
    var actions: PhoneActions
    /// iPhone 화면과 함께 쓰는 검색·필터·정렬·보기 방식.
    @Bindable var browser: FilesBrowserState
    @Binding var selectedRoute: FileItem.Route?

    @Environment(\.openURL) private var openURL
    @Environment(\.openSettingsAction) private var openSettingsAction
    @State private var gridPushPath: [FileItem.Route] = []
    @State private var showsGridInspector = false
    @State private var showsListInspector = false
    @State private var workspaceWidth: CGFloat = 0
    @State private var quickLookURL: URL?
    @State private var deleteRequest: FileDeleteRequest?
    @State private var remoteDeleteRequest: [ResourceDescriptor] = []
    @State private var remoteDeleteError: String?
    @State private var linkOpenFailed = false

    private var listing: FilesListing { FilesListing(state: state, browser: browser) }

    private var selectedGridEntry: FileEntry? {
        guard let selectedRoute else { return nil }
        return listing.entry(for: selectedRoute)
    }

    private var selectedFileItem: FileItem? {
        guard case .file(let id) = selectedRoute else { return nil }
        return listing.item(id: id)
    }

    private var showsGrid: Bool { browser.layoutMode == .grid && !listing.all.isEmpty }

    private var interaction: FilesInteraction {
        FilesInteraction(
            actions: actions,
            quickLook: { quickLookURL = $0 },
            openDetail: { route in
                if browser.layoutMode == .grid {
                    gridPushPath = [route]
                } else {
                    selectedRoute = route
                }
            },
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

    private var usesDockedGridInspector: Bool { workspaceWidth >= 760 }
    private var usesDockedListInspector: Bool { workspaceWidth >= 1020 }
    /// iPad 사이드바 폭: insetGrouped 여백을 감안해 제목·필터 칩이 과도하게 잘리지 않게 확보한다.
    private var listSidebarWidth: CGFloat { workspaceWidth >= 1000 ? 350 : 320 }

    var body: some View {
        let listing = self.listing
        NavigationStack(path: $gridPushPath) {
            Group {
                if showsGrid {
                    HStack(spacing: 0) {
                        ScrollView {
                            gridContent(listing)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padCanvasBackground()
                        .refreshable { await refresh() }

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
                            List(selection: $selectedRoute) { listContent(listing) }
                                .listStyle(.insetGrouped)
                                .contentMargins(.top, 4, for: .scrollContent)
                                .refreshable { await refresh() }
                        }
                        .frame(width: listSidebarWidth)
                        .background(Color(.systemGroupedBackground))

                        Divider()

                        Group {
                            if let selectedRoute {
                                destination(selectedRoute, embedded: true)
                                    .id(selectedRoute)
                            } else if listing.all.isEmpty {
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
            .toolbar { toolbarItems(listing) }
            .sheet(isPresented: Binding(
                get: { showsGrid && showsGridInspector && !usesDockedGridInspector && selectedGridEntry != nil },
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
                get: { !showsGrid && showsListInspector && !usesDockedListInspector && selectedFileItem != nil },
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
        .onAppear { ensureSplitSelection() }
        .onDisappear {
            showsGridInspector = false
            showsListInspector = false
        }
        .onChange(of: listing.routes) { _, _ in
            ensureSplitSelection()
        }
        .onChange(of: selectedRoute) { _, route in
            // 격자에서는 밖에서 고른 항목(알림)도 인스펙터로 보인다.
            if browser.layoutMode == .grid, route != nil, gridPushPath.isEmpty { showsGridInspector = true }
        }
        .onChange(of: browser.layoutMode) { _, mode in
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

    private func refresh() async {
        browser.dismissedProblem = nil
        if state.host != nil { await actions.refresh() }
    }

    // MARK: - 툴바

    private func inlineSearchField(prompt: LocalizedStringKey) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            TextField(prompt, text: $browser.searchText)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
            if !browser.searchText.isEmpty {
                Button {
                    browser.searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("검색어 지우기"))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ToolbarContentBuilder
    private func toolbarItems(_ listing: FilesListing) -> some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Text("파일")
                .font(.headline)
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if !listing.items.isEmpty {
                Button(browser.isSelecting ? String(localized: "완료") : String(localized: "선택")) {
                    if browser.isSelecting { browser.endSelecting() } else { browser.isSelecting = true }
                }
            }

            Button {
                browser.toggleLayout()
            } label: {
                Label(
                    browser.layoutMode == .list ? String(localized: "격자 보기") : String(localized: "목록 보기"),
                    systemImage: browser.layoutMode == .list ? "square.grid.2x2" : "list.bullet"
                )
            }

            FilesSortMenu(browser: browser)

            if !showsGrid, selectedFileItem != nil {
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

    // MARK: - 목록 모드 콘텐츠

    private func listContent(_ listing: FilesListing) -> some View {
        FilesListSections(state: state, actions: actions, listing: listing, browser: browser) { entry, showArea in
            switch entry.payload {
            case .file(let item): fileRow(item, areaCaption: showArea ? entry.areaTitle : nil)
            case .link(let link): linkRow(link, areaCaption: showArea ? entry.areaTitle : nil)
            }
        }
    }

    // MARK: - 격자 모드 & 인스펙터

    private func gridContent(_ listing: FilesListing) -> some View {
        let columns = [GridItem(.adaptive(minimum: 188), spacing: 16)]
        let sections = listing.gridSections(state: state, browser: browser)
        return VStack(alignment: .leading, spacing: 14) {
            inlineSearchField(prompt: "파일·링크 검색")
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
                            LazyVGrid(columns: columns, spacing: 16) {
                                ForEach(section.entries) { entry in
                                    gridCard(entry, areaCaption: section.showsAreaCaption ? entry.areaTitle : nil)
                                }
                            }
                        }
                    }
                }
            }
        }
        .padding(PadLayout.canvasPadding)
    }

    /// 카드를 누르면 고르고 인스펙터를 연다(여러 개를 고르는 중이면 선택을 바꾼다). 빠른 보기는 카드의 눈 모양 단추로 연다.
    private func gridCard(_ entry: FileEntry, areaCaption: String? = nil) -> some View {
        let isSelected = selectedRoute == entry.route && showsGridInspector && !browser.isSelecting

        return PadSurfaceCard(
            padding: 10,
            cornerRadius: 14,
            accentBorder: isSelected ? PhoneTheme.tint : nil,
            borderWidth: 2,
            tintFill: isSelected ? PhoneTheme.tint.opacity(0.06) : nil
        ) {
            switch entry.payload {
            case .file(let item):
                FileGridCardContent(
                    item: item,
                    selectionMark: browser.isSelecting ? browser.selection.contains(item.id) : nil,
                    areaCaption: areaCaption,
                    interaction: interaction
                ) {
                    if browser.isSelecting {
                        browser.toggleSelection(item.id)
                    } else {
                        selectedRoute = entry.route
                        showsGridInspector = true
                    }
                }
            case .link(let link):
                LinkGridCardContent(link: link, isMarked: isSelected, isSelecting: browser.isSelecting, areaCaption: areaCaption, interaction: interaction) {
                    guard !browser.isSelecting else { return }
                    selectedRoute = entry.route
                    showsGridInspector = true
                }
                .opacity(browser.isSelecting ? 0.4 : 1)
            }
        }
        .contextMenu {
            if !browser.isSelecting {
                switch entry.payload {
                case .file(let item): FileContextMenu(item: item, route: entry.route, interaction: interaction)
                case .link(let link): LinkContextMenu(link: link, interaction: interaction)
                }
            }
        }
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

                        FileStatusPill(item: item, showNotDownloaded: true)

                        if item.isDownloading {
                            if let progress = item.progress {
                                TransferProgressView(progress: progress)
                            }
                            Button(role: .destructive) {
                                if let id = item.resource?.id { actions.cancelDownload(id) }
                            } label: {
                                Label("받기 취소", systemImage: "xmark.circle").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                        } else {
                            VStack(spacing: 8) {
                                if case .failed(let message) = item.download {
                                    Label(message, systemImage: "exclamationmark.triangle.fill")
                                        .font(.footnote)
                                        .foregroundStyle(.orange)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                if let resource = item.downloadable {
                                    Button {
                                        actions.downloadFile(resource)
                                    } label: {
                                        Label(item.isFailed ? "다시 받기" : item.isOutdated ? "새 내용 받기" : "받기", systemImage: "arrow.down.circle.fill")
                                            .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.borderedProminent)
                                }
                                if let url = item.received?.url {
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
                                Button {
                                    gridPushPath = [entry.route]
                                } label: {
                                    Label("상세 보기", systemImage: "arrow.up.left.and.arrow.down.right").frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                if item.received != nil {
                                    Button(role: .destructive) {
                                        interaction.requestDelete([item])
                                    } label: {
                                        Label("이 기기에서 지우기", systemImage: "trash").frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.bordered)
                                }
                                if let resource = item.resource {
                                    Button(role: .destructive) {
                                        interaction.requestRemoteDelete([resource])
                                    } label: {
                                        Label("Mac에서 삭제", systemImage: "trash.slash").frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                        }

                        Divider()

                        VStack(alignment: .leading, spacing: 6) {
                            LabeledContent("프로젝트", value: entry.areaTitle)
                            LabeledContent("종류", value: item.type?.localizedDescription ?? String(localized: "파일"))
                            if let date = item.resource?.publishedAt ?? item.received?.modifiedAt {
                                LabeledContent("시각", value: date.formatted(date: .abbreviated, time: .shortened))
                            }
                            if let sha = item.resource?.sha256 ?? item.received?.sha256 {
                                DisclosureGroup("자세한 정보") {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("SHA-256").font(.caption).foregroundStyle(.secondary)
                                        Text(sha).font(.caption2.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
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
                                Button { interaction.openLink(url) } label: {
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
                            Button(role: .destructive) {
                                interaction.requestRemoteDelete([link])
                            } label: {
                                Label("Mac에서 삭제", systemImage: "trash").frame(maxWidth: .infinity)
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

    private var isTunnelFailed: Bool {
        if case .failed = state.tunnel { return true }
        return false
    }

    @ViewBuilder
    private func destination(_ route: FileItem.Route, embedded: Bool = false) -> some View {
        switch route {
        case .file(let id):
            if let item = listing.item(id: id) {
                PadFileCanvasView(
                    item: item,
                    actions: canvasActions(for: item),
                    tunnelConnected: state.isHostReachable,
                    canOfferVPN: state.canOfferVPN,
                    isVPNStarting: state.isVPNStarting,
                    tunnelFailed: isTunnelFailed,
                    tunnelActive: state.tunnelActive,
                    tunnelAvailable: state.tunnelAvailable,
                    managesOwnInspector: !embedded
                )
            } else {
                ContentUnavailableView("파일이 목록에서 빠졌습니다", systemImage: "doc.questionmark")
            }
        case .link(let id):
            if let link = state.resources.first(where: { $0.id == id }) {
                PadLinkCanvasView(resource: link, deleteFromMac: { await actions.deleteSharedResource(link.id) })
            } else {
                ContentUnavailableView("링크가 목록에서 빠졌습니다", systemImage: "link")
            }
        }
    }

    /// 상세 화면의 "지우기"가 이 사본의 실제 파일 이름을 지우게 한다.
    /// 사본은 다른 파일과 이름이 겹치면 `이름-2.확장자`로 저장되므로 Mac 목록의 이름과 다를 수 있다.
    private func canvasActions(for item: FileItem) -> PhoneActions {
        guard let copyName = item.received?.name, copyName != item.name else { return actions }
        var scoped = actions
        let delete = actions.deleteReceivedFile
        scoped.deleteReceivedFile = { _ in delete(copyName) }
        return scoped
    }

    @ViewBuilder
    private func linkRow(_ link: ResourceDescriptor, areaCaption: String? = nil) -> some View {
        let isSelected = selectedRoute == .link(link.id)
        if browser.isSelecting {
            // 링크는 받거나 지울 것이 없어 고를 수 없다.
            LinkRow(resource: link, areaCaption: areaCaption)
                .opacity(0.4)
        } else {
            HStack(spacing: 10) {
                LinkRow(resource: link, areaCaption: areaCaption, isSelected: isSelected)
                Spacer(minLength: 4)
                LinkOpenButton(link: link, interaction: interaction, isSelected: isSelected)
            }
            .tag(FileItem.Route.link(link.id))
            .contextMenu { LinkContextMenu(link: link, interaction: interaction) }
            .swipeActions {
                if let url = link.link.flatMap(URL.init(string:)) {
                    Button("열기") { interaction.openLink(url) }.tint(PhoneTheme.tint)
                }
            }
        }
    }

    /// 줄을 누르면 오른쪽에 상세가 보인다. 여러 개를 고르는 중이면 선택을 바꾼다.
    @ViewBuilder
    private func fileRow(_ item: FileItem, areaCaption: String? = nil) -> some View {
        let isSelected = selectedRoute == .file(item.id)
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
                FileListRow(item: item, areaCaption: areaCaption, isSelected: isSelected)
                FileQuickActionButton(item: item, interaction: interaction, isSelected: isSelected)
            }
            .tag(FileItem.Route.file(item.id))
            .contextMenu { FileContextMenu(item: item, route: .file(item.id), interaction: interaction) }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                FileSwipeActions(item: item, interaction: interaction)
            }
        }
    }

    private func ensureSplitSelection() {
        guard browser.layoutMode != .grid else { return }
        let listing = self.listing
        if let current = selectedRoute, listing.routes.contains(current) { return }
        selectedRoute = listing.filtered.first?.route ?? listing.all.first?.route
    }
}
