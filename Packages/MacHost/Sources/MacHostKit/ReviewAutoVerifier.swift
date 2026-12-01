import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import RDModels
import RDPackaging

/// 미디어 자동 점검 결과(`source: .system, required: false` 체크리스트 + 추출한 치수·길이·쪽 수).
public struct ReviewInspectionResult: Sendable {
    public var media: [ReviewMedia]
    public var systemChecklist: [ReviewChecklistItem]

    public init(media: [ReviewMedia], systemChecklist: [ReviewChecklistItem]) {
        self.media = media
        self.systemChecklist = systemChecklist
    }
}

/// 스테이징된 미디어 사본을 메인 액터 밖에서 자동 검증하고 메타데이터를 채운다.
public enum ReviewAutoVerifier {
    public static let maxJSONBytes: Int64 = 20 << 20
    public static let maxTextBytes: Int64 = 20 << 20
    public static let maxHTMLBytes: Int64 = 5 << 20

    public static func inspect(
        media: [ReviewMedia],
        stagingFolder: URL,
        reservedSlots: Int = 0,
        reservedIDs: Set<String> = []
    ) async -> ReviewInspectionResult {
        var updatedMedia = media
        var checks: [ReviewChecklistItem] = []
        var usedIDs = reservedIDs
        let budget = max(0, ReviewRules.maxChecklistItems - reservedSlots)

        for index in updatedMedia.indices {
            let item = updatedMedia[index]
            let fileURL = stagingFolder.appendingPathComponent(ReviewDesk.mediaFileName(item.id, name: item.name))
            let (enriched, check) = await inspectOne(item, at: fileURL)
            updatedMedia[index] = enriched
            if let check, checks.count < budget, !usedIDs.contains(check.id) {
                usedIDs.insert(check.id)
                checks.append(check)
            }
        }
        return ReviewInspectionResult(media: updatedMedia, systemChecklist: checks)
    }

    private static func inspectOne(_ media: ReviewMedia, at url: URL) async -> (ReviewMedia, ReviewChecklistItem?) {
        switch media.kind {
        case .video:
            return await inspectVideo(media, at: url)
        case .audio:
            return await inspectAudio(media, at: url)
        case .image:
            return inspectImage(media, at: url)
        case .subtitle:
            return inspectSubtitle(media, at: url)
        case .document:
            return inspectDocument(media, at: url)
        case .webBundle:
            return inspectWebBundle(media, at: url)
        case .file:
            return (media, nil)
        }
    }

    private static func inspectVideo(_ media: ReviewMedia, at url: URL) async -> (ReviewMedia, ReviewChecklistItem?) {
        var updated = media
        let asset = AVURLAsset(url: url)
        do {
            let duration = try await asset.load(.duration)
            let seconds = CMTimeGetSeconds(duration)
            if seconds.isFinite, seconds > 0 {
                updated.durationSeconds = seconds
            }
            let tracks = try await asset.loadTracks(withMediaType: .video)
            if let first = tracks.first {
                let (naturalSize, preferredTransform) = try await first.load(.naturalSize, .preferredTransform)
                let rect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
                let width = Int(abs(rect.width).rounded())
                let height = Int(abs(rect.height).rounded())
                if width > 0, height > 0 {
                    updated.dimensions = ReviewMediaDimensions(width: width, height: height)
                }
            }
            let playable = try await asset.load(.isPlayable)
            let status: ReviewAutoCheckStatus = (playable && !tracks.isEmpty) ? .pass : .fail
            let message = formatVideoMessage(updated, hasTrack: !tracks.isEmpty, playable: playable)
            return (
                updated,
                systemCheck(
                    id: "sys_\(media.id)_video",
                    title: String(localized: "동영상 형식·재생 확인 (\(media.displayName))"),
                    status: status,
                    message: message,
                    mediaId: media.id
                )
            )
        } catch {
            return (
                updated,
                systemCheck(
                    id: "sys_\(media.id)_video",
                    title: String(localized: "동영상 형식·재생 확인 (\(media.displayName))"),
                    status: .fail,
                    message: error.localizedDescription,
                    mediaId: media.id
                )
            )
        }
    }

    private static func inspectAudio(_ media: ReviewMedia, at url: URL) async -> (ReviewMedia, ReviewChecklistItem?) {
        var updated = media
        let asset = AVURLAsset(url: url)
        do {
            let duration = try await asset.load(.duration)
            let seconds = CMTimeGetSeconds(duration)
            if seconds.isFinite, seconds > 0 {
                updated.durationSeconds = seconds
            }
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            let playable = try await asset.load(.isPlayable)
            let ok = playable && !tracks.isEmpty
            let msg: String
            if ok, let secs = updated.durationSeconds {
                msg = String(localized: "길이 \(formatDuration(secs))")
            } else if ok {
                msg = String(localized: "재생 가능한 오디오")
            } else {
                msg = String(localized: "재생 가능한 오디오 트랙이 없습니다.")
            }
            return (
                updated,
                systemCheck(
                    id: "sys_\(media.id)_audio",
                    title: String(localized: "오디오 형식·길이 확인 (\(media.displayName))"),
                    status: ok ? .pass : .fail,
                    message: msg,
                    mediaId: media.id
                )
            )
        } catch {
            return (
                updated,
                systemCheck(
                    id: "sys_\(media.id)_audio",
                    title: String(localized: "오디오 형식·길이 확인 (\(media.displayName))"),
                    status: .fail,
                    message: error.localizedDescription,
                    mediaId: media.id
                )
            )
        }
    }

    private static func inspectImage(_ media: ReviewMedia, at url: URL) -> (ReviewMedia, ReviewChecklistItem?) {
        var updated = media
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) > 0 else {
            return (
                updated,
                systemCheck(
                    id: "sys_\(media.id)_image",
                    title: String(localized: "이미지 크기·디코딩 확인 (\(media.displayName))"),
                    status: .fail,
                    message: String(localized: "이미지 헤더를 읽지 못했습니다."),
                    mediaId: media.id
                )
            )
        }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let rawW = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let rawH = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let orientation = (props?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let swapped = (5...8).contains(orientation)
        let width = swapped ? rawH : rawW
        let height = swapped ? rawW : rawH
        if width > 0, height > 0 {
            updated.dimensions = ReviewMediaDimensions(width: width, height: height)
        }
        let ok = width > 0 && height > 0
        let msg = ok
            ? "\(width) × \(height) px"
            : String(localized: "이미지 픽셀 크기를 확인하지 못했습니다.")
        return (
            updated,
            systemCheck(
                id: "sys_\(media.id)_image",
                title: String(localized: "이미지 크기·디코딩 확인 (\(media.displayName))"),
                status: ok ? .pass : .warn,
                message: msg,
                mediaId: media.id
            )
        )
    }

    private static func inspectSubtitle(_ media: ReviewMedia, at url: URL) -> (ReviewMedia, ReviewChecklistItem?) {
        var updated = media
        guard media.size <= ReviewRules.maxSubtitleBytes else {
            return (
                updated,
                systemCheck(
                    id: "sys_\(media.id)_vtt",
                    title: String(localized: "자막 문법 확인 (\(media.displayName))"),
                    status: .warn,
                    message: String(localized: "자막 크기 상한(2MiB)을 넘어 검사를 건너뛰었습니다."),
                    mediaId: media.id
                )
            )
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let text = String(data: data, encoding: .utf8) else {
            return (
                updated,
                systemCheck(
                    id: "sys_\(media.id)_vtt",
                    title: String(localized: "자막 문법 확인 (\(media.displayName))"),
                    status: .fail,
                    message: String(localized: "UTF-8 자막 파일을 읽지 못했습니다."),
                    mediaId: media.id
                )
            )
        }
        updated.lineCount = countLines(text)
        do {
            let cues = try WebVTT.parse(text)
            let status: ReviewAutoCheckStatus = cues.isEmpty ? .warn : .pass
            let msg = cues.isEmpty
                ? String(localized: "WEBVTT 머리말은 맞지만 자막 큐가 비어 있습니다.")
                : String(localized: "큐 \(String(cues.count))개 · \(String(updated.lineCount ?? 0))줄")
            return (
                updated,
                systemCheck(
                    id: "sys_\(media.id)_vtt",
                    title: String(localized: "자막 문법 확인 (\(media.displayName))"),
                    status: status,
                    message: msg,
                    mediaId: media.id
                )
            )
        } catch {
            return (
                updated,
                systemCheck(
                    id: "sys_\(media.id)_vtt",
                    title: String(localized: "자막 문법 확인 (\(media.displayName))"),
                    status: .fail,
                    message: String(localized: "첫 줄에 WEBVTT 머리말이 없습니다."),
                    mediaId: media.id
                )
            )
        }
    }

    private static func inspectDocument(_ media: ReviewMedia, at url: URL) -> (ReviewMedia, ReviewChecklistItem?) {
        if media.isPDF {
            return inspectPDF(media, at: url)
        }
        if media.isJSON {
            return inspectJSON(media, at: url)
        }
        return inspectTextDocument(media, at: url)
    }

    private static func inspectPDF(_ media: ReviewMedia, at url: URL) -> (ReviewMedia, ReviewChecklistItem?) {
        var updated = media
        guard let doc = PDFDocument(url: url) else {
            return (
                updated,
                systemCheck(
                    id: "sys_\(media.id)_pdf",
                    title: String(localized: "PDF 문서 확인 (\(media.displayName))"),
                    status: .fail,
                    message: String(localized: "PDF 문서를 열지 못했습니다."),
                    mediaId: media.id
                )
            )
        }
        updated.pageCount = doc.pageCount
        let ok = doc.pageCount > 0
        return (
            updated,
            systemCheck(
                id: "sys_\(media.id)_pdf",
                title: String(localized: "PDF 문서 확인 (\(media.displayName))"),
                status: ok ? .pass : .warn,
                message: ok ? String(localized: "\(String(doc.pageCount))쪽") : String(localized: "빈 PDF 문서입니다."),
                mediaId: media.id
            )
        )
    }

    private static func inspectJSON(_ media: ReviewMedia, at url: URL) -> (ReviewMedia, ReviewChecklistItem?) {
        var updated = media
        guard media.size <= maxJSONBytes else {
            return (
                updated,
                systemCheck(
                    id: "sys_\(media.id)_json",
                    title: String(localized: "JSON 문법 확인 (\(media.displayName))"),
                    status: .warn,
                    message: String(localized: "파일이 20MiB보다 커서 자동 문법 검사를 건너뛰었습니다."),
                    mediaId: media.id
                )
            )
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let text = String(data: data, encoding: .utf8) else {
            return (
                updated,
                systemCheck(
                    id: "sys_\(media.id)_json",
                    title: String(localized: "JSON 문법 확인 (\(media.displayName))"),
                    status: .fail,
                    message: String(localized: "UTF-8 JSON 파일을 읽지 못했습니다."),
                    mediaId: media.id
                )
            )
        }
        updated.lineCount = countLines(text)
        do {
            _ = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            return (
                updated,
                systemCheck(
                    id: "sys_\(media.id)_json",
                    title: String(localized: "JSON 문법 확인 (\(media.displayName))"),
                    status: .pass,
                    message: String(localized: "올바른 JSON · \(String(updated.lineCount ?? 0))줄"),
                    mediaId: media.id
                )
            )
        } catch {
            return (
                updated,
                systemCheck(
                    id: "sys_\(media.id)_json",
                    title: String(localized: "JSON 문법 확인 (\(media.displayName))"),
                    status: .fail,
                    message: String(localized: "JSON 파싱 오류: \(error.localizedDescription)"),
                    mediaId: media.id
                )
            )
        }
    }

    private static func inspectTextDocument(_ media: ReviewMedia, at url: URL) -> (ReviewMedia, ReviewChecklistItem?) {
        var updated = media
        guard media.size <= maxTextBytes else {
            return (
                updated,
                systemCheck(
                    id: "sys_\(media.id)_text",
                    title: String(localized: "텍스트 인코딩·줄 수 확인 (\(media.displayName))"),
                    status: .warn,
                    message: String(localized: "파일이 20MiB보다 커서 줄 수 계산을 건너뛰었습니다."),
                    mediaId: media.id
                )
            )
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let text = String(data: data, encoding: .utf8) else {
            return (
                updated,
                systemCheck(
                    id: "sys_\(media.id)_text",
                    title: String(localized: "텍스트 인코딩·줄 수 확인 (\(media.displayName))"),
                    status: .fail,
                    message: String(localized: "올바른 UTF-8 텍스트가 아닙니다."),
                    mediaId: media.id
                )
            )
        }
        let lines = countLines(text)
        updated.lineCount = lines
        return (
            updated,
            systemCheck(
                id: "sys_\(media.id)_text",
                title: String(localized: "텍스트 인코딩·줄 수 확인 (\(media.displayName))"),
                status: .pass,
                message: String(localized: "UTF-8 · \(String(lines))줄"),
                mediaId: media.id
            )
        )
    }

    private static func inspectWebBundle(_ media: ReviewMedia, at url: URL) -> (ReviewMedia, ReviewChecklistItem?) {
        var updated = media
        if let entryPoint = media.entryPoint {
            do {
                let reader = try ZipReader(url: url)
                let normalizedEntry = try ReviewWebBundleArchive.normalizedEntryPoint(entryPoint)
                var fileEntries: [String: ZipEntry] = [:]
                for entry in reader.entries where !entry.isDirectory && !entry.isSymlink {
                    if let comps = try? ZipReader.safeComponents(entry.name), !comps.isEmpty {
                        fileEntries[comps.joined(separator: "/")] = entry
                    }
                }
                guard let entry = fileEntries[normalizedEntry] else {
                    return (
                        updated,
                        systemCheck(
                            id: "sys_\(media.id)_web",
                            title: String(localized: "웹 번들 상대 링크 확인 (\(media.displayName))"),
                            status: .fail,
                            message: String(localized: "시작 HTML(\(normalizedEntry))을 아카이브에서 찾지 못했습니다."),
                            mediaId: media.id
                        )
                    )
                }
                guard Int64(entry.uncompressedSize) <= maxHTMLBytes else {
                    return (
                        updated,
                        systemCheck(
                            id: "sys_\(media.id)_web",
                            title: String(localized: "웹 번들 상대 링크 확인 (\(media.displayName))"),
                            status: .warn,
                            message: String(localized: "시작 HTML이 5MiB를 넘어 링크 검사를 건너뛰었습니다."),
                            mediaId: media.id
                        )
                    )
                }
                let htmlData = try reader.data(for: entry, limit: UInt64(maxHTMLBytes))
                guard let html = String(data: htmlData, encoding: .utf8) else {
                    return (
                        updated,
                        systemCheck(
                            id: "sys_\(media.id)_web",
                            title: String(localized: "웹 번들 상대 링크 확인 (\(media.displayName))"),
                            status: .fail,
                            message: String(localized: "시작 HTML이 올바른 UTF-8이 아닙니다."),
                            mediaId: media.id
                        )
                    )
                }
                updated.lineCount = countLines(html)
                let missing = missingRelativeAssets(
                    in: html,
                    baseDirectory: (normalizedEntry as NSString).deletingLastPathComponent,
                    availableFiles: Set(fileEntries.keys)
                )
                if !missing.isEmpty {
                    let sample = missing.prefix(3).joined(separator: ", ")
                    return (
                        updated,
                        systemCheck(
                            id: "sys_\(media.id)_web",
                            title: String(localized: "웹 번들 상대 링크 확인 (\(media.displayName))"),
                            status: .warn,
                            message: String(localized: "번들에 없는 상대 경로 \(String(missing.count))개: \(sample)"),
                            mediaId: media.id
                        )
                    )
                }
                return (
                    updated,
                    systemCheck(
                        id: "sys_\(media.id)_web",
                        title: String(localized: "웹 번들 상대 링크 확인 (\(media.displayName))"),
                        status: .pass,
                        message: String(localized: "시작 HTML(\(normalizedEntry))·상대 리소스 확인 완료"),
                        mediaId: media.id
                    )
                )
            } catch {
                return (
                    updated,
                    systemCheck(
                        id: "sys_\(media.id)_web",
                        title: String(localized: "웹 번들 상대 링크 확인 (\(media.displayName))"),
                        status: .fail,
                        message: String(localized: "웹 번들 ZIP 검사 실패: \(error.localizedDescription)"),
                        mediaId: media.id
                    )
                )
            }
        }

        // 단일 HTML 파일
        guard media.size <= maxHTMLBytes else {
            return (
                updated,
                systemCheck(
                    id: "sys_\(media.id)_web",
                    title: String(localized: "HTML 문서·상대 링크 확인 (\(media.displayName))"),
                    status: .warn,
                    message: String(localized: "HTML이 5MiB를 넘어 검사를 건너뛰었습니다."),
                    mediaId: media.id
                )
            )
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let html = String(data: data, encoding: .utf8) else {
            return (
                updated,
                systemCheck(
                    id: "sys_\(media.id)_web",
                    title: String(localized: "HTML 문서·상대 링크 확인 (\(media.displayName))"),
                    status: .fail,
                    message: String(localized: "HTML 파일을 UTF-8로 읽지 못했습니다."),
                    mediaId: media.id
                )
            )
        }
        updated.lineCount = countLines(html)
        let missing = missingRelativeAssets(in: html, baseDirectory: "", availableFiles: [])
        if !missing.isEmpty {
            let sample = missing.prefix(3).joined(separator: ", ")
            return (
                updated,
                systemCheck(
                    id: "sys_\(media.id)_web",
                    title: String(localized: "HTML 문서·상대 링크 확인 (\(media.displayName))"),
                    status: .warn,
                    message: String(localized: "단일 HTML에 상대 경로 참조가 있습니다: \(sample)"),
                    mediaId: media.id
                )
            )
        }
        return (
            updated,
            systemCheck(
                id: "sys_\(media.id)_web",
                title: String(localized: "HTML 문서·상대 링크 확인 (\(media.displayName))"),
                status: .pass,
                message: String(localized: "HTML 확인 완료 · \(String(updated.lineCount ?? 0))줄"),
                mediaId: media.id
            )
        )
    }

    static func missingRelativeAssets(
        in html: String,
        baseDirectory: String,
        availableFiles: Set<String>
    ) -> [String] {
        // script/link/img/source/video/audio/iframe/a 태그의 src·href 상대 경로를 추출한다.
        let pattern = #"(?is)\b(?:src|href)\s*=\s*(?:"([^"]*)"|'([^']*)')"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        var missing: [String] = []
        var seen: Set<String> = []
        for match in regex.matches(in: html, range: range) {
            let rawRange = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
            guard let swiftRange = Range(rawRange, in: html) else { continue }
            let raw = String(html[swiftRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty,
                  !raw.hasPrefix("#"),
                  !raw.hasPrefix("//"),
                  !hasURIScheme(raw) else { continue }
            let withoutFragment = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? raw
            let pathOnly = withoutFragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? withoutFragment
            let decoded = pathOnly.removingPercentEncoding ?? pathOnly
            guard !decoded.isEmpty else { continue }
            guard let resolved = resolveRelativeBundlePath(decoded, baseDirectory: baseDirectory) else {
                if seen.insert(raw).inserted { missing.append(raw) }
                continue
            }
            let dirIndex = resolved.hasSuffix("/") ? resolved + "index.html" : resolved + "/index.html"
            let cleanResolved = resolved.hasSuffix("/") ? String(resolved.dropLast()) : resolved
            if !availableFiles.contains(cleanResolved) && !availableFiles.contains(dirIndex) {
                if seen.insert(raw).inserted { missing.append(raw) }
            }
        }
        return missing
    }

    private static func hasURIScheme(_ ref: String) -> Bool {
        guard let colon = ref.firstIndex(of: ":") else { return false }
        let prefix = ref[..<colon]
        guard let first = prefix.first, first.isLetter else { return false }
        return prefix.allSatisfy { $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == "." }
    }

    private static func resolveRelativeBundlePath(_ path: String, baseDirectory: String) -> String? {
        if path.hasPrefix("/") {
            let trimmed = String(path.drop(while: { $0 == "/" }))
            return normalizeComponents(trimmed.split(separator: "/").map(String.init))
        }
        let baseParts = baseDirectory.isEmpty ? [] : baseDirectory.split(separator: "/").map(String.init)
        return normalizeComponents(baseParts + path.split(separator: "/").map(String.init))
    }

    private static func normalizeComponents(_ parts: [String]) -> String? {
        var stack: [String] = []
        for part in parts {
            if part.isEmpty || part == "." { continue }
            if part == ".." {
                if stack.isEmpty { return nil }
                stack.removeLast()
            } else {
                stack.append(part)
            }
        }
        guard !stack.isEmpty else { return nil }
        return stack.joined(separator: "/")
    }

    private static func countLines(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return normalized.split(separator: "\n", omittingEmptySubsequences: false).count
    }

    private static func systemCheck(
        id: String,
        title: String,
        status: ReviewAutoCheckStatus,
        message: String,
        mediaId: String
    ) -> ReviewChecklistItem {
        ReviewChecklistItem(
            id: id,
            title: clippedUTF8(title, maxBytes: ReviewRules.maxTitleBytes),
            required: false,
            source: .system,
            autoStatus: status,
            autoMessage: clippedUTF8(message, maxBytes: 1024),
            mediaId: mediaId
        )
    }

    static func clippedUTF8(_ text: String, maxBytes: Int) -> String {
        let cleanedScalars = text.unicodeScalars.map { scalar -> Unicode.Scalar in
            CharacterSet.controlCharacters.contains(scalar) ? " " : scalar
        }
        var result = String(String.UnicodeScalarView(cleanedScalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.utf8.count > maxBytes else { return result }
        let suffix = "…"
        let budget = max(0, maxBytes - suffix.utf8.count)
        var kept = String.UnicodeScalarView()
        var used = 0
        for scalar in result.unicodeScalars {
            let cost = scalar.utf8.count
            if used + cost > budget { break }
            kept.append(scalar)
            used += cost
        }
        result = String(kept).trimmingCharacters(in: .whitespacesAndNewlines)
        return budget > 0 ? result + suffix : ""
    }

    private static func formatVideoMessage(_ media: ReviewMedia, hasTrack: Bool, playable: Bool) -> String {
        guard hasTrack, playable else {
            return String(localized: "재생 가능한 비디오 트랙을 찾지 못했습니다.")
        }
        var parts: [String] = []
        if let d = media.dimensions { parts.append("\(d.width) × \(d.height)") }
        if let s = media.durationSeconds { parts.append(formatDuration(s)) }
        return parts.isEmpty ? String(localized: "재생 가능") : parts.joined(separator: " · ")
    }

    private static func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }
}
