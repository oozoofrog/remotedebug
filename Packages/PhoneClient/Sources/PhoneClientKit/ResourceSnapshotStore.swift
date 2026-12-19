import Foundation
import RDModels

/// 마지막으로 받은 Mac의 파일 목록. Mac에 닿지 못할 때 받아 둔 파일이 어느 항목의 사본인지 알려 준다.
public struct ResourceSnapshot: Codable, Equatable, Sendable {
    /// 이 목록을 준 Mac(`PairedHost.hostId`).
    public var hostID: String
    public var resources: [ResourceDescriptor]
    /// 목록을 받은 시각.
    public var loadedAt: Date

    public init(hostID: String, resources: [ResourceDescriptor], loadedAt: Date) {
        self.hostID = hostID
        self.resources = resources
        self.loadedAt = loadedAt
    }
}

/// 파일 목록 스냅샷의 저장소. 페어링한 Mac은 하나이므로 스냅샷도 하나만 둔다.
public protocol ResourceSnapshotStoring: AnyObject, Sendable {
    /// `hostID`의 Mac에서 받은 스냅샷. 없거나 다른 Mac의 것이면 nil.
    func load(hostID: String) -> ResourceSnapshot?
    func save(_ snapshot: ResourceSnapshot)
    func clear()
}

/// 저장하지 않는 저장소(테스트, 업데이트 앱).
public final class MemoryResourceSnapshotStore: ResourceSnapshotStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: ResourceSnapshot?

    public init(_ snapshot: ResourceSnapshot? = nil) {
        self.snapshot = snapshot
    }

    public func load(hostID: String) -> ResourceSnapshot? {
        lock.withLock { snapshot?.hostID == hostID ? snapshot : nil }
    }

    public func save(_ snapshot: ResourceSnapshot) {
        lock.withLock { self.snapshot = snapshot }
    }

    public func clear() {
        lock.withLock { snapshot = nil }
    }
}

/// Application Support의 JSON 파일 하나에 둔다. 읽지 못하는 파일은 없는 것으로 본다.
public final class FileResourceSnapshotStore: ResourceSnapshotStoring, @unchecked Sendable {
    public let fileURL: URL
    private let lock = NSLock()

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public static func standard() -> FileResourceSnapshotStore {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        return FileResourceSnapshotStore(
            fileURL: support.appendingPathComponent("RemoteDebug", isDirectory: true).appendingPathComponent("resource-snapshot.json"))
    }

    public func load(hostID: String) -> ResourceSnapshot? {
        lock.withLock {
            guard let data = try? Data(contentsOf: fileURL),
                  let snapshot = try? RDJSON.decoder().decode(ResourceSnapshot.self, from: data),
                  snapshot.hostID == hostID
            else { return nil }
            return snapshot
        }
    }

    public func save(_ snapshot: ResourceSnapshot) {
        lock.withLock {
            guard let data = try? RDJSON.encoder().encode(snapshot) else { return }
            try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: fileURL, options: [.atomic])
        }
    }

    public func clear() {
        lock.withLock { try? FileManager.default.removeItem(at: fileURL) }
    }
}
