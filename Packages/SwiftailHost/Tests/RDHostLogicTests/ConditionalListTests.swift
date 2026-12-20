import Foundation
import RDModels
import Testing
@testable import RDHostLogic

@Suite("목록 조건부 응답(ETag / 304)")
struct ConditionalListTests {
    @Test("builds, resources, reviews는 ETag와 약한 If-None-Match로 304를 돌려준다")
    func conditionalListsReturn304AndInvalidateOnMutation() async throws {
        let fixture = try HostFixture()
        let firstBuild = try fixture.writeBuild()
        _ = try fixture.host.publish(firstBuild)
        _ = try fixture.host.publishResource(json: Data(#"{"name":"one","link":"sample:one"}"#.utf8))

        for path in ["/v1/builds", "/v1/resources", "/v1/reviews"] {
            let initial = await fixture.request(path)
            #expect(initial.status == 200)
            #expect(header(initial, "X-RD-Protocol") == "1")
            let etag = try #require(header(initial, "ETag"))
            #expect(etag.hasPrefix("\"") && etag.hasSuffix("\""))

            let hit = await fixture.request("GET", path, headers: [("if-none-match", etag)])
            #expect(hit.status == 304)
            #expect(header(hit, "X-RD-Protocol") == "1")
            #expect(header(hit, "ETag") == etag)
            if case .none = hit.body {} else { Issue.record("\(path) 304 response must have empty body") }

            let weakHit = await fixture.request("GET", path, headers: [("if-none-match", "W/" + etag)])
            #expect(weakHit.status == 304)
        }

        let oldResourceTag = try #require(header(await fixture.request("/v1/resources"), "ETag"))
        _ = try fixture.host.publishResource(json: Data(#"{"name":"two","link":"sample:two"}"#.utf8))
        let updated = await fixture.request("GET", "/v1/resources", headers: [("if-none-match", oldResourceTag)])
        #expect(updated.status == 200)
        #expect(header(updated, "ETag") != oldResourceTag)
    }
}
