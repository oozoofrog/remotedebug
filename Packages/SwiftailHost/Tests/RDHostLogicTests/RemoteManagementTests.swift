import Foundation
import RDModels
import Synchronization
import Testing
@testable import RDHostLogic

@Suite("원격 취소·삭제 API")
struct RemoteManagementTests {
    final class FakeHandler: RemoteManagementHandler, @unchecked Sendable {
        let state = Mutex<(projects: [RemoteProjectSummary], deletedProjects: [String], withdrawnReviews: [String])>(
            ([RemoteProjectSummary(id: "p_1", name: "DemoApp", container: "/tmp/DemoApp.xcodeproj")], [], [])
        )

        func withdrawReview(id: String) async -> RemoteManagementResult {
            state.withLock { $0.withdrawnReviews.append(id) }
            return id == "rv_1" ? .ok : .notFound
        }
        func deleteResource(id: String) async -> RemoteManagementResult { id == "res_1" ? .ok : .notFound }
        func deleteBuild(id: String) async -> RemoteManagementResult { id == "b_1" ? .ok : .notFound }
        func deleteApp(bundleID: String) async -> RemoteAppDeleteResult {
            bundleID == "com.example.app" ? .deleted(["b_1", "b_2"]) : .notFound
        }
        func listProjects() async -> [RemoteProjectSummary] {
            state.withLock { $0.projects }
        }
        func deleteProject(id: String) async -> RemoteManagementResult {
            state.withLock { value in
                guard let idx = value.projects.firstIndex(where: { $0.id == id }) else { return .notFound }
                value.projects.remove(at: idx)
                value.deletedProjects.append(id)
                return .ok
            }
        }
    }

    @Test("단독 모드에서 검토 취소·파일 삭제·빌드 삭제·앱 전체 버전 삭제를 처리한다")
    func standaloneWithdrawAndDeletes() async throws {
        let fixture = try HostFixture()

        // 빌드 3개 게시: 같은 앱 2버전 + 다른 앱 1버전
        var b1 = try fixture.writeBuild("ipa-v1")
        b1.build.bundleId = "com.example.alpha"
        b1.build.buildNumber = "1"
        var b2 = try fixture.writeBuild("ipa-v2")
        b2.build.bundleId = "com.example.alpha"
        b2.build.buildNumber = "2"
        var b3 = try fixture.writeBuild("ipa-other")
        b3.build.bundleId = "com.example.beta"
        b3.build.buildNumber = "1"
        let id1 = try fixture.host.publish(b1)
        let id2 = try fixture.host.publish(b2)
        let id3 = try fixture.host.publish(b3)

        // 단일 빌드 삭제: id1만 사라지고 id2, id3 유지
        let delBuild = await fixture.request("DELETE", "/v1/builds/\(id1)")
        #expect(delBuild.status == 200)
        let afterSingle: BuildsResponse = try decode(await fixture.request("/v1/builds"))
        #expect(Set(afterSingle.builds.map(\.id)) == Set([id2, id3]))

        // 앱 전체 버전 삭제: com.example.alpha의 남은 버전 삭제, com.example.beta 유지
        let delApp = await fixture.request("DELETE", "/v1/apps/com.example.alpha")
        #expect(delApp.status == 200)
        let delAppBody: DeleteAppResponse = try decode(delApp)
        #expect(delAppBody.bundleId == "com.example.alpha" && delAppBody.deletedBuildIds == [id2])
        let afterApp: BuildsResponse = try decode(await fixture.request("/v1/builds"))
        #expect(afterApp.builds.map(\.id) == [id3])

        // 공유 링크 게시 후 삭제
        let linkReq = ResourcePublishRequest(
            resource: ResourceDescriptor(id: "", name: "Docs", size: 0, sha256: "", publishedAt: fixture.clock.now(), link: "https://example.com"),
            path: ""
        )
        let resID = try fixture.host.publishResource(linkReq)
        let delRes = await fixture.request("DELETE", "/v1/resources/\(resID)")
        #expect(delRes.status == 200)
        let afterRes: ResourcesResponse = try decode(await fixture.request("/v1/resources"))
        #expect(afterRes.resources.isEmpty)

        // 검토 게시 후 취소(철회)
        let now = hostTimestamp(fixture.clock.now())
        let reviewItem = ReviewItem(
            id: "rv_0123456789ab",
            title: "테스트 검토",
            summary: nil,
            reviewUrl: "https://example.com/review",
            revision: 1,
            state: .pending,
            createdAt: now,
            updatedAt: now
        )
        _ = try fixture.host.publishReview(ReviewPublishRequest(item: reviewItem, mediaPaths: [:]))
        let withdrawResp = await fixture.request("POST", "/v1/reviews/rv_0123456789ab/withdraw")
        #expect(withdrawResp.status == 200)
        #expect(fixture.host.reviewItems().isEmpty)
        let withdrawAgain = await fixture.request("POST", "/v1/reviews/rv_0123456789ab/withdraw")
        #expect(try withdrawAgain.status == 404 && errorCode(withdrawAgain) == "review_not_found")
    }

    @Test("핸들러 연결 시 프로젝트 조회·삭제와 미허용 기기 차단이 동작한다")
    func handlerProjectsAndAuth() async throws {
        let fixture = try HostFixture()
        let handler = FakeHandler()
        fixture.host.setRemoteManagementHandler(handler)

        // 프로젝트 조회
        let listResp = await fixture.request("GET", "/v1/projects")
        #expect(listResp.status == 200)
        let list: RemoteProjectsResponse = try decode(listResp)
        #expect(list.projects.map(\.id) == ["p_1"])

        // 프로젝트 삭제
        let delResp = await fixture.request("DELETE", "/v1/projects/p_1")
        #expect(delResp.status == 200)
        let missingResp = await fixture.request("DELETE", "/v1/projects/p_1")
        #expect(try missingResp.status == 404 && errorCode(missingResp) == "project_not_found")

        // 허용 목록에 없는 기기는 차단
        let stranger = HostPeer(stableID: "n_stranger", nodeName: "stranger", loginName: "other@example.com")
        let denied = await fixture.request("DELETE", "/v1/projects/p_1", origin: .tailnet(stranger))
        #expect(try denied.status == 403 && errorCode(denied) == "not_paired")
    }
}
