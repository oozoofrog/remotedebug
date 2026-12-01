import Darwin
import Foundation

public enum ReviewWebBundleError: Error, Equatable, CustomStringConvertible {
    case notADirectory(String)
    case missingEntryPoint
    case invalidEntryPoint(String)
    case forbiddenFileType(String)
    case tooManyFiles(Int)
    case bundleTooLarge(Int64)
    case maxDepthExceeded(Int)
    case caseCollision(String)

    public var description: String {
        switch self {
        case .notADirectory(let path):
            String(localized: "웹 번들 폴더가 아닙니다: \(path)")
        case .missingEntryPoint:
            String(localized: "웹 번들에 시작 HTML 파일(index.html 또는 단일 HTML)이 없습니다.")
        case .invalidEntryPoint(let path):
            String(localized: "웹 번들 시작 경로가 올바르지 않습니다: \(path)")
        case .forbiddenFileType(let path):
            String(localized: "웹 번들에 넣을 수 없는 파일(심볼릭 링크 등)이 있습니다: \(path)")
        case .tooManyFiles(let limit):
            String(localized: "웹 번들 파일이 \(String(limit))개를 넘습니다.")
        case .bundleTooLarge(let limit):
            String(localized: "웹 번들 전체 크기가 \(ByteCountFormatter.string(fromByteCount: limit, countStyle: .file))를 넘습니다.")
        case .maxDepthExceeded(let limit):
            String(localized: "웹 번들 폴더 깊이가 \(String(limit))단계를 넘습니다.")
        case .caseCollision(let path):
            String(localized: "대소문자만 다른 경로가 겹칩니다: \(path)")
        }
    }
}

/// 로컬 HTML 정적 웹 번들 폴더를 안전하게 ZIP으로 묶고 iOS/Mac 캐시로 풀어 낸다.
public enum ReviewWebBundleArchive {
    public static let maxFiles = 2_000
    public static let maxUncompressedBytes: Int64 = 100 << 20
    public static let maxDepth = 16
    public static let limits = ZipLimits(
        maxTotalSize: UInt64(maxUncompressedBytes),
        maxEntryCount: maxFiles,
        maxCompressionRatio: 100,
        ratioFloor: 16 << 20
    )

    private static let ignoredNames: Set<String> = [".DS_Store", "__MACOSX", ".git"]
    private static let fixedModifiedDate = Date(timeIntervalSince1970: 1_577_836_800) // 2020-01-01T00:00:00Z (결정적 출력)

    /// 시작 HTML 상대 경로가 안전한지 확인하고 정규화된 경로(`a/b.html`)를 돌려준다.
    public static func normalizedEntryPoint(_ raw: String) throws -> String {
        let components = try ZipReader.safeComponents(raw)
        guard !components.isEmpty else { throw ReviewWebBundleError.invalidEntryPoint(raw) }
        return components.joined(separator: "/")
    }

    /// 폴더를 ZIP 파일로 묶는다. 심볼릭 링크·특수 파일·대소문자 충돌을 거부하고 시작 HTML을 결정한다.
    public static func packFolder(
        at folder: URL,
        to zipURL: URL,
        entryPoint: String? = nil
    ) throws -> (entryPoint: String, filePaths: [String], totalBytes: Int64) {
        let rootURL = folder.standardizedFileURL.resolvingSymlinksInPath()
        var rootStat = stat()
        guard lstat(rootURL.path, &rootStat) == 0, (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            throw ReviewWebBundleError.notADirectory(folder.path)
        }

        struct CollectedFile {
            var url: URL
            var relativePath: String
            var size: Int64
            var mode: UInt16
        }

        var collected: [CollectedFile] = []
        var totalBytes: Int64 = 0
        var seenLower: [String: String] = [:]

        func walk(directory: URL, prefix: [String], depth: Int) throws {
            if depth > maxDepth { throw ReviewWebBundleError.maxDepthExceeded(maxDepth) }
            guard let dir = opendir(directory.path) else {
                throw ZipError.io("\(directory.lastPathComponent): \(String(cString: strerror(errno)))")
            }
            defer { closedir(dir) }

            var childNames: [String] = []
            while let entry = readdir(dir) {
                let name = withUnsafePointer(to: entry.pointee.d_name) { ptr in
                    ptr.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
                }
                if name == "." || name == ".." || ignoredNames.contains(name) { continue }
                childNames.append(name)
            }
            childNames.sort()

            for name in childNames {
                if name.contains("/") || name.contains("\\") || name.contains("\0") {
                    throw ZipError.unsafePath(name)
                }
                let childURL = directory.appendingPathComponent(name)
                let relComps = prefix + [name]
                let relPath = relComps.joined(separator: "/")
                let lowerKey = relPath.lowercased()
                if let existing = seenLower[lowerKey], existing != relPath {
                    throw ReviewWebBundleError.caseCollision(relPath)
                }
                seenLower[lowerKey] = relPath

                var st = stat()
                guard lstat(childURL.path, &st) == 0 else {
                    throw ZipError.io("\(relPath): \(String(cString: strerror(errno)))")
                }
                switch st.st_mode & S_IFMT {
                case S_IFDIR:
                    try walk(directory: childURL, prefix: relComps, depth: depth + 1)
                case S_IFREG:
                    if collected.count >= maxFiles { throw ReviewWebBundleError.tooManyFiles(maxFiles) }
                    let size = Int64(st.st_size)
                    guard size >= 0 else { throw ZipError.io(relPath) }
                    if totalBytes + size > maxUncompressedBytes {
                        throw ReviewWebBundleError.bundleTooLarge(maxUncompressedBytes)
                    }
                    totalBytes += size
                    collected.append(CollectedFile(
                        url: childURL,
                        relativePath: relPath,
                        size: size,
                        mode: UInt16(st.st_mode & 0o777)
                    ))
                default:
                    // 심볼릭 링크(S_IFLNK), FIFO, 소켓, 장치 파일은 모두 거부한다.
                    throw ReviewWebBundleError.forbiddenFileType(relPath)
                }
            }
        }

        try walk(directory: rootURL, prefix: [], depth: 0)
        collected.sort { $0.relativePath < $1.relativePath }
        let filePaths = collected.map(\.relativePath)
        let resolvedEntry = try resolveEntryPoint(explicit: entryPoint, filePaths: filePaths)

        let fm = FileManager.default
        let tempZip = zipURL.deletingLastPathComponent().appendingPathComponent(".\(zipURL.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: tempZip) }

        let writer = try ZipWriter(url: tempZip)
        for item in collected {
            let fd = open(item.url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                if errno == ELOOP { throw ReviewWebBundleError.forbiddenFileType(item.relativePath) }
                throw ZipError.io("\(item.relativePath): \(String(cString: strerror(errno)))")
            }
            defer { close(fd) }
            var fdStat = stat()
            guard fstat(fd, &fdStat) == 0, (fdStat.st_mode & S_IFMT) == S_IFREG else {
                throw ReviewWebBundleError.forbiddenFileType(item.relativePath)
            }
            let actualSize = UInt64(max(0, fdStat.st_size))
            if Int64(actualSize) > maxUncompressedBytes {
                throw ReviewWebBundleError.bundleTooLarge(maxUncompressedBytes)
            }
            try writer.addFile(
                descriptor: fd,
                expectedSize: actualSize,
                name: item.relativePath,
                mode: item.mode,
                modified: fixedModifiedDate
            )
        }
        try writer.finish()

        try? fm.removeItem(at: zipURL)
        try fm.moveItem(at: tempZip, to: zipURL)
        return (resolvedEntry, filePaths, totalBytes)
    }

    private static func resolveEntryPoint(explicit: String?, filePaths: [String]) throws -> String {
        if let explicit, !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let normalized = try normalizedEntryPoint(explicit)
            guard filePaths.contains(normalized) else { throw ReviewWebBundleError.invalidEntryPoint(explicit) }
            return normalized
        }
        if filePaths.contains("index.html") { return "index.html" }
        let topHTML = filePaths.filter { path in
            guard !path.contains("/") else { return false }
            let ext = (path as NSString).pathExtension.lowercased()
            return ext == "html" || ext == "htm"
        }
        if topHTML.count == 1 { return topHTML[0] }
        throw ReviewWebBundleError.missingEntryPoint
    }

    /// 웹 번들 ZIP을 임시 폴더에 안전하게 푼 뒤 원자적으로 `destination`으로 옮기고 시작 HTML 파일 URL을 돌려준다.
    @discardableResult
    public static func extractArchive(
        at zipURL: URL,
        to destination: URL,
        expectedEntryPoint: String
    ) throws -> URL {
        let entryNormalized = try normalizedEntryPoint(expectedEntryPoint)
        let entryComponents = try ZipReader.safeComponents(entryNormalized)
        let finalRoot = destination.standardizedFileURL
        let expectedFinalEntry = entryComponents.reduce(finalRoot) { $0.appendingPathComponent($1) }

        if isRegularFile(expectedFinalEntry) {
            return expectedFinalEntry
        }

        let reader = try ZipReader(url: zipURL)
        var seenLower: [String: (isDirectory: Bool, path: String)] = [:]
        var hasExpectedEntry = false
        for entry in reader.entries {
            if entry.isSymlink {
                throw ZipError.unsafePath(String(localized: "웹 번들에서 심볼릭 링크는 허용되지 않습니다: \(entry.name)"))
            }
            let comps = try ZipReader.safeComponents(entry.name)
            guard !comps.isEmpty else { continue }
            let normalized = comps.joined(separator: "/")
            let lower = normalized.lowercased()
            if let existing = seenLower[lower], existing.path != normalized || existing.isDirectory != entry.isDirectory {
                throw ReviewWebBundleError.caseCollision(normalized)
            }
            seenLower[lower] = (entry.isDirectory, normalized)
            if !entry.isDirectory && normalized == entryNormalized {
                hasExpectedEntry = true
            }
        }
        guard hasExpectedEntry else {
            throw ReviewWebBundleError.invalidEntryPoint(entryNormalized)
        }

        let fm = FileManager.default
        let parent = finalRoot.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let tempRoot = parent.appendingPathComponent(".extract-\(UUID().uuidString)", isDirectory: true)
        var moved = false
        defer {
            if !moved { try? ZipReader.removeTree(at: tempRoot) }
        }

        try reader.extractAll(to: tempRoot, limits: limits, include: { !$0.isSymlink })

        let tempEntry = entryComponents.reduce(tempRoot) { $0.appendingPathComponent($1) }
        guard isRegularFile(tempEntry) else {
            throw ReviewWebBundleError.invalidEntryPoint(entryNormalized)
        }

        if fm.fileExists(atPath: finalRoot.path) {
            if isRegularFile(expectedFinalEntry) {
                return expectedFinalEntry
            }
            try ZipReader.removeTree(at: finalRoot)
        }
        try fm.moveItem(at: tempRoot, to: finalRoot)
        moved = true
        return expectedFinalEntry
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFREG
    }
}
