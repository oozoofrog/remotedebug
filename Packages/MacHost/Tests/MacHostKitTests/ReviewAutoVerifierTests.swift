import CoreGraphics
import Foundation
import ImageIO
@testable import MacHostKit
import RDModels
import Testing

@Suite("자동 미디어 검증(ReviewAutoVerifier)")
struct ReviewAutoVerifierTests {
    @Test func inspectsJSONVTTTextAndPDF() async throws {
        let tmp = try TempDir("verifier-docs")
        let stage = tmp.path("stage")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)

        // 1. 올바른 JSON
        let validJSONURL = stage.appendingPathComponent("m1.json")
        try Data("{\n  \"ok\": true\n}\n".utf8).write(to: validJSONURL)
        // 2. 깨진 JSON
        let badJSONURL = stage.appendingPathComponent("m2.json")
        try Data("{broken".utf8).write(to: badJSONURL)
        // 3. 올바른 VTT
        let goodVTTURL = stage.appendingPathComponent("m3.vtt")
        try Data("WEBVTT\n\n00:00:00.000 --> 00:00:01.500\n안녕하세요\n".utf8).write(to: goodVTTURL)
        // 4. 빈 VTT (warn)
        let emptyVTTURL = stage.appendingPathComponent("m4.vtt")
        try Data("WEBVTT\n".utf8).write(to: emptyVTTURL)
        // 5. 헤더 없는 VTT (fail)
        let badVTTURL = stage.appendingPathComponent("m5.vtt")
        try Data("00:00:00.000 --> 00:00:01.000\nmissing\n".utf8).write(to: badVTTURL)
        // 6. UTF-8 잘못된 텍스트 (fail)
        let badTextURL = stage.appendingPathComponent("m6.md")
        try Data([0xFF, 0xFE, 0x80]).write(to: badTextURL)
        // 7. 2페이지 PDF
        let pdfURL = stage.appendingPathComponent("m7.pdf")
        try writePDF(at: pdfURL, pages: 2)

        let media: [ReviewMedia] = [
            .init(id: "m1", kind: .document, role: .primary, name: "valid.json", contentType: "application/json", size: 18, sha256: String(repeating: "1", count: 64)),
            .init(id: "m2", kind: .document, role: .primary, name: "bad.json", contentType: "application/json", size: 7, sha256: String(repeating: "2", count: 64)),
            .init(id: "m3", kind: .subtitle, role: .primary, name: "good.vtt", contentType: "text/vtt", size: 42, sha256: String(repeating: "3", count: 64)),
            .init(id: "m4", kind: .subtitle, role: .primary, name: "empty.vtt", contentType: "text/vtt", size: 7, sha256: String(repeating: "4", count: 64)),
            .init(id: "m5", kind: .subtitle, role: .primary, name: "bad.vtt", contentType: "text/vtt", size: 36, sha256: String(repeating: "5", count: 64)),
            .init(id: "m6", kind: .document, role: .primary, name: "bad.md", contentType: "text/markdown", size: 3, sha256: String(repeating: "6", count: 64)),
            .init(id: "m7", kind: .document, role: .primary, name: "spec.pdf", contentType: "application/pdf", size: 1000, sha256: String(repeating: "7", count: 64)),
        ]

        let result = await ReviewAutoVerifier.inspect(media: media, stagingFolder: stage)
        let byID = Dictionary(uniqueKeysWithValues: result.media.map { ($0.id, $0) })
        let checksByMedia = Dictionary(grouping: result.systemChecklist, by: { $0.mediaId ?? "" })

        #expect(byID["m1"]?.lineCount == 4)
        #expect(checksByMedia["m1"]?.first?.autoStatus == .pass)
        #expect(checksByMedia["m2"]?.first?.autoStatus == .fail)
        #expect(checksByMedia["m3"]?.first?.autoStatus == .pass)
        #expect(checksByMedia["m4"]?.first?.autoStatus == .warn)
        #expect(checksByMedia["m5"]?.first?.autoStatus == .fail)
        #expect(checksByMedia["m6"]?.first?.autoStatus == .fail)
        #expect(byID["m7"]?.pageCount == 2)
        #expect(checksByMedia["m7"]?.first?.autoStatus == .pass)
        #expect(result.systemChecklist.allSatisfy { $0.source == .system && !$0.required })
    }

    @Test func inspectsImageDimensionsAndWAVAudioDuration() async throws {
        let tmp = try TempDir("verifier-av")
        let stage = tmp.path("stage")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)

        let pngURL = stage.appendingPathComponent("m1.png")
        try writePNG(at: pngURL, width: 120, height: 80)

        let wavURL = stage.appendingPathComponent("m2.wav")
        try writePCM16MonoWAV(at: wavURL, sampleRate: 8000, frames: 8000)

        let media: [ReviewMedia] = [
            .init(id: "m1", kind: .image, role: .primary, name: "shot.png", contentType: "image/png", size: 200, sha256: String(repeating: "a", count: 64)),
            .init(id: "m2", kind: .audio, role: .primary, name: "tone.wav", contentType: "audio/wav", size: 16044, sha256: String(repeating: "b", count: 64)),
        ]

        let result = await ReviewAutoVerifier.inspect(media: media, stagingFolder: stage)
        let img = try #require(result.media.first { $0.id == "m1" })
        let aud = try #require(result.media.first { $0.id == "m2" })
        #expect(img.dimensions == ReviewMediaDimensions(width: 120, height: 80))
        #expect((aud.durationSeconds ?? 0) > 0.8 && (aud.durationSeconds ?? 0) < 1.2)
        let checksByMedia = Dictionary(uniqueKeysWithValues: result.systemChecklist.map { ($0.mediaId ?? "", $0) })
        #expect(checksByMedia["m1"]?.autoStatus == .pass)
        #expect(checksByMedia["m2"]?.autoStatus == .pass)
    }

    @Test func inspectsSingleHTMLRelativeLinksAndLongFilenameTruncation() async throws {
        let tmp = try TempDir("verifier-html")
        let stage = tmp.path("stage")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)

        let longName = String(repeating: "가", count: 80) + ".txt" // > 240 UTF-8 bytes
        let textURL = stage.appendingPathComponent("m1.txt")
        try Data("line1\nline2".utf8).write(to: textURL)

        let htmlURL = stage.appendingPathComponent("m2.html")
        try Data("""
        <!doctype html><html><body>
        <script src="./missing.js"></script>
        <a href="https://example.com">ok</a>
        </body></html>
        """.utf8).write(to: htmlURL)

        let media: [ReviewMedia] = [
            .init(id: "m1", kind: .document, role: .primary, name: longName, contentType: "text/plain", size: 11, sha256: String(repeating: "1", count: 64)),
            .init(id: "m2", kind: .webBundle, role: .primary, name: "page.html", contentType: "text/html", size: 120, sha256: String(repeating: "2", count: 64)),
        ]

        let result = await ReviewAutoVerifier.inspect(media: media, stagingFolder: stage)
        let c1 = try #require(result.systemChecklist.first { $0.mediaId == "m1" })
        let c2 = try #require(result.systemChecklist.first { $0.mediaId == "m2" })
        #expect(c1.title.utf8.count <= ReviewRules.maxTitleBytes)
        #expect(c2.autoStatus == .warn)
    }

    private func writePNG(at url: URL, width: Int, height: Int) throws {
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let image = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            throw NSError(domain: "ReviewAutoVerifierTests", code: 1)
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "ReviewAutoVerifierTests", code: 2)
        }
    }

    private func writePDF(at url: URL, pages: Int) throws {
        var box = CGRect(x: 0, y: 0, width: 200, height: 200)
        guard let ctx = CGContext(url as CFURL, mediaBox: &box, nil) else {
            throw NSError(domain: "ReviewAutoVerifierTests", code: 3)
        }
        for _ in 0..<pages {
            ctx.beginPDFPage(nil)
            ctx.endPDFPage()
        }
        ctx.closePDF()
    }

    private func writePCM16MonoWAV(at url: URL, sampleRate: UInt32, frames: UInt32) throws {
        let dataBytes = frames * 2
        var data = Data()
        data.append("RIFF".data(using: .ascii)!)
        data.append(littleEndian: UInt32(36 + dataBytes))
        data.append("WAVEfmt ".data(using: .ascii)!)
        data.append(littleEndian: UInt32(16))
        data.append(littleEndian: UInt16(1)) // PCM
        data.append(littleEndian: UInt16(1)) // mono
        data.append(littleEndian: sampleRate)
        data.append(littleEndian: sampleRate * 2)
        data.append(littleEndian: UInt16(2))
        data.append(littleEndian: UInt16(16))
        data.append("data".data(using: .ascii)!)
        data.append(littleEndian: dataBytes)
        data.append(Data(count: Int(dataBytes)))
        try data.write(to: url)
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(littleEndian value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
