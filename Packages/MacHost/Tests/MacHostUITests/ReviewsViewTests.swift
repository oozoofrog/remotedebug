import AppKit
import Foundation
@testable import MacHostKit
@testable import MacHostUI
import RDModels
import SwiftUI
import Testing

@MainActor
@Suite("Mac 검토 화면과 사이드바")
struct ReviewsViewTests {
    @Test func reviewsTabLivesInDailySidebarAndRendersAtMinimumWindowSize() async throws {
        #expect(SidebarItem.daily.contains(.reviews))
        #expect(!SidebarItem.occasional.contains(.reviews))

        let tmp = try UITempDir("reviews-view")
        let model = await PreviewFactory.makeModel(.sharing, root: tmp.url)

        let rootHost = NSHostingView(rootView: RootView(selection: .reviews).environment(model))
        rootHost.frame = NSRect(x: 0, y: 0, width: 760, height: 520)
        rootHost.layoutSubtreeIfNeeded()

        let composeHost = NSHostingView(rootView: ReviewComposeSheet().environment(model))
        composeHost.frame = NSRect(x: 0, y: 0, width: 620, height: 600)
        composeHost.layoutSubtreeIfNeeded()
    }
}
