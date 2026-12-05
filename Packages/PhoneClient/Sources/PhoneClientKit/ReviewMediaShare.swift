import Foundation
import RDModels
import UniformTypeIdentifiers

/// 검토 첨부 리소스를 공유·보관하려고 준비하는 중 생기는 오류.
public enum ReviewShareFailure: Error, Equatable, LocalizedError, Sendable {
    case failed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .failed(let message): message
        case .cancelled: String(localized: "공유 준비를 취소했습니다.")
        }
    }
}

/// 여러 검토 첨부를 한꺼번에 공유하려고 준비한 결과.
public struct ReviewBatchShareResult: Sendable, Equatable {
    public struct Failure: Sendable, Equatable {
        public var mediaID: String
        public var displayName: String
        public var message: String

        public init(mediaID: String, displayName: String, message: String) {
            self.mediaID = mediaID
            self.displayName = displayName
            self.message = message
        }
    }

    public var urls: [URL]
    public var failed: [Failure]

    public init(urls: [URL], failed: [Failure]) {
        self.urls = urls
        self.failed = failed
    }
}

/// SHA-256 캐시 파일을 사람이 읽기 좋은 파일 이름으로 안전하게 내보낸다.
public enum ReviewMediaExport {
    private static let maxFileNameBytes = 180

    /// 첨부 메타데이터에서 안전하고 확장자가 보존된 파일 이름을 만든다.
    public static func sanitizedFileName(for media: ReviewMedia) -> String {
        let fallbackStem = cleanComponent(media.label ?? "")
            .nilIfEmpty
            ?? cleanComponent(media.id).nilIfEmpty
            ?? "attachment"
        let fallbackExt = UTType(mimeType: media.contentType)?.preferredFilenameExtension
            ?? defaultExtension(for: media.kind)
        return sanitizedFileName(
            preferredName: media.name,
            fallbackStem: fallbackStem,
            fallbackExtension: fallbackExt
        )
    }

    /// 임의의 파일 이름에서 경로 구분자·제어 문자·점 전용 이름을 걸러 내고 바이트 길이를 제한한다.
    public static func sanitizedFileName(
        preferredName: String,
        fallbackStem: String = "attachment",
        fallbackExtension: String? = nil
    ) -> String {
        let raw = cleanComponent(preferredName)
        let ns = raw as NSString
        let rawExt = cleanExtension(ns.pathExtension)
        let rawStem = rawExt.isEmpty ? raw : cleanComponent(ns.deletingPathExtension)

        let stem = rawStem.nilIfEmpty ?? cleanComponent(fallbackStem).nilIfEmpty ?? "attachment"
        let ext = rawExt.nilIfEmpty ?? cleanExtension(fallbackExtension ?? "")
        return clampedFileName(stem: stem, ext: ext, maxBytes: maxFileNameBytes)
    }

    /// 한 묶음 안에서 대소문자 구분 없이 겹치지 않는 파일 이름을 돌려준다 (`clip.mp4`, `clip (2).mp4`…).
    public static func deduplicatedFileName(_ desired: String, used: inout Set<String>) -> String {
        let sanitized = sanitizedFileName(preferredName: desired)
        if used.insert(sanitized.lowercased()).inserted {
            return sanitized
        }
        let ns = sanitized as NSString
        let ext = ns.pathExtension
        let stem = ext.isEmpty ? sanitized : ns.deletingPathExtension
        var index = 2
        while true {
            let candidateStem = clampedStem(stem, suffixBytes: " (\(index))".utf8.count, ext: ext, maxBytes: maxFileNameBytes)
            let candidate = ext.isEmpty ? "\(candidateStem) (\(index))" : "\(candidateStem) (\(index)).\(ext)"
            if used.insert(candidate.lowercased()).inserted {
                return candidate
            }
            index += 1
        }
    }

    /// 경로 구분자나 상위 폴더(`..`)가 들어갈 수 없는 안전한 하위 폴더 이름.
    public static func sanitizedIdentifierComponent(_ raw: String, fallback: String = "item", maxLength: Int = 64) -> String {
        let scalars = raw.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
        }
        let filtered = String(String(String.UnicodeScalarView(scalars)).prefix(maxLength))
        return filtered.isEmpty ? fallback : filtered
    }

    /// 가능하면 추가 디스크 복사를 피하는 APFS 하드 링크로, 불가하면 복사로 `destination`을 준비한다.
    public static func stageFile(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            if sameFileInode(source, destination) {
                return
            }
            try? fm.removeItem(at: destination)
        }
        do {
            try fm.linkItem(at: source, to: destination)
        } catch {
            if fm.fileExists(atPath: destination.path) {
                try? fm.removeItem(at: destination)
            }
            try fm.copyItem(at: source, to: destination)
        }
    }

    private static func sameFileInode(_ lhs: URL, _ rhs: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        guard let left = try? lhs.resourceValues(forKeys: keys).fileResourceIdentifier as? NSObject,
              let right = try? rhs.resourceValues(forKeys: keys).fileResourceIdentifier as? NSObject else {
            return false
        }
        return left.isEqual(right)
    }

    private static func defaultExtension(for kind: ReviewMediaKind) -> String? {
        switch kind {
        case .video: "mp4"
        case .audio: "m4a"
        case .image: "png"
        case .subtitle: "vtt"
        case .document: "txt"
        case .webBundle: "zip"
        case .file: "bin"
        }
    }

    private static func cleanComponent(_ text: String) -> String {
        let lastSegment = text
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: true)
            .last
            .map(String.init) ?? text
        let replaced = lastSegment.unicodeScalars.map { scalar -> String in
            if scalar == "/" || scalar == "\\" || scalar == ":" || CharacterSet.controlCharacters.contains(scalar) {
                return "-"
            }
            return String(scalar)
        }.joined()
        var trimmed = replaced.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasPrefix(".") {
            trimmed.removeFirst()
        }
        trimmed = trimmed.replacingOccurrences(of: "..", with: ".")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "." || trimmed == ".." {
            return ""
        }
        return trimmed
    }

    private static func cleanExtension(_ ext: String) -> String {
        let cleaned = ext.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" || $0 == "+"
        }
        let s = String(String.UnicodeScalarView(cleaned)).lowercased()
        return String(s.prefix(24))
    }

    private static func clampedFileName(stem: String, ext: String, maxBytes: Int) -> String {
        let boundedStem = clampedStem(stem, suffixBytes: 0, ext: ext, maxBytes: maxBytes)
        let candidate = ext.isEmpty ? boundedStem : "\(boundedStem).\(ext)"
        return ResourceDescriptor.isValidName(candidate) ? candidate : "attachment" + (ext.isEmpty ? "" : ".\(ext)")
    }

    private static func clampedStem(_ stem: String, suffixBytes: Int, ext: String, maxBytes: Int) -> String {
        let extBytes = ext.isEmpty ? 0 : (1 + ext.utf8.count)
        let budget = max(1, maxBytes - extBytes - suffixBytes)
        var result = ""
        var used = 0
        for ch in stem {
            let bytes = String(ch).utf8.count
            if used + bytes > budget { break }
            result.append(ch)
            used += bytes
        }
        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "file" : trimmed
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
