import SwiftUI
import UIKit

struct PreparedPreview: Sendable {
    let image: UIImage
    let pixels: CGSize

    nonisolated static func load(url: URL, maxPixels: CGFloat) async -> Self? {
        let job = Task.detached(priority: .userInitiated) { () -> Self? in
            guard !Task.isCancelled, let source = UIImage(contentsOfFile: url.path) else { return nil }
            let pixels = CGSize(width: source.size.width * source.scale, height: source.size.height * source.scale)
            let size = CGSize(width: maxPixels, height: maxPixels)
            let image = source.preparingThumbnail(of: size) ?? source.preparingForDisplay() ?? source
            return Self(image: image, pixels: pixels)
        }
        return await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
    }
}

/// 이미지 준비는 파일이 바뀔 때만 한다. 이전 페이지에서 늦게 끝난 작업은 버린다.
struct PreviewImage<Content: View>: View {
    let url: URL
    let maxPixels: CGFloat
    @ViewBuilder let content: (PreparedPreview) -> Content

    @State private var loaded: (url: URL, preview: PreparedPreview?)?

    var body: some View {
        Group {
            if let loaded, loaded.url == url {
                if let preview = loaded.preview {
                    content(preview)
                } else {
                    Image(systemName: "photo.badge.exclamationmark")
                }
            } else {
                ProgressView()
            }
        }
        .task(id: url) {
            guard loaded?.url != url else { return }
            loaded = nil
            let result = await PreparedPreview.load(url: url, maxPixels: maxPixels)
            guard !Task.isCancelled else { return }
            loaded = (url, result)
        }
    }
}

struct ZoomablePreview: UIViewRepresentable {
    let image: UIImage
    var isActive = true
    var onZoomChanged: (Bool) -> Void = { _ in }
    var onSingleTap: (() -> Void)?

    func makeUIView(context: Context) -> PreviewScrollView {
        PreviewScrollView()
    }

    func updateUIView(_ view: PreviewScrollView, context: Context) {
        view.onSingleTap = onSingleTap
        view.onZoomChanged = onZoomChanged
        view.show(image, active: isActive)
    }
}

/// 이동과 확대는 스크롤 뷰 안에서 처리하고, 갤러리에는 확대 여부가 바뀔 때만 알린다.
final class PreviewScrollView: UIScrollView, UIScrollViewDelegate {
    private let photo = UIImageView()
    private var viewport = CGSize.zero
    private var zoomed = false
    var onZoomChanged: (Bool) -> Void = { _ in }
    var onSingleTap: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        contentInsetAdjustmentBehavior = .never
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        maximumZoomScale = 6
        addSubview(photo)

        let double = UITapGestureRecognizer(target: self, action: #selector(toggleZoom(_:)))
        double.numberOfTapsRequired = 2
        let single = UITapGestureRecognizer(target: self, action: #selector(tap))
        single.require(toFail: double)
        addGestureRecognizer(double)
        addGestureRecognizer(single)
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ image: UIImage, active: Bool) {
        if photo.image !== image {
            photo.image = image
            viewport = .zero
            setNeedsLayout()
            setZoomScale(1, animated: false)
        } else if !active && zoomScale != 1 {
            setZoomScale(1, animated: false)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = bounds.size
        guard size.width > 0, size.height > 0, let image = photo.image else { return }
        if size != viewport {
            let previous = viewport
            viewport = size
            let fit = min(size.width / image.size.width, size.height / image.size.height)
            let old = photo.frame
            let focus = CGPoint(x: (contentOffset.x + previous.width / 2 - old.minX) / max(old.width, 1),
                                y: (contentOffset.y + previous.height / 2 - old.minY) / max(old.height, 1))
            photo.bounds.size = CGSize(width: image.size.width * fit, height: image.size.height * fit)
            contentSize = photo.frame.size
            if previous != .zero && zoomed {
                contentOffset = CGPoint(
                    x: max(0, min(contentSize.width - size.width, focus.x * contentSize.width - size.width / 2)),
                    y: max(0, min(contentSize.height - size.height, focus.y * contentSize.height - size.height / 2))
                )
            }
        }
        photo.center = CGPoint(x: max(size.width, contentSize.width) / 2,
                               y: max(size.height, contentSize.height) / 2)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { photo }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        let next = zoomScale > 1.01
        guard zoomed != next else { return }
        zoomed = next
        onZoomChanged(next)
    }

    @objc private func tap() { onSingleTap?() }

    @objc private func toggleZoom(_ gesture: UITapGestureRecognizer) {
        if zoomed {
            setZoomScale(1, animated: true)
        } else {
            let point = gesture.location(in: photo)
            let size = CGSize(width: bounds.width / 2.5, height: bounds.height / 2.5)
            zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                            width: size.width, height: size.height), animated: true)
        }
    }
}
