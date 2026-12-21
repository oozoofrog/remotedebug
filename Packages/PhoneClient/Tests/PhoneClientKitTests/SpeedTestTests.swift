import Foundation
import RDModels
import Testing
@testable import PhoneClientKit

@Suite("속도 측정 클라이언트(SpeedTest)")
struct SpeedTestTests {
    @Test("워밍업 1회 + RTT 3회 + 다운로드 + 업로드를 순서대로 측정하고 경로·수치를 기록한다")
    @MainActor
    func measuresLatencyDownloadAndUploadOverVPN() async throws {
        let h = Harness(tunnel: .connected, storedHost: Harness.pairedHost)
        await h.model.restore()
        let downSize = 65_536
        let upSize = 32_768
        let downloadData = SpeedTestPayload.bytes(count: downSize)
        #expect(Set(downloadData).count > 200)

        h.transport.on(
            "GET", "/v1/speedtest",
            Reply.binary(Data(), contentType: "application/octet-stream"),
            Reply.binary(Data(), contentType: "application/octet-stream"),
            Reply.binary(Data(), contentType: "application/octet-stream"),
            Reply.binary(Data(), contentType: "application/octet-stream"),
            Reply.binary(downloadData, contentType: "application/octet-stream")
        )
        h.transport.on("POST", "/v1/speedtest", Reply.json(#"{"receivedBytes":32768}"#))

        let relayPath = PeerPath(direct: false, relay: "26")
        let config = SpeedTestConfiguration(latencyWarmupCount: 1, latencySampleCount: 3, downloadBytes: downSize, uploadBytes: upSize)

        let result = await h.model.runSpeedTest(configuration: config, preferVPN: true, currentPeerPath: { relayPath })

        guard case .completed(let measured) = h.model.speedTestPhase else {
            Issue.record("expected completed phase, got \(h.model.speedTestPhase)")
            return
        }
        #expect(result == measured)
        #expect(measured.route == .vpn(relayPath))
        #expect(measured.route.displayLabel == "VPN · 중계 서버 경유 · 지역 26")
        #expect(measured.latency.samples == 3)
        #expect(measured.latency.minMs >= 0)
        #expect(measured.latency.minMs <= measured.latency.medianMs)
        #expect(measured.latency.medianMs <= measured.latency.maxMs)
        #expect(measured.download.bytes == Int64(downSize))
        #expect(measured.upload.bytes == Int64(upSize))
        #expect(measured.download.megabitsPerSecond > 0)
        #expect(measured.upload.megabitsPerSecond > 0)

        let getReqs = h.transport.requests.filter { $0.httpMethod == "GET" && $0.url?.path == "/v1/speedtest" }
        #expect(getReqs.count == 5)
        #expect(getReqs.prefix(4).allSatisfy { $0.url?.query == "bytes=0" })
        #expect(getReqs.last?.url?.query == "bytes=\(downSize)")
        #expect(getReqs.last?.value(forHTTPHeaderField: "Accept-Encoding") == "identity")

        let postReqs = h.transport.requests.filter { $0.httpMethod == "POST" && $0.url?.path == "/v1/speedtest" }
        #expect(postReqs.count == 1)
        #expect(postReqs.first?.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
        #expect(postReqs.first?.httpBody?.count == upSize)
        #expect(h.model.logBook.recent.contains { $0.source == "speedtest" })
    }

    @Test("구버전 Mac(404)과 다운로드 바이트 누락, 업로드 바이트 불일치를 오류로 보고한다")
    @MainActor
    func reportsUnsupportedMacAndShortTransfers() async {
        let config = SpeedTestConfiguration(latencyWarmupCount: 0, latencySampleCount: 1, downloadBytes: 1024, uploadBytes: 512)

        // 404 from older Mac host
        let h404 = Harness(tunnel: .connected, storedHost: Harness.pairedHost)
        await h404.model.restore()
        h404.transport.on("GET", "/v1/speedtest", Reply.error("not_found", status: 404))
        _ = await h404.model.runSpeedTest(configuration: config)
        if case .failed(let message) = h404.model.speedTestPhase {
            #expect(message.contains("Mac"))
        } else {
            Issue.record("expected failed phase for 404")
        }

        // Truncated download
        let hShort = Harness(tunnel: .connected, storedHost: Harness.pairedHost)
        await hShort.model.restore()
        hShort.transport.on("GET", "/v1/speedtest",
                            Reply.binary(Data(), contentType: "application/octet-stream"),
                            Reply.binary(Data(count: 100), contentType: "application/octet-stream"))
        _ = await hShort.model.runSpeedTest(configuration: config)
        if case .failed = hShort.model.speedTestPhase {} else {
            Issue.record("expected failed phase for truncated download")
        }

        // Upload byte mismatch
        let hMismatch = Harness(tunnel: .connected, storedHost: Harness.pairedHost)
        await hMismatch.model.restore()
        hMismatch.transport.on("GET", "/v1/speedtest",
                               Reply.binary(Data(), contentType: "application/octet-stream"),
                               Reply.binary(SpeedTestPayload.bytes(count: 1024), contentType: "application/octet-stream"))
        hMismatch.transport.on("POST", "/v1/speedtest", Reply.json(#"{"receivedBytes":100}"#))
        _ = await hMismatch.model.runSpeedTest(configuration: config)
        if case .failed = hMismatch.model.speedTestPhase {} else {
            Issue.record("expected failed phase for upload byte mismatch")
        }

        // Unpaired
        let hUnpaired = Harness(tunnel: .connected, storedHost: nil)
        _ = await hUnpaired.model.runSpeedTest(configuration: config)
        if case .failed = hUnpaired.model.speedTestPhase {} else {
            Issue.record("expected failed phase when unpaired")
        }
    }

    @Test("진행 중 취소하면 오류나 부분 결과 없이 idle로 돌아간다")
    @MainActor
    func cancellationResetsToIdle() async throws {
        let h = Harness(tunnel: .connected, storedHost: Harness.pairedHost)
        await h.model.restore()
        h.transport.hold("GET", "/v1/speedtest")
        let task = Task {
            await h.model.runSpeedTest(configuration: SpeedTestConfiguration(latencyWarmupCount: 0, latencySampleCount: 1, downloadBytes: 1024, uploadBytes: 512))
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while h.transport.waiting("GET", "/v1/speedtest") == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        h.model.cancelSpeedTest()
        h.transport.release("GET", "/v1/speedtest")
        _ = await task.value
        #expect(h.model.speedTestPhase == .idle)
    }
}
