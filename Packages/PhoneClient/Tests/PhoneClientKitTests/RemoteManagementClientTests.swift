import Foundation
import RDModels
import Testing
@testable import PhoneClientKit

@Suite("원격 검토 취소·파일·빌드·앱·프로젝트 삭제")
struct RemoteManagementClientTests {
    @Test @MainActor func withdrawsReviewDeletesResourceBuildsAppsAndProjects() async throws {
        let h = Harness(tunnel: .connected, storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds()
        h.transport.on("GET", "/v1/resources", .json("""
        {"resources":[{"id":"res_1","name":"notes.txt","size":10,"sha256":"abc","publishedAt":"2026-11-11T09:00:00Z"}]}
        """))
        h.transport.on("GET", "/v1/reviews", .json("""
        {"reviews":[{"id":"rv_1","title":"검토 1","state":"pending","revision":1,"createdAt":"2026-11-11T09:00:00Z","updatedAt":"2026-11-11T09:00:00Z","media":[]}]}
        """))
        h.transport.on("POST", "/v1/reviews/rv_1/withdraw", .json(#"{"id":"rv_1"}"#))
        h.transport.on("DELETE", "/v1/resources/res_1", .json(#"{"id":"res_1"}"#))
        h.transport.on("DELETE", "/v1/builds/b_9f3a1c2e", .json(#"{"id":"b_9f3a1c2e"}"#))
        h.transport.on("DELETE", "/v1/apps/com.example.sample", .json(#"{"bundleId":"com.example.sample","deletedBuildIds":["b_9f3a1c2e"]}"#))
        h.transport.on("GET", "/v1/projects", .json(#"{"projects":[{"id":"p_1","name":"Sample","container":"/tmp/Sample.xcodeproj"}]}"#))
        h.transport.on("DELETE", "/v1/projects/p_1", .json(#"{"id":"p_1"}"#))

        await h.model.restore()
        #expect(h.model.reviews.map(\.id) == ["rv_1"])
        #expect(h.model.resources.map(\.id) == ["res_1"])
        #expect(h.model.builds.map(\.id) == ["b_9f3a1c2e"])

        // 1) 검토 취소
        #expect(await h.model.withdrawReview("rv_1") == nil)
        #expect(h.model.reviews.isEmpty)

        // 2) Mac 공유 파일 삭제
        #expect(await h.model.deleteSharedResource("res_1") == nil)
        #expect(h.model.resources.isEmpty)

        // 3) 단일 빌드 삭제
        #expect(await h.model.deleteBuild("b_9f3a1c2e") == nil)
        #expect(h.model.builds.isEmpty)

        // 4) 앱 전체 버전 삭제
        await h.model.refresh()
        #expect(h.model.builds.count == 1)
        #expect(await h.model.deleteApp(bundleID: "com.example.sample") == nil)
        #expect(h.model.builds.isEmpty)

        // 5) 프로젝트 조회 및 별도 삭제
        #expect(await h.model.refreshRemoteProjects() == nil)
        #expect(h.model.remoteProjects.map(\.id) == ["p_1"])
        #expect(await h.model.deleteRemoteProject("p_1") == nil)
        #expect(h.model.remoteProjects.isEmpty)
    }

    @Test @MainActor func reportsUnsupportedOlderMacCleanly() async throws {
        let h = Harness(tunnel: .connected, storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds()
        h.transport.on("POST", "/v1/reviews/rv_old/withdraw", .error("not_found", status: 404))
        h.transport.on("DELETE", "/v1/resources/res_old", .error("method_not_allowed", status: 405))

        await h.model.restore()
        let reviewErr = await h.model.withdrawReview("rv_old")
        let resErr = await h.model.deleteSharedResource("res_old")
        #expect(reviewErr?.contains("최신 버전") == true)
        #expect(resErr?.contains("최신 버전") == true)
    }
}
