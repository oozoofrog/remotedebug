import Foundation
import RDModels
import Testing

@Suite("ReviewStream")
struct ReviewStreamTests {
    @Test("1080p 고비트레이트 영상은 360p·480p·720p·1080p 4단계 계단을 만든다")
    func ladder1080pHighBitrate() {
        let tiers = ReviewStreamLadder.plan(
            width: 1920,
            height: 1080,
            durationSeconds: 56,
            sourceBitrateBps: 10_000_000,
            hasAudio: true
        )
        #expect(tiers.map(\.id) == [.low, .medium, .high, .source])
        #expect(tiers[0].width == 640 && tiers[0].height == 360)
        #expect(tiers[1].width == 854 && tiers[1].height == 480)
        #expect(tiers[2].width == 1280 && tiers[2].height == 720)
        #expect(tiers[3].width == 1920 && tiers[3].height == 1080)
    }

    @Test("세로 쇼츠(1080x1920)는 단변 기준으로 비율을 유지하며 짝수 픽셀로 축소한다")
    func ladderPortraitShorts() {
        let tiers = ReviewStreamLadder.plan(
            width: 1080,
            height: 1920,
            durationSeconds: 44,
            sourceBitrateBps: 6_000_000,
            hasAudio: true
        )
        #expect(tiers.count >= 3)
        for tier in tiers {
            #expect(tier.width % 2 == 0)
            #expect(tier.height % 2 == 0)
            #expect(tier.height > tier.width)
        }
        #expect(tiers.first?.width == 360 && tiers.first?.height == 640)
    }

    @Test("1080p 3Mbps 중간 비트레이트 영상은 720p 중복 단계를 건너뛴다")
    func ladderMidBitrateSkipsRedundantTier() {
        let tiers = ReviewStreamLadder.plan(
            width: 1920,
            height: 1080,
            durationSeconds: 56,
            sourceBitrateBps: 2_900_000,
            hasAudio: true
        )
        #expect(tiers.map(\.id) == [.low, .medium, .source])
    }

    @Test("너무 짧거나 이미 저비트레이트인 영상은 계단을 만들지 않는다")
    func ladderSkipsShortOrTinyBitrate() {
        #expect(ReviewStreamLadder.plan(width: 1920, height: 1080, durationSeconds: 2.5, sourceBitrateBps: 8_000_000, hasAudio: true).isEmpty)
        #expect(ReviewStreamLadder.plan(width: 1920, height: 1080, durationSeconds: 60, sourceBitrateBps: 600_000, hasAudio: true).isEmpty)
    }

    @Test("자산 이름 허용 목록이 경로 탈출과 알 수 없는 이름을 차단한다")
    func assetAllowlist() {
        #expect(ReviewStreamAsset.contentType(for: "master.m3u8") == "application/vnd.apple.mpegurl")
        #expect(ReviewStreamAsset.contentType(for: "v_low.m3u8") == "application/vnd.apple.mpegurl")
        #expect(ReviewStreamAsset.contentType(for: "v_source.mp4") == "video/mp4")
        #expect(ReviewStreamAsset.contentType(for: "../secret.mp4") == nil)
        #expect(ReviewStreamAsset.contentType(for: "v_4k.mp4") == nil)
        #expect(ReviewStreamAsset.contentType(for: "") == nil)
    }

    @Test("마스터·미디어 재생목록 생성과 파싱이 왕복 일치한다")
    func playlistRoundTrip() {
        let variants = [
            ReviewStreamVariant(
                id: .source,
                label: "1080p",
                width: 1920,
                height: 1080,
                bandwidth: 4_800_000,
                averageBandwidth: 4_200_000,
                codecs: "avc1.640028,mp4a.40.2",
                frameRate: 30
            ),
            ReviewStreamVariant(
                id: .low,
                label: "360p",
                width: 640,
                height: 360,
                bandwidth: 620_000,
                averageBandwidth: 560_000,
                codecs: "avc1.4d401e,mp4a.40.2",
                frameRate: 30
            ),
        ]
        let master = ReviewStreamPlaylist.renderMasterPlaylist(variants: variants)
        #expect(master.contains("#EXTM3U"))
        #expect(master.contains("#EXT-X-VERSION:7"))
        #expect(master.contains("#EXT-X-INDEPENDENT-SEGMENTS"))

        let parsed = ReviewStreamPlaylist.parseMasterPlaylist(master)
        #expect(parsed.count == 2)
        #expect(parsed[0].id == .low)
        #expect(parsed[0].width == 640 && parsed[0].height == 360)
        #expect(parsed[0].bandwidth == 620_000)
        #expect(parsed[0].averageBandwidth == 560_000)
        #expect(parsed[1].id == .source)
        #expect(parsed[1].width == 1920 && parsed[1].height == 1080)

        let media = ReviewStreamPlaylist.renderMediaPlaylist(
            mediaName: "v_low.mp4",
            initLength: 1024,
            segments: [
                .init(offset: 1024, length: 120_000, duration: 2.0),
                .init(offset: 121_024, length: 115_000, duration: 1.85),
            ]
        )
        #expect(media.contains("#EXT-X-MAP:URI=\"v_low.mp4\",BYTERANGE=\"1024@0\""))
        #expect(media.contains("#EXT-X-BYTERANGE:120000@1024"))
        #expect(media.contains("#EXT-X-BYTERANGE:115000@121024"))
        #expect(media.contains("#EXT-X-ENDLIST"))
    }
}
