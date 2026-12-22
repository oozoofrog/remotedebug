import Foundation
import RDModels

/// 받은 앱 아이콘을 내용 해시(`BuildDescriptor.iconHash`)로 보관한다. 같은 아이콘을 다시 받지 않는다.
public protocol BuildIconStoring: Sendable {
    func load(hash: String) -> Data?
    func save(_ data: Data, hash: String)
}

/// 보관할 수 있는 값인지 확인하고 소문자 해시를 돌려준다. 해시는 파일 이름이 되므로 16진수 64자만 받는다.
private func validatedKey(_ hash: String) -> String? {
    BuildDescriptor.isValidIconHash(hash) ? hash.lowercased() : nil
}

private func isStorable(_ data: Data, key: String) -> Bool {
    data.count <= BuildDescriptor.maxIconBytes && BuildDescriptor.isPNG(data) && BuildDescriptor.computeIconHash(data) == key
}

/// 메모리에만 둔다(시험, 미리보기).
public final class MemoryBuildIconStore: BuildIconStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var icons: [String: Data] = [:]

    public init() {}

    public func load(hash: String) -> Data? {
        guard let key = validatedKey(hash) else { return nil }
        return lock.withLock { icons[key] }
    }

    public func save(_ data: Data, hash: String) {
        guard let key = validatedKey(hash), isStorable(data, key: key) else { return }
        lock.withLock { icons[key] = data }
    }
}

/// `<Caches>/RemoteDebug/BuildIcons/<해시>.png`에 둔다. 시스템이 지우면 다시 받는다.
public final class DiskBuildIconStore: BuildIconStoring, @unchecked Sendable {
    public static let shared = DiskBuildIconStore(
        directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RemoteDebug/BuildIcons", isDirectory: true))

    private let directory: URL
    /// `NSCache`는 여러 스레드에서 써도 된다. 메모리가 모자라면 비워지고 파일에서 다시 읽는다.
    private let memory = NSCache<NSString, NSData>()

    public init(directory: URL) {
        self.directory = directory
    }

    private func file(_ key: String) -> URL {
        directory.appendingPathComponent(key + ".png", isDirectory: false)
    }

    public func load(hash: String) -> Data? {
        guard let key = validatedKey(hash) else { return nil }
        if let data = memory.object(forKey: key as NSString) { return data as Data }
        // 깨진 파일은 없는 것으로 본다. 다시 받으면 덮어쓴다.
        guard let data = try? Data(contentsOf: file(key)), isStorable(data, key: key) else { return nil }
        memory.setObject(data as NSData, forKey: key as NSString)
        return data
    }

    public func save(_ data: Data, hash: String) {
        guard let key = validatedKey(hash), load(hash: key) == nil, isStorable(data, key: key) else { return }
        memory.setObject(data as NSData, forKey: key as NSString)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: file(key), options: .atomic)
    }
}
