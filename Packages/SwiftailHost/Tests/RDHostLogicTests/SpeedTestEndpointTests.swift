import Foundation
import RDModels
import Testing
@testable import RDHostLogic

@Suite("속도 측정 엔드포인트(/v1/speedtest)")
struct SpeedTestEndpointTests {
    @Test("GET /v1/speedtest는 RTT(0바이트)와 비압축성 다운로드 바이트를 no-store로 반환한다")
    func getLatencyAndDownloadPayload() async throws {
        let fixture = try HostFixture()

        let ping = await fixture.request("GET", "/v1/speedtest?bytes=0")
        #expect(ping.status == 200)
        #expect(header(ping, "X-RD-Protocol") == "1")
        #expect(header(ping, "Cache-Control") == "no-store")
        #expect(try responseData(ping).isEmpty)

        let download = await fixture.request("GET", "/v1/speedtest?bytes=65536")
        #expect(download.status == 200)
        #expect(header(download, "Content-Type") == "application/octet-stream")
        #expect(header(download, "Cache-Control") == "no-store")
        let data = try responseData(download)
        #expect(data.count == 65_536)
        // 비압축성 PRNG 바이트 확인(0 채우기나 단순 패턴 방지).
        #expect(Set(data).count > 200)
    }

    @Test("POST /v1/speedtest는 octet-stream 본문 바이트 수를 세어 돌려주고 잘못된 형식·초과 크기를 거절한다")
    func postUploadCountsBytesAndValidatesBoundaries() async throws {
        let fixture = try HostFixture()

        let payload = Data((0..<131_072).map { UInt8(truncatingIfNeeded: $0 &* 131 &+ 17) })
        let upload = await fixture.host.handle(HostRequest(
            method: "POST",
            target: "/v1/speedtest",
            headers: [("content-type", "application/octet-stream")],
            body: MemoryBody(payload, chunkSize: 16_384),
            contentLength: UInt64(payload.count),
            origin: .tailnet(HostFixture.peer)
        ))
        #expect(upload.status == 200)
        #expect(header(upload, "Cache-Control") == "no-store")
        struct UploadReply: Decodable { let receivedBytes: Int64 }
        let decoded = try decode(upload, as: UploadReply.self)
        #expect(decoded.receivedBytes == Int64(payload.count))

        let wrongType = await fixture.request("POST", "/v1/speedtest", body: "{}", headers: [("content-type", "application/json")])
        #expect(wrongType.status == 415)

        let oversized = await fixture.host.handle(HostRequest(
            method: "POST",
            target: "/v1/speedtest",
            headers: [("content-type", "application/octet-stream")],
            body: MemoryBody(Data(count: 16), chunkSize: 16),
            contentLength: UInt64((8 << 20) + 1),
            origin: .tailnet(HostFixture.peer)
        ))
        #expect(oversized.status == 413)
    }

    @Test("미페어링, 잘못된 bytes 파라미터, 허용되지 않은 메서드를 거절한다")
    func authAndQueryValidation() async throws {
        let unpaired = try HostFixture(paired: false)
        let deniedGet = await unpaired.request("GET", "/v1/speedtest?bytes=0")
        #expect(deniedGet.status == 403)
        #expect(try errorCode(deniedGet) == "not_paired")

        let fixture = try HostFixture()
        for bad in ["/v1/speedtest?bytes=-1", "/v1/speedtest?bytes=abc", "/v1/speedtest?bytes=99999999"] {
            let reply = await fixture.request("GET", bad)
            #expect(reply.status == 400, "expected 400 for \(bad)")
            #expect(try errorCode(reply) == "bad_request")
        }

        let badMethod = await fixture.request("DELETE", "/v1/speedtest")
        #expect(badMethod.status == 405)
    }
}
