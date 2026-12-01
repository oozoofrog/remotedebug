import Foundation

/// WebVTT 자막 읽기(검토 미디어의 `subtitle`, docs/protocol-addenda.md U.10).
/// 머리말·NOTE·STYLE·REGION 블록은 건너뛰고, 큐의 시작·끝 시각과 글자만 읽는다. 태그(`<i>`, `<c.x>`, `<00:01.000>`)는 지운다.
public enum WebVTT {
    public struct Cue: Sendable, Hashable, Identifiable {
        public var id: Int
        public var start: TimeInterval
        public var end: TimeInterval
        public var text: String

        public init(id: Int, start: TimeInterval, end: TimeInterval, text: String) {
            self.id = id
            self.start = start
            self.end = end
            self.text = text
        }
    }

    public enum ParseError: Error, Equatable {
        /// 첫 줄이 `WEBVTT`가 아니다.
        case missingHeader
    }

    public static func parse(_ text: String) throws -> [Cue] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if let first = lines.first, first.hasPrefix("\u{FEFF}") { lines[0] = String(first.dropFirst()) }
        guard let header = lines.first, header == "WEBVTT" || header.hasPrefix("WEBVTT ") || header.hasPrefix("WEBVTT\t") else {
            throw ParseError.missingHeader
        }
        var cues: [Cue] = []
        var index = 1
        // 블록은 빈 줄로 나뉜다.
        while index < lines.count {
            while index < lines.count && lines[index].trimmingCharacters(in: .whitespaces).isEmpty { index += 1 }
            guard index < lines.count else { break }
            var block: [String] = []
            while index < lines.count && !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                block.append(lines[index]); index += 1
            }
            guard let first = block.first else { continue }
            if first.hasPrefix("NOTE") || first.hasPrefix("STYLE") || first.hasPrefix("REGION") { continue }
            // 첫 줄이 시각 줄이 아니면 큐 식별자다.
            let timingIndex = first.contains("-->") ? 0 : 1
            guard timingIndex < block.count, let (start, end) = timing(block[timingIndex]) else { continue }
            let body = block[(timingIndex + 1)...].map(stripTags).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            cues.append(Cue(id: cues.count, start: start, end: max(start, end), text: body))
        }
        return cues
    }

    /// `t`초에 보일 큐들.
    public static func active(_ cues: [Cue], at t: TimeInterval) -> [Cue] {
        cues.filter { $0.start <= t && t < $0.end }
    }

    /// `00:01:02.500 --> 00:01:04.000 align:start` → (62.5, 64).
    static func timing(_ line: String) -> (TimeInterval, TimeInterval)? {
        let parts = line.components(separatedBy: "-->")
        guard parts.count == 2 else { return nil }
        let start = parts[0].trimmingCharacters(in: .whitespaces)
        let endField = parts[1].trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
        guard let a = seconds(start), let b = seconds(endField) else { return nil }
        return (a, b)
    }

    /// `hh:mm:ss.ttt` 또는 `mm:ss.ttt`.
    public static func seconds(_ text: String) -> TimeInterval? {
        let pieces = text.split(separator: ":").map(String.init)
        guard pieces.count == 2 || pieces.count == 3 else { return nil }
        let secondPart = pieces.last!.replacingOccurrences(of: ",", with: ".")
        guard let s = Double(secondPart), s >= 0, s < 60 else { return nil }
        let numbers = pieces.dropLast().map { Int($0) }
        guard numbers.allSatisfy({ $0 != nil && $0! >= 0 }) else { return nil }
        let values = numbers.map { $0! }
        if values.count == 2 { guard values[1] < 60 else { return nil } }
        else { guard values[0] < 60 else { return nil } }
        let minutes = values.last!
        let hours = values.count == 2 ? values[0] : 0
        return Double(hours * 3600 + minutes * 60) + s
    }

    /// 타임스탬프·스타일 태그를 지우고 문자 참조(`&amp;` 등)를 푼다.
    static func stripTags(_ line: String) -> String {
        var out = ""
        var inTag = false
        for ch in line {
            if ch == "<" { inTag = true; continue }
            if ch == ">" && inTag { inTag = false; continue }
            if !inTag { out.append(ch) }
        }
        return out.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: "\u{00A0}").replacingOccurrences(of: "&lrm;", with: "\u{200E}")
            .replacingOccurrences(of: "&rlm;", with: "\u{200F}").replacingOccurrences(of: "&amp;", with: "&")
    }

    /// `62.5` → `01:02.500`(한 시간을 넘으면 `1:01:02.500`).
    public static func format(_ t: TimeInterval) -> String {
        let totalMs = Int((max(0, t) * 1000).rounded())
        let ms = totalMs % 1000, seconds = totalMs / 1000
        let s = seconds % 60, m = seconds / 60 % 60, h = seconds / 3600
        let tail = String(format: "%02d:%02d.%03d", m, s, ms)
        return h > 0 ? "\(h):" + tail : tail
    }
}
