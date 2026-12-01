import Foundation
import Testing
@testable import RDModels

@Suite struct ReviewDiffTests {
    @Test func computesContextAddedAndRemovedLines() {
        let old = "첫 줄\n둘째 줄\n셋째 줄\n넷째 줄"
        let new = "첫 줄\n고친 둘째 줄\n셋째 줄\n추가된 줄\n넷째 줄"
        let lines = ReviewDiff.diff(old: old, new: new)
        #expect(lines.contains { $0.kind == .removed && $0.oldLine == 2 && $0.text == "둘째 줄" })
        #expect(lines.contains { $0.kind == .added && $0.newLine == 2 && $0.text == "고친 둘째 줄" })
        #expect(lines.contains { $0.kind == .added && $0.newLine == 4 && $0.text == "추가된 줄" })
        #expect(lines.contains { $0.kind == .context && $0.oldLine == 4 && $0.newLine == 5 && $0.text == "넷째 줄" })
    }

    @Test func handlesLargeFallbackWithoutCrashing() {
        let old = (1...20).map { "old \($0)" }.joined(separator: "\n")
        let new = (1...20).map { "new \($0)" }.joined(separator: "\n")
        let lines = ReviewDiff.diff(old: old, new: new, maxMatrixCells: 10)
        #expect(lines.filter { $0.kind == .removed }.count == 20)
        #expect(lines.filter { $0.kind == .added }.count == 20)
    }
}
