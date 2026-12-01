import Foundation
@testable import MacHostKit
import RDModels
import Testing

@MainActor
@Suite("콘텐츠 검증 ReviewDesk 확장 기능")
struct ReviewVerificationDeskTests {
    @Test func packsFolderWebBundleRejectsSymlinksAndKeepsRegularZipAsFile() async throws {
        let w = try ReviewDeskWorld()
        w.desk.load()
        await w.desk.activate()

        // 정적 웹 폴더 번들 + 일반 .zip + 확장자 없는 보낸 파일 승격(displayName)
        let bundleDir = w.tmp.path("site")
        try FileManager.default.createDirectory(at: bundleDir.appendingPathComponent("assets"), withIntermediateDirectories: true)
        try Data("<!doctype html><script src=\"./assets/app.js\"></script>".utf8).write(to: bundleDir.appendingPathComponent("index.html"))
        try Data("console.log('ok');".utf8).write(to: bundleDir.appendingPathComponent("assets/app.js"))

        let regularZip = try w.file("archive.zip", "PK\u{03}\u{04}dummy")
        let extensionless = try w.file("Published/Files/r_abc123", "# 제목\n내용")

        let stored = try await w.desk.register(ReviewSpec(
            title: "웹 번들과 첨부",
            media: [
                .init(path: bundleDir.path, role: .primary, label: "프로토타입 웹", id: "web"),
                .init(path: regularZip, role: .primary, label: "참고 압축", id: "zip"),
                .init(path: extensionless, role: .primary, label: "보낸 문서", id: "doc", displayName: "guide.md"),
            ],
            itemId: "WEB-1",
            sourceBot: "스위프티"
        ), project: nil)

        let mediaByID = Dictionary(uniqueKeysWithValues: stored.item.media.map { ($0.id, $0) })
        #expect(mediaByID["web"]?.kind == .webBundle && mediaByID["web"]?.entryPoint == "index.html")
        #expect(mediaByID["zip"]?.kind == .file && mediaByID["zip"]?.entryPoint == nil)
        #expect(mediaByID["doc"]?.kind == .document && mediaByID["doc"]?.name == "guide.md")

        let entryURL = try await w.desk.prepareWebBundle(for: stored, media: try #require(mediaByID["web"]))
        #expect(FileManager.default.fileExists(atPath: entryURL.path))
        #expect(entryURL.lastPathComponent == "index.html")

        // 폴더 안 심볼릭 링크는 거부한다.
        let symlinkDir = w.tmp.path("bad-site")
        try FileManager.default.createDirectory(at: symlinkDir, withIntermediateDirectories: true)
        try Data("<html></html>".utf8).write(to: symlinkDir.appendingPathComponent("index.html"))
        try FileManager.default.createSymbolicLink(atPath: symlinkDir.appendingPathComponent("secret.txt").path, withDestinationPath: extensionless)
        await #expect(throws: ReviewDeskFailure.self) {
            try await w.desk.register(ReviewSpec(title: "심볼릭 링크", media: [.init(path: symlinkDir.path)]), project: nil)
        }
    }

    @Test func retainsOneFullAndFiveTextRevisionsAcrossSixRevisions() async throws {
        let w = try ReviewDeskWorld()
        w.desk.load()
        await w.desk.activate()

        for rev in 1...6 {
            let docPath = try w.file("rev\(rev)/notes.md", "# Rev \(rev)\nline")
            let binPath = try w.file("rev\(rev)/clip.mp4", "video-\(rev)")
            _ = try await w.desk.register(ReviewSpec(
                title: "SE-REV r\(rev)",
                media: [
                    .init(path: docPath, id: "notes"),
                    .init(path: binPath, id: "clip"),
                ],
                itemId: "SE-REV",
                sourceBot: "스위프티"
            ), project: nil)
        }

        let stored = try #require(w.desk.reviews.first)
        #expect(stored.item.revision == 6)
        #expect(stored.item.revisions.map(\.revision) == [5, 4, 3, 2, 1])
        let snap5 = try #require(stored.item.revisionSnapshot(5))
        let snap4 = try #require(stored.item.revisionSnapshot(4))
        let snap1 = try #require(stored.item.revisionSnapshot(1))
        #expect(Set(snap5.availableMediaIds) == ["notes", "clip"], "직전 수정본(n-1)은 전체 미디어를 보관한다")
        #expect(snap4.availableMediaIds == ["notes"], "그 이전 수정본(n-2..n-5)은 텍스트 diff 가능한 첨부만 보관한다")
        #expect(snap1.availableMediaIds == ["notes"])
        #expect(FileManager.default.fileExists(atPath: w.desk.mediaURL(for: stored, media: try #require(snap5.media.first { $0.id == "clip" }), revision: 5).path))
        #expect(!FileManager.default.fileExists(atPath: w.desk.mediaURL(for: stored, media: try #require(snap4.media.first { $0.id == "clip" }), revision: 4).path))
        #expect(FileManager.default.fileExists(atPath: w.desk.mediaURL(for: stored, media: try #require(snap1.media.first { $0.id == "notes" }), revision: 1).path))
    }

    @Test func macApproveGatingReviseRulesIdempotentDecisionAndDraftConflict() async throws {
        let w = try ReviewDeskWorld()
        let decisionPath = w.tmp.path("bot/decision.json").path
        w.desk.load()
        await w.desk.activate()

        let docPath = try w.file("copy.md", "첫 줄\n둘째 줄")
        let stored = try await w.desk.register(ReviewSpec(
            title: "검증 게이팅",
            media: [.init(path: docPath, id: "doc")],
            itemId: "GATE-1",
            sourceBot: "스위프티",
            callbackUrl: "http://127.0.0.1:49999/hook",
            callbackToken: "tok",
            decisionFile: decisionPath,
            checklist: [
                .init(id: "chk_1", title: "브랜드 톤 확인", required: true),
            ],
            optionGroups: [
                .init(id: "grp_1", title: "카피 후보", required: true, maxSelections: 1, options: [
                    .init(id: "a", label: "안 A"),
                    .init(id: "b", label: "안 B"),
                ]),
            ]
        ), project: nil)

        // 1. 필수 체크·후보 없이 승인하면 verification_incomplete로 막힌다.
        do {
            _ = try await w.desk.decideLocally(id: stored.id, request: ReviewDecisionRequest(
                decision: .approve, revision: 1, decisionId: "D-BLOCK", via: .mac
            ))
            Issue.record("필수 검증 없이 승인되면 안 됩니다")
        } catch {
            #expect(error.code == "verification_incomplete")
        }

        // 2. 초안 저장 후, 낡은 baseVersion으로 저장하면 draft_conflict가 난다.
        let savedDraft = try await w.desk.saveDraftLocally(id: stored.id, request: ReviewDraftRequest(
            revision: 1,
            baseVersion: 0,
            note: "중간 검토",
            checklist: [.init(id: "chk_1", state: .passed)],
            annotations: [.init(id: "a1", mediaId: "doc", anchor: .line(2), body: "어미 수정", createdAt: RDTimestamp.string(w.clock.now), authorDevice: "Mac", revision: 1)],
            mediaDecisions: [.init(mediaId: "doc", verdict: .approve)],
            selections: ["grp_1": ["a"]]
        ))
        #expect(savedDraft.item.draft?.version == 1)
        do {
            _ = try await w.desk.saveDraftLocally(id: stored.id, request: ReviewDraftRequest(
                revision: 1, baseVersion: 0, note: "충돌"
            ))
            Issue.record("낡은 baseVersion은 draft_conflict여야 합니다")
        } catch {
            #expect(error.code == "draft_conflict")
        }

        // 3. receiveDraft는 더 낮은 버전을 무시하고 높은 버전만 반영한다.
        w.desk.receiveDraft(ReviewDraftUpdatedEvent(
            reviewId: stored.id,
            draft: ReviewDraft(revision: 1, version: 1, updatedAt: RDTimestamp.string(w.clock.now), updatedBy: "stale", note: "old"),
            deviceId: "d1", deviceName: "iPhone", nodeName: "n1"
        ))
        #expect(w.desk.find(stored.id)?.item.draft?.note == "중간 검토")

        // 4. 코멘트만 있고 note가 비어도 수정 요청 가능 & 또는 조건 충족 시 승인 가능. 여기서는 승인 + 결정 파일/웹훅 idempotency 확인.
        let decided = try await w.desk.decideLocally(id: stored.id, request: ReviewDecisionRequest(
            decision: .approve, note: "", revision: 1, decisionId: "D-OK", via: .mac
        ))
        await w.desk.waitForDeliveries()
        #expect(decided.item.state == .approved)
        #expect(decided.item.draft == nil)
        #expect(w.webhook.sent.count == 1)

        // 같은 decisionId로 다시 호출해도 웹훅을 중복 발송하지 않는다.
        _ = try await w.desk.decideLocally(id: stored.id, request: ReviewDecisionRequest(
            decision: .approve, note: "", revision: 1, decisionId: "D-OK", via: .mac
        ))
        await w.desk.waitForDeliveries()
        #expect(w.webhook.sent.count == 1)

        let body = try JSONDecoder().decode(ReviewDecisionDocument.self, from: try Data(contentsOf: URL(fileURLWithPath: decisionPath)))
        #expect(body.via == .mac && body.selections == ["grp_1": ["a"]] && body.annotations?.first?.anchor == .line(2))
    }
}
