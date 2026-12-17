import Testing
import UIKit
@testable import RemoteDebug

@MainActor
struct PreviewGestureTests {
    private func makeImage() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 400, height: 200)).image { context in
            context.fill(CGRect(x: 0, y: 0, width: 400, height: 200))
        }
    }

    private func makeView(_ image: UIImage) -> PreviewScrollView {
        let view = PreviewScrollView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.show(image, active: true)
        view.layoutIfNeeded()
        return view
    }

    @Test func thumbnailKeepsOriginalPixelDimensions() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        let source = makeImage()
        try #require(source.pngData()).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let loaded = await PreparedPreview.load(url: url, maxPixels: 128)
        let preview = try #require(loaded)
        #expect(preview.pixels.width == 400 * source.scale)
        #expect(preview.pixels.height == 200 * source.scale)
        #expect(preview.image.size.width * preview.image.scale <= 128)
    }

    @Test func zoomAndPanSurviveParentUpdates() {
        let image = makeImage()
        let view = makeView(image)
        #expect(view.contentSize == CGSize(width: 300, height: 150))
        #expect(view.viewForZooming(in: view)?.center == CGPoint(x: 150, y: 200))
        var changes: [Bool] = []
        view.onZoomChanged = { changes.append($0) }
        for tick in 1...60 {
            view.zoomScale = 1 + CGFloat(tick) / 20
            view.layoutIfNeeded()
        }
        view.contentOffset = CGPoint(x: 150, y: 100)
        view.show(image, active: true)
        view.layoutIfNeeded()
        #expect(view.zoomScale == 4)
        #expect(view.contentOffset == CGPoint(x: 150, y: 100))
        #expect(changes == [true])
        view.show(image, active: false)
        view.layoutIfNeeded()
        #expect(view.zoomScale == 1)
        #expect(view.contentOffset == .zero)
        #expect(changes == [true, false])
    }

    @Test func resizePreservesZoomAndNewImageResetsIt() {
        let view = makeView(makeImage())
        view.zoomScale = 3
        view.frame.size = CGSize(width: 400, height: 300)
        view.layoutIfNeeded()
        #expect(view.zoomScale == 3)
        #expect(view.contentSize == CGSize(width: 1200, height: 600))
        view.show(makeImage(), active: true)
        view.layoutIfNeeded()
        #expect(view.zoomScale == 1)
        #expect(view.contentSize == CGSize(width: 400, height: 200))
        #expect(view.contentOffset == .zero)
    }
}
