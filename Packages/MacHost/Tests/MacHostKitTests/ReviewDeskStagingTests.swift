import CryptoKit
import Foundation
import RDModels
import Testing
@testable import MacHostKit

/// 미디어 사본을 메인 액터 밖에서 만든다. 외부 볼륨의 권한 창이나 큰 동영상 복사가 다른 명령(`rd status`, `rd reviews`, 화면)을 막지 않는다.
@MainActor
@Suite("검토 미디어 사본", .serialized)
struct ReviewDeskStagingTests {
    /// 사본 만들기를 붙잡아 두는 문. 붙잡힌 스레드가 메인 스레드였는지 적는다.
    final class StageGate: @unchecked Sendable {
        private let lock = NSLock()
        private let opened = DispatchSemaphore(value: 0)
        private var _entries = 0
        private var _ranOnMain = false
        var entries: Int { lock.withLock { _entries } }
        var ranOnMain: Bool { lock.withLock { _ranOnMain } }

        func enter() {
            lock.withLock { _entries += 1; _ranOnMain = _ranOnMain || Thread.isMainThread }
            opened.wait()
        }

        func open(_ count: Int = 1) { for _ in 0..<count { opened.signal() } }
    }

    func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    }

    func spec(_ w: ReviewDeskWorld, itemId: String, content: String) throws -> ReviewSpec {
        ReviewSpec(title: "제목 \(itemId)", media: [
            .init(path: try w.file("\(itemId)-\(content).mp4", content), role: .primary, label: "본편", id: "main"),
            .init(path: try w.file("\(itemId)-\(content).png", content), role: .thumbnail, label: "썸네일"),
        ], itemId: itemId, sourceBot: "스위프티")
    }

    func leftoverWork(_ w: ReviewDeskWorld) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: w.paths.workDir.path)) ?? []).filter { $0.hasPrefix("review-") }
    }

    @Test(.timeLimit(.minutes(1)))
    func stagingRunsOffTheMainActorAndReadsStayResponsive() async throws {
        let w = try ReviewDeskWorld()
        w.desk.load()
        let first = try await w.desk.register(try spec(w, itemId: "A", content: "a"), project: nil)
        let gate = StageGate()
        w.desk.stager = { entries, work throws(ReviewDeskFailure) in
            gate.enter()
            return try ReviewDesk.stage(entries, into: work)
        }
        let pending = Task { try await w.desk.register(try spec(w, itemId: "B", content: "b"), project: nil) }
        // 메인 액터가 막혀 있으면 이 기다림부터 돌지 못한다.
        try await waitUntil { gate.entries == 1 }
        #expect(gate.entries == 1)
        #expect(!gate.ranOnMain, "사본을 메인 스레드에서 만들었다")
        #expect(w.desk.find(first.id) != nil)
        #expect(w.desk.list(filter: "all", bot: "").map(\.id) == [first.id])
        gate.open()
        let second = try await pending.value
        #expect(second.item.itemId == "B")
        #expect(w.desk.reviews.map(\.item.itemId) == ["B", "A"])
        #expect(leftoverWork(w).isEmpty)
    }

    @Test func failedCopyLeavesNoPartialFiles() async throws {
        let w = try ReviewDeskWorld()
        w.desk.load()
        var missing = try spec(w, itemId: "C", content: "c")
        missing.media[1].path = w.tmp.path("bot/없는파일.png").path
        await #expect(throws: ReviewDeskFailure.self) { try await w.desk.register(missing, project: nil) }
        // 사본 하나를 만든 뒤 실패해도 작업 폴더째 지운다.
        w.desk.stager = { entries, work throws(ReviewDeskFailure) in
            _ = try ReviewDesk.stage(Array(entries.prefix(1)), into: work)
            throw ReviewDeskFailure("복사 중단")
        }
        await #expect(throws: ReviewDeskFailure("복사 중단")) { try await w.desk.register(try spec(w, itemId: "C", content: "c"), project: nil) }
        #expect(w.desk.reviews.isEmpty)
        #expect(leftoverWork(w).isEmpty)
        let id = ReviewRules.makeID(sourceBot: "스위프티", itemId: "C")
        #expect(!FileManager.default.fileExists(atPath: w.paths.reviewsDir.appendingPathComponent(id).path))
        #expect(w.core.coreReviews.isEmpty)
    }

    /// 같은 항목의 두 등록은 차례로 처리된다. 수정본 번호가 겹치지 않고, 저장된 사본이 마지막 등록의 해시와 맞는다.
    @Test(.timeLimit(.minutes(1)))
    func concurrentRegistrationsOfOneItemRunInOrder() async throws {
        let w = try ReviewDeskWorld()
        w.desk.load()
        await w.desk.activate()
        let gate = StageGate()
        w.desk.stager = { entries, work throws(ReviewDeskFailure) in
            gate.enter()
            return try ReviewDesk.stage(entries, into: work)
        }
        let one = try spec(w, itemId: "SE-0010", content: "first")
        let two = try spec(w, itemId: "SE-0010", content: "second")
        let first = Task { try await w.desk.register(one, project: nil) }
        try await waitUntil { gate.entries == 1 }
        let second = Task { try await w.desk.register(two, project: nil) }
        // 둘째 등록은 첫째가 끝날 때까지 사본을 만들지 않는다.
        try await Task.sleep(for: .milliseconds(100))
        #expect(gate.entries == 1)
        gate.open(2)
        let a = try await first.value
        let b = try await second.value
        #expect(a.item.revision == 1 && b.item.revision == 2)
        let stored = try #require(w.desk.find("SE-0010"))
        #expect(stored.item.revision == 2)
        let main = try #require(stored.item.media.first { $0.id == "main" })
        let path = w.paths.reviewsDir.appendingPathComponent(stored.id).appendingPathComponent("main.mp4")
        let digest = SHA256.hash(data: try Data(contentsOf: path)).map { String(format: "%02x", $0) }.joined()
        #expect(digest == main.sha256)
        #expect(try String(contentsOf: path, encoding: .utf8) == "second")
        #expect(leftoverWork(w).isEmpty)
    }
}
