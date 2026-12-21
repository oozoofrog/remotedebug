import Foundation
import RDHostLogic
import Testing
import zlib

@testable import SwiftailHostServer

@Suite("HTTP gzip 압축과 헤더·첫 조각 병합", .serialized, .timeLimit(.minutes(2)))
struct HTTPCompressionAndCoalescingTests {
    @Test func acceptsGzipParsing() {
        #expect(ResponseCompression.acceptsGzip("gzip, deflate, br"))
        #expect(ResponseCompression.acceptsGzip("br;q=1.0, gzip;q=0.5"))
        #expect(ResponseCompression.acceptsGzip("x-gzip"))
        #expect(ResponseCompression.acceptsGzip("*"))
        #expect(!ResponseCompression.acceptsGzip(nil))
        #expect(!ResponseCompression.acceptsGzip("deflate, br"))
        #expect(!ResponseCompression.acceptsGzip("gzip;q=0"))
        #expect(!ResponseCompression.acceptsGzip("*, gzip;q=0"))
    }

    @Test func compressesEligibleJSONWithWeakETagAndDecompressesIntact() async throws {
        let original = String(repeating: #"{"id":"b_1","name":"RemoteDebug","notes":"relay-perf"}"#, count: 80)
        let rawBytes = Array(original.utf8)
        let server = try await startPlain(ClosureHandler { _ in
            HostResponse(
                status: 200,
                headers: [("Content-Type", "application/json"), ("ETag", "\"abc123\"")],
                body: .bytes(rawBytes))
        })
        defer { server.close() }

        let client = try await RawClient(port: server.port)
        await client.send("GET /v1/builds HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip\r\n\r\n")
        let compressed = try #require(await client.response())
        #expect(compressed.status == 200)
        #expect(compressed.headers["content-encoding"] == "gzip")
        #expect(compressed.headers["vary"] == "Accept-Encoding")
        #expect(compressed.headers["etag"] == "W/\"abc123\"")
        #expect(compressed.body.count < rawBytes.count / 5)
        #expect(try Self.gunzip(compressed.body) == rawBytes)

        await client.send("GET /v1/builds HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip;q=0\r\n\r\n")
        let plain = try #require(await client.response())
        #expect(plain.status == 200)
        #expect(plain.headers["content-encoding"] == nil)
        #expect(plain.headers["vary"] == "Accept-Encoding")
        #expect(plain.headers["etag"] == "\"abc123\"")
        #expect(plain.body == rawBytes)

        await client.send("HEAD /v1/builds HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip\r\n\r\n")
        let head = try #require(await client.response(headOnly: true))
        #expect(head.status == 200)
        #expect(head.headers["content-encoding"] == nil)
        #expect(head.headers["vary"] == "Accept-Encoding")
        #expect(head.body.isEmpty)
    }

    @Test func skipsCompressionForSmallOrBinaryResponses() async throws {
        let small = Array("{\"ok\":true}".utf8)
        let binary = (0..<2_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }
        let server = try await startPlain(ClosureHandler { request in
            if request.target == "/small" {
                return HostResponse(status: 200, headers: [("Content-Type", "application/json")], body: .bytes(small))
            }
            return HostResponse(status: 200, headers: [("Content-Type", "application/octet-stream")], body: .bytes(binary))
        })
        defer { server.close() }
        let client = try await RawClient(port: server.port)
        await client.send("GET /small HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip\r\n\r\n")
        let smallReply = try #require(await client.response())
        #expect(smallReply.headers["content-encoding"] == nil)
        #expect(smallReply.body == small)

        await client.send("GET /bin HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip\r\n\r\n")
        let binaryReply = try #require(await client.response())
        #expect(binaryReply.headers["content-encoding"] == nil)
        #expect(binaryReply.body == binary)
    }

    @Test func fileResponseCoalescesHeaderAndFirstChunkIntact() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rd-coalesce-\(UUID().uuidString)")
        let content = (0..<(HTTPConnectionServer.sendChunk + 12_345)).map { UInt8(truncatingIfNeeded: $0 &* 17) }
        try Data(content).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let server = try await startPlain(ClosureHandler { _ in
            HostResponse(status: 200, headers: [("Content-Type", "application/octet-stream")],
                         body: .file(path: url.path, offset: 0, count: UInt64(content.count)))
        })
        defer { server.close() }
        let client = try await RawClient(port: server.port)
        await client.send("GET /file HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip\r\n\r\n")
        let reply = try #require(await client.response())
        #expect(reply.status == 200)
        #expect(reply.headers["content-encoding"] == nil)
        #expect(reply.body == content)
    }

    @Test func speedTestOverHTTPListenerSkipsGzipAndCountsUploadBytes() async throws {
        let harness = try LogicHarness()
        try harness.pair(testPeer)
        let server = try await startPlain(harness.logic)
        defer { server.close() }

        let client = try await RawClient(port: server.port)
        await client.send("GET /v1/speedtest?bytes=65536 HTTP/1.1\r\nHost: \(LogicHarness.fqdn)\r\nAccept-Encoding: gzip\r\n\r\n")
        let down = try #require(await client.response())
        #expect(down.status == 200)
        #expect(down.headers["content-encoding"] == nil)
        #expect(down.headers["content-type"] == "application/octet-stream")
        #expect(down.headers["cache-control"] == "no-store")
        #expect(down.body.count == 65_536)

        let payload = [UInt8](repeating: 0x5A, count: 32_768)
        await client.send("POST /v1/speedtest HTTP/1.1\r\nHost: \(LogicHarness.fqdn)\r\nContent-Type: application/octet-stream\r\nContent-Length: \(payload.count)\r\n\r\n")
        await client.send(payload)
        let up = try #require(await client.response())
        #expect(up.status == 200)
        #expect(up.headers["cache-control"] == "no-store")
        struct UploadReply: Decodable { let receivedBytes: Int64 }
        let decoded = try JSONDecoder().decode(UploadReply.self, from: Data(up.body))
        #expect(decoded.receivedBytes == 32_768)
    }

    private static func gunzip(_ compressed: [UInt8]) throws -> [UInt8] {
        var stream = z_stream()
        #expect(inflateInit2_(&stream, MAX_WBITS + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK)
        defer { inflateEnd(&stream) }
        var output = [UInt8]()
        var scratch = [UInt8](repeating: 0, count: 16_384)
        let status: Int32 = compressed.withUnsafeBytes { inputRaw in
            stream.next_in = UnsafeMutablePointer(mutating: inputRaw.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(inputRaw.count)
            while true {
                let code = scratch.withUnsafeMutableBytes { outRaw -> Int32 in
                    stream.next_out = outRaw.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(outRaw.count)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                let produced = scratch.count - Int(stream.avail_out)
                if produced > 0 { output.append(contentsOf: scratch.prefix(produced)) }
                if code != Z_OK { return code }
            }
        }
        #expect(status == Z_STREAM_END)
        return output
    }
}
