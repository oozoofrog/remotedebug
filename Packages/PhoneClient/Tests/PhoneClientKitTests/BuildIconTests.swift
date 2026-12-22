import Foundation
import RDModels
import Testing

@testable import PhoneClientKit

/// 빌드 목록과 아이콘 분리(docs/protocol-addenda.md F).
@MainActor
@Suite("빌드 아이콘") struct BuildIconTests {
    private func png(_ tail: UInt8) -> Data {
        Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, tail])
    }

    /// `inline`이면 이전 Mac처럼 `icon`만, 아니면 새 Mac처럼 `iconHash`만 싣는다.
    private func list(_ builds: [(id: String, icon: Data?)], inline: Bool = false) throws -> String {
        let objects = try builds.map { build -> [String: Any] in
            var object = try JSONSerialization.jsonObject(with: Data(Examples.build.utf8)) as! [String: Any]
            object["id"] = build.id
            if inline { object["icon"] = build.icon?.base64EncodedString() } else { object["iconHash"] = BuildDescriptor.computeIconHash(build.icon) }
            return object
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: ["builds": objects]), as: UTF8.self)
    }

    @Test func refreshOmitsIconsAndFetchesEachMissingIconOnce() async throws {
        let store = MemoryBuildIconStore()
        let cached = png(1), shared = png(2)
        store.save(cached, hash: BuildDescriptor.computeIconHash(cached)!)
        let h = Harness(storedHost: Harness.pairedHost, iconStore: store)
        h.serveHostInfoAndBuilds(try list([("b_cached", cached), ("b_same1", shared), ("b_same2", shared), ("b_plain", nil)]))
        h.transport.on("GET", "/v1/builds/b_same1/icon", .binary(shared, contentType: "image/png"))
        h.transport.hold("GET", "/v1/builds/b_same1/icon")

        await h.model.restore()
        // 아이콘을 받는 중이어도 새로고침은 끝나고, 보관해 둔 아이콘은 이미 있다.
        let request = try #require(h.transport.requests.first { $0.url?.path == "/v1/builds" })
        #expect(request.value(forHTTPHeaderField: "X-RD-Icons") == "none")
        #expect(h.model.builds.map(\.icon) == [cached, nil, nil, nil])
        #expect(!h.model.isRefreshing)

        h.transport.release("GET", "/v1/builds/b_same1/icon")
        await h.model.waitForBackgroundWork()
        #expect(h.model.builds.map(\.icon) == [cached, shared, shared, nil])
        #expect(store.load(hash: BuildDescriptor.computeIconHash(shared)!) == shared)
        #expect(h.transport.requests.filter { $0.url?.path.hasSuffix("/icon") == true }.count == 1)
        #expect(!h.model.hasVPNNeed)

        await h.model.refresh()
        #expect(h.model.builds.map(\.icon) == [cached, shared, shared, nil])
        await h.model.waitForBackgroundWork()
        #expect(h.transport.requests.filter { $0.url?.path.hasSuffix("/icon") == true }.count == 1)
    }

    @Test func legacyHostInlineIconsStillWorkAndAreKept() async throws {
        let store = MemoryBuildIconStore()
        let icon = png(3)
        let h = Harness(storedHost: Harness.pairedHost, iconStore: store)
        h.serveHostInfoAndBuilds(try list([("b_old", icon)], inline: true))
        await h.model.restore()
        await h.model.waitForBackgroundWork()
        #expect(h.model.builds.map(\.icon) == [icon])
        #expect(store.load(hash: BuildDescriptor.computeIconHash(icon)!) == icon)
        #expect(!h.transport.requests.contains { $0.url?.path.hasSuffix("/icon") == true })
    }

    @Test func wrongOrMissingIconNeitherFailsRefreshNorIsStored() async throws {
        let store = MemoryBuildIconStore()
        let expected = png(4), other = png(5)
        let h = Harness(storedHost: Harness.pairedHost, iconStore: store)
        h.serveHostInfoAndBuilds(try list([("b_wrong", expected), ("b_gone", png(6))]))
        h.transport.on("GET", "/v1/builds/b_wrong/icon", .binary(other, contentType: "image/png"))
        await h.model.restore()
        await h.model.waitForBackgroundWork()
        #expect(h.model.builds.count == 2 && h.model.builds.allSatisfy { $0.icon == nil })
        #expect(h.model.refreshError == nil && h.model.lastError == nil)
        #expect(store.load(hash: BuildDescriptor.computeIconHash(expected)!) == nil)
        #expect(store.load(hash: BuildDescriptor.computeIconHash(other)!) == nil)
    }

    @Test func fetchesAtMostFourAtOnceAndStopsWhenHostIsForgotten() async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        let builds = (0..<6).map { (id: "b_\($0)", icon: Optional(png(UInt8(10 + $0)))) }
        h.serveHostInfoAndBuilds(try list(builds))
        for build in builds {
            h.transport.on("GET", "/v1/builds/\(build.id)/icon", .binary(build.icon!, contentType: "image/png"))
            h.transport.hold("GET", "/v1/builds/\(build.id)/icon")
        }
        await h.model.restore()
        func waiting() -> Int { builds.reduce(0) { $0 + h.transport.waiting("GET", "/v1/builds/\($1.id)/icon") } }
        await h.waitUntil { waiting() == 4 }
        for _ in 0..<200 { await Task.yield() }
        #expect(waiting() == 4)

        await h.model.forgetHost()
        for build in builds { h.transport.release("GET", "/v1/builds/\(build.id)/icon") }
        for _ in 0..<200 { await Task.yield() }
        #expect(h.model.builds.isEmpty)
        #expect(h.transport.requests.filter { $0.url?.path.hasSuffix("/icon") == true }.count == 4)
    }

    @Test func iconlessAndFullListsDoNotShareETags() async throws {
        let transport = FakeTransport()
        let api = try #require(HostAPI(host: hostFQDN, transport: transport, client: ClientInfo(osVersion: "26.1", appVersion: "0.2.0"),
                                       cache: ConditionalResponseCache(), cacheScope: "h_test"))
        var full = Reply.json(Examples.builds), slim = Reply.json(Examples.builds)
        full.headers["ETag"] = "\"full\""
        slim.headers["ETag"] = "\"slim\""
        transport.on("GET", "/v1/builds", full, slim, .json("", status: 304), .json("", status: 304))
        _ = try await api.builds()
        _ = try await api.builds(omitInlineIcons: true)
        _ = try await api.builds()
        _ = try await api.builds(omitInlineIcons: true)
        #expect(transport.requests.map { $0.value(forHTTPHeaderField: "If-None-Match") } == [nil, nil, "\"full\"", "\"slim\""])
        #expect(transport.requests.map { $0.value(forHTTPHeaderField: "X-RD-Icons") } == [nil, "none", nil, "none"])
    }

    @Test func buildIconRejectsBadResponses() async throws {
        let transport = FakeTransport()
        let api = try #require(HostAPI(host: hostFQDN, transport: transport, client: ClientInfo(osVersion: "26.1", appVersion: "0.2.0")))
        let path = "/v1/builds/b_1/icon"
        transport.on("GET", path, .binary(png(1), contentType: "image/png"), .binary(Data("nope".utf8), contentType: "image/png"),
                     .binary(png(1) + Data(count: BuildDescriptor.maxIconBytes), contentType: "image/png"), .error("not_found", status: 404))
        #expect(try await api.buildIcon(buildID: "b_1") == png(1))
        #expect(transport.requests[0].timeoutInterval == HostAPI.Timeouts.standard.request)
        for _ in 0..<3 {
            let error = await #expect(throws: HostAPIError.self) { try await api.buildIcon(buildID: "b_1") }
            #expect(error?.code == HostAPIError.invalidResponseCode)
        }
        await #expect(throws: HostAPIError.self) { try await api.buildIcon(buildID: "../x") }
        #expect(transport.requests.count == 4)
    }

    @Test func diskStoreKeepsValidatedIconsAndRejectsBadNames() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rd-icons-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let icon = png(7), hash = BuildDescriptor.computeIconHash(icon)!
        DiskBuildIconStore(directory: dir).save(icon, hash: hash.uppercased())
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["\(hash).png"])
        // 다른 인스턴스(앱을 다시 띄운 뒤)는 파일에서 읽는다.
        #expect(DiskBuildIconStore(directory: dir).load(hash: hash) == icon)

        let store = DiskBuildIconStore(directory: dir)
        store.save(icon, hash: "../" + String(hash.dropFirst(3)))
        store.save(Data("not png".utf8), hash: BuildDescriptor.computeIconHash(Data("not png".utf8))!)
        store.save(png(8), hash: hash)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 1)
        // 깨진 파일은 없는 것으로 본다.
        try Data("broken".utf8).write(to: dir.appendingPathComponent("\(hash).png"))
        #expect(DiskBuildIconStore(directory: dir).load(hash: hash) == nil)
    }
}
