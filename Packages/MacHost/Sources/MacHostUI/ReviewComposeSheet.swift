import AppKit
import MacHostKit
import RDModels
import SwiftUI
import UniformTypeIdentifiers

/// Mac 앱에서 새 검토 요청을 직접 만들어 올리는 시트(파일·폴더 끌어놓기 및 보낸 파일 승격 공용).
struct ReviewComposeSheet: View {
    struct MediaDraft: Identifiable, Hashable {
        let id = UUID()
        var path: String
        var displayName: String?
        var label: String
        var role: ReviewMediaRole = .primary
        var forMediaID: String = ""
        var entryPoint: String = ""

        var isDirectory: Bool {
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }

        var isZipArchive: Bool {
            let name = displayName ?? URL(fileURLWithPath: path).lastPathComponent
            return (name as NSString).pathExtension.lowercased() == "zip"
        }

        var isImage: Bool {
            let name = displayName ?? URL(fileURLWithPath: path).lastPathComponent
            return ReviewRules.mediaType(forName: name)?.kind == .image
        }

        var isSubtitle: Bool {
            let name = displayName ?? URL(fileURLWithPath: path).lastPathComponent
            return ReviewRules.mediaType(forName: name)?.kind == .subtitle
        }

        var shownFileName: String {
            displayName ?? URL(fileURLWithPath: path).lastPathComponent
        }
    }

    struct ChecklistDraft: Identifiable, Hashable {
        var id: String
        var title: String
        var detail: String = ""
        var required: Bool = false
    }

    struct OptionGroupDraft: Identifiable, Hashable {
        struct Option: Identifiable, Hashable {
            var id: String
            var label: String
        }
        var id: String
        var title: String
        var required: Bool = true
        var maxSelections: Int = 1
        var options: [Option] = [
            Option(id: "opt_1", label: "안 A"),
            Option(id: "opt_2", label: "안 B"),
        ]
    }

    @Environment(HostModel.self) private var model
    @Environment(ProjectsModel.self) private var projects: ProjectsModel?
    @Environment(\.dismiss) private var dismiss

    @State private var title: String
    @State private var summary: String
    @State private var reviewURL: String
    @State private var selectedProject: ResourceProject?
    @State private var mediaDrafts: [MediaDraft]
    @State private var checklistDrafts: [ChecklistDraft] = []
    @State private var optionGroupDrafts: [OptionGroupDraft] = []
    @State private var showingImporter = false
    @State private var isDropTargeted = false
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    var onCreated: ((StoredReview) -> Void)?

    init(
        initialTitle: String = "",
        initialSummary: String = "",
        initialReviewURL: String = "",
        initialProject: ResourceProject? = nil,
        initialMedia: [MediaDraft] = [],
        onCreated: ((StoredReview) -> Void)? = nil
    ) {
        _title = State(initialValue: initialTitle)
        _summary = State(initialValue: initialSummary)
        _reviewURL = State(initialValue: initialReviewURL)
        _selectedProject = State(initialValue: initialProject)
        _mediaDrafts = State(initialValue: initialMedia)
        self.onCreated = onCreated
    }

    private var areaChoices: [ResourceProject?] {
        FilesView.areaChoices(connected: projects?.projects ?? [], files: model.sharedFiles, current: selectedProject)
    }

    private var hasValidInput: Bool {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return false }
        let trimmedURL = reviewURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmedURL.isEmpty || !mediaDrafts.isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("검토 정보") {
                    TextField("제목", text: $title, prompt: Text("예: v2.4 온보딩 시안 검토"))
                    TextField("요약(선택)", text: $summary, prompt: Text("배경이나 중점 확인 사항"), axis: .vertical)
                        .lineLimit(2...5)
                    TextField("링크·앱 딥 링크(선택)", text: $reviewURL, prompt: Text("https://…, 앱스킴://…"))
                    if areaChoices.count > 1 {
                        Picker("구역", selection: $selectedProject) {
                            ForEach(areaChoices, id: \.self) { choice in
                                Text(choice?.name ?? ResourceArea.shownCommonTitle).tag(choice)
                            }
                        }
                    }
                }

                Section {
                    if mediaDrafts.isEmpty {
                        HStack {
                            Label("파일이나 정적 웹 번들 폴더를 끌어 놓거나 추가하세요.", systemImage: "doc.badge.plus")
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.vertical, 8)
                    } else {
                        ForEach($mediaDrafts) { $draft in
                            mediaRow($draft)
                        }
                    }
                    HStack {
                        Button("파일·폴더 추가…") { showingImporter = true }
                        Spacer()
                        Text("동영상·오디오·이미지·문서(PDF/MD/JSON/코드)·HTML·웹 폴더")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("첨부 파일 (\(mediaDrafts.count))")
                }

                Section {
                    ForEach($checklistDrafts) { $item in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                TextField("확인 항목 제목", text: $item.title)
                                Toggle("필수", isOn: $item.required)
                                    .toggleStyle(.checkbox)
                                Button(role: .destructive) {
                                    checklistDrafts.removeAll { $0.id == item.id }
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                            }
                            TextField("세부 설명(선택)", text: $item.detail)
                                .font(.caption)
                        }
                    }
                    Button("체크리스트 항목 추가") {
                        let next = "chk_\(checklistDrafts.count + 1)_\(UUID().uuidString.prefix(4))"
                        checklistDrafts.append(ChecklistDraft(id: next, title: ""))
                    }
                } header: {
                    Text("검증 체크리스트(선택)")
                } footer: {
                    Text("필수로 표시한 항목은 통과 처리될 때까지 승인을 막습니다.")
                        .foregroundStyle(.secondary)
                }

                Section {
                    ForEach($optionGroupDrafts) { $group in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                TextField("선택 그룹 제목", text: $group.title)
                                Toggle("필수", isOn: $group.required)
                                    .toggleStyle(.checkbox)
                                Button(role: .destructive) {
                                    optionGroupDrafts.removeAll { $0.id == group.id }
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                            }
                            ForEach($group.options) { $option in
                                HStack {
                                    TextField("후보 이름", text: $option.label)
                                    if group.options.count > 2 {
                                        Button(role: .destructive) {
                                            group.options.removeAll { $0.id == option.id }
                                        } label: {
                                            Image(systemName: "minus.circle")
                                        }
                                        .buttonStyle(.borderless)
                                    }
                                }
                            }
                            if group.options.count < ReviewRules.maxOptionsPerGroup {
                                Button("후보 추가") {
                                    group.options.append(.init(id: "opt_\(group.options.count + 1)_\(UUID().uuidString.prefix(4))", label: ""))
                                }
                                .font(.caption)
                            }
                        }
                    }
                    Button("A/B 선택 그룹 추가") {
                        let gid = "grp_\(optionGroupDrafts.count + 1)_\(UUID().uuidString.prefix(4))"
                        optionGroupDrafts.append(OptionGroupDraft(id: gid, title: ""))
                    }
                } header: {
                    Text("A/B 후보 선택 그룹(선택)")
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
            .overlay {
                if isDropTargeted {
                    RDTheme.cardShape
                        .strokeBorder(RDTheme.tint, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                        .padding(12)
                        .allowsHitTesting(false)
                }
            }
            .dropDestination(for: URL.self) { urls, _ in
                let files = urls.filter(\.isFileURL)
                guard !files.isEmpty else { return false }
                appendURLs(files)
                return true
            } isTargeted: { isDropTargeted = $0 }
            .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.item, .folder], allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result else { return }
                appendURLs(urls)
            }
            .navigationTitle("새 검토 요청")
            .frame(minWidth: 560, idealWidth: 620, minHeight: 520, idealHeight: 620)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("취소") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSubmitting ? "올리는 중…" : "검토 올리기") {
                        Task { await submit() }
                    }
                    .disabled(!hasValidInput || isSubmitting)
                }
            }
        }
    }

    private func mediaRow(_ draft: Binding<MediaDraft>) -> some View {
        let item = draft.wrappedValue
        let index = mediaDrafts.firstIndex(where: { $0.id == item.id }) ?? 0
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: item.isDirectory ? "folder.fill" : "doc")
                    .foregroundStyle(.secondary)
                Text(item.shownFileName)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if item.isDirectory {
                    Text("웹 번들")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(RDTheme.tint.opacity(0.15), in: Capsule())
                }
                Spacer()
                Text("m\(index + 1)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Button(role: .destructive) {
                    mediaDrafts.removeAll { $0.id == item.id }
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
            }
            HStack(spacing: 10) {
                TextField("표시 이름(선택)", text: draft.label)
                    .font(.caption)
                if item.isImage {
                    Picker("역할", selection: draft.role) {
                        Text("본문").tag(ReviewMediaRole.primary)
                        Text("썸네일").tag(ReviewMediaRole.thumbnail)
                    }
                    .labelsHidden()
                    .frame(width: 96)
                }
                if item.isDirectory || item.isZipArchive {
                    TextField("시작 HTML(예: index.html)", text: draft.entryPoint)
                        .font(.caption.monospaced())
                }
                if item.isSubtitle {
                    TextField("대상 id(예: m1)", text: draft.forMediaID)
                        .font(.caption.monospaced())
                        .frame(width: 110)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func appendURLs(_ urls: [URL]) {
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let path = url.path
            if !mediaDrafts.contains(where: { $0.path == path }) {
                let name = url.lastPathComponent
                mediaDrafts.append(MediaDraft(path: path, label: name))
                if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    title = name
                }
            }
        }
    }

    private func submit() async {
        errorMessage = nil
        isSubmitting = true
        defer { isSubmitting = false }

        let media: [ReviewSpec.Media] = mediaDrafts.enumerated().map { idx, draft in
            let entry = draft.entryPoint.trimmingCharacters(in: .whitespacesAndNewlines)
            let forID = draft.forMediaID.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = draft.label.trimmingCharacters(in: .whitespacesAndNewlines)
            return ReviewSpec.Media(
                path: draft.path,
                role: draft.role,
                label: label.isEmpty ? nil : label,
                id: "m\(idx + 1)",
                forMedia: forID.isEmpty ? nil : forID,
                displayName: draft.displayName,
                entryPoint: entry.isEmpty ? nil : entry
            )
        }

        let checklist: [ReviewChecklistItem] = checklistDrafts.compactMap { row in
            let t = row.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return nil }
            let d = row.detail.trimmingCharacters(in: .whitespacesAndNewlines)
            return ReviewChecklistItem(id: row.id, title: t, detail: d.isEmpty ? nil : d, required: row.required, source: .user)
        }

        let groups: [ReviewOptionGroup] = optionGroupDrafts.compactMap { group in
            let gt = group.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !gt.isEmpty else { return nil }
            let opts: [ReviewOption] = group.options.compactMap { opt in
                let lt = opt.label.trimmingCharacters(in: .whitespacesAndNewlines)
                return lt.isEmpty ? nil : ReviewOption(id: opt.id, label: lt)
            }
            guard opts.count >= 2 else { return nil }
            return ReviewOptionGroup(
                id: group.id,
                title: gt,
                required: group.required,
                maxSelections: min(group.maxSelections, opts.count),
                options: opts
            )
        }

        let trimmedURL = reviewURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let spec = ReviewSpec(
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            summary: trimmedSummary.isEmpty ? nil : trimmedSummary,
            reviewUrl: trimmedURL.isEmpty ? nil : trimmedURL,
            media: media,
            checklist: checklist,
            optionGroups: groups
        )

        do throws(ReviewDeskFailure) {
            let stored = try await model.reviewDesk.register(spec, project: selectedProject)
            onCreated?(stored)
            dismiss()
        } catch {
            errorMessage = error.message
        }
    }
}
