import Foundation
import Network
import RDModels
import Synchronization
import Testing

@testable import PhoneClientKit

@Suite("HostAPI 조건부 ETag 캐시")
struct ConditionalCacheTests {
    @Test func storesETagReusesBodyOn304AndRefreshesOnChange() async throws {
        let transport = FakeTransport()
        let cache = ConditionalResponseCache()
        let api = HostAPI(
            host: hostFQDN, transport: transport,
            client: ClientInfo(osVersion: "26.1", appVersion: "0.2.0"),
            cache: cache, cacheScope: "h_test")!

        var first = Reply.json(Examples.builds)
        first.headers["ETag"] = "\"etag-v1\""
        let notModified = Reply.json("", status: 304)
        var changed = Reply.json(Examples.emptyBuilds)
        changed.headers["ETag"] = "\"etag-v2\""
        transport.on("GET", "/v1/builds", first, notModified, changed)

        let b1 = try await api.builds()
        #expect(b1.map(\.id) == ["b_9f3a1c2e"])
        #expect(transport.requests[0].value(forHTTPHeaderField: "If-None-Match") == nil)

        let b2 = try await api.builds()
        #expect(b2.map(\.id) == ["b_9f3a1c2e"])
        #expect(transport.requests[1].value(forHTTPHeaderField: "If-None-Match") == "\"etag-v1\"")

        let b3 = try await api.builds()
        #expect(b3.isEmpty)
        #expect(transport.requests[2].value(forHTTPHeaderField: "If-None-Match") == "\"etag-v1\"")

        cache.clear()
        var fourth = Reply.json(Examples.builds)
        fourth.headers["ETag"] = "\"etag-v3\""
        transport.on("GET", "/v1/builds", fourth)
        _ = try await api.builds()
        #expect(transport.requests[3].value(forHTTPHeaderField: "If-None-Match") == nil)
    }

    @Test func retriesWithoutIfNoneMatchIf304ArrivesAfterCacheClear() async throws {
        let transport = FakeTransport()
        let cache = ConditionalResponseCache()
        let api = HostAPI(
            host: hostFQDN, transport: transport,
            client: ClientInfo(osVersion: "26.1", appVersion: "0.2.0"),
            cache: cache, cacheScope: "h_test")!
        cache.store(etag: "\"stale\"", data: Data(Examples.emptyBuilds.utf8), for: "h_test|/v1/builds")
        cache.clear()
        let fresh = Reply.json(Examples.builds)
        transport.on("GET", "/v1/builds", fresh)
        #expect(try await api.builds().map(\.id) == ["b_9f3a1c2e"])
    }

    @Test func urlSessionTransportReturnsHTTP304CleanlyOverLoopback() async throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        let receivedIfNoneMatch = Mutex<[String?]>([])
        let readyPort = Mutex<UInt16?>(nil)
        let requestCount = Mutex(0)
        listener.newConnectionHandler = { conn in
            conn.start(queue: .global())
            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let raw = String(decoding: data ?? Data(), as: UTF8.self)
                let header = raw.split(separator: "\r\n")
                    .first { $0.lowercased().hasPrefix("if-none-match:") }
                    .map { $0.dropFirst("if-none-match:".count).trimmingCharacters(in: .whitespaces) }
                receivedIfNoneMatch.withLock { $0.append(header) }
                let idx = requestCount.withLock { let v = $0; $0 += 1; return v }
                let body = Examples.builds
                let response: String
                if idx == 0 {
                    response = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nETag: W/\"abc\"\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                } else {
                    response = "HTTP/1.1 304 Not Modified\r\nETag: W/\"abc\"\r\nX-RD-Protocol: 1\r\nConnection: close\r\n\r\n"
                }
                conn.send(content: Data(response.utf8), completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        listener.stateUpdateHandler = { state in
            if case .ready = state {
                readyPort.withLock { $0 = listener.port?.rawValue }
            }
        }
        listener.start(queue: .global())
        defer { listener.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        while readyPort.withLock({ $0 }) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let port = try #require(readyPort.withLock { $0 })
        let transport = URLSessionTransport(maximumTimeout: 10)
        var req1 = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/v1/builds")))
        req1.httpMethod = "GET"
        let (d1, r1) = try await transport.send(req1)
        #expect(r1.statusCode == 200)
        #expect(r1.value(forHTTPHeaderField: "ETag") == "W/\"abc\"")
        #expect(!d1.isEmpty)

        var req2 = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/v1/builds")))
        req2.httpMethod = "GET"
        req2.setValue("W/\"abc\"", forHTTPHeaderField: "If-None-Match")
        let (d2, r2) = try await transport.send(req2)
        #expect(r2.statusCode == 304)
        #expect(d2.isEmpty)
        #expect(receivedIfNoneMatch.withLock { $0 } == [nil, "W/\"abc\""])
    }
}
