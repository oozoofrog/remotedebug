import Foundation

/// 텍스트·자막·코드·단일 HTML 수정본 비교용 줄 단위 diff.
public struct ReviewDiffLine: Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable, Hashable {
        case context
        case removed
        case added
    }

    public var id: Int
    public var kind: Kind
    public var oldLine: Int?
    public var newLine: Int?
    public var text: String

    public init(id: Int, kind: Kind, oldLine: Int? = nil, newLine: Int? = nil, text: String) {
        self.id = id
        self.kind = kind
        self.oldLine = oldLine
        self.newLine = newLine
        self.text = text
    }
}

public enum ReviewDiff {
    /// 두 문자열의 줄 단위 비교 결과를 돌려준다. 변경 구간이 매우 큰 경우 메모리 폭주를 막기 위해 단순 교체 요약으로 대체한다.
    public static func diff(old oldText: String, new newText: String, maxMatrixCells: Int = 1_000_000) -> [ReviewDiffLine] {
        let oldLines = splitLines(oldText)
        let newLines = splitLines(newText)
        if oldLines == newLines {
            return oldLines.enumerated().map { idx, line in
                ReviewDiffLine(id: idx, kind: .context, oldLine: idx + 1, newLine: idx + 1, text: line)
            }
        }

        var prefix = 0
        let minCount = min(oldLines.count, newLines.count)
        while prefix < minCount && oldLines[prefix] == newLines[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < (minCount - prefix)
            && oldLines[oldLines.count - 1 - suffix] == newLines[newLines.count - 1 - suffix] {
            suffix += 1
        }

        var result: [ReviewDiffLine] = []
        var nextID = 0
        func appendLine(_ kind: ReviewDiffLine.Kind, oldLine: Int?, newLine: Int?, text: String) {
            result.append(ReviewDiffLine(id: nextID, kind: kind, oldLine: oldLine, newLine: newLine, text: text))
            nextID += 1
        }

        for i in 0..<prefix {
            appendLine(.context, oldLine: i + 1, newLine: i + 1, text: oldLines[i])
        }

        let oldMid = Array(oldLines[prefix..<(oldLines.count - suffix)])
        let newMid = Array(newLines[prefix..<(newLines.count - suffix)])

        if oldMid.isEmpty {
            for (j, line) in newMid.enumerated() {
                appendLine(.added, oldLine: nil, newLine: prefix + j + 1, text: line)
            }
        } else if newMid.isEmpty {
            for (i, line) in oldMid.enumerated() {
                appendLine(.removed, oldLine: prefix + i + 1, newLine: nil, text: line)
            }
        } else if oldMid.count * newMid.count <= maxMatrixCells {
            let m = oldMid.count
            let n = newMid.count
            var dp = [Int](repeating: 0, count: (m + 1) * (n + 1))
            let rowWidth = n + 1
            for i in stride(from: m - 1, through: 0, by: -1) {
                for j in stride(from: n - 1, through: 0, by: -1) {
                    if oldMid[i] == newMid[j] {
                        dp[i * rowWidth + j] = dp[(i + 1) * rowWidth + (j + 1)] + 1
                    } else {
                        dp[i * rowWidth + j] = max(dp[(i + 1) * rowWidth + j], dp[i * rowWidth + (j + 1)])
                    }
                }
            }
            var i = 0
            var j = 0
            while i < m && j < n {
                if oldMid[i] == newMid[j] {
                    appendLine(.context, oldLine: prefix + i + 1, newLine: prefix + j + 1, text: oldMid[i])
                    i += 1
                    j += 1
                } else if dp[(i + 1) * rowWidth + j] >= dp[i * rowWidth + (j + 1)] {
                    appendLine(.removed, oldLine: prefix + i + 1, newLine: nil, text: oldMid[i])
                    i += 1
                } else {
                    appendLine(.added, oldLine: nil, newLine: prefix + j + 1, text: newMid[j])
                    j += 1
                }
            }
            while i < m {
                appendLine(.removed, oldLine: prefix + i + 1, newLine: nil, text: oldMid[i])
                i += 1
            }
            while j < n {
                appendLine(.added, oldLine: nil, newLine: prefix + j + 1, text: newMid[j])
                j += 1
            }
        } else {
            // 매우 큰 변경 구간: 앞쪽 삭제 + 뒤쪽 추가로 표현한다.
            for (i, line) in oldMid.enumerated() {
                appendLine(.removed, oldLine: prefix + i + 1, newLine: nil, text: line)
            }
            for (j, line) in newMid.enumerated() {
                appendLine(.added, oldLine: nil, newLine: prefix + j + 1, text: line)
            }
        }

        let oldTailStart = oldLines.count - suffix
        let newTailStart = newLines.count - suffix
        for k in 0..<suffix {
            appendLine(.context, oldLine: oldTailStart + k + 1, newLine: newTailStart + k + 1, text: oldLines[oldTailStart + k])
        }
        return result
    }

    private static func splitLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }
}
