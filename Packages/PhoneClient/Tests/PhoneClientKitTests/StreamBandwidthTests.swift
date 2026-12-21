import CoreGraphics
import Foundation
import PhoneClientKit
import RDModels
import Testing

@Suite("StreamBandwidth")
struct StreamBandwidthTests {
    private static let sampleVariants: [ReviewStreamVariant] = [
        ReviewStreamVariant(
            id: .low,
            label: "360p",
            width: 640,
            height: 360,
            bandwidth: 600_000,
            averageBandwidth: 540_000,
            codecs: "avc1.4d401f,mp4a.40.2"
        ),
        ReviewStreamVariant(
            id: .medium,
            label: "480p",
            width: 854,
            height: 480,
            bandwidth: 1_250_000,
            averageBandwidth: 1_150_000,
            codecs: "avc1.640028,mp4a.40.2"
        ),
        ReviewStreamVariant(
            id: .high,
            label: "720p",
            width: 1280,
            height: 720,
            bandwidth: 2_600_000,
            averageBandwidth: 2_400_000,
            codecs: "avc1.640028,mp4a.40.2"
        ),
        ReviewStreamVariant(
            id: .source,
            label: "1080p",
            width: 1920,
            height: 1080,
            bandwidth: 5_200_000,
            averageBandwidth: 4_800_000,
            codecs: "avc1.640028,mp4a.40.2"
        ),
    ]

    @Test("LAN 직접 연결은 상한 없이 시작하고, 저데이터 모드·내장 Swiftail은 보수적 상한으로 시작한다")
    func initialCeilingByRoute() {
        let lan = StreamBandwidthEstimator(
            variants: Self.sampleVariants,
            hint: StreamNetworkHint(route: .directLAN, isExpensive: false, isConstrained: false)
        )
        #expect(lan.targetPeakBitRateBps == 0)
        #expect(lan.activeVariant?.id == .source)

        let constrained = StreamBandwidthEstimator(
            variants: Self.sampleVariants,
            hint: StreamNetworkHint(route: .officialTailscale, isExpensive: true, isConstrained: true)
        )
        #expect(constrained.targetPeakBitRateBps > 0 && constrained.targetPeakBitRateBps <= 1_300_000)

        let relay = StreamBandwidthEstimator(
            variants: Self.sampleVariants,
            hint: StreamNetworkHint(route: .builtinSwiftail, isExpensive: true, isConstrained: false)
        )
        #expect(relay.targetPeakBitRateBps == 2_200_000)
    }

    @Test("대역폭 하락·스톨 시 즉시 낮추고, 쿨다운 뒤 고속 세그먼트가 이어지면 단계적으로 회복한다")
    func dropStallAndRecover() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var est = StreamBandwidthEstimator(
            variants: Self.sampleVariants,
            hint: StreamNetworkHint(route: .directLAN)
        )
        #expect(est.targetPeakBitRateBps == 0)

        // 느린 세그먼트(120 KB / 1.2s = 800 kbps) 관측 → 즉시 대역폭 제한.
        let afterSlow = est.recordTransfer(bytes: 120_000, durationSeconds: 1.2, now: t0)
        #expect(afterSlow > 0 && afterSlow <= 800_000)

        // 스톨 발생 → 최하단 근처로 낮아지고 스톨 카운트 증가.
        let afterStall = est.recordStall(now: t0.addingTimeInterval(1))
        #expect(est.stallCount == 1)
        #expect(afterStall <= afterSlow)

        // 쿨다운(8초) 이내에는 고속 세그먼트가 와도 섣불리 올리지 않는다.
        let duringCooldown = est.recordTransfer(bytes: 2_000_000, durationSeconds: 0.5, now: t0.addingTimeInterval(3))
        #expect(duringCooldown == afterStall)

        // 쿨다운 이후 고속 세그먼트가 연속 도착하면 상한이 풀린다(무제한 0).
        _ = est.recordTransfer(bytes: 2_000_000, durationSeconds: 0.4, now: t0.addingTimeInterval(12))
        let recovered = est.recordTransfer(bytes: 2_000_000, durationSeconds: 0.4, now: t0.addingTimeInterval(14))
        #expect(recovered == 0 || recovered > afterStall)
    }

    @Test("수동 화질 선택(특정 단계 고정 / 원본 / 자동)이 목표 대역폭과 해상도를 정확히 바꾼다")
    func manualQualitySelection() {
        var est = StreamBandwidthEstimator(variants: Self.sampleVariants)
        let pinned = est.setSelection(.tier(.medium))
        #expect(pinned.peakBitRate == Double(1_250_000) * 1.05)
        #expect(pinned.maxResolution == CGSize(width: 854, height: 480))
        #expect(est.activeVariant?.id == .medium)

        let orig = est.setSelection(.original)
        #expect(orig.peakBitRate == 0)
        #expect(orig.maxResolution == .zero)

        let auto = est.setSelection(.auto)
        #expect(auto.maxResolution == .zero)
    }

    @Test("루프백 HLS 프록시가 master.m3u8(200), Range 세그먼트(206), 캐시 히트, 잘못된 토큰(404)을 처리한다")
    func loopbackProxyServesAndCaches() async throws {
        let proxy = ReviewHLSProxyServer()
        defer { proxy.stop() }

        let masterBytes = Data("#EXTM3U\n#EXT-X-VERSION:7\n".utf8)
        let mp4Bytes = Data((0..<4096).map { UInt8($0 & 0xFF) })

        final class Counter: @unchecked Sendable {
            var fetches = 0
            var transfers: [(Int64, Double)] = []
        }
        let counter = Counter()

        let (token, masterURL) = try await proxy.registerSession(
            initialMasterData: masterBytes,
            fetcher: { asset, range in
                counter.fetches += 1
                guard asset == "v_low.mp4" else { return .unavailable }
                let slice: Data
                let start: Int64
                if let range {
                    let lo = Int(range.lowerBound)
                    let hi = Int(min(range.upperBound, Int64(mp4Bytes.count)))
                    slice = mp4Bytes.subdata(in: lo..<hi)
                    start = range.lowerBound
                    return .data(slice, contentType: ReviewStreamAsset.mp4ContentType, startOffset: start, totalLength: Int64(mp4Bytes.count), statusCode: 206)
                }
                return .data(mp4Bytes, contentType: ReviewStreamAsset.mp4ContentType, startOffset: 0, totalLength: Int64(mp4Bytes.count), statusCode: 200)
            },
            onTransfer: { bytes, elapsed in
                counter.transfers.append((bytes, elapsed))
            }
        )
        defer { proxy.unregisterSession(token: token) }

        // 1. 초기 캐시된 master.m3u8 응답(네트워크 페치 0회).
        let (mData, mResp) = try await URLSession.shared.data(from: masterURL)
        #expect((mResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(mData == masterBytes)
        #expect(counter.fetches == 0)

        // 2. Range 요청 206 Partial Content.
        let mp4URL = masterURL.deletingLastPathComponent().appendingPathComponent("v_low.mp4")
        var req = URLRequest(url: mp4URL)
        req.setValue("bytes=100-599", forHTTPHeaderField: "Range")
        let (segData, segResp) = try await URLSession.shared.data(for: req)
        let httpSeg = try #require(segResp as? HTTPURLResponse)
        #expect(httpSeg.statusCode == 206)
        #expect(httpSeg.value(forHTTPHeaderField: "Content-Range") == "bytes 100-599/4096")
        #expect(segData == mp4Bytes.subdata(in: 100..<600))
        #expect(counter.fetches == 1)
        #expect(counter.transfers.count == 1)

        // 3. 같은 Range 재요청은 캐시 히트(페치 수 증가 없음).
        let (cachedData, _) = try await URLSession.shared.data(for: req)
        #expect(cachedData == segData)
        #expect(counter.fetches == 1)

        // 4. 잘못된 토큰은 404.
        let badURL = masterURL.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("deadbeef/master.m3u8")
        let (_, badResp) = try await URLSession.shared.data(from: badURL)
        #expect((badResp as? HTTPURLResponse)?.statusCode == 404)
    }
}
