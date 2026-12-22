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

    private static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01])

    private func publishTwo(_ fixture: HostFixture) throws -> (withIcon: String, plain: String) {
        var first = try fixture.writeBuild("one")
        first.build.icon = Self.png
        return (try fixture.host.publish(first), try fixture.host.publish(try fixture.writeBuild("two")))
    }

    @Test("X-RD-Icons: none은 아이콘만 빼고, 두 모양의 ETag는 서로 맞지 않는다")
    func buildsOmitIconsOnRequest() async throws {
        let fixture = try HostFixture()
        let ids = try publishTwo(fixture)
        let hash = digest(Self.png)
        func dictionaries(_ response: HostResponse) throws -> [String: [String: Any]] {
            let object = try JSONSerialization.jsonObject(with: responseData(response)) as? [String: Any]
            let builds = try #require(object?["builds"] as? [[String: Any]])
            return Dictionary(uniqueKeysWithValues: builds.map { ($0["id"] as! String, $0) })
        }
        let full = await fixture.request("/v1/builds")
        let slim = await fixture.request("GET", "/v1/builds", headers: [("x-rd-icons", " None ")])
        for response in [full, slim] {
            #expect(response.status == 200)
            #expect(header(response, "Vary") == "X-RD-Icons")
            let builds = try dictionaries(response)
            #expect(builds[ids.withIcon]?["iconHash"] as? String == hash)
            #expect(builds[ids.plain]?.keys.contains("iconHash") == false)
            #expect(builds[ids.plain]?.keys.contains("icon") == false)
        }
        #expect(try dictionaries(full)[ids.withIcon]?["icon"] as? String == Self.png.base64EncodedString())
        #expect(try dictionaries(slim)[ids.withIcon]?.keys.contains("icon") == false)

        let fullTag = try #require(header(full, "ETag")), slimTag = try #require(header(slim, "ETag"))
        #expect(fullTag != slimTag)
        for (tag, headers, status) in [(fullTag, [], 304), (slimTag, [("x-rd-icons", "none")], 304),
                                       (slimTag, [], 200), (fullTag, [("x-rd-icons", "none")], 200)] as [(String, [(String, String)], Int)] {
            let response = await fixture.request("GET", "/v1/builds", headers: headers + [("if-none-match", tag)])
            #expect(response.status == status)
            #expect(header(response, "Vary") == "X-RD-Icons")
        }
    }

    @Test("GET /v1/builds/{id}/icon은 모든 리스너에서 바뀌지 않는 PNG를 준다")
    func buildIconRoute() async throws {
        let fixture = try HostFixture(direct: true)
        let ids = try publishTwo(fixture)
        let token = ("authorization", auth(try await fixture.enroll()))
        let path = "/v1/builds/\(ids.withIcon)/icon"
        let cacheControl = "private, max-age=31536000, immutable"
        let etag = "\"" + digest(Self.png) + "\""
        let origins: [HostOrigin] = [.tailnet(HostFixture.peer), .direct(remoteIP: "192.168.0.5"),
                                     .officialTailscale(remoteIP: "100.64.0.5", publicOrigin: "https://rd-mac-1.example.ts.net:53443")]
        for origin in origins {
            let hit = await fixture.request("GET", path, headers: [token], origin: origin)
            #expect(hit.status == 200)
            #expect(try responseData(hit) == Self.png)
            #expect(header(hit, "Content-Type") == "image/png")
            #expect(header(hit, "Cache-Control") == cacheControl)
            #expect(header(hit, "X-Content-Type-Options") == "nosniff")
            #expect(header(hit, "ETag") == etag)
            #expect(header(hit, "X-RD-Protocol") == "1")
        }
        let cached = await fixture.request("GET", path, headers: [("if-none-match", etag)])
        #expect(cached.status == 304)
        #expect(header(cached, "ETag") == etag && header(cached, "Cache-Control") == cacheControl)
        #expect(try responseData(cached).isEmpty)

        let missing = await fixture.request("/v1/builds/b_missing/icon")
        #expect(missing.status == 404)
        #expect(try errorCode(missing) == "build_not_found")
        let plain = await fixture.request("/v1/builds/\(ids.plain)/icon")
        #expect(plain.status == 404)
        #expect(try errorCode(plain) == "not_found")
        #expect(await fixture.request("POST", path).status == 405)
        let stranger = HostPeer(stableID: "n_other", nodeName: "other", loginName: "")
        #expect(await fixture.request("GET", path, origin: .tailnet(stranger)).status == 403)
    }
}
