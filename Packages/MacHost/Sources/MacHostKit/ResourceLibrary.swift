import CryptoKit
import Foundation
import RDModels

public enum ResourceConflictPolicy: Sendable, Hashable {
    case replace, keepBoth
}

public typealias ResourceConflictResolver = @MainActor @Sendable (ResourceDescriptor) async -> ResourceConflictPolicy?

/// iPhone에 보내는 파일 목록(docs/protocol-addenda.md H).
///
/// 파일은 `Published/Files/<id>`에 사본으로 두고 목록은 `resources.json`에 저장한다.
/// 공유 중(`activate` 뒤)이면 넣고 빼는 즉시 코어에 반영하고, 공유를 시작할 때 저장된 파일을 모두 다시 게시한다.
/// iPhone이 파일 이름으로 저장하므로 다른 프로젝트에 있는 파일도 교체하거나 새 이름으로 보관한다.
/// 항목마다 프로젝트 구역(`project`)을 함께 저장한다. 없으면 공통이다.
public actor ResourceLibrary {
    public static let maxFileBytes: Int64 = 4 << 30
    public static let maxCount = 500

    public private(set) var resources: [ResourceDescriptor] = []
    private let paths: HostPaths
    private let host: any HostCore
    private let now: @Sendable () -> Date
    private let file: JSONFile<[ResourceDescriptor]>
    private var isActive = false
    private var loaded = false

    // 코어 호출이 중단되는 동안에도 게시와 목록 저장은 한 번에 한 건씩 처리한다.
    private var writing = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private func beginWrite() async {
        if writing {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            writing = true
        }
    }

    private func endWrite() {
        if waiters.isEmpty { writing = false } else { waiters.removeFirst().resume() }
    }

    public init(paths: HostPaths, host: any HostCore, now: @escaping @Sendable () -> Date = { Date() }) {
        self.paths = paths
        self.host = host
        self.now = now
        self.file = JSONFile(url: paths.resourcesFile)
    }

    /// 저장된 목록을 읽는다. 파일이 없어진 항목은 뺀다.
    public func load() throws {
        loaded = false
        let stored = try file.load() ?? []
        let present = stored.filter { $0.isLink || FileManager.default.fileExists(atPath: paths.resourceURL(forID: $0.id).path) }
        if present.count != stored.count { try file.save(present) }
        resources = present
        loaded = true
    }

    private func save(_ updated: [ResourceDescriptor]) throws {
        guard loaded else { throw ResourceLibraryError.notLoaded }
        try file.save(updated)
        resources = updated
    }

    /// 공유를 시작했다. 저장된 파일을 모두 코어에 게시하고 실패한 파일 이름을 돌려준다.
    public func activate() async -> [String] {
        await beginWrite()
        defer { endWrite() }
        isActive = true
        var failed: [String] = []
        for r in resources {
            do {
                try await host.publishResource(request(r))
            } catch {
                failed.append(r.name)
            }
        }
        return failed
    }

    /// 공유를 멈췄다(코어가 게시본을 모두 지운다).
    public func deactivate() {
        isActive = false
    }

    // iPhone은 프로젝트와 관계없이 파일 이름으로 저장한다.
    public func conflictingSharedFile(named name: String, in _: ResourceProject?) -> ResourceDescriptor? {
        Self.conflictingSharedFile(named: name, in: resources)
    }

    static func conflictingSharedFile(named name: String, in items: [ResourceDescriptor]) -> ResourceDescriptor? {
        let safe = safeName(name)
        return items.first { !$0.isLink && $0.name == safe }
    }

    private func availableName(_ name: String) -> String {
        let names = Set(resources.lazy.filter { !$0.isLink }.map(\.name))
        guard names.contains(name) else { return name }
        var stem = (name as NSString).deletingPathExtension
        var ext = String(name.dropFirst(stem.count))
        var n = 2
        while true {
            let suffix = "-\(n)"
            while (stem + suffix + ext).utf8.count > 255 {
                if stem.count > 1 {
                    stem.removeLast()
                } else if !ext.isEmpty {
                    ext.removeLast()
                } else {
                    stem = "file"
                }
            }
            let candidate = Self.safeName(stem + suffix + ext)
            if !names.contains(candidate) { return candidate }
            n += 1
        }
    }

    @discardableResult
    public func add(_ source: URL, project: ResourceProject? = nil,
                    conflictPolicy: ResourceConflictPolicy = .replace) async throws -> ResourceDescriptor {
        try await add(source, project: project, conflictPolicy: conflictPolicy, resolve: nil)
    }

    func add(_ source: URL, project: ResourceProject?, conflictPolicy: ResourceConflictPolicy,
             resolve: ResourceConflictResolver?) async throws -> ResourceDescriptor {
        let project = Self.cleaned(project)
        let fm = FileManager.default
        let resolved = source.resolvingSymlinksInPath()
        let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values?.isRegularFile == true, let bytes = values?.fileSize else { throw ResourceLibraryError.notAFile(source.lastPathComponent) }
        guard Int64(bytes) <= Self.maxFileBytes else { throw ResourceLibraryError.tooLarge(source.lastPathComponent) }
        if !loaded { try load() }
        let original = Self.safeName(source.lastPathComponent)
        let conflict = conflictingSharedFile(named: original, in: project)
        guard resources.count < Self.maxCount || (conflict != nil && conflictPolicy == .replace) else {
            throw ResourceLibraryError.tooMany
        }

        try fm.createDirectory(at: paths.workDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: paths.filesDir, withIntermediateDirectories: true)
        let temp = paths.workDir.appendingPathComponent("file-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: temp) }
        try fm.copyItem(at: resolved, to: temp)
        let (size, sha) = try Self.hash(temp)
        var policy = conflictPolicy
        if let conflict, let resolve, conflict.sha256 != sha || conflict.project != project {
            guard let choice = await resolve(conflict) else { throw CancellationError() }
            policy = choice
        }

        await beginWrite()
        defer { endWrite() }
        let current = conflictingSharedFile(named: original, in: project)
        if resolve != nil, policy == .replace, current != conflict { throw ResourceLibraryError.changed }
        let name = policy == .keepBoth ? availableName(original) : original
        let previous = policy == .replace ? current : nil
        guard previous != nil || resources.count < Self.maxCount else { throw ResourceLibraryError.tooMany }
        let id = ResourceDescriptor.makeID(name: name, sha256: sha)
        if let previous, previous.id == id, previous.sha256 == sha {
            return try await moveExisting(previous, to: project)
        }
        guard !resources.contains(where: { $0.id == id }) else { throw ResourceLibraryError.changed }

        let destination = paths.resourceURL(forID: id)
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: temp, to: destination)
        let descriptor = ResourceDescriptor(id: id, name: name, size: size, sha256: sha, publishedAt: Self.wholeSeconds(now()), project: project)
        do {
            try await insert(descriptor, replacing: previous)
        } catch {
            try? fm.removeItem(at: destination)
            throw error
        }
        return descriptor
    }

    @discardableResult
    public func addLink(_ url: URL, title: String? = nil, project: ResourceProject? = nil) async throws -> ResourceDescriptor {
        let project = Self.cleaned(project)
        let link = url.absoluteString
        guard url.scheme?.isEmpty == false, link.utf8.count <= 8 << 10 else { throw ResourceLibraryError.badLink(link) }
        await beginWrite()
        defer { endWrite() }
        if !loaded { try load() }
        let previous = resources.first { $0.link == link }
        guard previous != nil || resources.count < Self.maxCount else { throw ResourceLibraryError.tooMany }
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = Self.safeName(trimmed.isEmpty ? Self.linkName(url) : trimmed)
        let sha = ResourceDescriptor.linkHash(link)
        let id = ResourceDescriptor.makeID(name: name, sha256: sha)
        if let previous, previous.id == id, previous.name == name {
            return try await moveExisting(previous, to: project)
        }
        guard !resources.contains(where: { $0.id == id }) else { throw ResourceLibraryError.changed }
        let descriptor = ResourceDescriptor(id: id, name: name, size: 0, sha256: sha, publishedAt: Self.wholeSeconds(now()), link: link, project: project)
        try await insert(descriptor, replacing: previous)
        return descriptor
    }

    private func insert(_ item: ResourceDescriptor, replacing old: ResourceDescriptor?) async throws {
        if isActive { try await host.publishResource(request(item)) }
        do {
            try save([item] + resources.filter { $0.id != old?.id })
        } catch {
            if isActive { try? await host.unpublishResource(id: item.id) }
            throw error
        }
        if let old {
            if isActive { try? await host.unpublishResource(id: old.id) }
            discardCopy(old)
        }
    }

    @discardableResult
    public func move(id: String, to project: ResourceProject?) async throws -> ResourceDescriptor {
        await beginWrite()
        defer { endWrite() }
        guard let item = resources.first(where: { $0.id == id }) else { throw ResourceLibraryError.missing }
        return try await moveExisting(item, to: Self.cleaned(project))
    }

    private func moveExisting(_ item: ResourceDescriptor, to project: ResourceProject?) async throws -> ResourceDescriptor {
        guard project != item.project else { return item }
        var moved = item
        moved.project = project
        if isActive { try await host.publishResource(request(moved)) }
        do {
            try save(resources.map { $0.id == item.id ? moved : $0 })
        } catch {
            if isActive { try? await host.publishResource(request(item)) }
            throw error
        }
        return moved
    }

    /// 코어가 받는 모양으로 맞춘다: 이름의 제어 문자를 빼고 255바이트 안으로 줄인다. 맞출 수 없으면 공통(nil)이다.
    static func cleaned(_ project: ResourceProject?) -> ResourceProject? {
        guard var project else { return nil }
        project.name = String(String.UnicodeScalarView(project.name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
            .trimmingCharacters(in: .whitespaces)
        while project.name.utf8.count > ResourceProject.maxNameBytes { project.name.removeLast() }
        return project.isValid ? project : nil
    }

    /// 주소에서 보기 좋은 이름: 호스트와 경로 끝(`example.com – docs`), 호스트가 없으면 스킴.
    static func linkName(_ url: URL) -> String {
        let host = url.host(percentEncoded: false) ?? ""
        let last = url.pathComponents.last(where: { $0 != "/" }) ?? ""
        let base = host.isEmpty ? (url.scheme ?? "링크") + " 링크" : host
        return last.isEmpty ? base : "\(base) – \(last)"
    }

    /// 파일을 목록에서 뺀다.
    public func remove(id: String) async throws {
        await beginWrite()
        defer { endWrite() }
        guard let item = resources.first(where: { $0.id == id }) else { return }
        if isActive {
            do {
                try await host.unpublishResource(id: id)
            } catch let error as APIErrorBody where error.error.code == "resource_not_found" {
                // 코어에 이미 없다.
            }
        }
        do {
            try save(resources.filter { $0.id != id })
        } catch {
            if isActive { try? await host.publishResource(request(item)) }
            throw error
        }
        discardCopy(item)
    }

    public static func quickLookDirectory(for id: String) -> URL? {
        guard !id.isEmpty, id != ".", id != "..", !id.contains("/") else { return nil }
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return root.appendingPathComponent("RemoteDebugQuickLook", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
    }

    private func discardCopy(_ item: ResourceDescriptor) {
        guard !item.isLink else { return }
        try? FileManager.default.removeItem(at: paths.resourceURL(forID: item.id))
        if let cache = Self.quickLookDirectory(for: item.id) { try? FileManager.default.removeItem(at: cache) }
    }

    public static func normalizedLink(_ input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { return nil }
        let bare = URL(string: text)?.scheme == nil
        guard let url = URL(string: bare ? "https://" + text : text),
              let scheme = url.scheme?.lowercased(), url.absoluteString.utf8.count <= 8 << 10 else { return nil }
        if scheme == "https" || scheme == "http" {
            guard let host = url.host(), !host.isEmpty, !host.hasPrefix("."), !host.contains(".."),
                  !bare || (host.contains(".") && !host.hasSuffix(".") && url.user == nil) else { return nil }
        } else if text.dropFirst(scheme.count + 1).trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty {
            return nil
        }
        return url
    }

    private func request(_ r: ResourceDescriptor) -> ResourcePublishRequest {
        ResourcePublishRequest(resource: r, path: r.isLink ? "" : paths.resourceURL(forID: r.id).path)
    }

    /// 코어가 받지 않는 글자(`/ \ :`, 제어 문자)를 `_`로 바꾸고 255바이트 안으로 줄인다.
    public static func safeName(_ raw: String) -> String {
        var name = String(String.UnicodeScalarView(raw.unicodeScalars.map {
            "/\\:".unicodeScalars.contains($0) || CharacterSet.controlCharacters.contains($0) ? "_" : $0
        }))
        while name.utf8.count > 255 { name.removeFirst() }
        return ResourceDescriptor.isValidName(name) ? name : "file"
    }

    /// 저장·전송 형식(초 단위 ISO-8601)과 같게 맞춘다.
    static func wholeSeconds(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }

    static func hash(_ url: URL) throws -> (Int64, String) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var size: Int64 = 0
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
            size += Int64(chunk.count)
        }
        return (size, hasher.finalize().map { String(format: "%02x", $0) }.joined())
    }
}

public enum ResourceLibraryError: LocalizedError, Equatable {
    case notAFile(String)
    case tooLarge(String)
    case tooMany
    case badLink(String)
    case missing
    case notLoaded
    case changed

    public var errorDescription: String? {
        switch self {
        case .notAFile(let name): String(localized: "\(name)은(는) 파일이 아닙니다. 폴더는 압축해서 보내세요.")
        case .tooLarge(let name): String(localized: "\(name)이(가) 4GB보다 큽니다.")
        case .notLoaded: String(localized: "공유 목록을 읽지 못했습니다. 목록을 복구한 뒤 다시 시도하세요.")
        case .changed: String(localized: "같은 이름이나 식별자를 가진 항목이 있습니다. 공유 목록을 확인한 뒤 다시 시도하세요.")
        case .tooMany: String(localized: "파일과 링크는 총 500개까지 공유할 수 있습니다. 쓰지 않는 항목을 목록에서 뺀 뒤 다시 시도하세요.")
        case .missing: String(localized: "공유 목록에 없는 항목입니다.")
        case .badLink(let text): String(localized: "\(text)은(는) 보낼 수 있는 주소가 아닙니다. 웹 주소나 앱 링크를 입력하세요.")
        }
    }
}
