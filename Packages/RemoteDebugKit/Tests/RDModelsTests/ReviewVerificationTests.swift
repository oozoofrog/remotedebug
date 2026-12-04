import Foundation
import Testing
@testable import RDModels

@Suite struct ReviewVerificationTests {
    private func sampleItem(
        checklist: [ReviewChecklistItem] = [],
        optionGroups: [ReviewOptionGroup] = [],
        draft: ReviewDraft? = nil,
        media: [ReviewMedia] = [
            ReviewMedia(id: "m1", kind: .document, role: .primary, name: "script.md", contentType: "text/markdown; charset=utf-8", size: 120, sha256: "aa"),
            ReviewMedia(id: "m2", kind: .audio, role: .primary, name: "voice.m4a", contentType: "audio/mp4", size: 2048, sha256: "bb"),
        ]
    ) -> ReviewItem {
        ReviewItem(
            id: "rv_111111111111",
            itemId: "content-1",
            sourceBot: "스위프티",
            title: "대본 및 나레이션 검수",
            createdAt: "2026-12-01T01:00:00Z",
            updatedAt: "2026-12-01T01:00:00Z",
            media: media,
            checklist: checklist,
            optionGroups: optionGroups,
            draft: draft
        )
    }

    @Test func approvalBlockersAndStructuredDecisionValidation() throws {
        let item = sampleItem(
            checklist: [
                ReviewChecklistItem(id: "c1", title: "오탈자 확인", required: true, source: .bot),
                ReviewChecklistItem(id: "c2", title: "JSON 구문", required: false, source: .system, autoStatus: .fail, autoMessage: "구문 오류")
            ],
            optionGroups: [
                ReviewOptionGroup(id: "g1", title: "썸네일 선택", required: true, maxSelections: 1, options: [
                    ReviewOption(id: "a", label: "안 A"),
                    ReviewOption(id: "b", label: "안 B"),
                ])
            ]
        )
        #expect(item.requiresInAppReview)

        // 필수 체크·필수 후보 미완료 상태에서는 승인 거부(verification_incomplete).
        let blocked = ReviewDecisionRequest(decision: .approve, note: "", revision: 1, decisionId: "dec-1", via: .app)
        #expect(ReviewRules.validateDecision(blocked, for: item)?.code == "verification_incomplete")

        // 첨부별 수정 요청이 하나라도 있으면 체크·후보가 완료되어도 승인 거부.
        let blockedByMedia = ReviewDecisionRequest(
            decision: .approve,
            note: "",
            revision: 1,
            decisionId: "dec-2",
            via: .app,
            checklist: [ReviewChecklistResult(id: "c1", state: .passed)],
            mediaDecisions: [ReviewMediaDecision(mediaId: "m2", verdict: .revise, note: "잡음")],
            selections: ["g1": ["a"]]
        )
        #expect(ReviewRules.validateDecision(blockedByMedia, for: item)?.code == "verification_incomplete")

        // 모두 충족하면 승인 통과.
        let validApprove = ReviewDecisionRequest(
            decision: .approve,
            note: "",
            revision: 1,
            decisionId: "dec-3",
            via: .app,
            checklist: [ReviewChecklistResult(id: "c1", state: .passed)],
            mediaDecisions: [ReviewMediaDecision(mediaId: "m1", verdict: .approve)],
            selections: ["g1": ["b"]]
        )
        #expect(ReviewRules.validateDecision(validApprove, for: item) == nil)

        // 별도 메모가 없어도 세부 코멘트·체크 실패·첨부 수정 요청이 있으면 revise 허용.
        let validReviseWithAnnotation = ReviewDecisionRequest(
            decision: .revise,
            note: "",
            revision: 1,
            decisionId: "dec-4",
            via: .mac,
            annotations: [
                ReviewAnnotation(
                    id: "ann-1",
                    mediaId: "m2",
                    anchor: .timecode(12.5),
                    body: "이 구간 속도 조절",
                    createdAt: "2026-12-01T01:10:00Z",
                    authorDevice: "Mac",
                    revision: 1
                )
            ]
        )
        #expect(ReviewRules.validateDecision(validReviseWithAnnotation, for: item) == nil)

        // 아무 사유 없이 빈 revise는 거절(단, 시스템 자동 검증 실패 항목이 있으면 허용되는 점도 확인).
        let noSystemFailItem = sampleItem()
        let emptyRevise = ReviewDecisionRequest(decision: .revise, note: "   ", revision: 1, decisionId: "dec-5", via: .app)
        #expect(ReviewRules.validateDecision(emptyRevise, for: noSystemFailItem)?.code == "bad_request")
    }

    @Test func backwardCompatibleDecisionRequestAndViaDecode() throws {
        // 기존 클라이언트는 note, via, checklist 등을 생략하거나 null로 보낼 수 있다.
        let minimal = #"{"decision":"approve","revision":2,"decisionId":"A-1"}"#
        let decoded = try RDJSON.decoder().decode(ReviewDecisionRequest.self, from: Data(minimal.utf8))
        #expect(decoded.note == "")
        #expect(decoded.via == .app)
        #expect(decoded.checklist == nil)

        // 요청 본문은 지정되지 않은 알 수 없는 via를 400(디코딩 실패)으로 거절하고, 응답 모델(ReviewDecision)은 하위 호환으로 .app으로 읽는다.
        let unknownViaRequest = #"{"decision":"hold","note":null,"revision":1,"decisionId":"A-2","via":"future_surface"}"#
        #expect(throws: DecodingError.self) {
            _ = try RDJSON.decoder().decode(ReviewDecisionRequest.self, from: Data(unknownViaRequest.utf8))
        }

        let storedDecisionUnknownVia = #"{"decision":"hold","note":"","revision":1,"decidedAt":"2026-12-01T02:05:00Z","deviceId":"d_1","deviceName":"폰","via":"future_surface","decisionId":"A-2"}"#
        let decodedStored = try RDJSON.decoder().decode(ReviewDecision.self, from: Data(storedDecisionUnknownVia.utf8))
        #expect(decodedStored.via == .app)
        #expect(decoded.note == "")
    }

    @Test func itemAndDraftValidationRules() {
        var bundleItem = sampleItem(media: [
            ReviewMedia(id: "web", kind: .webBundle, role: .primary, name: "site.zip", contentType: "application/zip", size: 512, sha256: "cc", entryPoint: "index.html")
        ])
        #expect(ReviewRules.validateItem(bundleItem) == nil)

        bundleItem.media[0].entryPoint = "../evil.html"
        #expect(ReviewRules.validateItem(bundleItem) != nil)

        // 일반 zip(.file)에 entryPoint가 있으면 거부.
        let badFile = sampleItem(media: [
            ReviewMedia(id: "f1", kind: .file, role: .primary, name: "archive.zip", contentType: "application/zip", size: 100, sha256: "dd", entryPoint: "index.html")
        ])
        #expect(ReviewRules.validateItem(badFile) != nil)

        // 좌표 경계 검증(0...1)
        let hostItem = sampleItem()
        let badPointDraft = ReviewDraftRequest(
            revision: 1,
            baseVersion: 0,
            annotations: [
                ReviewAnnotation(id: "a1", mediaId: "m1", anchor: .point(x: 1.2, y: 0.5), body: "범위 밖", createdAt: "2026-12-01T01:00:00Z", authorDevice: "iPhone", revision: 1)
            ]
        )
        #expect(ReviewRules.validateDraft(badPointDraft, for: hostItem) != nil)
    }

    @Test func draftUpdatedEventRoundTripsWithoutTypeCollision() throws {
        let draft = ReviewDraft(
            revision: 1,
            version: 3,
            updatedAt: "2026-12-01T01:20:00Z",
            updatedBy: "시험용 iPhone",
            note: "임시 메모",
            checklist: [ReviewChecklistResult(id: "c1", state: .passed)]
        )
        let event = CoreEvent.reviewDraftUpdated(
            ReviewDraftUpdatedEvent(reviewId: "rv_111111111111", draft: draft, deviceId: "d_1", deviceName: "iPhone", nodeName: "rd-phone-1")
        )
        let encoded = try RDJSON.encoder().encode(event)
        let decoded = try RDJSON.decoder().decode(CoreEvent.self, from: encoded)
        #expect(decoded == event)
        #expect(decoded.type == "review-draft-updated")
    }

    @Test func reviewModeAndPresentationHelpers() throws {
        let thumb = ReviewMedia(id: "thumb", kind: .image, role: .thumbnail, name: "thumb.png", contentType: "image/png", size: 100, sha256: "t")
        let compare = ReviewMedia(id: "compare", kind: .video, role: .primary, name: "compare.mp4", contentType: "video/mp4", size: 200, sha256: "c")
        let sam = ReviewMedia(id: "sam", kind: .video, role: .primary, name: "sam.mp4", contentType: "video/mp4", size: 200, sha256: "s")
        let baseline = ReviewMedia(id: "baseline", kind: .video, role: .primary, name: "baseline.mp4", contentType: "video/mp4", size: 200, sha256: "b")
        let sub = ReviewMedia(id: "sub", kind: .subtitle, role: .primary, name: "sam.vtt", contentType: "text/vtt; charset=utf-8", size: 50, sha256: "v", forMedia: "sam")

        let choiceGroup = ReviewOptionGroup(
            id: "pick",
            title: "가장 좋은 후보 선택",
            required: true,
            maxSelections: 1,
            options: [
                ReviewOption(id: "sam", label: "SAM 2.1", mediaId: "sam"),
                ReviewOption(id: "baseline", label: "Baseline", mediaId: "baseline"),
            ]
        )

        // 단일 선택 후보 그룹 + 시스템 점검만(또는 선택적 사람 체크만) 있으면 mode 생략 시 자동 .choice.
        let autoChoice = sampleItem(
            checklist: [
                ReviewChecklistItem(id: "sys_c", title: "비교", source: .system, autoStatus: .pass),
                ReviewChecklistItem(id: "opt", title: "메모 참고", required: false, source: .bot),
            ],
            optionGroups: [choiceGroup],
            media: [thumb, compare, sam, baseline, sub]
        )
        #expect(autoChoice.effectiveMode == .choice)
        #expect(autoChoice.primaryChoiceGroup == choiceGroup)
        #expect(autoChoice.inspectableMedia.map(\.id) == ["compare", "sam", "baseline"])
        #expect(autoChoice.referenceMedia(for: choiceGroup).map(\.id) == ["compare"])
        #expect(autoChoice.option(forMediaID: "sam", in: choiceGroup)?.id == "sam")
        #expect(autoChoice.option(forMediaID: "compare", in: choiceGroup) == nil)
        #expect(autoChoice.selectedOptionLabels(from: ["pick": ["baseline"]]) == ["Baseline"])
        #expect(autoChoice.humanChecklist.map(\.id) == ["opt"])
        #expect(autoChoice.systemChecklist.map(\.id) == ["sys_c"])

        // 썸네일만 단독으로 있을 때는 inspectableMedia가 썸네일을 포함한다.
        let thumbOnly = sampleItem(media: [thumb, sub])
        #expect(thumbOnly.inspectableMedia.map(\.id) == ["thumb"])

        // 필수 사람 체크리스트가 있으면 자동 mode는 .standard이지만, 명시적 .choice가 우선한다.
        var requiredCheckItem = autoChoice
        requiredCheckItem.checklist.append(ReviewChecklistItem(id: "req", title: "필수", required: true, source: .bot))
        #expect(requiredCheckItem.effectiveMode == .standard)
        requiredCheckItem.mode = .choice
        #expect(requiredCheckItem.effectiveMode == .choice)

        // 명시적 mode: .standard는 자동 .choice를 끈다.
        var forcedStandard = autoChoice
        forcedStandard.mode = .standard
        #expect(forcedStandard.effectiveMode == .standard)

        // 알 수 없는 mode 문자열은 하위 호환으로 nil로 디코딩된다.
        let rawFuture = #"{"id":"rv_future","title":"t","createdAt":"2026-12-01T01:00:00Z","reviewUrl":"https://e.com","mode":"future_mode"}"#
        let decodedFuture = try RDJSON.decoder().decode(ReviewItem.self, from: Data(rawFuture.utf8))
        #expect(decodedFuture.mode == nil)

        // ReviewMode JSON 왕복 확인.
        var encodedItem = autoChoice
        encodedItem.mode = .choice
        let roundTripped = try RDJSON.decoder().decode(ReviewItem.self, from: RDJSON.encoder().encode(encodedItem))
        #expect(roundTripped.mode == .choice)
    }
}
