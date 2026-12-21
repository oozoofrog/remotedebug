import PhoneClientKit
import RDModels
import SwiftUI

/// 빌드 삭제 확인 대상(단일 버전 또는 앱 전체 버전).
private enum BuildDeleteTarget: Identifiable {
    case single(BuildDescriptor)
    case app(bundleID: String, displayName: String, count: Int)

    var id: String {
        switch self {
        case .single(let b): "build:\(b.id)"
        case .app(let bundleID, _, _): "app:\(bundleID)"
        }
    }
}

/// Mac이 공유 중인 빌드 목록. 이 앱 자신의 빌드는 `state.builds`에 없고(업데이트 앱에서 설치한다),
/// 업데이트 앱의 빌드는 `UpdaterBuildsSection`에 따로 보인다.
struct BuildListSection: View {
    var state: PhoneViewState
    var actions: PhoneActions
    @State private var deleteTarget: BuildDeleteTarget?
    @State private var deleteError: String?

    /// 업데이트 앱을 뺀 빌드.
    private var builds: [BuildDescriptor] {
        state.builds.filter { $0.bundleId != AppPair.otherAppID }
    }

    var body: some View {
        Section {
            if state.buildsLoadedAt == nil {
                notLoaded
            } else {
                if let error = state.displayedRefreshError {
                    VStack(alignment: .leading, spacing: 6) {
                        Label {
                            Text("목록을 새로 받지 못했습니다. 아래는 이전 목록입니다.")
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        }
                        .font(.footnote.weight(.medium))
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("다시 시도") { Task { await actions.refresh() } }
                            .font(.footnote.weight(.semibold))
                            .buttonStyle(.borderless)
                    }
                    .padding(.vertical, 2)
                }
                if builds.isEmpty {
                    ContentUnavailableView {
                        Label("공유 중인 빌드가 없습니다", systemImage: "shippingbox")
                    } description: {
                        Text("Mac 앱에서 빌드를 공유한 뒤 새로고침하세요.")
                    }
                } else {
                    // 같은 앱의 빌드는 최신 것만 보여 주고 나머지는 접어 둔다.
                    ForEach(AppBuildGrouping.groups(builds)) { group in
                        let totalCount = 1 + group.older.count
                        ListedBuildRow(
                            build: group.latest,
                            state: state,
                            actions: actions,
                            appVersionCount: totalCount,
                            requestDeleteBuild: { deleteTarget = .single($0) },
                            requestDeleteApp: { deleteTarget = .app(bundleID: group.bundleId, displayName: group.latest.displayName, count: totalCount) }
                        )
                        if !group.older.isEmpty {
                            DisclosureGroup("\(group.latest.displayName) 이전 빌드 \(group.older.count)개") {
                                ForEach(group.older) { build in
                                    ListedBuildRow(
                                        build: build,
                                        state: state,
                                        actions: actions,
                                        isOlder: true,
                                        appVersionCount: totalCount,
                                        requestDeleteBuild: { deleteTarget = .single($0) },
                                        requestDeleteApp: { deleteTarget = .app(bundleID: group.bundleId, displayName: group.latest.displayName, count: totalCount) }
                                    )
                                }
                            }
                            .font(.subheadline)
                        }
                    }
                }
            }
        } header: {
            HStack {
                Text("빌드")
                Spacer()
                if state.isRefreshing {
                    ProgressView().controlSize(.small)
                } else {
                    Button {
                        Task { await actions.refresh() }
                    } label: {
                        Label("새로고침", systemImage: "arrow.clockwise")
                            .labelStyle(.iconOnly)
                    }
                    .accessibilityLabel("빌드 목록 새로고침")
                }
            }
        } footer: {
            if let loaded = state.buildsLoadedAt {
                Text("\(loaded.formatted(date: .omitted, time: .shortened))에 받은 목록")
            }
        }
        .buildDeleteDialogs(target: $deleteTarget, error: $deleteError, actions: actions)
    }

    @ViewBuilder
    private var notLoaded: some View {
        if state.isRefreshing {
            HStack(spacing: 12) {
                ProgressView()
                Text("빌드 목록을 받는 중")
            }
        } else if let error = state.displayedRefreshError {
            VStack(alignment: .leading, spacing: 8) {
                Text(error)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                Button("다시 시도") { Task { await actions.refresh() } }
                    .buttonStyle(.borderless)
            }
        } else if !state.isHostReachable {
            Text("VPN이 연결되면 빌드 목록을 받습니다.")
                .foregroundStyle(.secondary)
        } else {
            Button("빌드 목록 받기") { Task { await actions.refresh() } }
        }
    }
}

/// 빌드 목록의 한 줄. 설치된 앱이면 크래시 기록 버튼을 붙인다.
private struct ListedBuildRow: View {
    var build: BuildDescriptor
    var state: PhoneViewState
    var actions: PhoneActions
    var isOlder = false
    var appVersionCount = 1
    var requestDeleteBuild: (BuildDescriptor) -> Void = { _ in }
    var requestDeleteApp: () -> Void = {}
    @Environment(\.crashPanel) private var crashPanel
    @State private var showsCrashes = false

    private var installed: InstalledApp? { state.installedApps[build.bundleId] }

    private var crashCount: Int {
        crashPanel?.state.crashes.count { $0.bundleId == build.bundleId } ?? 0
    }

    var body: some View {
        BuildRow(build: build, install: state.installs[build.id], actions: actions.installActions, isOlder: isOlder,
                 installed: installed, preparation: state.installPreparations[build.id],
                 accessory: installed != nil && !isOlder && crashPanel != nil ? AnyView(crashButton) : nil)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button(role: .destructive) {
                    requestDeleteBuild(build)
                } label: {
                    Label("이 버전 삭제", systemImage: "trash")
                }
            }
            .contextMenu {
                Button(role: .destructive) {
                    requestDeleteBuild(build)
                } label: {
                    Label("이 버전 삭제", systemImage: "trash")
                }
                Button(role: .destructive) {
                    requestDeleteApp()
                } label: {
                    Label("앱과 모든 버전 삭제 (\(String(appVersionCount))개)", systemImage: "trash.slash")
                }
            }
            .sheet(isPresented: $showsCrashes) {
                if let crashPanel { AppCrashSheet(app: build, panel: crashPanel) }
            }
    }

    private var crashButton: some View {
        Button {
            showsCrashes = true
        } label: {
            Label(crashCount == 0 ? "크래시 기록" : "크래시 기록 \(crashCount)개", systemImage: "waveform.path.ecg")
                .font(.footnote)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("\(build.displayName) 크래시 기록")
    }
}

/// 업데이트 앱(RD 업데이트)의 빌드. 다른 앱의 빌드와 섞이지 않게 따로 둔다. 게시된 빌드가 없으면 칸도 없다.
struct UpdaterBuildsSection: View {
    var state: PhoneViewState
    var actions: PhoneActions
    @State private var deleteTarget: BuildDeleteTarget?
    @State private var deleteError: String?

    private var builds: [BuildDescriptor] {
        state.builds.filter { $0.bundleId == AppPair.otherAppID }
    }

    var body: some View {
        if !builds.isEmpty {
            Section {
                ForEach(AppBuildGrouping.groups(builds)) { group in
                    let totalCount = 1 + group.older.count
                    ListedBuildRow(
                        build: group.latest,
                        state: state,
                        actions: actions,
                        appVersionCount: totalCount,
                        requestDeleteBuild: { deleteTarget = .single($0) },
                        requestDeleteApp: { deleteTarget = .app(bundleID: group.bundleId, displayName: group.latest.displayName, count: totalCount) }
                    )
                    if !group.older.isEmpty {
                        DisclosureGroup("\(group.latest.displayName) 이전 빌드 \(group.older.count)개") {
                            ForEach(group.older) { build in
                                ListedBuildRow(
                                    build: build,
                                    state: state,
                                    actions: actions,
                                    isOlder: true,
                                    appVersionCount: totalCount,
                                    requestDeleteBuild: { deleteTarget = .single($0) },
                                    requestDeleteApp: { deleteTarget = .app(bundleID: group.bundleId, displayName: group.latest.displayName, count: totalCount) }
                                )
                            }
                        }
                        .font(.subheadline)
                    }
                }
            } header: {
                Text("RD 업데이트 빌드")
            } footer: {
                Text("RemoteDebug를 업데이트하는 앱입니다. 여기서 설치하거나 새 빌드로 올립니다.")
            }
            .buildDeleteDialogs(target: $deleteTarget, error: $deleteError, actions: actions)
        }
    }
}

private extension View {
    func buildDeleteDialogs(
        target: Binding<BuildDeleteTarget?>,
        error: Binding<String?>,
        actions: PhoneActions
    ) -> some View {
        confirmationDialog(
            target.wrappedValue.map {
                switch $0 {
                case .single: String(localized: "이 버전을 Mac에서 삭제할까요?")
                case .app: String(localized: "앱과 모든 버전을 Mac에서 삭제할까요?")
                }
            } ?? "",
            isPresented: Binding(get: { target.wrappedValue != nil }, set: { if !$0 { target.wrappedValue = nil } }),
            titleVisibility: .visible,
            presenting: target.wrappedValue
        ) { item in
            switch item {
            case .single(let build):
                Button("이 버전 삭제", role: .destructive) {
                    Task {
                        if let message = await actions.deleteBuild(build.id) {
                            error.wrappedValue = message
                        }
                    }
                }
            case .app(let bundleID, _, _):
                Button("모든 버전 삭제", role: .destructive) {
                    Task {
                        if let message = await actions.deleteApp(bundleID) {
                            error.wrappedValue = message
                        }
                    }
                }
            }
            Button("취소", role: .cancel) {}
        } message: { item in
            switch item {
            case .single(let build):
                Text("\(build.displayName) \(build.version) (\(build.buildNumber))의 배포용 IPA를 Mac에서 삭제합니다. 이 기기에 설치된 앱은 유지됩니다.")
            case .app(_, let displayName, let count):
                Text("\(displayName)의 배포된 모든 버전 \(String(count))개(IPA)를 Mac에서 삭제합니다. 연결된 프로젝트와 이 기기에 설치된 앱은 유지됩니다.")
            }
        }
        .alert("빌드 삭제", isPresented: Binding(get: { error.wrappedValue != nil }, set: { if !$0 { error.wrappedValue = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(error.wrappedValue ?? "")
        }
    }
}
