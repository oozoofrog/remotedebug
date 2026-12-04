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

    @Test func choiceModeAndLoopDefaultsRenderCleanly() async throws {
        let tmp = try UITempDir("reviews-choice")
        let model = await PreviewFactory.makeModel(.sharing, root: tmp.url)
        let editor = ReviewDraftEditor()

        let shortClip = ReviewMedia(id: "sam", kind: .video, role: .primary, name: "sam.mp4", contentType: "video/mp4", size: 100, sha256: "a", durationSeconds: 6)
        let longClip = ReviewMedia(id: "long", kind: .video, role: .primary, name: "long.mp4", contentType: "video/mp4", size: 100, sha256: "b", durationSeconds: 30)
        let noDuration = ReviewMedia(id: "unknown", kind: .video, role: .primary, name: "unknown.mp4", contentType: "video/mp4", size: 100, sha256: "c")

        #expect(editor.effectiveLooping(for: shortClip))
        #expect(!editor.effectiveLooping(for: longClip))
        #expect(!editor.effectiveLooping(for: noDuration))
        editor.loopPlaybackOverride = false
        #expect(!editor.effectiveLooping(for: shortClip))
        editor.loopPlaybackOverride = true
        #expect(editor.effectiveLooping(for: longClip))

        editor.selectedMediaID = "sam"
        editor.isMediaCurrentlyPlaying = true
        editor.selectMedia("long")
        #expect(editor.selectedMediaID == "long")
        #expect(editor.shouldAutoplayOnMediaSwitch)

        let item = ReviewItem(
            id: "rv_choice1",
            title: "후보 고르기",
            summary: "가장 좋은 하나만 선택해 주세요.",
            createdAt: "2026-12-01T01:00:00Z",
            updatedAt: "2026-12-01T01:00:00Z",
            media: [shortClip, longClip],
            checklist: [
                ReviewChecklistItem(id: "sys_sam", title: "동영상 확인", source: .system, autoStatus: .pass, mediaId: "sam")
            ],
            optionGroups: [
                ReviewOptionGroup(id: "pick", title: "최고의 영상", required: true, options: [
                    ReviewOption(id: "a", label: "후보 A", mediaId: "sam"),
                    ReviewOption(id: "b", label: "후보 B", mediaId: "long"),
                ])
            ]
        )
        let stored = StoredReview(item: item)
        editor.sync(with: stored, force: true)
        #expect(editor.selectedMediaID == "sam")
        #expect(editor.loopPlaybackOverride == nil)
        #expect(!editor.shouldAutoplayOnMediaSwitch)

        let canvasHost = NSHostingView(rootView: ReviewContentCanvas(stored: stored, editor: editor).environment(model))
        canvasHost.frame = NSRect(x: 0, y: 0, width: 640, height: 520)
        canvasHost.layoutSubtreeIfNeeded()

        let inspectorHost = NSHostingView(rootView: ReviewInspectorView(stored: stored, editor: editor) { _ in }.environment(model))
        inspectorHost.frame = NSRect(x: 0, y: 0, width: 320, height: 640)
        inspectorHost.layoutSubtreeIfNeeded()
    }
}
