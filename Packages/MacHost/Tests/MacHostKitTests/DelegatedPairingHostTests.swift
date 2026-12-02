import CryptoKit
import Foundation
import RDModels
import Synchronization
import Testing
@testable import MacHostKit

/// 에이전트의 키 없는 앱 페어링 링크(Workstream A)와 이미 페어링한 기기의 대리 승인(issue #1).
@MainActor
@Suite("키 없는 앱 페어링과 대리 승인")
struct DelegatedPairingHostTests {
    struct Harness {
        let tmp: TempDir
        let core: FakeHostCore
        let model: HostModel
        let paths: HostPaths
    }

    static let client = TailscaleAPI.OAuthClient(id: "kClient123", secret: "tskey-client-kClient123-SECRET", tags: ["tag:phone"])

    func makeHarness(_ label: String, devices: [DeviceEntry] = [], tokens: MemoryTailscaleClientStore = MemoryTailscaleClientStore(),
                     clock: @escaping @Sendable () -> Date = { Date() }) throws -> Harness {
        let tmp = try TempDir(label)
        let paths = HostPaths(root: tmp.path("host"))
        try paths.prepare()
        if !devices.isEmpty { try JSONFile<DeviceList>(url: paths.devicesFile).save(DeviceList(devices: devices)) }
        let core = FakeHostCore()
        let model = HostModel(core: core, paths: paths, inspector: FakeInspector(), packager: FakePackager(), bookmarks: FakeBookmarks(),
                              watcherOptions: .init(useFileEvents: false), id8: "ab12cd34", hostDisplayName: "작업용 Mac", appVersion: "0.1.0",
                              tailscaleClients: tokens, feedbackKeys: MemoryFeedbackKeyStore(), now: clock)
        return Harness(tmp: tmp, core: core, model: model, paths: paths)
    }

    func appRequest(_ id: String, code: String = "482913", expiresIn: TimeInterval = 120) -> PairRequestEvent {
        PairRequestEvent(requestId: id, deviceName: "새 iPad", nodeName: "rd-phone-9", loginName: "user@example.com",
                         expiresAt: Date().addingTimeInterval(expiresIn), confirmationCode: code)
    }

    func browserRequest(_ id: String, expiresIn: TimeInterval = 120) -> PairRequestEvent {
        PairRequestEvent(requestId: id, deviceName: "Safari iPhone", nodeName: "rd-phone-8", loginName: "user@example.com",
                         expiresAt: Date().addingTimeInterval(expiresIn))
    }

    func receive(_ h: Harness, _ e: PairRequestEvent) {
        h.core.registerRequest(e.requestId)
        h.model.handle(.pairRequest(e))
    }

    func savedDevices(_ paths: HostPaths) throws -> [DeviceEntry] {
        try RDJSON.decoder().decode(DeviceList.self, from: Data(contentsOf: paths.devicesFile)).devices
    }

    /// 링크의 쿼리와 조각(`#…`)에 든 이름.
    func parameterNames(_ link: String) throws -> [String] {
        let parts = try #require(URLComponents(string: link))
        var fragment = URLComponents()
        fragment.percentEncodedQuery = parts.percentEncodedFragment
        return (parts.queryItems ?? []).map(\.name) + (fragment.queryItems ?? []).map(\.name)
    }

    // MARK: Workstream A: 키 없는 앱 페어링 링크

    @Test func agentOfferIsKeylessEvenWithAStoredOAuthClient() async throws {
        let h = try makeHarness("agent-offer", tokens: MemoryTailscaleClientStore(Self.client))
        await h.model.start()
        let offer = try await h.model.openAppPairingForAgent()

        // 클라이언트가 키체인에 있어도 코어에는 넘기지 않는다(`oauthClient: nil`).
        #expect(h.core.calls.contains(.openOffer(HostModel.pairingTTLSeconds, false)))
        #expect(!h.core.calls.contains(.openOffer(HostModel.pairingTTLSeconds, true)))
        #expect(offer.keyless)
        #expect(!(try parameterNames(offer.link)).contains { $0.lowercased() == "k" })
        #expect(h.model.pairingKeyState == .off)
        // Mac 화면도 같은 제안을 본다.
        #expect(h.model.pairingLink?.absoluteString == offer.link)
        // 로그·dump에는 링크를 가린다.
        #expect(!offer.description.contains(offer.link) && offer.description.contains("<가림>"))
        #expect(!String(reflecting: offer).contains("s=FAKE"))
        await h.model.shutdown()
    }

    @Test func agentOfferCarryingAnAuthKeyIsClosedAndRefused() async throws {
        let h = try makeHarness("agent-offer-key")
        h.core.state.withLock { $0.offerKeyWithoutClient = .included(expires: Date().addingTimeInterval(300)) }
        await h.model.start()
        await #expect(throws: ProjectsModel.PairingFailure.self) { try await h.model.openAppPairingForAgent() }
        #expect(h.core.calls.contains(.closeOffer))
        #expect(h.model.openInvite == nil && h.model.pairingInvite == nil)
        await h.model.shutdown()
    }

    @Test func agentOfferWhoseLinkCarriesAKeyParameterIsRefused() async throws {
        let h = try makeHarness("agent-offer-k")
        h.core.state.withLock {
            $0.offerLinkOverride = URL(string: "remotedebug://pair#v=1&h=rd-mac-test.example.ts.net&p=4747&s=FAKE&k=tskey-auth-LEAK&e=1")!
        }
        await h.model.start()
        do {
            _ = try await h.model.openAppPairingForAgent()
            Issue.record("키가 든 링크를 돌려줬습니다")
        } catch let failure as ProjectsModel.PairingFailure {
            #expect(!failure.message.contains("tskey"))
        }
        #expect(h.core.calls.contains(.closeOffer))
        #expect(h.model.pairingInvite == nil)
        await h.model.shutdown()
    }

    @Test func isKeylessChecksAuthKeyAndLinkParameters() {
        let clean = URL(string: "https://pair.example.com/p#v=1&h=h&p=4747&s=S&e=1")!
        #expect(HostModel.isKeyless(PairingInvite(link: clean, qrImage: nil, expiresAt: Date(), authKey: .none, tailnetLockEnabled: false)))
        #expect(HostModel.isKeyless(PairingInvite(link: clean, qrImage: nil, expiresAt: Date(), authKey: .failed(.network), tailnetLockEnabled: false)))
        #expect(!HostModel.isKeyless(PairingInvite(link: clean, qrImage: nil, expiresAt: Date(), authKey: .included(expires: Date()), tailnetLockEnabled: false)))
        #expect(!HostModel.isKeyless(PairingInvite(link: nil, qrImage: nil, expiresAt: Date(), authKey: .none, tailnetLockEnabled: false)))
        for leaky in ["remotedebug://pair#v=1&k=tskey", "remotedebug://pair?k=tskey#v=1", "remotedebug://pair#v=1&K=tskey"] {
            #expect(!HostModel.isKeyless(PairingInvite(link: URL(string: leaky)!, qrImage: nil, expiresAt: Date(), authKey: .none, tailnetLockEnabled: false)), "\(leaky)")
        }
    }

    @Test func agentAppPairingOfferInitializerEnforcesKeylessInvariant() throws {
        let expires = Date(timeIntervalSince1970: 1_800_000_000)
        let valid = try AgentAppPairingOffer(link: "remotedebug://pair#v=1&h=rd-mac-test.example.ts.net&p=4747&s=FAKE&e=1", expiresAt: expires)
        #expect(valid.keyless)

        let rejectedLinks = [
            "remotedebug://pair#v=1&k=tskey-auth-LEAK",
            "remotedebug://pair?k=tskey-auth-LEAK#v=1",
            "remotedebug://pair#v=1&K=tskey-auth-LEAK",
            "remotedebug://pair?K=tskey-auth-LEAK",
            "remotedebug://pair#v=1&%6b=tskey-auth-LEAK",
            "remotedebug://pair?%4B=tskey-auth-LEAK#v=1",
            "remotedebug://pair#k",
            "https://pair.example.com/p?v=1&k=tskey#s=S",
            "",
            "not-a-url-without-scheme"
        ]
        for link in rejectedLinks {
            #expect(throws: AgentAppPairingOffer.ValidationError.notKeyless, "\(link)") {
                _ = try AgentAppPairingOffer(link: link, expiresAt: expires)
            }
        }
    }

    @Test func pairAppCommandReturnsAKeylessOfferAndApproveStillFails() async throws {
        let tmp = try TempDir("agent-pair-app")
        let expires = Date(timeIntervalSince1970: 1_800_000_000)
        let link = "remotedebug://pair#v=1&h=rd-mac-test.example.ts.net&p=4747&s=FAKE&e=1"
        let model = ProjectsModel(root: tmp.path("state"), scanner: DerivedDataScanner(root: tmp.path("derived")),
                                  hostStatus: { .init(sharing: true, installPage: nil) },
                                  openAppPairing: { try AgentAppPairingOffer(link: link, expiresAt: expires) }) { _, _ in nil }
        let response = await model.handleAgentRequest("pair-app\n\n\n")
        #expect(response.ok && response.sharing == true)
        let offer = try #require(response.offer)
        #expect(offer.link == link && offer.expiresAt == expires && offer.keyless && offer.requiresApproval)
        #expect(offer.usage == ProjectsModel.AppPairingInfo.usage && offer.usage.contains("6자리"))
        #expect(!(try parameterNames(offer.link)).contains("k"))
        // 에이전트는 여전히 허용할 수 없다.
        let approve = await model.handleAgentRequest("approve\npr_1\n\n")
        #expect(!approve.ok && approve.error == ProjectsModel.approveInMacApp)
        #expect(ProjectsModel.approveInMacApp.contains("Mac 앱") && ProjectsModel.approveInMacApp.contains("대리 승인"))

        // 키가 실린 링크는 생성자에서 막히고, 응답은 깨끗한 한국어 오류만 돌려준다.
        let keyed = ProjectsModel(root: tmp.path("state-keyed"), scanner: DerivedDataScanner(root: tmp.path("derived")),
                                  openAppPairing: { try AgentAppPairingOffer(link: link + "&k=tskey-secret", expiresAt: expires) }) { _, _ in nil }
        let refused = await keyed.handleAgentRequest("pair-app\n\n\n")
        #expect(!refused.ok && refused.offer == nil)
        #expect(refused.error == "키 없는 페어링 링크를 만들지 못했습니다.")

        // 원시 오류 문구(비밀·내부 경로 등)는 에이전트 응답에 그대로 넘기지 않는다.
        let rawFailure = ProjectsModel(root: tmp.path("state-raw"), scanner: DerivedDataScanner(root: tmp.path("derived")),
                                       openAppPairing: {
                                           throw NSError(domain: "test", code: 1,
                                                         userInfo: [NSLocalizedDescriptionKey: "raw internal secret tskey-LEAK /private/var"])
                                       }) { _, _ in nil }
        let sanitized = await rawFailure.handleAgentRequest("pair-app\n\n\n")
        #expect(!sanitized.ok && sanitized.offer == nil)
        let sanitizedError = try #require(sanitized.error)
        #expect(!sanitizedError.contains("tskey") && !sanitizedError.contains("raw") && !sanitizedError.contains("/private/var"))

        // 통로가 없으면 실패한다.
        let none = ProjectsModel(root: tmp.path("state-none"), scanner: DerivedDataScanner(root: tmp.path("derived"))) { _, _ in nil }
        #expect(await !none.handleAgentRequest("pair-app\n\n\n").ok)
    }

    @Test func mcpPairingOfferToolSendsPairAppAndDecideApproveStillFails() async throws {
        let calls = Mutex<[String]>([])
        let server = AgentMCPServer { command, path, scheme, _ in
            calls.withLock { $0.append("\(command)|\(path)|\(scheme)") }
            if command == "pair-app" {
                return Data(#"{"ok":true,"sharing":true,"offer":{"link":"remotedebug://pair#v=1&s=S","expiresAt":"2027-01-15T08:00:00Z","keyless":true,"requiresApproval":true,"usage":"u"}}"#.utf8)
            }
            return Data(#"{"ok":false,"error":"x"}"#.utf8)
        }
        func call(_ body: String) async throws -> [String: Any] {
            let data = try #require(await server.handle(Data(body.utf8)))
            let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            return try #require(object["result"] as? [String: Any])
        }
        let offered = try await call(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"remotedebug_pairing_offer","arguments":{}}}"#)
        #expect(offered["isError"] as? Bool == false)
        let text = try #require(((offered["content"] as? [[String: Any]])?.first)?["text"] as? String)
        #expect(text.contains(#""keyless":true"#) && text.contains(#""requiresApproval":true"#))
        let approve = try await call(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"remotedebug_pair_decide","arguments":{"request_id":"pr_1","approve":true}}}"#)
        #expect(approve["isError"] as? Bool == true)
        #expect(calls.withLock { $0 } == ["pair-app||", "approve|pr_1|"])
        let tool = try #require(AgentMCPServer.tools.first { $0["name"] as? String == "remotedebug_pairing_offer" })
        let description = try #require(tool["description"] as? String)
        #expect(description.contains("키 없는") && description.contains("6자리") && description.contains("에이전트는 허용할 수 없다"))
    }

    @Test func agentRequestListStillOmitsConfirmationCode() async throws {
        let h = try makeHarness("agent-list-code")
        await h.model.start()
        receive(h, appRequest("pr_app"))
        let encoded = try String(decoding: JSONEncoder().encode(h.model.pairRequestsForAgent), as: UTF8.self)
        #expect(encoded.contains("pr_app") && !encoded.contains("482913"))
        await h.model.shutdown()
    }

    // MARK: issue #1: 대리 승인

    @Test func defaultDeviceCannotReadRequestsOrApproveUntilExplicitlyEnabled() async throws {
        let defaultDevice = sampleDevice(2)
        #expect(defaultDevice.canApprovePairing == false)
        let h = try makeHarness("delegate-default-closed", devices: [defaultDevice])
        await h.model.start()
        let bridge = try #require(h.core.delegatedBridge)
        receive(h, appRequest("pr_app"))

        // 기본값(false) 기기는 대기 요청을 읽거나 승인할 수 없다.
        #expect(await bridge.pendingRequests(defaultDevice) == nil)
        let denied = await bridge.decide("pr_app", true, defaultDevice)
        guard case .conflict = denied else { Issue.record("기본 권한 기기의 결정을 받았습니다: \(denied)"); return }
        #expect(h.core.decideCalls.isEmpty)

        // 명시적으로 켠 뒤에는 읽고 승인할 수 있다.
        await h.model.setCanApprovePairing(true, for: defaultDevice)
        let enabled = try #require(h.model.devices.first)
        #expect(enabled.canApprovePairing)
        let pending = try #require(await bridge.pendingRequests(enabled))
        #expect(pending.map(\.requestId) == ["pr_app"])
        #expect(await bridge.decide("pr_app", true, enabled) == .decided(approvedByDeviceId: enabled.id))
        await h.model.shutdown()
    }

    @Test func bridgeIsAttachedBeforeTheCoreStartsAndListsBothRoutes() async throws {
        let approver = sampleDevice(2, canApprovePairing: true)
        let h = try makeHarness("delegate-list", devices: [approver])
        await h.model.start()
        let bridge = try #require(h.core.delegatedBridge)
        receive(h, appRequest("pr_app"))
        receive(h, browserRequest("pr_web"))
        receive(h, browserRequest("pr_old", expiresIn: -1))

        let pending = try #require(await bridge.pendingRequests(approver))
        #expect(pending.map(\.requestId).sorted() == ["pr_app", "pr_web"])
        let app = try #require(pending.first { $0.requestId == "pr_app" })
        #expect(app.kind == "app" && app.confirmationCode == "482913" && app.deviceName == "새 iPad")
        let web = try #require(pending.first { $0.requestId == "pr_web" })
        #expect(web.kind == "browser" && web.confirmationCode == nil)
        await h.model.shutdown()
    }

    @Test func trustedDeviceApprovesAppAndDeniesBrowserRequestsWithAudit() async throws {
        let approver = sampleDevice(2, canApprovePairing: true)
        let h = try makeHarness("delegate-decide", devices: [approver])
        await h.model.start()
        receive(h, appRequest("pr_app"))
        receive(h, browserRequest("pr_web"))
        let bridge = try #require(h.core.delegatedBridge)

        let approved = await bridge.decide("pr_app", true, approver)
        #expect(approved == .decided(approvedByDeviceId: approver.id))
        let denied = await h.model.decideFromTrustedDevice(requestId: "pr_web", approve: false, approver: approver)
        #expect(denied == .decided(approvedByDeviceId: approver.id))

        #expect(h.core.calls.contains(.decide("pr_app", true)) && h.core.calls.contains(.decide("pr_web", false)))
        #expect(h.model.pendingPairRequests.isEmpty)
        // 승인되면 코어가 준 기기가 허용 목록에 들어간다.
        #expect(h.model.devices.contains { $0.id == sampleDevice(1).id })
        let texts = h.model.activity.map(\.text)
        #expect(texts.contains("\(approver.name) 기기가 '새 iPad' 페어링 요청을 허용했습니다."))
        #expect(texts.contains("\(approver.name) 기기가 'Safari iPhone' 페어링 요청을 거부했습니다."))
        await h.model.shutdown()
    }

    @Test func secondDecisionIsRejectedWithoutReachingTheCore() async throws {
        let approver = sampleDevice(2, canApprovePairing: true)
        let h = try makeHarness("delegate-twice", devices: [approver])
        await h.model.start()
        receive(h, appRequest("pr_app"))

        // 첫 결정이 코어에 머무는 동안 두 번째(다른 기기·Mac 화면)는 코어에 가지 않는다.
        let gate = Gate()
        h.core.state.withLock { $0.decideGates = [gate] }
        let first = Task { await h.model.decideFromTrustedDevice(requestId: "pr_app", approve: true, approver: approver) }
        #expect(await eventually { await gate.arrivals == 1 })
        let racing = await h.model.decideFromTrustedDevice(requestId: "pr_app", approve: false, approver: approver)
        guard case .conflict = racing else { Issue.record("결정 중인 요청을 다시 받았습니다: \(racing)"); return }
        await gate.open()
        #expect(await first.value == .decided(approvedByDeviceId: approver.id))

        // 결정한 뒤에도 마찬가지다.
        let after = await h.model.decideFromTrustedDevice(requestId: "pr_app", approve: true, approver: approver)
        guard case .conflict = after else { Issue.record("결정한 요청을 다시 받았습니다: \(after)"); return }
        await h.model.approve("pr_app")
        #expect(h.core.decideCalls == ["pr_app"])
        await h.model.shutdown()
    }

    @Test func revokedOrUnknownApproverIsRejectedImmediatelyOnListAndDecide() async throws {
        let approver = sampleDevice(2, canApprovePairing: true)
        let h = try makeHarness("delegate-revoked", devices: [approver])
        await h.model.start()
        let bridge = try #require(h.core.delegatedBridge)
        receive(h, appRequest("pr_app"))

        // 코어 동기화가 끝나기 전이라도 모델 목록에서 거두면 즉시 목록 조회가 nil을 돌려준다.
        let gate = Gate()
        h.core.state.withLock { $0.canApproveGates = [gate] }
        let revoking = Task { await h.model.setCanApprovePairing(false, for: approver) }
        #expect(await eventually { await gate.arrivals == 1 })
        #expect(await bridge.pendingRequests(approver) == nil)
        await gate.open()
        await revoking.value

        #expect(h.core.calls.contains(.setCanApprove(approver.id, false)))
        #expect(h.model.devices.first?.canApprovePairing == false)
        #expect(try savedDevices(h.paths).first?.canApprovePairing == false)
        #expect(h.model.activity.first?.text == "\(approver.name) 기기의 페어링 대리 승인을 거두었습니다.")

        // 코어가 들고 있던 값(승인 가능)을 넘겨도 모델의 지금 목록으로 다시 본다.
        #expect(await bridge.pendingRequests(approver) == nil)
        #expect(await bridge.pendingRequests(sampleDevice(7, canApprovePairing: true)) == nil)
        let revoked = await h.model.decideFromTrustedDevice(requestId: "pr_app", approve: true, approver: approver)
        guard case .conflict = revoked else { Issue.record("권한을 거둔 기기의 결정을 받았습니다: \(revoked)"); return }
        let stranger = await h.model.decideFromTrustedDevice(requestId: "pr_app", approve: true, approver: sampleDevice(7, canApprovePairing: true))
        guard case .conflict = stranger else { Issue.record("목록에 없는 기기의 결정을 받았습니다: \(stranger)"); return }
        #expect(h.core.decideCalls.isEmpty)
        #expect(h.model.pendingPairRequests.map(\.requestId) == ["pr_app"])

        // 다시 켜면 읽고 결정할 수 있다.
        await h.model.setCanApprovePairing(true, for: approver)
        #expect(try savedDevices(h.paths).first?.canApprovePairing == true)
        #expect(try #require(await bridge.pendingRequests(approver)).map(\.requestId) == ["pr_app"])
        #expect(await h.model.decideFromTrustedDevice(requestId: "pr_app", approve: true, approver: approver) == .decided(approvedByDeviceId: approver.id))
        await h.model.shutdown()
    }

    @Test func failedDeviceSaveDoesNotCommitPermissionChangeOrLogSuccessActivity() async throws {
        let approver = sampleDevice(2, canApprovePairing: false)
        let h = try makeHarness("delegate-save-fail", devices: [approver])
        await h.model.start()
        let activityBefore = h.model.activity
        let coreCallsBefore = h.core.calls.count

        // devices.json 경로를 폴더로 바꿔 저장이 반드시 실패하게 만든다.
        try FileManager.default.removeItem(at: h.paths.devicesFile)
        try FileManager.default.createDirectory(at: h.paths.devicesFile, withIntermediateDirectories: true)

        await h.model.setCanApprovePairing(true, for: approver)
        #expect(h.model.devices.first?.canApprovePairing == false)
        #expect(h.model.lastError != nil)
        #expect(h.model.activity == activityBefore)
        #expect(h.core.calls.count == coreCallsBefore)
        await h.model.shutdown()
    }

    @Test func notFoundExpiredAndScopeConflictMapToOutcomes() async throws {
        var now = Date()
        let clock = Mutex(now)
        let approver = sampleDevice(2, canApprovePairing: true)
        let h = try makeHarness("delegate-outcomes", devices: [approver], clock: { clock.withLock { $0 } })
        await h.model.start()
        #expect(await h.model.decideFromTrustedDevice(requestId: "pr_none", approve: true, approver: approver) == .notFound)

        receive(h, appRequest("pr_late", expiresIn: 30))
        now = now.addingTimeInterval(60)
        clock.withLock { $0 = now }
        #expect(await h.model.decideFromTrustedDevice(requestId: "pr_late", approve: true, approver: approver) == .expired)
        #expect(h.core.decideCalls.isEmpty)
        await h.model.shutdown()
    }

    @Test func permissionChangeFallsBackToTheWholeListWhenTheCoreDoesNotKnowTheDevice() async throws {
        let approver = sampleDevice(2, canApprovePairing: true)
        let h = try makeHarness("delegate-fallback", devices: [approver])
        h.core.state.withLock { $0.canApproveUnknown = true }
        await h.model.start()
        let before = h.core.setDevicesCalls.count
        await h.model.setCanApprovePairing(false, for: approver)
        #expect(h.core.setDevicesCalls.count == before + 1)
        #expect(h.core.setDevicesCalls.last?.first?.canApprovePairing == false)
        // 같은 값으로 다시 부르면 아무것도 하지 않는다.
        await h.model.setCanApprovePairing(false, for: approver)
        #expect(h.core.setDevicesCalls.count == before + 1)
        await h.model.shutdown()
    }

    @Test func newPairRequestNotifiesOnce() async throws {
        let h = try makeHarness("delegate-notify")
        let seen = Mutex<[String]>([])
        h.model.onPairRequest = { e in seen.withLock { $0.append(e.requestId) } }
        await h.model.start()
        receive(h, appRequest("pr_app"))
        receive(h, appRequest("pr_app"))
        receive(h, browserRequest("pr_old", expiresIn: -1))
        #expect(seen.withLock { $0 } == ["pr_app"])
        await h.model.shutdown()
    }

    // MARK: 대리 초대(POST /v1/pair-offers)

    func openOfferCalls(_ h: Harness) -> Int {
        h.core.calls.filter { if case .openOffer = $0 { true } else { false } }.count
    }

    func hasOfferActivity(_ h: Harness) -> Bool {
        h.model.activity.contains { if case .pairingOfferDelegated = $0.kind { true } else { false } }
    }

    @Test func trustedDeviceOpensKeylessOfferWithAuditThatOmitsTheLink() async throws {
        let issuer = sampleDevice(2, canApprovePairing: true)
        let h = try makeHarness("delegate-offer", devices: [issuer], tokens: MemoryTailscaleClientStore(Self.client))
        await h.model.start()
        let bridge = try #require(h.core.delegatedBridge)

        let outcome = await bridge.openOffer(issuer)
        guard case .opened(let link, let expiresAt, let issuedBy) = outcome else { Issue.record("제안을 열지 못했습니다: \(outcome)"); return }
        #expect(issuedBy == issuer.id)
        #expect(expiresAt > Date())
        // 키체인에 클라이언트가 있어도 키 없는 제안만 연다(`oauthClient: nil`).
        #expect(h.core.calls.contains(.openOffer(HostModel.pairingTTLSeconds, false)))
        #expect(!h.core.calls.contains(.openOffer(HostModel.pairingTTLSeconds, true)))
        #expect(!(try parameterNames(link)).contains { $0.lowercased() == "k" })
        #expect(h.model.pairingKeyState == .off)
        // 활동에는 연 기기만 남고 링크·비밀은 남지 않는다.
        let entry = try #require(h.model.activity.first)
        #expect(entry.kind == .pairingOfferDelegated(issuer))
        #expect(entry.text == "\(issuer.name) 기기가 새 기기 페어링 QR을 열었습니다.")
        #expect(!h.model.activity.contains { $0.text.contains(link) || $0.text.contains("s=FAKE") })
        await h.model.shutdown()
    }

    @Test func defaultRevokedOrUnknownDeviceIsForbiddenWithoutOpeningAnOffer() async throws {
        let defaultDevice = sampleDevice(2)
        let issuer = sampleDevice(3, canApprovePairing: true)
        let h = try makeHarness("delegate-offer-forbidden", devices: [defaultDevice, issuer])
        await h.model.start()
        let bridge = try #require(h.core.delegatedBridge)

        #expect(await bridge.openOffer(defaultDevice) == .forbidden)
        // 코어가 권한이 켜진 값을 넘겨도 모델의 지금 목록으로 다시 본다.
        var claimed = defaultDevice
        claimed.canApprovePairing = true
        #expect(await bridge.openOffer(claimed) == .forbidden)
        #expect(await h.model.openPairingOfferFromTrustedDevice(requester: sampleDevice(7, canApprovePairing: true)) == .forbidden)

        // 권한을 거두면 바로 막힌다.
        await h.model.setCanApprovePairing(false, for: issuer)
        #expect(await bridge.openOffer(issuer) == .forbidden)

        #expect(openOfferCalls(h) == 0)
        #expect(h.model.openInvite == nil)
        #expect(!hasOfferActivity(h))
        await h.model.shutdown()
    }

    @Test func offerOutcomeRedactsTheLinkInDescriptionAndDump() {
        let link = "remotedebug://pair#v=1&h=rd-mac-test.example.ts.net&p=4747&s=SECRET-OFFER&e=1"
        let outcome = DelegatedPairingOfferOutcome.opened(link: link, expiresAt: Date(timeIntervalSince1970: 1_800_000_000), issuedByDeviceId: "d_2")
        var dumped = ""
        dump(outcome, to: &dumped)
        for text in [String(describing: outcome), "\(outcome)", String(reflecting: outcome), dumped] {
            #expect(!text.contains(link) && !text.contains("SECRET-OFFER") && !text.contains("remotedebug://"), "\(text)")
            #expect(text.contains("<redacted>") && text.contains("d_2"), "\(text)")
        }
    }

    @Test func permissionRevokedWhileTheOfferOpensClosesThatOfferAndIsForbidden() async throws {
        let issuer = sampleDevice(2, canApprovePairing: true)
        let h = try makeHarness("delegate-offer-midflight", devices: [issuer])
        await h.model.start()
        let gate = Gate()
        h.core.state.withLock { $0.offerGates = [gate] }

        // 코어가 제안을 여는 동안 권한을 거둔다.
        let opening = Task { await h.model.openPairingOfferFromTrustedDevice(requester: issuer) }
        #expect(await eventually { await gate.arrivals == 1 })
        await h.model.setCanApprovePairing(false, for: issuer)
        #expect(!h.core.calls.contains(.closeOffer))
        await gate.open()

        #expect(await opening.value == .forbidden)
        #expect(h.core.calls.contains(.offerOpened) && h.core.calls.contains(.closeOffer))
        #expect(h.model.openInvite == nil && h.model.pairingInvite == nil)
        #expect(!hasOfferActivity(h))
        await h.model.shutdown()
    }

    @Test func offerIsRefusedWhileTheHostIsNotSharing() async throws {
        let issuer = sampleDevice(2, canApprovePairing: true)
        let h = try makeHarness("delegate-offer-stopped", devices: [issuer])
        await h.model.start()
        let bridge = try #require(h.core.delegatedBridge)
        await h.model.stop()

        #expect(await bridge.openOffer(issuer) == .notRunning("Mac이 공유 중일 때만 페어링 초대를 열 수 있습니다."))
        #expect(openOfferCalls(h) == 0)
        #expect(!hasOfferActivity(h))
        await h.model.shutdown()
    }

    @Test func offerCarryingAnAuthKeyIsClosedAndFailsWithoutLeakingTheLink() async throws {
        let issuer = sampleDevice(2, canApprovePairing: true)
        let h = try makeHarness("delegate-offer-key", devices: [issuer])
        h.core.state.withLock { $0.offerKeyWithoutClient = .included(expires: Date().addingTimeInterval(300)) }
        await h.model.start()

        let outcome = await h.model.openPairingOfferFromTrustedDevice(requester: issuer)
        guard case .failed(let message) = outcome else { Issue.record("키가 실린 제안을 돌려줬습니다: \(outcome)"); return }
        #expect(!message.contains("tskey") && !message.contains("s=FAKE") && !message.contains("remotedebug://"))
        #expect(h.core.calls.contains(.closeOffer))
        #expect(h.model.openInvite == nil && h.model.pairingInvite == nil)
        #expect(!hasOfferActivity(h))
        await h.model.shutdown()
    }
}

/// 대리 승인 알림의 문구와 받는 기기.
@MainActor
@Suite("대리 승인 알림")
struct PairingPushTests {
    let request = PairRequestEvent(requestId: "pr_7", deviceName: "새 iPad", nodeName: "rd-phone-9", loginName: "user@example.com",
                                   expiresAt: Date().addingTimeInterval(120), confirmationCode: "482913")

    func json(_ n: APNsNotification) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: n.payload()) as? [String: Any])
    }

    @Test func notificationNamesTheDeviceButNeverTheCode() throws {
        let n = PushPlanner.pairingNotification(request: request, hideNames: false)
        #expect(n.kind == .pairing && n.category == .pairing && n.id == "pr_7" && n.threadID == "pairing-pr_7")
        #expect(n.body.contains("새 iPad") && n.bodyLocArgs == ["새 iPad"])
        let text = String(decoding: n.payload(), as: UTF8.self)
        #expect(!text.contains("482913"))
        let payload = try json(n)
        let aps = try #require(payload["aps"] as? [String: Any])
        #expect(aps["category"] as? String == PushCategory.pairing.rawValue && aps["thread-id"] as? String == "pairing-pr_7")
        #expect((payload["rd"] as? [String: Any])?["kind"] as? String == "pairing")
        #expect((payload["rd"] as? [String: Any])?["id"] as? String == "pr_7")
    }

    @Test func hiddenNamesKeepOnlyTheRequestID() throws {
        let n = PushPlanner.pairingNotification(request: request, hideNames: true)
        #expect(n.title == "RemoteDebug" && n.id == "pr_7" && n.category == .pairing && n.bodyLocArgs.isEmpty)
        let text = String(decoding: n.payload(), as: UTF8.self)
        #expect(!text.contains("새 iPad") && !text.contains("rd-phone-9") && !text.contains("482913"))
    }

    @Test func sendPairingRequestSkipsDevicesWithoutPermission() async throws {
        let tmp = try TempDir("push-pairing")
        let paths = HostPaths(root: tmp.path("host"))
        try paths.prepare()
        let defaultDisabled = pushDevice(2, token: otherTestToken)
        #expect(defaultDisabled.canApprovePairing == false)
        let devices = [
            pushDevice(1, token: testToken, canApprovePairing: true),
            defaultDisabled,
            pushDevice(3, token: nil, canApprovePairing: true)
        ]
        try JSONFile<DeviceList>(url: paths.devicesFile).save(DeviceList(devices: devices))
        let model = HostModel(core: FakeHostCore(), paths: paths, inspector: FakeInspector(), packager: FakePackager(), bookmarks: FakeBookmarks(),
                              watcherOptions: .init(useFileEvents: false), id8: "ab12cd34", hostDisplayName: "작업용 Mac", appVersion: "0.1.0",
                              tailscaleClients: MemoryTailscaleClientStore(), feedbackKeys: MemoryFeedbackKeyStore())
        let defaults = InMemoryDefaults()
        let keys = MemoryAPNsKeyStore()
        try keys.save(P256.Signing.PrivateKey().pemRepresentation)
        defaults.set("KEY0000001", forKey: "RDAPNsKeyID")
        defaults.set("TEAM000001", forKey: "RDAPNsTeamID")
        let transport = FakeAPNsTransport()
        let push = PushModel(host: model, keys: keys, defaults: defaults, transport: transport, sleep: { _ in })
        await model.start()

        push.sendPairingRequest(request, devices: model.devices)
        await push.waitForDelivery()
        #expect(transport.requests.compactMap { $0.url?.lastPathComponent } == [testToken])
        let body = String(decoding: transport.requests.first?.httpBody ?? Data(), as: UTF8.self)
        #expect(body.contains("pr_7") && !body.contains("482913"))

        #expect(PushModel.pairingTargets(recipients: model.pushRecipients, devices: model.devices).map(\.id) == ["d_1"])
        // 넘긴 목록에서 권한이 꺼진 기기도 뺀다.
        var stale = model.devices
        stale[0].canApprovePairing = false
        #expect(PushModel.pairingTargets(recipients: model.pushRecipients, devices: stale).isEmpty)
        await model.shutdown()
    }

    @Test func sendPairingRequestRespectsLiveRevocationAndHideNamesMidFanout() async throws {
        let thirdToken = String(repeating: "ef456789", count: 8)
        let tmp = try TempDir("push-pairing-live")
        let paths = HostPaths(root: tmp.path("host"))
        try paths.prepare()
        let d1 = pushDevice(1, token: testToken, canApprovePairing: true)
        let d2 = pushDevice(2, token: otherTestToken, canApprovePairing: true)
        let d3 = pushDevice(3, token: thirdToken, canApprovePairing: true)
        try JSONFile<DeviceList>(url: paths.devicesFile).save(DeviceList(devices: [d1, d2, d3]))
        let model = HostModel(core: FakeHostCore(), paths: paths, inspector: FakeInspector(), packager: FakePackager(), bookmarks: FakeBookmarks(),
                              watcherOptions: .init(useFileEvents: false), id8: "ab12cd34", hostDisplayName: "작업용 Mac", appVersion: "0.1.0",
                              tailscaleClients: MemoryTailscaleClientStore(), feedbackKeys: MemoryFeedbackKeyStore())
        let defaults = InMemoryDefaults()
        let keys = MemoryAPNsKeyStore()
        try keys.save(P256.Signing.PrivateKey().pemRepresentation)
        defaults.set("KEY0000001", forKey: "RDAPNsKeyID")
        defaults.set("TEAM000001", forKey: "RDAPNsTeamID")
        let gate = Gate()
        let transport = FakeAPNsTransport()
        transport.state.withLock { $0.gate = gate }
        let push = PushModel(host: model, keys: keys, defaults: defaults, transport: transport, sleep: { _ in })
        await model.start()

        push.sendPairingRequest(request, devices: model.devices)
        #expect(await eventually { await gate.arrivals == 1 })
        // 첫 기기로 전송 중인 사이에 둘째 기기의 권한을 거두고 이름 가리기를 켠다.
        await model.setCanApprovePairing(false, for: d2)
        push.hideNames = true
        await gate.open()
        await push.waitForDelivery()

        let sent = transport.requests
        #expect(sent.compactMap { $0.url?.lastPathComponent } == [testToken, thirdToken])
        let firstBody = String(decoding: sent[0].httpBody ?? Data(), as: UTF8.self)
        #expect(firstBody.contains("새 iPad") && firstBody.contains("pr_7") && !firstBody.contains("482913"))
        let thirdBody = String(decoding: sent[1].httpBody ?? Data(), as: UTF8.self)
        #expect(!thirdBody.contains("새 iPad") && !thirdBody.contains("rd-phone-9") && !thirdBody.contains("482913") && thirdBody.contains("pr_7"))
        #expect(push.lastDelivery?.failed == false)
        await model.shutdown()
    }
}

