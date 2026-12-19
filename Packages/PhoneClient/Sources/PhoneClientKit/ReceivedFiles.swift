import CryptoKit
import Foundation
import RDModels

enum FileDigest {
    /// 파일 크기와 SHA-256(소문자 16진수).
    static func sha256(of url: URL) throws -> (Int64, String) {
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

/// iPhone에 받아 둔 파일 하나.
public struct ReceivedFile: Hashable, Sendable, Identifiable {
    public var url: URL
    public var size: Int64
    public var modifiedAt: Date?
    /// Mac 목록의 SHA-256(이 앱이 받은 파일이면). 파일 앱에서 바꾸면 맞지 않을 수 있다.
    public var sha256: String?
    /// 이 사본을 받을 때의 Mac 목록 항목 id. 예전 기록이거나 Mac 목록에서 받은 파일이 아니면 nil.
    public var resourceID: String?
    /// 이 앱이 저장한 파일인지. 사용자가 파일 앱에서 넣은 파일은 `false`다.
    public var isAppManaged: Bool

    public var id: String { name }
    public var name: String { url.lastPathComponent }

    public init(url: URL, size: Int64, modifiedAt: Date?, sha256: String?, resourceID: String? = nil, isAppManaged: Bool = false) {
        self.url = url
        self.size = size
        self.modifiedAt = modifiedAt
        self.sha256 = sha256
        self.resourceID = resourceID
        self.isAppManaged = isAppManaged
    }

    /// Mac 목록의 이 항목과 같은 내용인지.
    public func hasContent(of resource: ResourceDescriptor) -> Bool {
        size == resource.size && sha256 == resource.sha256.lowercased()
    }
}

/// 받은 파일 기록 한 줄(파일 이름별).
struct ReceivedFileIndexEntry: Codable, Equatable, Sendable {
    var sha256: String
    var resourceID: String?
    var managedByApp: Bool
}

/// 기록 파일의 모양. 예전 기록은 `이름 → SHA-256`이었고, 모두 이 앱이 저장한 파일이다.
enum ReceivedFileIndex {
    static func decode(_ data: Data) -> [String: ReceivedFileIndexEntry] {
        if let current = try? JSONDecoder().decode([String: ReceivedFileIndexEntry].self, from: data) { return current }
        guard let legacy = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return legacy.mapValues { ReceivedFileIndexEntry(sha256: $0, resourceID: nil, managedByApp: true) }
    }
}

/// Mac 목록의 항목과 받아 둔 사본을 잇는다.
public struct ReceivedFileMatches: Equatable, Sendable {
    /// `ResourceDescriptor.id` → 그 항목의 사본.
    public var copies: [String: ReceivedFile]
    /// 어느 항목에도 이어지지 않은 파일(목록에서 빠진 파일, 파일 앱에서 넣은 파일).
    public var unmatched: [ReceivedFile]

    /// 받을 때 기록한 항목 id가 같은 사본을 먼저 잇는다. 남은 항목은 이름이 같은 이 앱의 사본 중
    /// 다른 살아 있는 항목의 것이 아닌 사본(예전 기록, 내용이 바뀌기 전 사본)에 잇는다.
    /// 이 앱이 저장하지 않은 파일은 이름이 같아도 잇지 않는다. 파일 하나는 항목 하나에만 이어진다.
    public init(resources: [ResourceDescriptor], files: [ReceivedFile]) {
        let targets = resources.filter { !$0.isLink }
        let live = Set(targets.map(\.id))
        var copies: [String: ReceivedFile] = [:]
        var claimed: Set<String> = []
        for resource in targets {
            guard copies[resource.id] == nil, let file = files.first(where: { $0.resourceID == resource.id && !claimed.contains($0.name) }) else { continue }
            copies[resource.id] = file
            claimed.insert(file.name)
        }
        func candidate(for resource: ResourceDescriptor, sameContent: Bool) -> ReceivedFile? {
            files.first { file in
                guard file.isAppManaged, file.name == resource.name, !claimed.contains(file.name) else { return false }
                if let owner = file.resourceID, live.contains(owner) { return false }
                return !sameContent || file.hasContent(of: resource)
            }
        }
        // 내용까지 같은 항목이 먼저 차지한다(이름이 같은 항목이 둘일 때 엉뚱한 쪽이 "받음"으로 보이지 않게).
        for sameContent in [true, false] {
            for resource in targets where copies[resource.id] == nil {
                guard let file = candidate(for: resource, sameContent: sameContent) else { continue }
                copies[resource.id] = file
                claimed.insert(file.name)
            }
        }
        self.copies = copies
        self.unmatched = files.filter { !claimed.contains($0.name) }
    }
}

/// 받은 파일을 앱의 Documents 폴더에 둔다. 파일 앱의 "나의 iPhone > RemoteDebug"에 보인다.
/// 어떤 항목의 어떤 내용(SHA-256)을 받았는지는 따로 기록해 Mac 목록과 비교한다.
/// 기록에 없는 파일은 사용자가 파일 앱에서 넣은 것으로 보고 덮어쓰지 않는다.
public final class ReceivedFileStore: @unchecked Sendable {
    public let directory: URL
    private let indexURL: URL
    private let lock = NSLock()

    public init(directory: URL, indexURL: URL) {
        self.directory = directory
        self.indexURL = indexURL
    }

    /// 앱의 Documents와 Application Support의 기록 파일.
    public static func standard() -> ReceivedFileStore {
        let fm = FileManager.default
        let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        return ReceivedFileStore(directory: documents, indexURL: support.appendingPathComponent("received-files.json"))
    }

    /// 받은 임시 파일을 Documents에 둔다. 저장한 위치를 돌려준다.
    ///
    /// 같은 이름의 파일이 이미 있을 때:
    /// - 이 항목(`resource.id`)의 사본, 예전 기록의 사본, 목록에서 사라진 항목(내용이 바뀌기 전)의 사본이면 그 자리에서 바꾼다.
    /// - 사용자가 파일 앱에서 넣은 다른 내용의 파일이거나, `liveResourceIDs`에 있는 다른 항목(다른 프로젝트의 같은 이름)의
    ///   사본이면 덮어쓰지 않고 `이름-2.확장자`처럼 번호를 붙여 저장한다.
    ///
    /// - Parameter liveResourceIDs: 지금 Mac 목록에 있는 항목 id. 비어 있으면 이 앱의 사본은 모두 바꿔도 되는 것으로 본다.
    @discardableResult
    public func save(_ temp: URL, as resource: ResourceDescriptor, liveResourceIDs: Set<String> = []) throws -> URL {
        guard ResourceDescriptor.isValidName(resource.name) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let sha = resource.sha256.lowercased()
        return try lock.withLock {
            var index = loadIndex()
            let name = destinationName(for: resource, sha256: sha, liveResourceIDs: liveResourceIDs, index: index)
            let destination = directory.appendingPathComponent(name, isDirectory: false)
            if fm.fileExists(atPath: destination.path) {
                _ = try fm.replaceItemAt(destination, withItemAt: temp)
            } else {
                try fm.moveItem(at: temp, to: destination)
            }
            index[name] = ReceivedFileIndexEntry(sha256: sha, resourceID: resource.id, managedByApp: true)
            saveIndex(index)
            return destination
        }
    }

    /// `resource`를 저장할 파일 이름. 이미 이 항목의 사본이 있으면 그 이름, 아니면 바꿔도 되는 첫 이름.
    private func destinationName(for resource: ResourceDescriptor, sha256: String, liveResourceIDs: Set<String>,
                                 index: [String: ReceivedFileIndexEntry]) -> String {
        let fm = FileManager.default
        func exists(_ name: String) -> Bool { fm.fileExists(atPath: directory.appendingPathComponent(name, isDirectory: false).path) }
        if let own = index.first(where: { $0.value.managedByApp && $0.value.resourceID == resource.id && exists($0.key) })?.key { return own }

        let ns = resource.name as NSString
        let ext = ns.pathExtension
        let stem = ext.isEmpty ? resource.name : ns.deletingPathExtension
        var attempt = 1
        while true {
            let candidate = attempt == 1 ? resource.name : suffixedName(stem: stem, ext: ext, index: attempt)
            guard exists(candidate) else { return candidate }
            if let entry = index[candidate], entry.managedByApp {
                // 예전 기록이거나 목록에서 사라진 항목의 사본이면 이 자리를 쓴다.
                guard let owner = entry.resourceID, liveResourceIDs.contains(owner) else { return candidate }
            } else if (try? FileDigest.sha256(of: directory.appendingPathComponent(candidate, isDirectory: false)).1) == sha256 {
                // 사용자가 넣은 파일이지만 내용이 같다. 바꿔도 잃는 것이 없다.
                return candidate
            }
            attempt += 1
        }
    }

    /// 임의의 로컬 파일 사본을 Documents 폴더에 사람이 읽기 좋은 이름으로 보관한다.
    /// 같은 내용(SHA-256)이 이미 그 이름으로 있으면 덮어쓰지 않고 재사용하며, 다른 내용이면 `-2`, `-3`…을 붙여 보존한다.
    @discardableResult
    public func saveCopy(from source: URL, preferredName: String, sha256: String? = nil) throws -> ReceivedFile {
        let sanitized = ReviewMediaExport.sanitizedFileName(preferredName: preferredName)
        guard ResourceDescriptor.isValidName(sanitized) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let (fileSize, computedSHA) = try FileDigest.sha256(of: source)
        let recordedSHA = (sha256?.isEmpty == false ? sha256!.lowercased() : computedSHA)

        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        let ns = sanitized as NSString
        let ext = ns.pathExtension
        let stem = ext.isEmpty ? sanitized : ns.deletingPathExtension

        var attempt = 1
        while true {
            let candidate = attempt == 1 ? sanitized : suffixedName(stem: stem, ext: ext, index: attempt)
            let destination = directory.appendingPathComponent(candidate, isDirectory: false)
            if fm.fileExists(atPath: destination.path) {
                let existing = lock.withLock { loadIndex()[candidate] }
                let existingSHA = existing?.sha256 ?? (try? FileDigest.sha256(of: destination).1)
                if existingSHA == recordedSHA {
                    // 기록에 없는(사용자가 넣은) 같은 내용의 파일은 그대로 다시 쓰되, 이 앱의 파일로 바꿔 적지 않는다.
                    return ReceivedFile(url: destination, size: fileSize, modifiedAt: Self.modifiedDate(of: destination), sha256: recordedSHA,
                                        resourceID: existing?.resourceID, isAppManaged: existing?.managedByApp ?? false)
                }
                attempt += 1
                continue
            }

            let temp = directory.appendingPathComponent(".rd-copy-\(UUID().uuidString).tmp", isDirectory: false)
            try? fm.removeItem(at: temp)
            do {
                try fm.copyItem(at: source, to: temp)
                try fm.moveItem(at: temp, to: destination)
            } catch {
                try? fm.removeItem(at: temp)
                throw error
            }
            lock.withLock {
                var index = loadIndex()
                index[candidate] = ReceivedFileIndexEntry(sha256: recordedSHA, resourceID: nil, managedByApp: true)
                saveIndex(index)
            }
            return ReceivedFile(url: destination, size: fileSize, modifiedAt: Self.modifiedDate(of: destination) ?? Date(), sha256: recordedSHA,
                                isAppManaged: true)
        }
    }

    private static func modifiedDate(of url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    private func suffixedName(stem: String, ext: String, index: Int) -> String {
        let suffix = "-\(index)"
        let extBytes = ext.isEmpty ? 0 : (1 + ext.utf8.count)
        let budget = max(1, 180 - extBytes - suffix.utf8.count)
        var clipped = ""
        var bytes = 0
        for ch in stem {
            let c = String(ch).utf8.count
            if bytes + c > budget { break }
            clipped.append(ch)
            bytes += c
        }
        let base = clipped.isEmpty ? "file" : clipped
        return ext.isEmpty ? "\(base)\(suffix)" : "\(base)\(suffix).\(ext)"
    }

    public func delete(_ name: String) throws {
        guard ResourceDescriptor.isValidName(name) else { throw CocoaError(.fileNoSuchFile) }
        let url = directory.appendingPathComponent(name, isDirectory: false)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        lock.withLock {
            var index = loadIndex()
            index[name] = nil
            saveIndex(index)
        }
    }

    /// 폴더의 파일(숨김 파일·폴더 제외), 최근에 바뀐 것부터.
    public func list() -> [ReceivedFile] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let items = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
        let index = lock.withLock { loadIndex() }
        return items.compactMap { url -> ReceivedFile? in
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { return nil }
            let entry = index[url.lastPathComponent]
            return ReceivedFile(url: url, size: Int64(values.fileSize ?? 0), modifiedAt: values.contentModificationDate,
                                sha256: entry?.sha256, resourceID: entry?.resourceID, isAppManaged: entry?.managedByApp ?? false)
        }
        .sorted { ($0.modifiedAt ?? .distantPast) > ($1.modifiedAt ?? .distantPast) }
    }

    private func loadIndex() -> [String: ReceivedFileIndexEntry] {
        guard let data = try? Data(contentsOf: indexURL) else { return [:] }
        return ReceivedFileIndex.decode(data)
    }

    private func saveIndex(_ index: [String: ReceivedFileIndexEntry]) {
        try? FileManager.default.createDirectory(at: indexURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(index).write(to: indexURL, options: [.atomic])
    }
}
