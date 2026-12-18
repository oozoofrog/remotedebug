import Foundation
import RDModels
import Testing
@testable import MacHostKit

final class FakeReviewNotifier: ReviewNotifyTransport, @unchecked Sendable {
    struct Call: Sendable {
        var target: ReviewNotifyTarget
        var decision: ReviewDecisionKind
        var decisionId: String
        var decisionFilePath: String?
        var idempotencyKey: String
    }

    private let lock = NSLock()
    private var handler: @Sendable (ReviewNotifyTarget, ReviewDecisionDocument, String?, String) -> String?
    private var recorded: [Call] = []

    init(_ handler: @escaping @Sendable (ReviewNotifyTarget, ReviewDecisionDocument, String?, String) -> String? = { _, _, _, _ in nil }) {
        self.handler = handler
    }

    func deliver(
        _ target: ReviewNotifyTarget,
        document: ReviewDecisionDocument,
        decisionFilePath: String?,
        idempotencyKey: String
    ) async -> String? {
        let fn = lock.withLock { () -> @Sendable (ReviewNotifyTarget, ReviewDecisionDocument, String?, String) -> String? in
            recorded.append(Call(
                target: target,
                decision: document.decision,
                decisionId: document.decisionId,
                decisionFilePath: decisionFilePath,
                idempotencyKey: idempotencyKey
            ))
            return handler
        }
        return fn(target, document, decisionFilePath, idempotencyKey)
    }

    var calls: [Call] { lock.withLock { recorded } }

    func setHandler(_ next: @escaping @Sendable (ReviewNotifyTarget, ReviewDecisionDocument, String?, String) -> String?) {
        lock.withLock { handler = next }
    }
}

final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
}

@MainActor
@Suite("검토 무토큰 푸시 전달과 kqueue 대기")
struct ReviewNotifyDeliveryTests {
    @Test func legacyStoredReviewDecodesWithoutNewKeys() throws {
        let item = ReviewItem(
            id: "rv_legacy000001",
            title: "레거시 검토",
            reviewUrl: "https://example.com/r",
            revision: 1,
            state: .pending,
            createdAt: "2026-12-01T00:00:00Z",
            updatedAt: "2026-12-01T00:00:00Z",
            media: []
        )
        let itemData = try RDJSON.encoder().encode(item)
        let itemJSON = String(decoding: itemData, as: UTF8.self)
        let legacyJSON = #"[{"item":\#(itemJSON),"callbackUrl":"http://127.0.0.1:8080/hook","hasCallbackToken":false,"mediaSources":{}}]"#
        let decoded = try RDJSON.decoder().decode([StoredReview].self, from: Data(legacyJSON.utf8))
        #expect(decoded.count == 1)
        #expect(decoded[0].id == "rv_legacy000001")
        #expect(decoded[0].notifyTargets.isEmpty)
        #expect(decoded[0].webhookDelivery == nil)
        #expect(decoded[0].notifyDeliveries.isEmpty)
    }

    @Test func callerContextAutoResolvesAndRespectsOptOutAndCallbackCompat() {
        let paseoEnv = ["PASEO_AGENT_ID": "agent_99", "PASEO_HOME": "/Users/me/.paseo", "ORCA_TERMINAL_HANDLE": "term_1"]
        let paseoCaller = ReviewCallerContext.current(environment: paseoEnv)
        let plainSpec = ReviewSpec(title: "T", reviewUrl: "https://example.com")
        // notify 생략 + callbackUrl 없음 -> Paseo 자동 감지(최우선).
        #expect(ReviewCallerContext.resolve(spec: plainSpec, caller: paseoCaller) == [
            .paseo(agentId: "agent_99", home: "/Users/me/.paseo", behavior: .queue, onHold: false),
        ])

        // callbackUrl이 있으면 notify 생략 시 기존 웹훅 호환을 지켜 자동 추가하지 않는다.
        let webhookSpec = ReviewSpec(title: "T", reviewUrl: "https://example.com", callbackUrl: "http://127.0.0.1:47123/h")
        #expect(ReviewCallerContext.resolve(spec: webhookSpec, caller: paseoCaller).isEmpty)

        // 명시적 "none"은 자동 감지를 끈다.
        let noneSpec = ReviewSpec(title: "T", reviewUrl: "https://example.com", notify: .disabled)
        #expect(ReviewCallerContext.resolve(spec: noneSpec, caller: paseoCaller).isEmpty)

        // 혼합 배열 ["auto", orca]는 중복 없이 합친다.
        let collabSpec = ReviewSpec(title: "T", reviewUrl: "https://example.com", notify: .list([
            .auto,
            .target(.orca(target: "bot:스위프티", chat: "c1")),
            .target(.paseo(agentId: "agent_99", home: "/Users/me/.paseo")),
        ]))
        #expect(ReviewCallerContext.resolve(spec: collabSpec, caller: paseoCaller).count == 2)

        // Orca 터미널 자동 감지.
        let orcaCaller = ReviewCallerContext.current(environment: ["ORCA_TERMINAL_HANDLE": "term_xyz"])
        #expect(ReviewCallerContext.resolve(spec: plainSpec, caller: orcaCaller) == [
            .orca(target: "term_xyz", chat: nil, item: nil, messageType: .handoff, onHold: false),
        ])
    }

    @Test func partialFailureRetriesOnlyFailedTargetWithoutDuplicateWakeups() async throws {
        let tmp = try TempDir()
        let paths = HostPaths(root: tmp.path("state"))
        let core = FakeHostCore()
        let webhook = FakeWebhook()
        let orcaAttempts = AtomicCounter()
        let notifier = FakeReviewNotifier { target, _, _, _ in
            switch target {
            case .paseo:
                return nil
            case .orca:
                return orcaAttempts.next() == 1 ? "orca 종료 코드 1" : nil
            }
        }
        let desk = ReviewDesk(paths: paths, core: core, tokens: MemoryReviewTokenStore(), transport: webhook, notifier: notifier, sleep: { _ in })
        desk.load()
        _ = await desk.activate()

        let spec = ReviewSpec(
            title: "협업 검토",
            reviewUrl: "https://example.com/r",
            callbackUrl: "http://127.0.0.1:47123/hook",
            notify: .list([
                .target(.paseo(agentId: "agent_coord")),
                .target(.orca(target: "bot:스위프티")),
            ])
        )
        let stored = try await desk.register(spec, project: nil)
        _ = try await desk.decideLocally(
            id: stored.id,
            request: ReviewDecisionRequest(decision: .revise, note: "자막 수정", revision: 1, decisionId: "dec-collab-1", via: .mac)
        )
        await desk.waitForDeliveries()

        let updated = try #require(desk.find(stored.id))
        #expect(updated.item.delivery?.state == ReviewDeliveryState.delivered)
        // 웹훅 1회, Paseo 1회(재시도 중복 없음!), Orca 2회(실패 후 1회 재시도).
        #expect(webhook.requests.withLock { $0.count } == 1)
        let paseoCalls = notifier.calls.filter { $0.target.kindName == "paseo" }
        let orcaCalls = notifier.calls.filter { $0.target.kindName == "orca" }
        #expect(paseoCalls.count == 1)
        #expect(orcaCalls.count == 2)
        #expect(orcaCalls[0].idempotencyKey == orcaCalls[1].idempotencyKey)
        #expect(paseoCalls[0].decisionFilePath == paths.reviewDecisionURL(forID: stored.id).path)
    }

    @Test func holdSkipsDefaultNotifyAndClearsCoreDeliveryState() async throws {
        let tmp = try TempDir()
        let paths = HostPaths(root: tmp.path("state"))
        let core = FakeHostCore()
        let notifier = FakeReviewNotifier()
        let desk = ReviewDesk(paths: paths, core: core, tokens: MemoryReviewTokenStore(), notifier: notifier, sleep: { _ in })
        desk.load()
        _ = await desk.activate()

        let spec = ReviewSpec(
            title: "보류 테스트",
            reviewUrl: "https://example.com/r",
            notify: .list([.target(.paseo(agentId: "agent_idle", onHold: false))])
        )
        let stored = try await desk.register(spec, project: nil)
        desk.receive(ReviewDecidedEvent(
            reviewId: stored.id,
            revision: 1,
            decision: .hold,
            note: "나중에 확인",
            decisionId: "dec-hold-1",
            via: .app,
            decidedAt: "2026-12-03T07:00:00Z",
            deviceId: "d1",
            deviceName: "eyephone",
            nodeName: "rd-phone-test"
        ))
        await desk.waitForDeliveries()
        // iPhone 동기화 Task 완료 여유
        try? await Task.sleep(for: .milliseconds(50))

        #expect(notifier.calls.isEmpty)
        let afterHold = try #require(desk.find(stored.id))
        #expect(afterHold.item.delivery?.state == ReviewDeliveryState.none)
        #expect(core.coreReviews[stored.id]?.item.delivery?.state == ReviewDeliveryState.none)

        // 수동 redeliver는 notify-only 검토에서도 동작한다.
        try desk.redeliver(stored.id)
        await desk.waitForDeliveries()
        #expect(notifier.calls.count == 1)
        #expect(desk.find(stored.id)?.item.delivery?.state == ReviewDeliveryState.delivered)
    }

    @Test func reviewDecisionWaiterWakesOnKqueueDecisionRevisionAndWithdraw() async throws {
        let tmp = try TempDir()
        let paths = HostPaths(root: tmp.path("state"))
        let core = FakeHostCore()
        let notifier = FakeReviewNotifier()
        let desk = ReviewDesk(paths: paths, core: core, tokens: MemoryReviewTokenStore(), notifier: notifier, sleep: { _ in })
        desk.load()

        let spec = ReviewSpec(title: "대기 테스트", reviewUrl: "https://example.com/r", itemId: "SE-WAIT-1", sourceBot: "스위프티", notify: .disabled)
        let stored = try await desk.register(spec, project: nil)

        // 1. 비동기 kqueue 깨우기(hold는 건너뛰고 revise에서 깨워야 함).
        let waitTask = Task {
            await ReviewDecisionWaiter.wait(
                options: .init(reviewKey: "SE-WAIT-1", expectedRevision: 1, includeHold: false, timeoutSeconds: 5),
                paths: paths
            )
        }
        try? await Task.sleep(for: .milliseconds(100))
        _ = try await desk.decideLocally(
            id: stored.id,
            request: ReviewDecisionRequest(decision: .hold, note: "보류", revision: 1, decisionId: "dec-w-hold", via: .mac)
        )
        try? await Task.sleep(for: .milliseconds(100))
        _ = try await desk.decideLocally(
            id: stored.id,
            request: ReviewDecisionRequest(decision: .revise, note: "수정 필요", revision: 1, decisionId: "dec-w-revise", via: .mac)
        )

        let result = await waitTask.value
        #expect(result.exitCode == 0)
        #expect(result.output.ok)
        #expect(result.output.decision?.decision == .revise)
        #expect(result.output.decision?.decisionId == "dec-w-revise")

        // 2. 이미 결정된 항목은 race 없이 즉시 반환한다.
        let immediate = await ReviewDecisionWaiter.wait(
            options: .init(reviewKey: stored.id, expectedRevision: 1, timeoutSeconds: 2),
            paths: paths
        )
        #expect(immediate.exitCode == 0)
        #expect(immediate.output.decision?.decisionId == "dec-w-revise")

        // 3. afterDecisionId로 이전 결정을 건너뛰면 타임아웃(124).
        let timedOut = await ReviewDecisionWaiter.wait(
            options: .init(reviewKey: stored.id, expectedRevision: 1, afterDecisionId: "dec-w-revise", timeoutSeconds: 0.2),
            paths: paths
        )
        #expect(timedOut.exitCode == 124)
        #expect(timedOut.output.timedOut == true)

        // 4. 새 수정본 등록 후 철회 시 withdrawn으로 즉시 깨어난다.
        _ = try await desk.register(spec, project: nil)
        let withdrawWait = Task {
            await ReviewDecisionWaiter.wait(
                options: .init(reviewKey: stored.id, expectedRevision: 2, timeoutSeconds: 5),
                paths: paths
            )
        }
        try? await Task.sleep(for: .milliseconds(100))
        try await desk.withdraw(stored.id)
        let withdrawnResult = await withdrawWait.value
        #expect(withdrawnResult.exitCode == 0)
        #expect(withdrawnResult.output.withdrawn == true)
        #expect(withdrawnResult.output.state == .withdrawn)
    }

    @Test func sanitizedEnvironmentAndCompactMessageBounds() {
        let transport = ProcessReviewNotifyTransport(homeDirectory: "/Users/tester")
        let env = transport.sanitizedEnvironment()
        #expect(env["ORCA_CLI_COMMAND"] == nil)
        #expect(env["ORCA_ENVIRONMENT"] == nil)
        #expect(env["ORCA_TERMINAL_HANDLE"] == nil)
        #expect(env["ORCA_AGENT_SESSION_ID"] == nil)
        #expect(env["ORCA_SESSION_ID"] == nil)
        #expect(env["PASEO_AGENT_ID"] == nil)
        #expect(env["PASEO_HOST"] == nil)
        #expect(env["PATH"]?.contains("/usr/bin") == true)

        let item = ReviewItem(
            id: "rv_msg1",
            itemId: "SE-99",
            sourceBot: "스위프티",
            title: "긴 메모 테스트",
            revision: 3,
            state: .revisionRequested,
            createdAt: "2026-12-03T00:00:00Z",
            updatedAt: "2026-12-03T01:00:00Z",
            media: []
        )
        let longNote = String(repeating: "가", count: 1200)
        let annotations = (1...12).map { i in
            ReviewAnnotation(
                id: "a\(i)",
                mediaId: "m1",
                anchor: .timecode(Double(i)),
                body: "주석 내용 \(i)",
                createdAt: "2026-12-03T01:00:00Z",
                authorDevice: "eyephone",
                revision: 3
            )
        }
        let decision = ReviewDecision(
            decision: .revise,
            note: longNote,
            revision: 3,
            decidedAt: "2026-12-03T01:00:00Z",
            deviceId: "d1",
            deviceName: "eyephone",
            via: .app,
            decisionId: "dec-99",
            annotations: annotations,
            selections: ["thumb": ["opt-b"]]
        )
        let doc = ReviewDecisionDocument(item: item, decision: decision)
        let body = ReviewNotifyMessage.body(for: doc, decisionFilePath: "/tmp/rv_msg1.json")
        #expect(body.contains("decisionId: dec-99"))
        #expect(body.contains("decisionFile: /tmp/rv_msg1.json"))
        #expect(body.contains("외 7건"))
        #expect(body.count < 2000)
    }

    @Test func securityAndEdgeCaseRegressions() async throws {
        let tmp = try TempDir()
        let paths = HostPaths(root: tmp.path("state"))
        try FileManager.default.createDirectory(at: paths.reviewDecisionsDir, withIntermediateDirectories: true)
        try Data("[]".utf8).write(to: paths.reviewsFile)

        // 1. Path traversal in resolveReviewID is rejected.
        #expect(ReviewDecisionWaiter.resolveReviewID(key: "../../reviews", paths: paths) == nil)
        #expect(ReviewDecisionWaiter.resolveReviewID(key: "../reviews", paths: paths) == nil)

        // 2. Non-finite / overflowing timeout values are rejected instead of trapping.
        for bad in ["inf", "nan", "1e15", "0", "-5"] {
            if case .success = ReviewDecisionWaiter.parse(arguments: ["rv_1234567890ab", "--timeout", bad]) {
                Issue.record("Should reject timeout \(bad)")
            }
        }

        // 3. ReviewCallerContext decodes empty strings from `rd review` JSON to nil.
        let emptyCaller = try #require(ReviewCallerContext.decode(#"{"paseoAgentId":"","paseoHome":"  ","orcaTerminalHandle":""}"#))
        #expect(emptyCaller.isEmpty)
        #expect(emptyCaller.paseoAgentId == nil && emptyCaller.paseoHome == nil && emptyCaller.orcaTerminalHandle == nil)

        // 4. ProcessReviewNotifyTransport sanitizes invalid-target errors without leaking paths.
        let transport = ProcessReviewNotifyTransport(homeDirectory: "/Users/tester")
        let sampleItem = ReviewItem(id: "rv_sec1", title: "보안", revision: 1, state: .approved,
                                    createdAt: "2026-12-03T00:00:00Z", updatedAt: "2026-12-03T00:00:00Z", media: [])
        let sampleDecision = ReviewDecision(decision: .approve, note: "", revision: 1, decidedAt: "2026-12-03T00:00:00Z",
                                            deviceId: "d1", deviceName: "Mac", via: .mac, decisionId: "dec-sec-1")
        let err = await transport.deliver(
            .paseo(agentId: "agent_1", home: "/Users/secret/../etc"),
            document: ReviewDecisionDocument(item: sampleItem, decision: sampleDecision),
            decisionFilePath: nil,
            idempotencyKey: "k1"
        )
        #expect(err != nil && !(err?.contains("/Users/secret") ?? false))

        // 5. Unparseable persisted callbackUrl marks webhook failed instead of spinning.
        let badStored = StoredReview(
            item: ReviewItem(
                id: "rv_badurl0001",
                title: "잘못된 웹훅",
                revision: 1,
                state: .approved,
                createdAt: "2026-12-03T00:00:00Z",
                updatedAt: "2026-12-03T00:00:00Z",
                media: [],
                decision: sampleDecision,
                delivery: ReviewDelivery(state: .pending)
            ),
            callbackUrl: "http://[::1",
            webhookDelivery: ReviewDelivery(state: .pending)
        )
        try JSONFile<[StoredReview]>(url: paths.reviewsFile).save([badStored])
        let fixedNow = try #require(ISO8601DateFormatter().date(from: "2026-12-04T00:00:00Z"))
        let desk = ReviewDesk(paths: paths, core: FakeHostCore(), tokens: MemoryReviewTokenStore(), notifier: FakeReviewNotifier(), now: { fixedNow }, sleep: { _ in })
        desk.load()
        await desk.waitForDeliveries()
        #expect(desk.find("rv_badurl0001")?.item.delivery?.state == ReviewDeliveryState.failed)
    }

    @Test func orcaAgentSessionIDAndProcArgs2ParsingAndRequestIDPID() {
        // ORCA_AGENT_SESSION_ID가 ORCA_SESSION_ID·ORCA_TERMINAL_HANDLE보다 우선한다.
        let env = [
            "ORCA_AGENT_SESSION_ID": "260ded5a-b849-415a-b955-ea30f1e3d48a",
            "ORCA_SESSION_ID": "old-session",
            "ORCA_TERMINAL_HANDLE": "term_fallback",
        ]
        let ctx = ReviewCallerContext.current(environment: env)
        #expect(ctx.orcaSessionId == "260ded5a-b849-415a-b955-ea30f1e3d48a")
        #expect(ctx.autoTarget() == .orca(target: "orca_session_id:260ded5a-b849-415a-b955-ea30f1e3d48a", chat: nil, item: nil, messageType: .handoff, onHold: false))

        // KERN_PROCARGS2 버퍼 파싱(허용된 키만 수집, 비밀 키는 무시).
        var raw = Data()
        var argc: Int32 = 2
        withUnsafeBytes(of: &argc) { raw.append(contentsOf: $0) }
        raw.append(contentsOf: "/usr/local/bin/codex\0\0\0".utf8)
        raw.append(contentsOf: "codex\0app-server\0".utf8)
        raw.append(contentsOf: "SECRET_TOKEN=do-not-read\0".utf8)
        raw.append(contentsOf: "PASEO_AGENT_ID=49f618f0-0058-443f-9db0-4c91a4b7c2bf\0".utf8)
        raw.append(contentsOf: "PASEO_HOME=/Users/me/.paseo\0".utf8)
        raw.append(contentsOf: "ORCA_AGENT_SESSION_ID=ad98d38d-faac-4915-9a92-30dd13a9500f\0".utf8)
        let parsed = ProcessEnvironmentInspector.parseProcArgs2(raw, allowedKeys: ProcessEnvironmentInspector.allowedKeys)
        #expect(parsed["SECRET_TOKEN"] == nil)
        #expect(parsed["PASEO_AGENT_ID"] == "49f618f0-0058-443f-9db0-4c91a4b7c2bf")
        #expect(parsed["PASEO_HOME"] == "/Users/me/.paseo")
        #expect(parsed["ORCA_AGENT_SESSION_ID"] == "ad98d38d-faac-4915-9a92-30dd13a9500f")

        // 요청 id에서 호출자 PID 추출(자기 자신 PID·잘못된 형식은 제외).
        #expect(ReviewCallerContext.callerPID(fromRequestID: "1797600000-7762-a1b2c3d4", excludingPID: 999) == 7762)
        #expect(ReviewCallerContext.callerPID(fromRequestID: "1797600000-7762", excludingPID: 999) == 7762)
        #expect(ReviewCallerContext.callerPID(fromRequestID: "1797600000-999-a1b2c3d4", excludingPID: 999) == nil)
        #expect(ReviewCallerContext.callerPID(fromRequestID: "invalid", excludingPID: 999) == nil)
    }

    @Test func processTransportRoutesOrcaTargetsWithoutSenderTerminal() async {
        let sampleItem = ReviewItem(id: "rv_orca1", title: "Orca 푸시", revision: 1, state: .approved,
                                    createdAt: "2026-12-18T00:00:00Z", updatedAt: "2026-12-18T00:00:00Z", media: [])
        let sampleDecision = ReviewDecision(decision: .approve, note: "좋습니다", revision: 1, decidedAt: "2026-12-18T00:01:00Z",
                                            deviceId: "d1", deviceName: "eyephone", via: .app, decisionId: "dec-orca-1")
        let doc = ReviewDecisionDocument(item: sampleItem, decision: sampleDecision)

        // 1. orca_session_id -> `orca agent send --id ... --text ... --environment local --json`
        let calls1 = SentCommands()
        let t1 = ProcessReviewNotifyTransport(executableResolver: { _ in "/usr/local/bin/orca" }) { _, _, args in
            calls1.append(args)
            return .init(exitCode: 0, stdout: Data(#"{"ok":true}"#.utf8), stderr: Data(), transportError: nil)
        }
        let err1 = await t1.deliver(.orca(target: "orca_session_id:260ded5a-b849-415a-b955-ea30f1e3d48a", item: 464),
                                    document: doc, decisionFilePath: "/tmp/dec.json", idempotencyKey: "k1")
        #expect(err1 == nil)
        #expect(calls1.all.count == 1)
        #expect(calls1.all[0].prefix(4) == ["agent", "send", "--id", "orca_session_id:260ded5a-b849-415a-b955-ea30f1e3d48a"])
        #expect(!calls1.all[0].contains("orchestration"))
        #expect(!calls1.all[0].contains("--retry-request"))

        // 2. bot:<name> + item -> `bot item show` -> `agent send`
        let calls2 = SentCommands()
        let t2 = ProcessReviewNotifyTransport(executableResolver: { _ in "/usr/local/bin/orca" }) { _, _, args in
            calls2.append(args)
            if args.starts(with: ["bot", "item", "show"]) {
                return .init(exitCode: 0, stdout: Data(#"{"ok":true,"result":{"item":{"chat":{"id":"f025ba6d-dedd-4866-8e5a-995711fb9964"}}}}"#.utf8), stderr: Data(), transportError: nil)
            }
            return .init(exitCode: 0, stdout: Data(#"{"ok":true}"#.utf8), stderr: Data(), transportError: nil)
        }
        let err2 = await t2.deliver(.orca(target: "bot:스위프티", item: 484), document: doc, decisionFilePath: nil, idempotencyKey: "k2")
        #expect(err2 == nil)
        #expect(calls2.all.count == 2)
        #expect(calls2.all[0].prefix(4) == ["bot", "item", "show", "484"])
        #expect(calls2.all[1].prefix(4) == ["agent", "send", "--id", "orca_session_id:f025ba6d-dedd-4866-8e5a-995711fb9964"])

        // 3. bot:<name> + 닫힌 chat -> `bot chats open` 재시도 실패 시 Home Chat 폴백
        let calls3 = SentCommands()
        let t3 = ProcessReviewNotifyTransport(executableResolver: { _ in "/usr/local/bin/orca" }) { _, _, args in
            calls3.append(args)
            if args.starts(with: ["agent", "send", "--id", "orca_session_id:closed-chat-1"]) {
                return .init(exitCode: 1, stdout: Data(#"{"ok":false,"error":{"code":"agent_unknown","data":{"effectsApplied":false}}}"#.utf8), stderr: Data(), transportError: nil)
            }
            if args.starts(with: ["bot", "chats", "open"]) {
                return .init(exitCode: 1, stdout: Data(#"{"ok":false,"error":{"code":"chat_closed"}}"#.utf8), stderr: Data(), transportError: nil)
            }
            if args.starts(with: ["bot", "chats", "--bot"]) {
                return .init(exitCode: 0, stdout: Data(#"{"ok":true,"result":{"chats":[{"id":"home-chat-1","home":true,"closed":false}]}}"#.utf8), stderr: Data(), transportError: nil)
            }
            return .init(exitCode: 0, stdout: Data(#"{"ok":true}"#.utf8), stderr: Data(), transportError: nil)
        }
        let err3 = await t3.deliver(.orca(target: "bot:스위프티", chat: "closed-chat-1"), document: doc, decisionFilePath: nil, idempotencyKey: "k3")
        #expect(err3 == nil)
        #expect(calls3.all.count == 4)
        #expect(calls3.all[1].prefix(4) == ["bot", "chats", "open", "closed-chat-1"])
        #expect(calls3.all[3].prefix(4) == ["agent", "send", "--id", "orca_session_id:home-chat-1"])

        // 4. effectsApplied == true인 오류는 중복 전달 방지를 위해 재시도·폴백하지 않는다.
        let calls4 = SentCommands()
        let t4 = ProcessReviewNotifyTransport(executableResolver: { _ in "/usr/local/bin/orca" }) { _, _, args in
            calls4.append(args)
            return .init(exitCode: 1, stdout: Data(#"{"ok":false,"error":{"code":"ambiguous_delivery","data":{"effectsApplied":true}}}"#.utf8), stderr: Data(), transportError: nil)
        }
        let err4 = await t4.deliver(.orca(target: "bot:스위프티", chat: "chat-x"), document: doc, decisionFilePath: nil, idempotencyKey: "k4")
        #expect(err4 == "orca: ambiguous_delivery")
        #expect(calls4.all.count == 1)

        // 5. 터미널 핸들 -> `orca terminal send --terminal ... --text ... --enter`
        let calls5 = SentCommands()
        let t5 = ProcessReviewNotifyTransport(executableResolver: { _ in "/usr/local/bin/orca" }) { _, _, args in
            calls5.append(args)
            return .init(exitCode: 0, stdout: Data(#"{"ok":true}"#.utf8), stderr: Data(), transportError: nil)
        }
        let err5 = await t5.deliver(.orca(target: "term_abc123"), document: doc, decisionFilePath: nil, idempotencyKey: "k5")
        #expect(err5 == nil)
        #expect(calls5.all.count == 1)
        #expect(calls5.all[0].prefix(4) == ["terminal", "send", "--terminal", "term_abc123"])
        #expect(calls5.all[0].contains("--enter"))

        // 6. dispatch -> `worker-show` -> 살아 있는 터미널이면 `terminal send`, 종료됐으면 명확한 오류.
        let calls6 = SentCommands()
        let t6 = ProcessReviewNotifyTransport(executableResolver: { _ in "/usr/local/bin/orca" }) { _, _, args in
            calls6.append(args)
            if args.starts(with: ["orchestration", "worker-show"]) {
                return .init(exitCode: 0, stdout: Data(#"{"ok":true,"result":{"terminal":"term_w1","terminalState":"active","liveness":"running"}}"#.utf8), stderr: Data(), transportError: nil)
            }
            return .init(exitCode: 0, stdout: Data(#"{"ok":true}"#.utf8), stderr: Data(), transportError: nil)
        }
        #expect(await t6.deliver(.orca(target: "dispatch:ctx_1"), document: doc, decisionFilePath: nil, idempotencyKey: "k6") == nil)
        #expect(calls6.all.count == 2)
        #expect(calls6.all[1].prefix(4) == ["terminal", "send", "--terminal", "term_w1"])

        let t6Dead = ProcessReviewNotifyTransport(executableResolver: { _ in "/usr/local/bin/orca" }) { _, _, _ in
            .init(exitCode: 0, stdout: Data(#"{"ok":true,"result":{"terminal":"term_w1","terminalState":"released","liveness":"exited"}}"#.utf8), stderr: Data(), transportError: nil)
        }
        #expect(await t6Dead.deliver(.orca(target: "dispatch:ctx_1"), document: doc, decisionFilePath: nil, idempotencyKey: "k6d") == "orca: dispatch_not_running")
    }
}
