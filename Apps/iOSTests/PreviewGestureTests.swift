import PhoneClientKit
import RDModels
import SwiftUI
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

/// 파일 탭 레이아웃·상태 불변량 자동 UI 린트(좁은 iPad 사이드바·중복 섹션·선택 행 대비).
@MainActor
struct FilesUILintTests {
    private func measure<V: View>(_ view: V, width: CGFloat, height: CGFloat = 400) -> (size: CGSize, view: UIView) {
        let controller = UIHostingController(rootView: view)
        controller.safeAreaRegions = []
        let size = controller.sizeThatFits(in: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: max(height, size.height)))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.frame = CGRect(x: 0, y: 0, width: width, height: max(height, size.height))
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        return (size, controller.view)
    }

    private func collectSubviews(of root: UIView) -> [UIView] {
        var result: [UIView] = [root]
        for child in root.subviews {
            result.append(contentsOf: collectSubviews(of: child))
        }
        return result
    }

    private func makeRealisticState() -> PhoneViewState {
        let p1 = ResourceProject(id: "aaa111222333", name: "BrowserHubMobile")
        let p2a = ResourceProject(id: "bbb111222333", name: "DesignWorkbenchStudio")
        let p2b = ResourceProject(id: "ccc444555666", name: "DesignWorkbenchStudio")
        let link1 = ResourceDescriptor(
            id: "r_link1",
            name: "BrowserHub Mac 페어링 (Tailnet Lock 서명 완료)",
            size: 0,
            sha256: ResourceDescriptor.linkHash("browserhub://pair?v=1"),
            publishedAt: Date(timeIntervalSince1970: 1_797_000_100),
            link: "browserhub://pair?v=1&token=abcdef",
            project: p1
        )
        let doc1 = ResourceDescriptor(
            id: "r_doc1",
            name: "Cydeck_설계문서_8_51까지.md",
            size: 20_480,
            sha256: String(repeating: "a", count: 64),
            publishedAt: Date(timeIntervalSince1970: 1_797_000_050),
            project: p2a
        )
        let img1 = ResourceDescriptor(
            id: "r_img1",
            name: "앱아이콘_시안.png",
            size: 21_500_000,
            sha256: String(repeating: "b", count: 64),
            publishedAt: Date(timeIntervalSince1970: 1_797_000_040),
            project: p2b
        )
        let received = ReceivedFile(
            url: URL(fileURLWithPath: "/tmp/앱아이콘_시안.png"),
            size: 21_500_000,
            modifiedAt: Date(timeIntervalSince1970: 1_797_000_040),
            sha256: String(repeating: "b", count: 64),
            resourceID: "r_img1",
            isAppManaged: true
        )
        var state = PhoneViewState()
        state.host = PairedHost(hostId: "h1", hostName: "Mac", fqdn: "mac.example.ts.net", pairedAt: .now)
        state.resources = [link1, doc1, img1]
        state.receivedFiles = [received]
        state.resourcesLoadedAt = .now
        return state
    }

    @Test("좁은 iPad 사이드바 폭(268pt)에서도 FilesFilterBar 칩이 여러 줄 원형으로 꺾이지 않는다")
    func filterBarChipsStaySingleLineInNarrowIPadSidebar() {
        let state = makeRealisticState()
        let browser = FilesBrowserState()
        let listing = FilesListing(state: state, browser: browser)

        var heights: [CGFloat: CGFloat] = [:]
        for width in [CGFloat(268), CGFloat(340), CGFloat(370)] {
            let measured = measure(
                FilesFilterBar(listing: listing, browser: browser)
                    .padding(.horizontal, 12),
                width: width,
                height: 180
            )
            heights[width] = measured.size.height
            // 1행(프로젝트·받은 파일만) + 2행(범주 칩) + 저장됨 캡션 합계는 105pt 이하여야 한다.
            #expect(measured.size.height <= 105, "FilesFilterBar height \(measured.size.height)pt at width \(width)pt suggests wrapped chips")

            for subview in collectSubviews(of: measured.view) {
                if let button = subview as? UIButton, !button.isHidden, button.bounds.width > 0 {
                    #expect(button.bounds.height <= 36, "Chip button wrapped vertically (\(button.bounds.height)pt) at width \(width)pt")
                }
            }
        }
        if let narrow = heights[268], let wide = heights[370] {
            #expect(abs(narrow - wide) <= 1, "Narrow width (268pt: \(narrow)pt) wrapped compared to wide width (370pt: \(wide)pt)")
        }
    }

    @Test("경로가 다른 동일 이름 프로젝트는 중복 섹션 헤더나 중복 필터 항목을 만들지 않는다")
    func duplicateProjectNamesMergeIntoSingleSectionAndFilter() {
        let state = makeRealisticState()
        let browser = FilesBrowserState()
        let listing = FilesListing(state: state, browser: browser)

        let areaTitles = listing.areas.map(\.title)
        #expect(Set(areaTitles).count == areaTitles.count, "Duplicate project titles in filter: \(areaTitles)")
        #expect(areaTitles.filter { $0 == "DesignWorkbenchStudio" }.count == 1)

        let macEntries = listing.filtered.filter { $0.resource != nil }
        let listSectionTitles = FilesListing.macProjectSections(from: macEntries).map(\.title)
        #expect(Set(listSectionTitles).count == listSectionTitles.count, "Duplicate list section titles: \(listSectionTitles)")
        #expect(listSectionTitles.filter { $0 == "DesignWorkbenchStudio" }.count == 1)

        let gridSectionTitles = listing.gridSections(state: state, browser: browser).map(\.title)
        #expect(Set(gridSectionTitles).count == gridSectionTitles.count, "Duplicate grid section titles: \(gridSectionTitles)")
    }

    @Test("선택된 iPad 행과 상태 배지·격자 카드가 정상 크기로 렌더링된다")
    func selectedRowsAndStatusPillRenderWithoutClipping() {
        let state = makeRealisticState()
        let browser = FilesBrowserState()
        let listing = FilesListing(state: state, browser: browser)
        let link = state.resources.first { $0.isLink }!
        let file = listing.items.first { $0.received != nil }!

        let selectedLink = measure(
            LinkRow(resource: link, areaCaption: nil, isSelected: true).padding(8),
            width: 320,
            height: 80
        )
        #expect(selectedLink.size.height >= 44 && selectedLink.size.height <= 76)

        let pill = measure(
            FileStatusPill(item: file, isSelected: true),
            width: 120,
            height: 44
        )
        #expect(pill.size.height > 0 && pill.size.height <= 28)
    }
}

@MainActor
@Suite struct PhoneViewStateErrorTests {
    private let host = PairedHost(
        hostId: "h_test",
        hostName: "Test Mac",
        fqdn: "test-mac.tail1234.ts.net",
        pairedAt: Date(timeIntervalSince1970: 1_794_387_600)
    )

    @Test("상단 오류 배너는 빌드 새로고침 오류를 중복으로 보이지 않는다")
    func topBannerSuppressesDuplicateRefreshError() {
        let generic = HostAPIError(status: 0, code: HostAPIError.connectionFailedCode, message: "").userMessage
        var state = PhoneViewState(phase: .paired, host: host, tunnel: .connected)
        state.refreshError = generic
        state.refreshErrorCode = HostAPIError.connectionFailedCode
        state.lastError = generic
        #expect(state.topBannerError == nil)

        state.lastError = ClientModel.reopenFailedMessage
        #expect(state.topBannerError == ClientModel.reopenFailedMessage)

        state.host = nil
        state.lastError = generic
        #expect(state.topBannerError == HostAPIError.reachableConnectionFailedMessage)
    }

    @Test("새로고침 오류 문구는 새로고침 중 숨기고 연결 상태에 맞게 바뀐다")
    func displayedRefreshErrorHidesWhileRefreshingAndAdaptsToReachability() {
        let generic = HostAPIError(status: 0, code: HostAPIError.connectionFailedCode, message: "").userMessage
        let notPaired = HostAPIError(status: 403, code: "not_paired", message: "").userMessage

        var state = PhoneViewState(phase: .paired, host: host, tunnel: .connected)
        state.refreshError = generic
        state.refreshErrorCode = HostAPIError.connectionFailedCode
        state.isRefreshing = true
        #expect(state.displayedRefreshError == nil)

        state.isRefreshing = false
        #expect(state.displayedRefreshError == HostAPIError.reachableConnectionFailedMessage)

        state.refreshErrorCode = HostAPIError.timedOutCode
        #expect(state.displayedRefreshError == HostAPIError.reachableTimedOutMessage)

        state.tunnel = .off
        #expect(state.displayedRefreshError == generic)

        state.directLink = .network
        #expect(state.displayedRefreshError == HostAPIError.reachableTimedOutMessage)

        state.refreshError = notPaired
        state.refreshErrorCode = "not_paired"
        #expect(state.displayedRefreshError == notPaired)
    }
}
