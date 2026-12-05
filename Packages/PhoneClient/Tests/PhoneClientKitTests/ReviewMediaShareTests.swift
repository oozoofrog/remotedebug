import CryptoKit
import Foundation
import RDModels
import Testing

@testable import PhoneClientKit

@MainActor
@Suite("검토 리소스 공유 및 내보내기")
struct ReviewMediaShareTests {
    private func tempDir(_ name: String) throws -> URL {
        let base = ProcessInfo.processInfo.environment["RD_TEST_TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("rd-share-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func jsonString(_ value: some Encodable) throws -> String {
        String(decoding: try RDJSON.encoder().encode(value), as: UTF8.self)
    }

    @Test func sanitizesTraversalAndPreservesHumanReadableNames() {
        let traversal = ReviewMedia(
            id: "m1",
            kind: .video,
            role: .primary,
            name: "../../etc/passwd:evil\nclip.mp4",
            contentType: "video/mp4",
            size: 10,
            sha256: String(repeating: "a", count: 64)
        )
        let sanitizedTraversal = ReviewMediaExport.sanitizedFileName(for: traversal)
        #expect(!sanitizedTraversal.contains("/"))
        #expect(!sanitizedTraversal.contains("\\"))
        #expect(!sanitizedTraversal.contains(":"))
        #expect(!sanitizedTraversal.contains(".."))
        #expect(sanitizedTraversal.hasSuffix(".mp4"))

        let missingExt = ReviewMedia(
            id: "m2",
            kind: .image,
            role: .primary,
            name: "...only-dots",
            contentType: "image/png",
            size: 10,
            sha256: String(repeating: "b", count: 64),
            label: "화면 시안"
        )
        let resolvedMissingExt = ReviewMediaExport.sanitizedFileName(for: missingExt)
        #expect(resolvedMissingExt == "only-dots.png")

        let koreanLong = ReviewMedia(
            id: "m3",
            kind: .video,
            role: .primary,
            name: String(repeating: "가", count: 80) + ".mp4",
            contentType: "video/mp4",
            size: 10,
            sha256: String(repeating: "c", count: 64)
        )
        let clamped = ReviewMediaExport.sanitizedFileName(for: koreanLong)
        #expect(clamped.hasSuffix(".mp4"))
        #expect(clamped.utf8.count <= 180)
        #expect(ResourceDescriptor.isValidName(clamped))
    }

    @Test func deduplicatesCaseInsensitivelyWithinBatch() {
        var used = Set<String>()
        #expect(ReviewMediaExport.deduplicatedFileName("Clip.mp4", used: &used) == "Clip.mp4")
        #expect(ReviewMediaExport.deduplicatedFileName("clip.mp4", used: &used) == "clip (2).mp4")
        #expect(ReviewMediaExport.deduplicatedFileName("CLIP.MP4", used: &used) == "CLIP (3).mp4")
    }

    @Test func saveCopyIsIdempotentForSameContentAndNonDestructiveForDifferentContent() throws {
        let dir = try tempDir("save-copy")
        defer { try? FileManager.default.removeItem(at: dir) }

        let docs = dir.appendingPathComponent("docs", isDirectory: true)
        let index = dir.appendingPathComponent("received.json")
        let store = ReceivedFileStore(directory: docs, indexURL: index)

        let src1 = dir.appendingPathComponent("a.bin")
        let data1 = Data("first-video-payload".utf8)
        let sha1 = sha256Hex(data1)
        try data1.write(to: src1)

        let saved1 = try store.saveCopy(from: src1, preferredName: "cheetah-v1.mp4", sha256: sha1)
        #expect(saved1.name == "cheetah-v1.mp4")
        #expect(saved1.sha256 == sha1)

        // Remove source cache file; Documents copy remains independent.
        try FileManager.default.removeItem(at: src1)
        #expect(try Data(contentsOf: saved1.url) == data1)

        // Same content reuses existing file cleanly without duplicating.
        let src1Again = dir.appendingPathComponent("a-again.bin")
        try data1.write(to: src1Again)
        let saved1Again = try store.saveCopy(from: src1Again, preferredName: "cheetah-v1.mp4", sha256: sha1)
        #expect(saved1Again.name == "cheetah-v1.mp4")
        #expect(store.list().count == 1)

        // Different content with the same preferred filename gets `-2` suffix instead of overwriting.
        let src2 = dir.appendingPathComponent("b.bin")
        let data2 = Data("second-different-payload".utf8)
        let sha2 = sha256Hex(data2)
        try data2.write(to: src2)
        let saved2 = try store.saveCopy(from: src2, preferredName: "cheetah-v1.mp4", sha256: sha2)
        #expect(saved2.name == "cheetah-v1-2.mp4")
        #expect(try Data(contentsOf: saved2.url) == data2)
        #expect(store.list().count == 2)
    }

    @Test func preparesSingleAndBatchShareURLsSavesToFilesAndPrunesStaleShareDirs() async throws {
        let h = Harness(tunnel: .connected, storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds()

        let dataA = Data("video-a-bytes".utf8)
        let dataB = Data("image-b-bytes".utf8)
        let shaA = sha256Hex(dataA)
        let shaB = sha256Hex(dataB)

        let mediaA = ReviewMedia(
            id: "cand-a",
            kind: .video,
            role: .primary,
            name: "runny-cheetah-v1.mp4",
            contentType: "video/mp4",
            size: Int64(dataA.count),
            sha256: shaA,
            label: "후보 A"
        )
        let mediaB = ReviewMedia(
            id: "cand-b",
            kind: .image,
            role: .primary,
            name: "runny-cheetah-v1.mp4",
            contentType: "image/png",
            size: Int64(dataB.count),
            sha256: shaB,
            label: "후보 B"
        )
        let item = ReviewItem(
            id: "rv_sharetest01",
            title: "공유 테스트",
            revision: 1,
            state: .pending,
            createdAt: RDTimestamp.string(t0),
            updatedAt: RDTimestamp.string(t0),
            media: [mediaA, mediaB]
        )

        h.transport.set("GET", "/v1/reviews", .json(try jsonString(["reviews": [item]])))
        h.transport.on("GET", "/v1/reviews/\(item.id)/media/\(mediaA.id)", Reply.binary(dataA, contentType: "video/mp4"))
        h.transport.on("GET", "/v1/reviews/\(item.id)/media/\(mediaB.id)", Reply.binary(dataB, contentType: "image/png"))

        await h.model.restore()
        await h.model.refreshReviews()

        // Before download, no staged share URL exists.
        #expect(h.model.stagedReviewShareURL(for: item, media: mediaA) == nil)

        // Single share downloads and stages under human-readable name.
        let singleResult = await h.model.prepareReviewMediaForShare(item, mediaA)
        guard case .success(let shareURL) = singleResult else {
            Issue.record("Expected single share success, got \(singleResult)")
            return
        }
        #expect(shareURL.lastPathComponent == "runny-cheetah-v1.mp4")
        #expect(try Data(contentsOf: shareURL) == dataA)

        // Batch share handles duplicate names cleanly and reports progress.
        var progressEvents: [(Int, Int)] = []
        let batch = await h.model.prepareReviewResourcesForShare(item, mediaList: [mediaA, mediaB]) { done, total in
            progressEvents.append((done, total))
        }
        #expect(batch.failed.isEmpty)
        #expect(batch.urls.map(\.lastPathComponent) == ["runny-cheetah-v1.mp4", "runny-cheetah-v1 (2).mp4"])
        #expect(progressEvents.map { "\($0.0)/\($0.1)" } == ["0/2", "1/2", "2/2"])

        // Save to Files creates an independent copy in Documents / receivedFiles.
        let saveResult = await h.model.saveReviewMediaToFiles(item, mediaA)
        guard case .success(let receivedFile) = saveResult else {
            Issue.record("Expected save to files success, got \(saveResult)")
            return
        }
        #expect(receivedFile.name == "runny-cheetah-v1.mp4")
        #expect(h.model.receivedFiles.contains { $0.name == "runny-cheetah-v1.mp4" })

        // Refresh while review still exists keeps staged share URL intact (not deleted by pruneReviewCache).
        await h.model.refreshReviews()
        #expect(FileManager.default.fileExists(atPath: shareURL.path))

        // Advance clock > 7 days and mark review approved; pruneReviewCache cleans share folder while Documents copy stays.
        var closedItem = item
        closedItem.state = .approved
        h.transport.set("GET", "/v1/reviews", .json(try jsonString(["reviews": [closedItem]])))
        h.clock.advance(by: 8 * 24 * 3600)
        await h.model.refreshReviews()
        #expect(!FileManager.default.fileExists(atPath: shareURL.path))
        #expect(FileManager.default.fileExists(atPath: receivedFile.url.path))
    }
}
