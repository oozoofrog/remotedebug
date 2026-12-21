import CryptoKit
import Foundation
import RDHostLogic
import RDModels
import Testing

@Suite("ReviewStreamRoutes")
struct ReviewStreamRouteTests {
    @Test("검토 동영상 ABR 스트림 경로가 준비 중(202)·준비 완료(200/206)·불가(404)와 허용 목록을 정확히 처리한다")
    func streamRouteResponses() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rd-host-stream-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let videoData = Data(repeating: 0x2A, count: 4096)
        let videoSHA = SHA256.hash(data: videoData).map { String(format: "%02x", $0) }.joined()
        let videoPath = dir.appendingPathComponent("clip.mp4")
        try videoData.write(to: videoPath)

        let imageData = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let imageSHA = SHA256.hash(data: imageData).map { String(format: "%02x", $0) }.joined()
        let imagePath = dir.appendingPathComponent("thumb.png")
        try imageData.write(to: imagePath)

        let masterData = Data("#EXTM3U\n#EXT-X-VERSION:7\n".utf8)
        let masterPath = dir.appendingPathComponent("master.m3u8")
        try masterData.write(to: masterPath)

        let segmentData = Data((0..<2048).map { UInt8($0 & 0xFF) })
        let segmentPath = dir.appendingPathComponent("v_low.mp4")
        try segmentData.write(to: segmentPath)

        final class ModeBox: @unchecked Sendable {
            var ready = false
        }
        let mode = ModeBox()

        let logic = try HostLogic(options: HostLogic.Options(
            publishDirectory: dir.path,
            info: { .init(hostID: "h1", hostName: "Mac", fqDN: "rd-mac.ts.net", appVersion: "0.2.0") },
            baseURL: { "https://rd-mac.ts.net" },
            events: { _ in },
            reviewStreamAsset: { sha, asset, _ in
                guard sha == videoSHA else { return .unavailable }
                if !mode.ready { return .preparing }
                switch asset {
                case "master.m3u8": return .ready(path: masterPath.path, contentType: ReviewStreamAsset.m3u8ContentType)
                case "v_low.mp4": return .ready(path: segmentPath.path, contentType: ReviewStreamAsset.mp4ContentType)
                default: return .unavailable
                }
            }
        ))
        defer { logic.close() }

        let peer = HostPeer(stableID: "n_phone", nodeName: "phone", loginName: "user@example.com")
        try logic.setDevices([
            DeviceEntry(id: "d_1", name: "iPhone", nodeStableId: peer.stableID, nodeName: peer.nodeName, loginName: peer.loginName, pairedAt: Date())
        ])

        let item = ReviewItem(
            id: "rv_a1b2c3d4e5f6",
            title: "스트림 테스트",
            project: ResourceProject(id: "proj", name: "Proj"),
            revision: 1,
            state: .pending,
            createdAt: "2026-12-21T00:00:00Z",
            updatedAt: "2026-12-21T00:00:00Z",
            media: [
                ReviewMedia(id: "v1", kind: .video, role: .primary, name: "clip.mp4", contentType: "video/mp4", size: Int64(videoData.count), sha256: videoSHA),
                ReviewMedia(id: "img1", kind: .image, role: .primary, name: "thumb.png", contentType: "image/png", size: Int64(imageData.count), sha256: imageSHA),
            ]
        )
        try logic.publishReview(ReviewPublishRequest(
            item: item,
            mediaPaths: ["v1": videoPath.path, "img1": imagePath.path]
        ))

        func request(_ target: String, headers: [(String, String)] = []) async -> HostResponse {
            await logic.handle(HostRequest(
                method: "GET",
                target: target,
                headers: headers,
                body: nil,
                contentLength: 0,
                origin: .tailnet(peer)
            ))
        }

        // 1. 인코딩 준비 중이면 202 + Retry-After.
        let prep = await request("/v1/reviews/rv_a1b2c3d4e5f6/media/v1/stream/master.m3u8")
        #expect(prep.status == 202)
        #expect(prep.headers.contains { $0.name == "Retry-After" && $0.value == "2" })

        // 2. 준비 완료 후 master.m3u8은 200 + HLS Content-Type.
        mode.ready = true
        let master = await request("/v1/reviews/rv_a1b2c3d4e5f6/media/v1/stream/master.m3u8")
        #expect(master.status == 200)
        #expect(master.headers.contains { $0.name.lowercased() == "content-type" && $0.value == ReviewStreamAsset.m3u8ContentType })

        // 3. v_low.mp4는 Range 요청으로 206 Partial Content를 돌려준다.
        let ranged = await request("/v1/reviews/rv_a1b2c3d4e5f6/media/v1/stream/v_low.mp4", headers: [("range", "bytes=100-199")])
        #expect(ranged.status == 206)
        #expect(ranged.headers.contains { $0.name == "Content-Range" && $0.value == "bytes 100-199/2048" })

        // 4. 이미지 미디어·허용되지 않은 자산은 404.
        let imageStream = await request("/v1/reviews/rv_a1b2c3d4e5f6/media/img1/stream/master.m3u8")
        #expect(imageStream.status == 404)
        let bogusAsset = await request("/v1/reviews/rv_a1b2c3d4e5f6/media/v1/stream/evil.mp4")
        #expect(bogusAsset.status == 404)
    }
}
