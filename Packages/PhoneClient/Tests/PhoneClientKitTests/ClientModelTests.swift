import Foundation
import RDModels
import Testing

@testable import PhoneClientKit

private let otherFQDN = "other-mac.example-tailnet.ts.net"
private let token = "Zm9vYmFyYmF6cXV4Zm9vYmFyYmF6cXV4Zm9vYmFyYmE"
private let manifest = "https://\(hostFQDN)/i/\(token)/manifest.plist"
private func enc(_ s: String) -> String {
    s.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
}
private let otherInfo = Examples.info
    .replacingOccurrences(of: "h_4be0c7a1", with: "h_other000")
    .replacingOccurrences(of: "rd-mac-ab12cd34.example-tailnet.ts.net", with: otherFQDN)

@MainActor
@Suite struct ClientModelPairingTests {
    private let secret = "tskey-auth-kTest1CNTRL-abc"

    /// 링크로 연 페어링: 묻고 → 확인하면 짝을 맺고 Mac 정보를 받아 저장한다.
    @Test func openedLinkAsksFirstThenPairsAndLoadsBuilds() async throws {
        let h = Harness()
        h.serveHostInfoAndBuilds()
        let link = pairingLink()

        #expect(h.model.handle(url: URL(string: link)!))
        // 묻기 전에는 아무것도 하지 않는다.
        #expect(h.model.pendingConfirmation?.host == hostFQDN)
        #expect(h.model.pendingConfirmation?.reason == .openedLink)
        #expect(h.pairing.calls.isEmpty)
        #expect(h.transport.requests.isEmpty)
        #expect(h.model.phase == .unpaired)

        h.model.confirmPending()
        await h.model.waitForBackgroundWork()

        #expect(h.model.pendingConfirmation == nil)
        #expect(h.model.phase == .paired)
        #expect(h.model.host == PairedHost(hostId: "h_4be0c7a1", hostName: "작업용 Mac", fqdn: hostFQDN, pairedAt: t0))
        #expect(h.store.load() == h.model.host)
        #expect(h.model.builds.map(\.id) == ["b_9f3a1c2e"])
        #expect(h.model.buildsLoadedAt == t0)
        #expect(h.model.lastError == nil)
        #expect(h.model.pairingExpiresAt == nil)
        #expect(h.model.confirmationCode == nil)
        #expect(h.pairing.calls == [.init(host: hostFQDN, deviceName: "내 iPhone")])
        // 페어링은 VPN 구성을 건드리지 않는다. 앱의 모든 요청은 제안의 호스트로만 갔다.
        #expect(h.tunnel.prepareCount == 0)
        #expect(h.transport.count("GET", "/v1/info") >= 1)
        #expect(h.transport.requests.allSatisfy { $0.url?.host == hostFQDN && $0.url?.scheme == "https" })
        // 설치 웹 페이지의 코드 페어링 경로는 앱이 부르지 않는다.
        #expect(h.transport.requests.allSatisfy { request in
            guard let path = request.url?.path else { return false }
            return path != "/v1/pair" && !path.hasPrefix("/v1/pair/")
        })
    }

    @Test func dismissingTheQuestionStartsNothing() async {
        let h = Harness()
        h.model.handle(url: URL(string: pairingLink())!)
        h.model.dismissPending()
        await h.model.waitForBackgroundWork()
        #expect(h.model.pendingConfirmation == nil)
        #expect(h.pairing.calls.isEmpty)
        #expect(h.model.phase == .unpaired)
    }

    /// 앱 안 카메라로 읽은 QR은 묻지 않고 시작한다.
    @Test func scannedQRStartsWithoutAsking() async {
        let h = Harness()
        h.serveHostInfoAndBuilds()
        #expect(h.model.pair(scanned: pairingLink()) == nil)
        #expect(h.model.pendingConfirmation == nil)
        await h.model.waitForBackgroundWork()
        #expect(h.model.phase == .paired)
        #expect(h.pairing.calls.count == 1)
    }

    @Test func infoFieldsAreStored() async throws {
        let h = Harness()
        let info = Examples.info.replacingOccurrences(of: "\"appVersion\"", with: "\"updatePage\": \"https://login.example.com/update\", \"appVersion\"")
        h.transport.on("GET", "/v1/info", .json(info))
        h.transport.on("GET", "/v1/builds", .json(Examples.emptyBuilds))
        _ = h.model.pair(scanned: pairingLink())
        await h.model.waitForBackgroundWork()
        #expect(h.model.host?.updatePage == URL(string: "https://login.example.com/update"))
        #expect(h.model.host?.hostId == "h_4be0c7a1")
        #expect(h.model.host?.hostName == "작업용 Mac")
    }

    // MARK: 승인 대기와 확인 숫자

    @Test func confirmationCodeAndCountdownWhileWaitingAndCancel() async {
        let h = Harness()
        h.pairing.setHolds(true)
        _ = h.model.pair(scanned: pairingLink())
        await h.waitUntil { h.model.phase == .waitingApproval(deviceName: "내 iPhone") }
        #expect(h.model.phase == .waitingApproval(deviceName: "내 iPhone"))
        #expect(h.model.confirmationCode == "482915")
        #expect(h.model.pairingExpiresAt == t0.addingTimeInterval(120))
        #expect(h.model.pairingHost == hostFQDN)

        h.model.cancelPairing()
        #expect(h.model.phase == .unpaired)
        #expect(h.model.confirmationCode == nil)
        #expect(h.model.pairingExpiresAt == nil)
        await h.model.waitForBackgroundWork()
        // 작업 취소가 짝 맺기까지 닿았고, 안내 문구는 없다.
        await h.waitUntil { h.pairing.cancelledJoins == 1 }
        #expect(h.pairing.cancelledJoins == 1)
        #expect(h.model.lastError == nil)
        #expect(h.store.load() == nil)
    }

    @Test func connectingPhaseBeforeTheCodeArrives() async {
        let h = Harness()
        h.pairing.setCode(nil)
        h.pairing.setHolds(true)
        _ = h.model.pair(scanned: pairingLink())
        await h.waitUntil { !h.pairing.calls.isEmpty }
        for _ in 0..<20 { await Task.yield() }
        #expect(h.model.phase == .requestingPairing)
        #expect(h.model.confirmationCode == nil)
        h.model.cancelPairing()
        await h.model.waitForBackgroundWork()
    }

    @Test func deviceNameIsSanitizedForThePairing() async {
        let h = Harness(deviceName: "홍길동의 iPhone\u{200B}\u{202E}")
        h.serveHostInfoAndBuilds()
        _ = h.model.pair(scanned: pairingLink())
        await h.model.waitForBackgroundWork()
        #expect(h.pairing.calls.first?.deviceName == "홍길동의 iPhone")
    }

    // MARK: 오류별 문구

    @Test(arguments: [
        PairingFailure.unreachable, .notOnTailnet, .rejected, .denied, .timedOut, .hostNotVerified, .protocolViolation, .unexpected,
    ])
    func failureShowsItsMessageAndPairsNothing(_ failure: PairingFailure) async {
        let h = Harness()
        h.pairing.setOutcome(.failed(failure))
        _ = h.model.pair(scanned: pairingLink())
        await h.model.waitForBackgroundWork()
        #expect(h.model.phase == .unpaired)
        #expect(h.model.lastError == failure.userMessage)
        #expect(h.model.lastError?.isEmpty == false)
        #expect(h.model.host == nil)
        #expect(h.store.load() == nil)
        #expect(h.model.confirmationCode == nil)
        // 짝을 맺지 못했으면 Mac에 정보도 묻지 않는다.
        #expect(h.transport.requests.isEmpty)
    }

    @Test func aCancelledResultShowsNoMessage() async {
        let h = Harness()
        h.pairing.setOutcome(.failed(.cancelled))
        _ = h.model.pair(scanned: pairingLink())
        await h.model.waitForBackgroundWork()
        #expect(h.model.phase == .unpaired)
        #expect(h.model.lastError == nil)
    }

    @Test func infoIsRetriedAndThenReportedWithoutSavingAPartialPairing() async {
        let h = Harness()
        h.transport.on("GET", "/v1/info", .fail(.timedOut), .json(Examples.info))
        h.transport.on("GET", "/v1/builds", .json(Examples.emptyBuilds))
        _ = h.model.pair(scanned: pairingLink())
        await h.model.waitForBackgroundWork()
        #expect(h.model.phase == .paired)
        #expect(h.model.lastError == nil)

        let failing = Harness()
        failing.transport.on("GET", "/v1/info", .fail(.cannotConnectToHost))
        _ = failing.model.pair(scanned: pairingLink())
        await failing.model.waitForBackgroundWork()
        #expect(failing.transport.count("GET", "/v1/info") == 3)
        #expect(failing.model.phase == .unpaired)
        #expect(failing.model.lastError == ClientModel.pairingInfoFailedMessage)
        #expect(failing.store.load() == nil)
        #expect(failing.model.host == nil)
    }

    @Test func infoFromAnotherAddressIsRejected() async {
        let h = Harness()
        h.transport.on("GET", "/v1/info", .json(Examples.info.replacingOccurrences(of: "rd-mac-ab12cd34", with: "other-mac")))
        _ = h.model.pair(scanned: pairingLink())
        await h.model.waitForBackgroundWork()
        #expect(h.model.phase == .unpaired)
        #expect(h.model.lastError == ClientModel.pairedAddressMismatchMessage)
        #expect(h.store.load() == nil)
    }

    // MARK: 링크 읽기

    @Test func linkOutsidePolicySendsNothing() async {
        let h = Harness()
        #expect(h.model.handle(url: URL(string: pairingLink(host: "evil.example.com"))!))
        #expect(h.model.lastError == PairingOfferIssue.hostNotAllowed.userMessage)
        #expect(h.model.pair(scanned: pairingLink(host: "100.64.0.10")) == PairingOfferIssue.hostNotAllowed.userMessage)
        #expect(h.model.pair(scanned: pairingLink(host: "127.0.0.1")) == PairingOfferIssue.hostNotAllowed.userMessage)
        await h.model.waitForBackgroundWork()
        #expect(h.pairing.calls.isEmpty)
        #expect(h.transport.requests.isEmpty)
        #expect(h.tunnel.prepareCount == 0)
        #expect(h.model.pendingConfirmation == nil)
        #expect(h.model.phase == .unpaired)
        #expect(h.model.handle(url: URL(string: "https://example.com")!) == false)
    }

    /// 연결 도메인 주소로 빌드한 앱: 그 https 링크는 사용자 지정 스킴 링크처럼 묻고 시작한다.
    @Test func httpsLinkOfTheConfiguredBaseAsksFirst() async {
        let h = Harness(linkBase: exampleLinkBase)
        let https = pairingLink(base: "https://example.com/remotedebug/pair")
        #expect(h.model.handle(url: URL(string: https)!))
        #expect(h.model.pendingConfirmation?.host == hostFQDN)
        #expect(h.model.pendingConfirmation?.reason == .openedLink)
        #expect(h.model.lastError == nil)
        #expect(h.pairing.calls.isEmpty)
        h.model.dismissPending()
        // 사용자 지정 스킴 링크도 그대로 받는다.
        #expect(h.model.handle(url: URL(string: pairingLink())!))
        #expect(h.model.pendingConfirmation?.reason == .openedLink)
        h.model.dismissPending()
        // 앱 안 카메라는 두 꼴을 다 읽는다.
        #expect(h.model.pair(scanned: https) == nil)
        await h.model.waitForBackgroundWork()
        #expect(h.pairing.calls.map(\.host) == [hostFQDN])
    }

    @Test func httpsLinkOfAnotherAddressShowsTheMismatchGuidance() async {
        let h = Harness(linkBase: exampleLinkBase)
        let other = pairingLink(base: "https://other.example.com/remotedebug/pair")
        #expect(h.model.handle(url: URL(string: other)!))
        #expect(h.model.lastError == PairingOfferIssue.linkBaseMismatch.userMessage)
        #expect(h.model.pair(scanned: other) == PairingOfferIssue.linkBaseMismatch.userMessage)
        #expect(h.model.pair(scanned: pairingLink(base: "http://example.com/remotedebug/pair")) == PairingOfferIssue.notAnOffer.userMessage)
        h.model.clearError()
        // 페어링과 상관없는 https 주소는 다루지 않는다.
        #expect(h.model.handle(url: URL(string: "https://example.com/remotedebug/help")!) == false)
        #expect(h.model.handle(url: URL(string: "https://example.com/remotedebug/pair")!))
        #expect(h.model.lastError == PairingOfferIssue.notAnOffer.userMessage)
        #expect(h.model.pendingConfirmation == nil && h.pairing.calls.isEmpty)
    }

    /// 주소 없이 빌드한 앱: 지금과 같다. https 제안에는 이 앱에 주소가 없다는 안내를 낸다.
    @Test func withoutABaseHTTPSOffersAskToBuildWithTheSameAddress() async {
        let h = Harness()
        let https = pairingLink(base: "https://example.com/remotedebug/pair")
        #expect(h.model.handle(url: URL(string: https)!))
        #expect(h.model.lastError == PairingOfferIssue.linkBaseNotConfigured.userMessage)
        #expect(h.model.pair(scanned: https) == PairingOfferIssue.linkBaseNotConfigured.userMessage)
        #expect(h.model.pendingConfirmation == nil && h.pairing.calls.isEmpty)
        h.model.clearError()
        #expect(h.model.handle(url: URL(string: "https://example.com/page")!) == false)
        #expect(h.model.lastError == nil)
    }

    @Test func oldLinkShowsTheUpdateGuidanceInBothPaths() async {
        let h = Harness()
        let old = "remotedebug://pair?host=\(hostFQDN)&code=K7M29QXD"
        #expect(h.model.handle(url: URL(string: old)!))
        #expect(h.model.lastError == PairingOfferIssue.legacyLink.userMessage)
        h.model.clearError()
        #expect(h.model.pair(scanned: old) == PairingOfferIssue.legacyLink.userMessage)
        #expect(h.model.lastError == nil)
        #expect(h.model.pendingConfirmation == nil)
        #expect(h.pairing.calls.isEmpty)
    }

    @Test func badLinksShowTheirOwnMessage() async {
        let h = Harness()
        #expect(h.model.pair(scanned: "https://example.com/not-a-link") == PairingOfferIssue.notAnOffer.userMessage)
        #expect(h.model.pair(scanned: "remotedebug://pair") == PairingOfferIssue.notAnOffer.userMessage)
        #expect(h.model.pair(scanned: pairingLink(bad: "secret")) == PairingOfferIssue.invalidSecret.userMessage)
        #expect(h.model.pair(scanned: pairingLink(bad: "wrapped")) == PairingOfferIssue.wrappedAuthKey.userMessage)
        #expect(h.model.pair(scanned: pairingLink(bad: "authkey")) == PairingOfferIssue.invalidAuthKey.userMessage)
        h.model.handle(url: URL(string: pairingLink(bad: "wrapped"))!)
        #expect(h.model.lastError == PairingOfferIssue.wrappedAuthKey.userMessage)
        #expect(h.pairing.calls.isEmpty)
        #expect(h.model.phase == .unpaired)
    }

    // MARK: VPN과 인증 키

    @Test func tunnelOffBlocksPairingUntilConnected() async throws {
        let h = Harness(tunnel: .off)
        h.serveHostInfoAndBuilds()

        _ = h.model.pair(scanned: pairingLink())
        await h.model.waitForBackgroundWork()
        #expect(h.pairing.calls.isEmpty)
        #expect(h.model.queuedPairing?.host == hostFQDN)
        #expect(h.model.needsTunnel)
        #expect(h.model.lastError == ClientModel.tunnelOffMessage)
        #expect(h.model.phase == .unpaired)

        await h.model.connectTunnel()
        await h.model.waitForBackgroundWork()
        #expect(h.tunnel.prepareCount == 1)
        #expect(h.tunnel.connectCount == 1)
        #expect(h.model.tunnel == .connected)
        #expect(!h.model.needsTunnel)
        #expect(h.model.queuedPairing == nil)
        #expect(h.model.phase == .paired)
        #expect(h.model.lastError == nil)
        #expect(h.pairing.calls.count == 1)
    }

    @Test func cancelDropsQueuedPairing() async {
        let h = Harness(tunnel: .off)
        _ = h.model.pair(scanned: pairingLink())
        #expect(h.model.queuedPairing != nil)
        h.model.cancelPairing()
        #expect(h.model.queuedPairing == nil)
        h.tunnel.set(.connected)
        for _ in 0..<50 { await Task.yield() }
        await h.model.waitForBackgroundWork()
        #expect(h.pairing.calls.isEmpty)
    }

    @Test func authKeyTurnsOnVPNOnceThenPairsAndLeavesNoTrace() async throws {
        let h = Harness(tunnel: .off)
        h.serveHostInfoAndBuilds()
        var usedKeys: [String] = []
        let tunnel = h.tunnel
        h.model.connectWithAuthKey = { key in
            usedKeys.append(key)
            tunnel.set(.connected)
        }
        let link = pairingLink(key: secret)
        #expect(h.model.handle(url: URL(string: link)!))
        h.model.confirmPending()
        await h.waitUntil { !usedKeys.isEmpty }
        #expect(usedKeys == [secret])
        await h.waitUntil { h.model.phase == .paired }
        await h.model.waitForBackgroundWork()
        #expect(h.model.phase == .paired)
        #expect(usedKeys == [secret])  // 한 번만 쓴다
        #expect(h.pairing.calls.count == 1)
        #expect(h.model.lastError == nil)
        // 키·링크·확인 숫자는 로그와 안내 문구에 남지 않는다.
        for entry in h.model.logBook.recent {
            #expect(!entry.message.contains("tskey"))
            #expect(!entry.message.contains(link))
            #expect(!entry.message.contains("s1"))
            #expect(!entry.message.contains("482915"))
        }
        #expect(h.model.lastError?.contains("tskey") != true)
        #expect(String(describing: h.model.queuedPairing).contains("tskey") == false)
    }

    @Test func authKeyIsNotUsedWhenAlreadyOnTheTailnet() async throws {
        let h = Harness(tunnel: .connected)
        h.serveHostInfoAndBuilds()
        var used = 0
        h.model.connectWithAuthKey = { _ in used += 1 }
        _ = h.model.pair(scanned: pairingLink(key: secret))
        await h.model.waitForBackgroundWork()
        #expect(used == 0)
        #expect(h.pairing.calls.count == 1)
        #expect(h.model.phase == .paired)
    }

    @Test func authKeyAlsoStartsTheVPNWhenLoginIsNeeded() async throws {
        let h = Harness(tunnel: .needsLogin(authURL: URL(string: "https://login.tailscale.com/a/x")))
        h.serveHostInfoAndBuilds()
        var usedKeys: [String] = []
        let tunnel = h.tunnel
        h.model.connectWithAuthKey = { key in
            usedKeys.append(key)
            tunnel.set(.connected)
        }
        _ = h.model.pair(scanned: pairingLink(key: secret))
        await h.waitUntil { h.model.phase == .paired }
        await h.model.waitForBackgroundWork()
        #expect(usedKeys == [secret])
        #expect(h.model.phase == .paired)
        #expect(h.model.lastError == nil)
    }

    @Test func refreshDoesNotReplaceQueuedPairing() async throws {
        let h = Harness(tunnel: .off, storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds()
        await h.model.restore()
        // 같은 Mac의 새 QR이라 확인 없이 VPN을 기다린다.
        let link = pairingLink()
        _ = h.model.pair(scanned: link)
        let queued = h.model.queuedPairing
        #expect(queued?.host == hostFQDN)
        await h.model.refresh()  // 당겨서 새로고침
        #expect(h.model.queuedPairing == queued)

        await h.model.connectTunnel()
        await h.model.waitForBackgroundWork()
        #expect(h.pairing.calls.count == 1)
        #expect(h.transport.count("GET", "/v1/info") >= 1)
        #expect(h.model.phase == .paired)
        #expect(h.model.builds.count == 1)
    }

    @Test func tunnelNeedsLoginMessage() async {
        let h = Harness(tunnel: .needsLogin(authURL: URL(string: "https://login.tailscale.com/a/x")))
        _ = h.model.pair(scanned: pairingLink())
        await h.model.waitForBackgroundWork()
        #expect(h.model.lastError == ClientModel.tunnelNeedsLoginMessage)
        #expect(h.pairing.calls.isEmpty)
    }

    @Test func tunnelConnectFailure() async {
        let h = Harness(tunnel: .off)
        h.tunnel.connectError = URLError(.notConnectedToInternet)
        await h.model.connectTunnel()
        #expect(h.model.lastError == ClientModel.tunnelConnectFailedMessage)
        #expect(h.model.tunnel == .off)
    }

    @Test func tunnelPrepareFailureOnConnect() async {
        let h = Harness(tunnel: .off)
        h.tunnel.prepareError = URLError(.userCancelledAuthentication)
        await h.model.connectTunnel()
        #expect(h.model.lastError == ClientModel.tunnelPrepareFailedMessage)
        #expect(h.tunnel.connectCount == 0)
        #expect(h.model.tunnel == .off)
    }

    // MARK: 백그라운드

    @Test func goingToTheBackgroundEndsTheJoinAndSaysSo() async {
        let h = Harness()
        h.pairing.setHolds(true)
        _ = h.model.pair(scanned: pairingLink())
        await h.waitUntil { h.model.confirmationCode != nil }
        h.model.stopPolling()
        await h.model.waitForBackgroundWork()
        #expect(h.model.phase == .unpaired)
        #expect(h.model.confirmationCode == nil)
        #expect(h.model.lastError == ClientModel.pairingInterruptedMessage)
        await h.waitUntil { h.pairing.cancelledJoins == 1 }
        #expect(h.pairing.cancelledJoins == 1)
        h.model.resumePolling()
        await h.model.waitForBackgroundWork()
        // 1회용 제안이라 돌아와도 다시 보내지 않는다.
        #expect(h.pairing.calls.count == 1)
        #expect(h.model.phase == .unpaired)
        #expect(h.store.load() == nil)
    }

    @Test func goingToTheBackgroundWithoutPairingSaysNothing() async {
        let h = Harness()
        h.model.stopPolling()
        h.model.resumePolling()
        #expect(h.model.lastError == nil)
    }

    // MARK: 같은 QR·다른 QR

    @Test func sameLinkWhileWaitingIsIgnored() async {
        let h = Harness()
        h.pairing.setHolds(true)
        let link = pairingLink()
        _ = h.model.pair(scanned: link)
        await h.waitUntil { h.model.confirmationCode != nil }
        _ = h.model.pair(scanned: link)
        h.model.handle(url: URL(string: link)!)
        #expect(h.pairing.calls.count == 1)
        #expect(h.model.phase == .waitingApproval(deviceName: "내 iPhone"))
        #expect(h.model.pendingConfirmation == nil)
        #expect(h.model.lastError == nil)
        h.model.cancelPairing()
        await h.model.waitForBackgroundWork()
    }

    @Test func sameLinkAfterApprovalIsIgnored() async {
        let h = Harness()
        h.serveHostInfoAndBuilds()
        let link = pairingLink()
        _ = h.model.pair(scanned: link)
        await h.model.waitForBackgroundWork()
        _ = h.model.pair(scanned: link)
        h.model.handle(url: URL(string: link)!)
        await h.model.waitForBackgroundWork()
        #expect(h.pairing.calls.count == 1)
        #expect(h.model.pendingConfirmation == nil)
        #expect(h.model.lastError == nil)
    }

    @Test func differentLinkWhileWaitingAsksFirst() async throws {
        let h = Harness()
        h.pairing.setHolds(true)
        _ = h.model.pair(scanned: pairingLink())
        await h.waitUntil { h.model.confirmationCode != nil }

        _ = h.model.pair(scanned: pairingLink(secret: "s2"))
        #expect(h.model.pendingConfirmation?.reason == .replacement)
        #expect(h.pairing.calls.count == 1)
        #expect(h.model.phase == .waitingApproval(deviceName: "내 iPhone"))

        h.model.confirmPending()
        #expect(h.model.pendingConfirmation == nil)
        await h.waitUntil { h.pairing.calls.count == 2 }
        #expect(h.pairing.calls.count == 2)
        // 바꾼 QR의 확인 숫자와 승인 대기 화면도 나온다.
        await h.waitUntil { h.model.confirmationCode != nil }
        #expect(h.model.confirmationCode == "482915")
        #expect(h.model.phase == .waitingApproval(deviceName: "내 iPhone"))
        h.model.cancelPairing()
        await h.waitUntil { h.pairing.cancelledJoins == 2 }
        #expect(h.pairing.cancelledJoins == 2)
    }

    @Test func linkForOtherMacAsksBeforeReplacing() async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds()
        await h.model.restore()

        _ = h.model.pair(scanned: pairingLink(host: otherFQDN))
        #expect(h.model.pendingConfirmation?.host == otherFQDN)
        #expect(h.model.pendingConfirmation?.reason == .replacement)
        #expect(h.model.phase == .paired)
        h.model.dismissPending()
        await h.model.waitForBackgroundWork()
        #expect(h.model.pendingConfirmation == nil)
        #expect(h.model.host == Harness.pairedHost)
        #expect(h.pairing.calls.isEmpty)
    }

    @Test func failedPairingWithOtherMacKeepsCurrentMac() async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds()
        await h.model.restore()
        let prepares = h.tunnel.prepareCount
        h.pairing.setOutcome(.failed(.rejected))

        _ = h.model.pair(scanned: pairingLink(host: otherFQDN))
        h.model.confirmPending()
        await h.model.waitForBackgroundWork()
        #expect(h.model.phase == .paired)
        #expect(h.model.host == Harness.pairedHost)
        #expect(h.store.load() == Harness.pairedHost)
        #expect(h.model.builds.count == 1)
        #expect(h.model.lastError == PairingFailure.rejected.userMessage)
        #expect(h.tunnel.prepareCount == prepares)
        #expect(h.tunnel.connectCount == 0 && h.tunnel.disconnectCount == 0)
        #expect(h.model.tunnel == .connected)

        // 이후 요청은 지금 페어링한 Mac으로 간다.
        await h.model.refresh()
        #expect(h.transport.requests.last?.url?.host == hostFQDN)
        #expect(h.model.refreshError == nil)
    }

    @Test func cancelledPairingWithOtherMacKeepsCurrentMac() async throws {
        let h = Harness(storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds()
        await h.model.restore()
        h.pairing.setHolds(true)
        _ = h.model.pair(scanned: pairingLink(host: otherFQDN))
        h.model.confirmPending()
        await h.waitUntil { h.model.confirmationCode != nil }
        h.model.cancelPairing()
        await h.model.waitForBackgroundWork()
        #expect(h.model.phase == .paired)
        #expect(h.model.host == Harness.pairedHost)
        #expect(h.model.builds.count == 1)
        #expect(h.tunnel.connectCount == 0 && h.tunnel.disconnectCount == 0)
    }

    @Test func pairingWithOtherMacResetsHostScopedState() async throws {
        let clock = TestClock(mode: .blocking)
        let h = Harness(storedHost: Harness.pairedHost, clock: clock)
        h.transport.on("GET", "/v1/info", .json(Examples.info), .json(otherInfo))
        h.transport.on("GET", "/v1/builds", .json(Examples.builds), .json(Examples.emptyBuilds))
        await h.model.restore()
        #expect(h.model.builds.count == 1)

        // 설치 창을 연 뒤 확인이 멈춘 세션 하나.
        h.transport.on("POST", "/v1/builds/b_9f3a1c2e/sessions", .json(Examples.sessionCreated, status: 201))
        h.model.install(try Examples.buildDescriptor())
        await h.waitUntilSleeping()
        h.model.stopPolling()
        await h.model.waitForBackgroundWork()
        #expect(h.model.installs["b_9f3a1c2e"] == .waitingForInstaller)

        clock.setMode(.instant)
        _ = h.model.pair(scanned: pairingLink(host: otherFQDN))
        h.model.confirmPending()
        await h.model.waitForBackgroundWork()

        #expect(h.model.host?.fqdn == otherFQDN)
        #expect(h.model.host?.hostId == "h_other000")
        #expect(h.store.load()?.fqdn == otherFQDN)
        #expect(h.model.builds.isEmpty)
        #expect(h.model.installs.isEmpty)
        #expect(h.model.lastError == nil)

        h.model.resumePolling()
        await h.model.waitForBackgroundWork()
        #expect(h.transport.count("GET", "/v1/sessions/s_52d9a07e") == 0)
    }

    // MARK: 저장 값 호환

    /// 공용 설정 `RemoteDebug.pairedHost`는 예전 값과 같은 모양이다. 이미 페어링한 사용자는 다시 페어링하지 않는다.
    @Test func savedValueKeepsTheOldShapeAndOldValuesStillLoad() async throws {
        let legacy = """
        {"hostId":"h_4be0c7a1","hostName":"작업용 Mac","fqdn":"\(hostFQDN)","pairedAt":"2026-11-11T09:00:00Z"}
        """
        let suite = "rd-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data(legacy.utf8), forKey: UserDefaultsPairedHostStore.defaultKey)
        let loaded = try #require(UserDefaultsPairedHostStore(defaults: defaults).load())
        #expect(loaded == Harness.pairedHost)

        // 예전 값으로 시작한 앱은 다시 페어링하지 않고 Mac에 바로 닿는다.
        let h = Harness(storedHost: loaded)
        h.serveHostInfoAndBuilds()
        await h.model.restore()
        #expect(h.model.phase == .paired)
        #expect(h.pairing.calls.isEmpty)

        // 새로 짝을 맺고 저장한 값도 같은 키만 쓴다.
        let fresh = Harness()
        fresh.serveHostInfoAndBuilds()
        _ = fresh.model.pair(scanned: pairingLink())
        await fresh.model.waitForBackgroundWork()
        let saved = try #require(fresh.store.load())
        let store = UserDefaultsPairedHostStore(defaults: defaults, key: "RemoteDebug.test.saved")
        try store.save(saved)
        let data = try #require(defaults.data(forKey: "RemoteDebug.test.saved"))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["hostId", "hostName", "fqdn", "pairedAt"])
        #expect(UserDefaultsPairedHostStore(defaults: defaults, key: "RemoteDebug.test.saved").load() == saved)
    }
}

@MainActor
@Suite struct ClientModelHostTests {
    @Test func restoreLoadsBuildsFromSavedHost() async {
        let h = Harness(storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds(Examples.emptyBuilds)
        #expect(h.model.buildsLoadedAt == nil)
        await h.model.restore()
        #expect(h.model.phase == .paired)
        #expect(h.model.host == Harness.pairedHost)
        // 받았지만 비어 있다(게시된 빌드 없음).
        #expect(h.model.builds.isEmpty)
        #expect(h.model.buildsLoadedAt == t0)
        #expect(h.model.lastError == nil)
        #expect(h.model.refreshError == nil)
        #expect(!h.model.isRefreshing)
        // 앱 시작은 VPN 구성을 저장하거나 켜지 않는다(사용자가 고른 다른 VPN을 바꾸지 않는다).
        #expect(h.tunnel.prepareCount == 0)
        #expect(h.transport.requests.map { $0.url?.absoluteString } == [
            "https://\(hostFQDN)/v1/info", "https://\(hostFQDN)/v1/builds",
            // 파일 목록은 빌드 목록 뒤에 따로 받는다.
            "https://\(hostFQDN)/v1/resources",
            // 검토 목록(addenda U). 이전 Mac은 404라 검토 탭을 숨긴다.
            "https://\(hostFQDN)/v1/reviews",
            "https://\(hostFQDN)/v1/pair-requests",
            // 목록을 받은 뒤 쌓인 진단 로그를 보낸다.
            "https://\(hostFQDN)/v1/logs",
        ])
    }

    @Test func restoreWithoutHost() async {
        let h = Harness()
        await h.model.restore()
        #expect(h.model.phase == .unpaired)
        #expect(h.transport.requests.isEmpty)
        #expect(h.tunnel.prepareCount == 0)
    }

    @Test(arguments: ["evil.example.com", "100.64.0.10"])
    func restoreDropsHostOutsidePolicy(_ fqdn: String) async {
        let h = Harness(storedHost: PairedHost(hostId: "h_x", hostName: "x", fqdn: fqdn, pairedAt: t0))
        await h.model.restore()
        #expect(h.model.phase == .unpaired)
        #expect(h.store.load() == nil)
        #expect(h.transport.requests.isEmpty)
    }

    @Test func restoreWithTunnelOffWaitsThenRefreshes() async {
        let h = Harness(tunnel: .off, storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds()
        await h.model.restore()
        #expect(h.model.phase == .paired)
        #expect(h.model.needsTunnel)
        #expect(h.transport.requests.isEmpty)

        h.tunnel.set(.connected)  // 사용자가 설정 앱 등에서 VPN을 켬
        for _ in 0..<100 { await Task.yield() }
        await h.model.waitForBackgroundWork()
        #expect(h.model.builds.count == 1)
        #expect(!h.model.needsTunnel)
        #expect(h.model.lastError == nil)
    }

    @Test func restoreWithTunnelOffDoesNotTouchVPNConfiguration() async {
        let h = Harness(tunnel: .off, storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds()
        await h.model.restore()
        #expect(h.tunnel.prepareCount == 0)
        #expect(h.tunnel.connectCount == 0)
        #expect(h.model.lastError == ClientModel.tunnelOffMessage)
        #expect(h.model.needsTunnel)

        // 구성 저장·켜기는 사용자가 VPN을 켤 때만 한다.
        await h.model.connectTunnel()
        await h.model.waitForBackgroundWork()
        #expect(h.tunnel.prepareCount == 1)
        #expect(h.tunnel.connectCount == 1)
        #expect(h.model.builds.count == 1)
        #expect(h.model.lastError == nil)
    }

    @Test func restoreDoesNotSurfacePrepareErrors() async {
        let h = Harness(storedHost: Harness.pairedHost)
        h.tunnel.prepareError = URLError(.userCancelledAuthentication)
        h.serveHostInfoAndBuilds()
        await h.model.restore()
        #expect(h.model.builds.count == 1)
        #expect(h.model.lastError == nil)
        #expect(h.tunnel.prepareCount == 0)
    }

    @Test func refreshReportsNotPaired() async {
        let h = Harness(storedHost: Harness.pairedHost)
        h.transport.on("GET", "/v1/info", .error("not_paired", status: 403))
        await h.model.restore()
        #expect(h.model.lastError == "이 iPhone은 Mac에서 승인되지 않았습니다. 다시 페어링하세요.")
        #expect(h.model.refreshError == h.model.lastError)
        #expect(h.model.phase == .paired)
    }

    /// 백그라운드에서 끊긴 새로고침은 오류로 올리지 않고, 앱으로 돌아와 실패하면 올린다.
    @Test func refreshFailureInBackgroundStaysQuiet() async {
        let h = Harness(storedHost: Harness.pairedHost)
        h.transport.on("GET", "/v1/info", .fail(.networkConnectionLost), .fail(.networkConnectionLost))
        h.model.stopPolling()
        await h.model.restore()
        #expect(h.model.lastError == nil)
        #expect(h.model.refreshError == nil)
        h.model.resumePolling()
        await h.model.refresh()
        #expect(h.model.refreshError != nil)
        #expect(h.model.refreshError == h.model.lastError)
    }

    @Test func refreshDetectsDifferentHost() async {
        let h = Harness(storedHost: Harness.pairedHost)
        h.transport.on("GET", "/v1/info", .json(Examples.info.replacingOccurrences(of: "h_4be0c7a1", with: "h_other000")))
        await h.model.restore()
        #expect(h.model.lastError == ClientModel.hostChangedMessage)
        #expect(h.transport.count("GET", "/v1/builds") == 0)
    }

    @Test func refreshRejectsOtherProtocolVersion() async {
        let h = Harness(storedHost: Harness.pairedHost)
        h.transport.on("GET", "/v1/info", .json(Examples.info.replacingOccurrences(of: "\"protocol\": 1", with: "\"protocol\": 2")))
        await h.model.restore()
        #expect(h.model.lastError == "Mac 앱과 앱 버전이 맞지 않습니다. iPhone 앱과 Mac 앱을 최신 버전으로 맞추세요.")
        #expect(h.model.refreshError == h.model.lastError)
        #expect(h.transport.count("GET", "/v1/builds") == 0)
        #expect(h.model.buildsLoadedAt == nil)
    }

    @Test func refreshConnectionFailure() async {
        let h = Harness(storedHost: Harness.pairedHost)
        h.transport.on("GET", "/v1/info", .fail(.cannotConnectToHost), .json(Examples.info))
        h.transport.on("GET", "/v1/builds", .json(Examples.builds))
        await h.model.restore()
        #expect(h.model.lastError == "Mac에 연결할 수 없습니다. iPhone의 VPN이 켜져 있는지, Mac 앱이 공유 중인지 확인하세요.")
        #expect(h.model.refreshError == h.model.lastError)

        // 다시 성공하면 새로고침 실패 안내를 지운다.
        await h.model.refresh()
        #expect(h.model.refreshError == nil)
        #expect(h.model.lastError == nil)
        #expect(h.model.builds.count == 1)
    }

    @Test func forgetHostClearsEverything() async {
        let h = Harness(storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds()
        await h.model.restore()
        #expect(h.model.builds.count == 1)
        await h.model.forgetHost()
        #expect(h.model.phase == .unpaired)
        #expect(h.model.host == nil)
        #expect(h.model.builds.isEmpty)
        #expect(h.model.buildsLoadedAt == nil)
        #expect(h.store.load() == nil)
        #expect(h.tunnel.disconnectCount == 1)
        #expect(h.model.tunnel == .off)
        let before = h.transport.requests.count
        await h.model.refresh()
        #expect(h.transport.requests.count == before)
    }

    @Test func forgetHostDuringRefreshIgnoresLateFailure() async {
        let h = Harness(storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds()
        await h.model.restore()
        h.transport.set("GET", "/v1/info", .fail(.timedOut))
        h.transport.hold("GET", "/v1/info")
        let refresh = Task { await h.model.refresh() }
        await h.waitUntil { h.transport.waiting("GET", "/v1/info") == 1 }
        #expect(h.model.isRefreshing)
        await h.model.forgetHost()
        h.transport.release("GET", "/v1/info")
        await refresh.value
        #expect(h.model.phase == .unpaired)
        #expect(h.model.lastError == nil)
        #expect(h.model.refreshError == nil)
        #expect(!h.model.isRefreshing)
    }

    @Test func forgetHostDuringRefreshIgnoresLateBuilds() async {
        let h = Harness(storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds(Examples.emptyBuilds)
        await h.model.restore()
        h.transport.set("GET", "/v1/builds", .json(Examples.builds))
        h.transport.hold("GET", "/v1/builds")
        let refresh = Task { await h.model.refresh() }
        await h.waitUntil { h.transport.waiting("GET", "/v1/builds") == 1 }
        await h.model.forgetHost()
        h.transport.release("GET", "/v1/builds")
        await refresh.value
        #expect(h.model.builds.isEmpty)
        #expect(h.model.buildsLoadedAt == nil)
        #expect(h.model.host == nil)
    }
}

@MainActor
@Suite struct ClientModelInstallTests {
    let buildID = "b_9f3a1c2e"
    let sessionPath = "/v1/sessions/s_52d9a07e"
    let createPath = "/v1/builds/b_9f3a1c2e/sessions"

    private func pairedHarness(clock: TestClock = TestClock(), tunnel: TunnelState = .connected) async -> Harness {
        let h = Harness(tunnel: tunnel, storedHost: Harness.pairedHost, clock: clock)
        h.serveHostInfoAndBuilds()
        await h.model.restore()
        return h
    }

    @Test func installProgressesToCompletion() async throws {
        let recorder = Recorder()
        let clock = TestClock { recorder.record() }
        let h = await pairedHarness(clock: clock)
        recorder.model = h.model
        h.transport.on("POST", createPath, .json(Examples.sessionCreated, status: 201))
        h.transport.on("GET", sessionPath,
            .json(try Examples.sessionStatus(.created)),
            .json(try Examples.sessionStatus(.manifestServed)),
            .json(try Examples.sessionStatus(.downloading, served: 26_214_400)),
            .json(try Examples.sessionStatus(.completed, served: 52_428_800)))

        h.model.install(try Examples.buildDescriptor())
        #expect(h.model.installs[buildID] == .preparing)
        await h.model.waitForBackgroundWork()

        #expect(h.model.installs[buildID] == .completed)
        #expect(h.model.installs[buildID]?.message == "Mac이 빌드를 모두 보냈습니다. 설치 진행은 홈 화면의 앱 아이콘에서 확인하세요. 앱이 실행되지 않으면 설정 > 개인정보 보호 및 보안 > 개발자 모드가 켜져 있는지 확인하세요.")
        #expect(h.model.installs[buildID]?.showsDeveloperModeHint == true)
        #expect(h.opener.opened.map(\.absoluteString) == [
            "itms-services://?action=download-manifest&url=https%3A%2F%2Frd-mac-ab12cd34.example-tailnet.ts.net%2Fi%2FZm9vYmFyYmF6cXV4Zm9vYmFyYmF6cXV4Zm9vYmFyYmE%2Fmanifest.plist",
        ])
        // 매니페스트를 내준 뒤(manifest_served)에도 IPA 전송이 시작되기 전까지는 설치 창을 기다리는 상태다.
        #expect(recorder.seen == [
            .waitingForInstaller,
            .waitingForInstaller,
            .waitingForInstaller,
            .transferring(bytesServed: 26_214_400, size: 52_428_800),
        ])
        #expect(recorder.progress == [nil, nil, nil, InstallProgress(bytesServed: 26_214_400, size: 52_428_800)])
        #expect(InstallState.transferring(bytesServed: 26_214_400, size: 52_428_800).fraction == 0.5)
        #expect(h.model.installProgress(for: buildID) == nil)
        #expect(h.transport.count("POST", createPath) == 1)
        #expect(h.transport.count("GET", sessionPath) == 4)
        #expect(h.transport.requests.allSatisfy { $0.url?.host == hostFQDN })

        h.model.clearInstall(buildID)
        #expect(h.model.installs[buildID] == nil)
    }

    @Test func createSessionUsesLongTimeout() async throws {
        let h = await pairedHarness()
        h.transport.on("POST", createPath, .json(Examples.sessionCreated, status: 201))
        h.transport.on("GET", sessionPath, .json(try Examples.sessionStatus(.completed)))
        h.model.install(try Examples.buildDescriptor())
        await h.model.waitForBackgroundWork()
        let create = try #require(h.transport.requests.first { $0.url?.path == createPath })
        #expect(create.timeoutInterval == 60)
        let info = try #require(h.transport.requests.first { $0.url?.path == "/v1/info" })
        #expect(info.timeoutInterval == 10)
    }

    @Test func createSessionTimeoutIsNotReportedAsVPNProblem() async throws {
        let h = await pairedHarness()
        h.transport.on("POST", createPath, .fail(.timedOut))
        h.model.install(try Examples.buildDescriptor())
        await h.model.waitForBackgroundWork()
        #expect(h.model.installs[buildID] == .failed(message: ClientModel.createSessionTimeoutMessage))
    }

    @Test func openerFailure() async throws {
        let h = await pairedHarness()
        h.transport.on("POST", createPath, .json(Examples.sessionCreated, status: 201))
        h.opener.result = false
        h.model.install(try Examples.buildDescriptor())
        await h.model.waitForBackgroundWork()
        #expect(h.model.installs[buildID] == .failed(message: "설치 창을 열지 못했습니다. 설치를 다시 누르세요."))
        #expect(h.transport.count("GET", sessionPath) == 0)
    }

    @Test func sessionExpires() async throws {
        let h = await pairedHarness()
        h.transport.on("POST", createPath, .json(Examples.sessionCreated, status: 201))
        h.transport.on("GET", sessionPath, .json(try Examples.sessionStatus(.created)), .json(try Examples.sessionStatus(.expired)))
        h.model.install(try Examples.buildDescriptor())
        await h.model.waitForBackgroundWork()
        #expect(h.model.installs[buildID] == .expired)
        #expect(h.model.installs[buildID]?.message == ClientModel.sessionExpiredMessage)
        #expect(h.model.installs[buildID]?.showsDeveloperModeHint == false)
    }

    @Test func sessionFails() async throws {
        let h = await pairedHarness()
        h.transport.on("POST", createPath, .json(Examples.sessionCreated, status: 201))
        h.transport.on("GET", sessionPath, .json(try Examples.sessionStatus(.created)), .json(try Examples.sessionStatus(.failed)))
        h.model.install(try Examples.buildDescriptor())
        await h.model.waitForBackgroundWork()
        #expect(h.model.installs[buildID] == .failed(message: ClientModel.sessionFailedMessage))
    }

    @Test func sessionPollingTimesOut() async throws {
        let h = await pairedHarness()
        h.transport.on("POST", createPath, .json(Examples.sessionCreated, status: 201))
        h.transport.on("GET", sessionPath, .json(try Examples.sessionStatus(.downloading, served: 1)))
        h.model.install(try Examples.buildDescriptor())
        await h.model.waitForBackgroundWork()
        #expect(h.model.installs[buildID] == .failed(message: ClientModel.installTimeoutMessage))
        // 1초마다 600번 + 마감 뒤 마지막 확인 1번.
        #expect(h.transport.count("GET", sessionPath) == 601)
    }

    @Test func completedAfterLocalDeadlineIsTrusted() async throws {
        let clock = TestClock(mode: .blocking)
        let h = await pairedHarness(clock: clock)
        h.transport.on("POST", createPath, .json(Examples.sessionCreated, status: 201))
        h.transport.on("GET", sessionPath, .json(try Examples.sessionStatus(.completed, served: 52_428_800)))
        h.model.install(try Examples.buildDescriptor())
        await h.waitUntilSleeping()
        h.model.stopPolling()
        await h.model.waitForBackgroundWork()

        clock.advance(by: 900)  // 앱이 15분 동안 백그라운드에 있었다
        clock.setMode(.instant)
        h.model.resumePolling()
        await h.model.waitForBackgroundWork()
        #expect(h.model.installs[buildID] == .completed)
        #expect(h.transport.count("GET", sessionPath) == 1)
    }

    @Test(arguments: [
        ("build_changed", 409, "Mac에서 빌드가 바뀌었습니다. 목록을 새로고침하세요."),
        ("build_not_found", 404, "Mac에 이 빌드가 없습니다. 목록을 새로고침하세요."),
        ("not_paired", 403, "이 iPhone은 Mac에서 승인되지 않았습니다. 다시 페어링하세요."),
    ])
    func createSessionErrors(_ code: String, _ status: Int, _ message: String) async throws {
        let h = await pairedHarness()
        h.transport.on("POST", createPath, .error(code, status: status))
        h.model.install(try Examples.buildDescriptor())
        await h.model.waitForBackgroundWork()
        #expect(h.model.installs[buildID] == .failed(message: message))
        #expect(h.opener.opened.isEmpty)
    }

    @Test func statusTokenInvalidFails() async throws {
        let h = await pairedHarness()
        h.transport.on("POST", createPath, .json(Examples.sessionCreated, status: 201))
        h.transport.on("GET", sessionPath, .error("token_invalid", status: 403))
        h.model.install(try Examples.buildDescriptor())
        await h.model.waitForBackgroundWork()
        #expect(h.model.installs[buildID] == .failed(message: "설치 세션을 확인할 수 없습니다. 다시 설치하세요."))
    }

    @Test func transientConnectionLossIsRetried() async throws {
        let h = await pairedHarness()
        h.transport.on("POST", createPath, .json(Examples.sessionCreated, status: 201))
        h.transport.on("GET", sessionPath, .fail(.networkConnectionLost), .json(try Examples.sessionStatus(.completed)))
        h.model.install(try Examples.buildDescriptor())
        await h.model.waitForBackgroundWork()
        #expect(h.model.installs[buildID] == .completed)
    }

    @Test func installURLForOtherHostIsNotOpened() async throws {
        let h = await pairedHarness()
        h.transport.on("POST", createPath, .json(Examples.sessionCreated.replacingOccurrences(of: "%2F%2Frd-mac-ab12cd34", with: "%2F%2Fevil"), status: 201))
        h.model.install(try Examples.buildDescriptor())
        await h.model.waitForBackgroundWork()
        #expect(h.model.installs[buildID] == .failed(message: ClientModel.untrustedInstallURLMessage))
        #expect(h.opener.opened.isEmpty)
    }

    @Test func installURLMustMatchManifestURL() async throws {
        let h = await pairedHarness()
        let body = Examples.sessionCreated.replacingOccurrences(of: "\"manifestUrl\": \"https://rd-mac", with: "\"manifestUrl\": \"https://x-rd-mac")
        h.transport.on("POST", createPath, .json(body, status: 201))
        h.model.install(try Examples.buildDescriptor())
        await h.model.waitForBackgroundWork()
        #expect(h.model.installs[buildID] == .failed(message: ClientModel.untrustedInstallURLMessage))
        #expect(h.opener.opened.isEmpty)
    }

    @Test func trustedInstallURLAccepted() throws {
        let ok = try #require(URL(string: "itms-services://?action=download-manifest&url=\(enc(manifest))"))
        #expect(ClientModel.isTrustedInstallURL(ok, manifestURL: URL(string: manifest), host: hostFQDN, policy: .tailnetOnly))
        let upper = try #require(URL(string: "itms-services://?action=download-manifest&url=\(enc(manifest.replacingOccurrences(of: "rd-mac", with: "RD-MAC")))"))
        #expect(ClientModel.isTrustedInstallURL(upper, manifestURL: nil, host: hostFQDN, policy: .tailnetOnly))
        let port443 = try #require(URL(string: "itms-services://?action=download-manifest&url=\(enc("https://\(hostFQDN):443/i/\(token)/manifest.plist"))"))
        #expect(ClientModel.isTrustedInstallURL(port443, manifestURL: nil, host: hostFQDN, policy: .tailnetOnly))
    }

    @Test(arguments: [
        ("duplicate url", "itms-services://?action=download-manifest&url=\(enc(manifest))&url=\(enc("https://evil.ts.net/i/\(token)/manifest.plist"))"),
        ("duplicate action", "itms-services://?action=download-manifest&action=download-manifest&url=\(enc(manifest))"),
        ("extra item", "itms-services://?action=download-manifest&url=\(enc(manifest))&x=1"),
        ("missing action", "itms-services://?url=\(enc(manifest))"),
        ("other action", "itms-services://?action=install&url=\(enc(manifest))"),
        ("outer authority", "itms-services://evil.example?action=download-manifest&url=\(enc(manifest))"),
        ("outer path", "itms-services:///x?action=download-manifest&url=\(enc(manifest))"),
        ("outer scheme", "https://?action=download-manifest&url=\(enc(manifest))"),
        ("userinfo", "itms-services://?action=download-manifest&url=\(enc("https://user:pw@\(hostFQDN)/i/\(token)/manifest.plist"))"),
        ("port", "itms-services://?action=download-manifest&url=\(enc("https://\(hostFQDN):8443/i/\(token)/manifest.plist"))"),
        ("path", "itms-services://?action=download-manifest&url=\(enc("https://\(hostFQDN)/v1/info"))"),
        ("short token", "itms-services://?action=download-manifest&url=\(enc("https://\(hostFQDN)/i/T/manifest.plist"))"),
        ("token chars", "itms-services://?action=download-manifest&url=\(enc("https://\(hostFQDN)/i/\(token.dropLast())%2E/manifest.plist"))"),
        ("other host", "itms-services://?action=download-manifest&url=\(enc("https://evil.ts.net/i/\(token)/manifest.plist"))"),
        ("trailing dot host", "itms-services://?action=download-manifest&url=\(enc("https://\(hostFQDN)./i/\(token)/manifest.plist"))"),
        ("http", "itms-services://?action=download-manifest&url=\(enc("http://\(hostFQDN)/i/\(token)/manifest.plist"))"),
        ("other scheme", "itms-services://?action=download-manifest&url=\(enc("ftp://\(hostFQDN)/i/\(token)/manifest.plist"))"),
        ("manifest query", "itms-services://?action=download-manifest&url=\(enc(manifest + "?a=b"))"),
        ("manifest fragment", "itms-services://?action=download-manifest&url=\(enc(manifest + "#x"))"),
    ])
    func untrustedInstallURLRejected(_ name: String, _ text: String) throws {
        let url = try #require(URL(string: text), "\(name)")
        #expect(!ClientModel.isTrustedInstallURL(url, manifestURL: nil, host: hostFQDN, policy: .tailnetOnly), "\(name)")
    }

    @Test func installURLRejectedWhenManifestURLDiffers() throws {
        let ok = try #require(URL(string: "itms-services://?action=download-manifest&url=\(enc(manifest))"))
        let other = URL(string: "https://\(hostFQDN)/i/\(token.dropLast())A/manifest.plist")
        #expect(!ClientModel.isTrustedInstallURL(ok, manifestURL: other, host: hostFQDN, policy: .tailnetOnly))
    }

    @Test func loopbackTestPolicyAllowsHTTPPort() throws {
        let url = try #require(URL(string: "itms-services://?action=download-manifest&url=\(enc("http://127.0.0.1:8080/i/\(token)/manifest.plist"))"))
        #expect(ClientModel.isTrustedInstallURL(url, manifestURL: nil, host: "127.0.0.1", policy: .allowingLoopbackForTesting))
        #expect(!ClientModel.isTrustedInstallURL(url, manifestURL: nil, host: "127.0.0.1", policy: .tailnetOnly))
    }

    @Test func duplicateInstallIsIgnored() async throws {
        let clock = TestClock(mode: .blocking)
        let h = await pairedHarness(clock: clock)
        h.transport.on("POST", createPath, .json(Examples.sessionCreated, status: 201))
        let build = try Examples.buildDescriptor()
        h.model.install(build)
        h.model.install(build)
        await h.waitUntilSleeping()
        h.model.install(build)
        #expect(h.transport.count("POST", createPath) == 1)
        #expect(h.opener.opened.count == 1)
        #expect(h.model.installs[buildID] == .waitingForInstaller)
        h.model.clearInstall(buildID)  // 진행 중이면 지우지 않는다
        #expect(h.model.installs[buildID] == .waitingForInstaller)
        h.model.stopPolling()
        await h.model.waitForBackgroundWork()
    }

    @Test func reopenInstallerOpensSameSessionURL() async throws {
        let clock = TestClock(mode: .blocking)
        let h = await pairedHarness(clock: clock)
        h.transport.on("POST", createPath, .json(Examples.sessionCreated, status: 201))
        h.model.install(try Examples.buildDescriptor())
        await h.waitUntilSleeping()
        #expect(h.model.installs[buildID] == .waitingForInstaller)

        await h.model.reopenInstaller(buildID)
        #expect(h.opener.opened.count == 2)
        #expect(h.opener.opened[0] == h.opener.opened[1])
        #expect(h.transport.count("POST", createPath) == 1)
        #expect(h.model.installs[buildID] == .waitingForInstaller)
        #expect(h.model.lastError == nil)

        h.opener.result = false
        await h.model.reopenInstaller(buildID)
        #expect(h.model.lastError == ClientModel.reopenFailedMessage)
        #expect(h.model.installs[buildID] == .waitingForInstaller)
        h.model.stopPolling()
        await h.model.waitForBackgroundWork()
    }

    @Test func reopenInstallerIgnoredWhenNotWaiting() async throws {
        let h = await pairedHarness()
        await h.model.reopenInstaller(buildID)
        #expect(h.opener.opened.isEmpty)
    }

    /// iOS는 설치 창에 앱 이름을 보여 주려고 매니페스트를 먼저 받는다. 사용자가 그 창을 닫으면 세션은 manifest_served에서 멈춘다.
    @Test func reopenAndCancelStayAvailableAfterManifestServed() async throws {
        let recorder = Recorder()
        recorder.stopAtSleep = 3  // 두 번째 확인(manifest_served) 뒤 첫 대기에서 진행 확인을 멈춘다
        let clock = TestClock { recorder.record() }
        let h = await pairedHarness(clock: clock)
        recorder.model = h.model
        h.transport.on("POST", createPath, .json(Examples.sessionCreated, status: 201))
        h.transport.on("GET", sessionPath, .json(try Examples.sessionStatus(.created)), .json(try Examples.sessionStatus(.manifestServed)))
        h.model.install(try Examples.buildDescriptor())
        await h.model.waitForBackgroundWork()
        #expect(h.transport.count("GET", sessionPath) == 2)
        #expect(h.model.installs[buildID] == .waitingForInstaller)

        await h.model.reopenInstaller(buildID)
        #expect(h.opener.opened.count == 2)
        #expect(h.opener.opened[0] == h.opener.opened[1])

        h.model.cancelInstall(buildID)
        #expect(h.model.installs[buildID] == nil)
    }

    /// IPA 전송이 시작된 뒤에는 설치 창을 다시 열거나 취소하지 않는다(같은 세션에서 전송이 겹친다).
    @Test func reopenAndCancelIgnoredWhileTransferring() async throws {
        let recorder = Recorder()
        recorder.stopAtSleep = 2  // 첫 확인(전송 시작) 뒤 첫 대기에서 진행 확인을 멈춘다
        let clock = TestClock { recorder.record() }
        let h = await pairedHarness(clock: clock)
        recorder.model = h.model
        h.transport.on("POST", createPath, .json(Examples.sessionCreated, status: 201))
        h.transport.on("GET", sessionPath, .json(try Examples.sessionStatus(.downloading, served: 1_048_576)))
        h.model.install(try Examples.buildDescriptor())
        await h.model.waitForBackgroundWork()
        let transferring = InstallState.transferring(bytesServed: 1_048_576, size: 52_428_800)
        #expect(h.model.installs[buildID] == transferring)
        #expect(h.opener.opened.count == 1)

        await h.model.reopenInstaller(buildID)
        #expect(h.opener.opened.count == 1)
        h.model.cancelInstall(buildID)
        #expect(h.model.installs[buildID] == transferring)
    }

    @Test func cancelInstallStopsWaitingAndAllowsNewSession() async throws {
        let clock = TestClock(mode: .blocking)
        let h = await pairedHarness(clock: clock)
        h.transport.on("POST", createPath, .json(Examples.sessionCreated, status: 201))
        let build = try Examples.buildDescriptor()
        h.model.install(build)
        await h.waitUntilSleeping()

        h.model.cancelInstall(buildID)
        #expect(h.model.installs[buildID] == nil)
        // 진행 확인 작업이 실제로 취소됐다. 남아 있으면 마감까지 돌며 취소한 행을 되살리고 새 세션을 지운다.
        await h.waitUntil { clock.cancelledSleeps == 1 }
        #expect(clock.cancelledSleeps == 1)
        await h.model.waitForBackgroundWork()
        #expect(h.model.installs[buildID] == nil)
        // 멈춘 세션을 이어 가지 않는다. 세션이 남아 있다면 바로 호스트에 물어 GET이 나가도록(멈춰서 시험이 걸리지 않게) 시계를 즉시 모드로 둔다.
        clock.setMode(.instant)
        h.model.resumePolling()
        await h.model.waitForBackgroundWork()
        #expect(h.transport.count("GET", sessionPath) == 0)

        // 다시 설치하면 새 세션을 만든다.
        h.transport.on("POST", createPath, .json(Examples.sessionCreated, status: 201))
        h.transport.on("GET", sessionPath, .json(try Examples.sessionStatus(.completed)))
        h.model.install(build)
        await h.model.waitForBackgroundWork()
        #expect(h.transport.count("POST", createPath) == 2)
        #expect(h.model.installs[buildID] == .completed)
    }

    @Test func cancelInstallIgnoredAfterCompletion() async throws {
        let h = await pairedHarness()
        h.transport.on("POST", createPath, .json(Examples.sessionCreated, status: 201))
        h.transport.on("GET", sessionPath, .json(try Examples.sessionStatus(.completed)))
        h.model.install(try Examples.buildDescriptor())
        await h.model.waitForBackgroundWork()
        h.model.cancelInstall(buildID)
        #expect(h.model.installs[buildID] == .completed)
    }

    @Test func pollingStopAndResumeKeepsSession() async throws {
        let clock = TestClock(mode: .blocking)
        let h = await pairedHarness(clock: clock)
        h.transport.on("POST", createPath, .json(Examples.sessionCreated, status: 201))
        h.transport.on("GET", sessionPath, .json(try Examples.sessionStatus(.completed)))
        let build = try Examples.buildDescriptor()
        h.model.install(build)
        await h.waitUntilSleeping()

        h.model.stopPolling()
        await h.model.waitForBackgroundWork()
        #expect(h.model.installs[buildID] == .waitingForInstaller)
        #expect(h.transport.count("GET", sessionPath) == 0)

        clock.setMode(.instant)
        h.model.install(build)  // 멈춘 세션의 확인을 이어 간다(새 세션 없음)
        await h.model.waitForBackgroundWork()
        #expect(h.model.installs[buildID] == .completed)
        #expect(h.transport.count("POST", createPath) == 1)

        // 끝난 뒤에는 새 세션으로 다시 설치할 수 있다.
        h.transport.on("GET", sessionPath, .json(try Examples.sessionStatus(.completed)))
        h.model.install(build)
        await h.model.waitForBackgroundWork()
        #expect(h.transport.count("POST", createPath) == 2)
    }

    @Test func resumePollingRestartsStoppedInstall() async throws {
        let clock = TestClock(mode: .blocking)
        let h = await pairedHarness(clock: clock)
        h.transport.on("POST", createPath, .json(Examples.sessionCreated, status: 201))
        h.transport.on("GET", sessionPath, .json(try Examples.sessionStatus(.completed)))
        h.model.install(try Examples.buildDescriptor())
        await h.waitUntilSleeping()
        h.model.stopPolling()
        await h.model.waitForBackgroundWork()

        clock.setMode(.instant)
        h.model.resumePolling()
        await h.model.waitForBackgroundWork()
        #expect(h.model.installs[buildID] == .completed)
    }

    @Test func stopWhileInstallerOpensKeepsSessionForResume() async throws {
        let h = await pairedHarness()
        h.transport.on("POST", createPath, .json(Examples.sessionCreated, status: 201))
        h.transport.on("GET", sessionPath, .json(try Examples.sessionStatus(.completed)))
        h.opener.holds = true
        h.model.install(try Examples.buildDescriptor())
        await h.waitUntil { h.opener.isWaiting }
        h.model.stopPolling()  // 설치 알림이 뜨며 앱이 비활성으로 감
        h.opener.release(true)
        await h.model.waitForBackgroundWork()
        for _ in 0..<20 { await Task.yield() }
        #expect(h.model.installs[buildID] == .waitingForInstaller)
        #expect(h.transport.count("GET", sessionPath) == 0)

        h.model.resumePolling()
        await h.model.waitForBackgroundWork()
        #expect(h.model.installs[buildID] == .completed)
    }

    @Test func forgetHostWhileInstallerOpensWritesNothing() async throws {
        let h = await pairedHarness()
        h.transport.on("POST", createPath, .json(Examples.sessionCreated, status: 201))
        h.transport.on("GET", sessionPath, .json(try Examples.sessionStatus(.completed)))
        h.opener.holds = true
        h.model.install(try Examples.buildDescriptor())
        await h.waitUntil { h.opener.isWaiting }
        await h.model.forgetHost()
        h.opener.release(true)
        for _ in 0..<50 { await Task.yield() }
        await h.model.waitForBackgroundWork()
        #expect(h.model.phase == .unpaired)
        #expect(h.model.installs.isEmpty)
        h.model.resumePolling()
        await h.model.waitForBackgroundWork()
        #expect(h.transport.count("GET", sessionPath) == 0)
    }

    @Test func forgetHostDuringCreateSessionWritesNothing() async throws {
        let h = await pairedHarness()
        h.transport.on("POST", createPath, .json(Examples.sessionCreated, status: 201))
        h.transport.hold("POST", createPath)
        h.model.install(try Examples.buildDescriptor())
        await h.waitUntil { h.transport.waiting("POST", createPath) == 1 }
        await h.model.forgetHost()
        h.transport.release("POST", createPath)
        for _ in 0..<50 { await Task.yield() }
        await h.model.waitForBackgroundWork()
        #expect(h.model.installs.isEmpty)
        #expect(h.opener.opened.isEmpty)
    }

    @Test func tunnelOffBlocksInstall() async throws {
        let h = await pairedHarness()
        h.tunnel.set(.off)
        await Task.yield()
        let before = h.transport.requests.count
        h.model.install(try Examples.buildDescriptor())
        await h.model.waitForBackgroundWork()
        #expect(h.transport.requests.count == before)
        #expect(h.model.installs[buildID] == nil)
        #expect(h.model.needsTunnel)
        #expect(h.model.lastError == ClientModel.tunnelOffMessage)
    }

    @Test func installWithoutHostDoesNothing() async throws {
        let h = Harness()
        h.model.install(try Examples.buildDescriptor())
        await h.model.waitForBackgroundWork()
        #expect(h.transport.requests.isEmpty)
        #expect(h.model.installs.isEmpty)
    }
}

@MainActor
private final class Recorder {
    weak var model: ClientModel?
    var seen: [InstallState?] = []
    var progress: [InstallProgress?] = []
    /// 이 번째 대기(1부터)를 기록한 직후 진행 확인을 멈춘다. 그 시점의 상태를 그대로 둔 채 시험하기 위한 것.
    var stopAtSleep: Int?
    func record() {
        guard let model else { return }
        seen.append(model.installs["b_9f3a1c2e"])
        progress.append(model.installProgress(for: "b_9f3a1c2e"))
        if seen.count == stopAtSleep { model.stopPolling() }
    }
}

@MainActor
@Suite struct ClientModelAgentTests {
    static let board = #"{"enabled":true,"projects":[{"id":"p1","name":"MyApp"}],"agents":["claude","새 에이전트"],"requests":[{"id":"a_1","text":"고쳐줘","project":"p1","projectName":"MyApp","agent":"claude","origin":"내 iPhone","state":"running","createdAt":"2026-11-13T03:00:00Z","activity":"▸ Bash: swift test","output":"","session":"","continues":""}]}"#

    @Test func loadsBoardAndSendsRequest() async {
        let h = Harness(storedHost: Harness.pairedHost)
        await h.model.restore()
        await h.model.waitForBackgroundWork()
        h.transport.on("GET", "/v1/agent", .json(Self.board))
        h.transport.on("POST", "/v1/agent/requests", .json(#"{"id":"a_2"}"#, status: 202))

        await h.model.refreshAgent()
        #expect(h.model.agentBoard?.enabled == true)
        #expect(h.model.agentBoard?.agents == [.claude])
        #expect(h.model.agentBoard?.requests.first?.state == .running)

        let problem = await h.model.sendAgentRequest(AgentSubmission(text: "커밋해줘", project: "p1", agent: .claude))
        #expect(problem == nil)
        #expect(h.transport.count("POST", "/v1/agent/requests") == 1)
    }

    @Test func olderMacAndDisabledSwitchAreExplained() async {
        let h = Harness(storedHost: Harness.pairedHost)
        await h.model.restore()
        await h.model.waitForBackgroundWork()
        h.transport.on("GET", "/v1/agent", .error("not_found", status: 404))
        h.transport.on("POST", "/v1/agent/requests", .error("agent_disabled", status: 403))

        await h.model.refreshAgent()
        #expect(h.model.agentBoard == nil)
        #expect(h.model.agentError == ClientModel.agentUnsupportedMessage)
        let problem = await h.model.sendAgentRequest(AgentSubmission(text: "hi", project: "p1"))
        #expect(problem?.contains("받지 않습니다") == true)
    }
}

// 새 빌드·파일 알림(docs/protocol-addenda.md P): 기기 토큰 등록·지우기와 알림을 눌렀을 때의 새로고침.
@MainActor
@Suite struct ClientModelPushTests {
    private let pushPath = "/v1/devices/self/push-token"

    private func harness(enabled: Bool = true, tunnel: TunnelState = .connected, record: PushRecord? = nil) -> (Harness, InMemoryPushSettingsStore) {
        let store = InMemoryPushSettingsStore(enabled: enabled, record: record)
        let h = Harness(tunnel: tunnel, storedHost: Harness.pairedHost, push: PushSetup(store: store, bundleId: phoneBundleID))
        h.serveHostInfoAndBuilds()
        h.transport.on("PUT", pushPath, .json(#"{"registered":true}"#))
        h.transport.on("DELETE", pushPath, .json(#"{"registered":false}"#))
        return (h, store)
    }

    private var registered: PushRecord { PushRecord(hostId: "h_4be0c7a1", token: fakePushToken, bundleId: phoneBundleID) }

    private func pushRequests(_ h: Harness) -> Int {
        h.transport.count("PUT", pushPath) + h.transport.count("DELETE", pushPath)
    }

    @Test func withoutPushSetupNothingIsSent() async {
        let h = Harness(storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds()
        await h.model.receivePushToken(fakePushToken)
        await h.model.setPushEnabled(true)
        await h.model.restore()
        await h.model.refresh()
        await h.model.forgetHost()
        #expect(pushRequests(h) == 0)
        #expect(!h.model.isPushAvailable)
        #expect(h.model.pushStatus == .off)
    }

    @Test func registersOnceAfterRefreshInThisRun() async throws {
        let (h, store) = harness()
        await h.model.receivePushToken(fakePushToken.uppercased())  // 아직 페어링한 Mac을 불러오지 않았다.
        #expect(pushRequests(h) == 0)
        await h.model.restore()
        #expect(h.transport.count("PUT", pushPath) == 1)
        let body = try #require(h.transport.requests.first { $0.httpMethod == "PUT" }?.jsonBody)
        #expect(body["token"] as? String == fakePushToken)
        #expect(body["bundleId"] as? String == phoneBundleID)
        #expect(body["environment"] as? String == "development")
        #expect(store.record == registered)
        #expect(h.model.pushStatus == .registered)
        await h.model.refresh()
        await h.model.refresh()
        #expect(h.transport.count("PUT", pushPath) == 1)
    }

    @Test func recordFromEarlierRunIsConfirmedAgain() async {
        let (h, _) = harness(record: registered)
        await h.model.receivePushToken(fakePushToken)
        await h.model.restore()
        #expect(h.transport.count("PUT", pushPath) == 1)
        await h.model.refresh()
        #expect(h.transport.count("PUT", pushPath) == 1)
    }

    @Test func changedTokenRegistersAgain() async throws {
        let (h, store) = harness()
        await h.model.restore()
        // VPN이 연결돼 있으면 토큰을 받자마자 등록한다.
        await h.model.receivePushToken(fakePushToken)
        #expect(h.transport.count("PUT", pushPath) == 1)
        await h.model.receivePushToken(otherPushToken)
        #expect(h.transport.count("PUT", pushPath) == 2)
        let body = try #require(h.transport.requests.last { $0.httpMethod == "PUT" }?.jsonBody)
        #expect(body["token"] as? String == otherPushToken)
        #expect(store.record?.matches(token: otherPushToken) == true)
        // 같은 토큰을 다시 받으면 보내지 않는다.
        await h.model.receivePushToken(otherPushToken)
        #expect(h.transport.count("PUT", pushPath) == 2)
    }

    @Test func failedRegistrationRetriesOnNextRefreshWithoutScreenError() async {
        let (h, store) = harness()
        h.transport.set("PUT", pushPath, .error("internal", status: 500), .fail(.timedOut), .json(#"{"registered":true}"#))
        await h.model.receivePushToken(fakePushToken)
        await h.model.restore()
        #expect(h.transport.count("PUT", pushPath) == 1)
        #expect(h.model.lastError == nil)
        #expect(h.model.refreshError == nil)
        #expect(h.model.pushStatus == .pending)
        #expect(store.record == nil)
        await h.model.refresh()
        #expect(h.transport.count("PUT", pushPath) == 2)
        #expect(h.model.lastError == nil)
        await h.model.refresh()
        #expect(h.transport.count("PUT", pushPath) == 3)
        #expect(h.model.pushStatus == .registered)
        #expect(h.model.logBook.recent.allSatisfy { !$0.message.contains(fakePushToken) })
    }

    @Test func tokenDoesNotTurnOnVPN() async {
        let (h, _) = harness(tunnel: .off)
        await h.model.restore()  // VPN 구성이 없어 켜지 못하고 기다린다.
        h.tunnel.autoStartConfiguration = .ready
        await h.model.receivePushToken(fakePushToken)
        await h.model.setPushEnabled(true)
        #expect(h.tunnel.autoStartCount == 0)
        #expect(h.tunnel.connectCount == 0)
        #expect(pushRequests(h) == 0)
        #expect(h.model.pushStatus == .pending)
        // VPN이 연결되면 기다리던 새로고침이 이어 가며 등록한다.
        h.tunnel.set(.connected)
        await h.waitUntil { h.transport.count("PUT", pushPath) == 1 }
        await h.model.waitForBackgroundWork()
        #expect(h.transport.count("PUT", pushPath) == 1)
        #expect(h.model.pushStatus == .registered)
    }

    @Test func notFoundIsNotRetriedInThisRun() async {
        let (h, store) = harness()
        h.transport.set("PUT", pushPath, .error("not_found", status: 404))
        await h.model.receivePushToken(fakePushToken)
        await h.model.restore()
        #expect(h.transport.count("PUT", pushPath) == 1)
        #expect(h.model.pushStatus == .unsupported)
        #expect(h.model.lastError == nil)
        await h.model.refresh()
        await h.model.receivePushToken(otherPushToken)
        #expect(h.transport.count("PUT", pushPath) == 1)
        #expect(store.record == nil)
    }

    @Test func switchingOffRemovesFromMac() async {
        let (h, store) = harness()
        await h.model.receivePushToken(fakePushToken)
        await h.model.restore()
        #expect(store.record == registered)
        await h.model.setPushEnabled(false)
        #expect(h.transport.count("DELETE", pushPath) == 1)
        #expect(h.transport.requests.last { $0.httpMethod == "DELETE" }?.httpBody == nil)
        #expect(store.enabled == false)
        #expect(store.record == nil)
        #expect(h.model.pushStatus == .off)
        await h.model.refresh()
        #expect(pushRequests(h) == 2)
    }

    @Test func switchingOffWhileUnreachableRemovesOnNextRefresh() async {
        let (h, store) = harness()
        await h.model.receivePushToken(fakePushToken)
        await h.model.restore()
        h.tunnel.set(.off)
        await h.model.setPushEnabled(false)
        #expect(h.transport.count("DELETE", pushPath) == 0)
        #expect(store.record == registered)
        h.tunnel.set(.connected)
        await h.model.refresh()
        #expect(h.transport.count("DELETE", pushPath) == 1)
        #expect(store.record == nil)
    }

    @Test func forgetHostClearsRecordAndRePairingRegistersAgain() async {
        let (h, store) = harness()
        await h.model.receivePushToken(fakePushToken)
        await h.model.restore()
        #expect(h.transport.count("PUT", pushPath) == 1)
        await h.model.forgetHost()
        #expect(h.transport.count("DELETE", pushPath) == 1)
        #expect(store.record == nil)
        #expect(store.enabled)

        h.tunnel.set(.connected)
        _ = h.model.pair(scanned: pairingLink())
        await h.model.waitForBackgroundWork()
        #expect(h.model.phase == .paired)
        #expect(h.transport.count("PUT", pushPath) == 2)
        #expect(store.record == registered)
    }

    @Test func forgetHostWithoutRouteOnlyClearsRecord() async {
        let (h, store) = harness()
        await h.model.receivePushToken(fakePushToken)
        await h.model.restore()
        h.tunnel.set(.off)
        await h.model.forgetHost()
        #expect(h.transport.count("DELETE", pushPath) == 0)
        #expect(store.record == nil)
    }

    /// PUT이 Mac에는 닿았는데 응답을 잃었다: 기록은 없지만 끄면 Mac이 지웠다고 확인할 때까지 지우기를 보낸다.
    @Test func lostRegistrationResponseIsStillRemovedWhenSwitchedOff() async {
        let (h, store) = harness()
        h.transport.set("PUT", pushPath, .fail(.timedOut))
        h.transport.set("DELETE", pushPath, .fail(.timedOut), .json(#"{"registered":false}"#))
        await h.model.receivePushToken(fakePushToken)
        await h.model.restore()
        #expect(store.record == nil)
        #expect(store.pendingRemoval == "h_4be0c7a1")
        await h.model.setPushEnabled(false)
        #expect(h.transport.count("DELETE", pushPath) == 1)
        #expect(store.pendingRemoval == "h_4be0c7a1", "지우기가 확인되지 않았으면 표시를 남긴다")
        await h.model.refresh()
        #expect(h.transport.count("DELETE", pushPath) == 2)
        #expect(store.pendingRemoval == nil)
        await h.model.refresh()
        #expect(h.transport.count("DELETE", pushPath) == 2)
    }

    /// 지우기가 Mac에는 닿았는데 응답을 잃었다: 다시 켜면 등록을 다시 보낸다.
    @Test func switchingBackOnAfterALostRemovalResponseRegistersAgain() async {
        let (h, _) = harness()
        await h.model.receivePushToken(fakePushToken)
        await h.model.restore()
        #expect(h.transport.count("PUT", pushPath) == 1)
        h.transport.set("DELETE", pushPath, .fail(.timedOut))
        await h.model.setPushEnabled(false)
        #expect(h.transport.count("DELETE", pushPath) == 1)
        await h.model.setPushEnabled(true)
        #expect(h.transport.count("PUT", pushPath) == 2)
        #expect(h.model.pushStatus == .registered)
    }

    /// 등록이 가는 도중 Mac을 잊으면, 등록이 끝난 뒤에 지우기를 보낸다(지우기가 먼저 도착하면 토큰이 남는다).
    @Test func forgetHostWaitsForARegistrationInFlight() async {
        let (h, store) = harness()
        h.transport.hold("PUT", pushPath)
        await h.model.restore()
        let registering = Task { await h.model.receivePushToken(fakePushToken) }
        for _ in 0..<10_000 where h.transport.waiting("PUT", pushPath) == 0 { await Task.yield() }
        #expect(h.transport.waiting("PUT", pushPath) == 1)
        let forgetting = Task { await h.model.forgetHost() }
        for _ in 0..<200 { await Task.yield() }
        #expect(h.transport.count("DELETE", pushPath) == 0, "등록이 끝나기 전에는 지우기를 보내지 않는다")
        h.transport.release("PUT", pushPath)
        await registering.value
        await forgetting.value
        let order = h.transport.requests.filter { $0.url?.path == pushPath }.compactMap(\.httpMethod)
        #expect(order == ["PUT", "DELETE"])
        #expect(store.record == nil)
        #expect(store.pendingRemoval == nil)
        #expect(h.model.host == nil)
    }

    /// 지우기에 Mac이 404(알림을 모름)로 답해도 지운 것으로 본다.
    @Test func pendingRemovalClearsOnNotFound() async {
        let (h, store) = harness(enabled: false)
        store.pendingRemoval = "h_4be0c7a1"
        h.transport.set("DELETE", pushPath, .error("not_found", status: 404))
        await h.model.restore()
        #expect(h.transport.count("DELETE", pushPath) == 1)
        #expect(store.pendingRemoval == nil)
    }

    @Test func forgetHostRemovesAfterALostRegistrationResponse() async {
        let (h, store) = harness()
        h.transport.set("PUT", pushPath, .fail(.timedOut))
        await h.model.receivePushToken(fakePushToken)
        await h.model.restore()
        #expect(store.record == nil)
        await h.model.forgetHost()
        #expect(h.transport.count("DELETE", pushPath) == 1)
        #expect(store.pendingRemoval == nil)
        #expect(h.model.host == nil)
    }

    @Test func forgetHostIsNotBlockedByAFailedRemoval() async {
        let (h, store) = harness()
        await h.model.receivePushToken(fakePushToken)
        await h.model.restore()
        h.transport.set("DELETE", pushPath, .error("internal", status: 500))
        await h.model.forgetHost()
        #expect(h.transport.count("DELETE", pushPath) == 1)
        #expect(h.model.host == nil)
        #expect(store.record == nil)
        #expect(store.pendingRemoval == nil)
    }

    @Test(arguments: [PushTarget.builds, .files, .unchanged])
    func openingNotificationRefreshes(_ target: PushTarget) async {
        let (h, _) = harness()
        await h.model.restore()
        let before = h.transport.count("GET", "/v1/info")
        #expect(await h.model.openNotification(PushOpen(target: target)) == .none)
        #expect(h.transport.count("GET", "/v1/info") == before + 1)
    }

    @Test func installActionReturnsTheBuildFromTheRefreshedList() async {
        let (h, _) = harness()
        await h.model.restore()
        let id = h.model.builds[0].id
        #expect(await h.model.openNotification(PushOpen(target: .builds, action: .install, id: id)) == .install(h.model.builds[0]))
        #expect(await h.model.openNotification(PushOpen(target: .builds, action: .install, id: "b_gone0000")) == PushFollowUp.none)
        #expect(await h.model.openNotification(PushOpen(target: .files, action: .openLink, id: id)) == PushFollowUp.none)
    }
}

@MainActor
@Suite struct ClientModelRefreshRecoveryTests {
    @Test func concurrentRefreshesCoalesceIntoSingleListFetch() async {
        let h = Harness(storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds()
        h.transport.hold("GET", "/v1/info")

        let first = Task { await h.model.restore() }
        await h.waitUntil { h.transport.waiting("GET", "/v1/info") == 1 }
        let second = Task { await h.model.refresh() }
        await Task.yield()

        h.transport.release("GET", "/v1/info")
        await first.value
        await second.value

        #expect(h.transport.count("GET", "/v1/info") == 1)
        #expect(h.transport.count("GET", "/v1/builds") == 1)
        #expect(!h.model.isRefreshing)
    }

    @Test func isRefreshingClearsBeforePostListLogUploadFinishes() async {
        let h = Harness(storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds()
        h.transport.on("POST", "/v1/logs", .json(#"{"accepted":1}"#, status: 202))
        h.transport.hold("POST", "/v1/logs")
        h.model.log(.info, "app", "로그")

        let refresh = Task { await h.model.restore() }
        await h.waitUntil { h.transport.waiting("POST", "/v1/logs") == 1 }

        #expect(!h.model.isRefreshing)
        #expect(h.model.hasVPNNeed)

        h.transport.release("POST", "/v1/logs")
        await refresh.value
        #expect(!h.model.isRefreshing)
        #expect(!h.model.hasVPNNeed)
    }

    @Test func connectionFailureDuringVPNTransitionQueuesRetryAndRecovers() async {
        let h = Harness(storedHost: Harness.pairedHost)
        h.transport.on("GET", "/v1/info", .fail(.networkConnectionLost), .json(Examples.info))
        h.transport.on("GET", "/v1/builds", .json(Examples.builds))
        h.transport.hold("GET", "/v1/info")

        let refresh = Task { await h.model.restore() }
        await h.waitUntil { h.transport.waiting("GET", "/v1/info") == 1 }

        h.tunnel.set(.connecting)
        await h.waitUntil { h.model.tunnel == .connecting }
        h.transport.release("GET", "/v1/info")
        await refresh.value

        #expect(h.model.refreshError == nil)
        #expect(h.model.lastError == nil)
        #expect(h.model.needsTunnel)

        let resetsBefore = h.transport.resetCount
        h.tunnel.set(.connected)
        await h.waitUntil { h.model.buildsLoadedAt != nil }

        #expect(h.transport.resetCount > resetsBefore)
        #expect(h.model.builds.count == 1)
        #expect(h.model.refreshError == nil)
        #expect(h.model.lastError == nil)
    }

    @Test func vpnReconnectAfterConnectionRefreshErrorAutomaticallyRetriesAndClearsError() async {
        let h = Harness(storedHost: Harness.pairedHost)
        h.transport.on("GET", "/v1/info", .fail(.timedOut), .json(Examples.info))
        h.transport.on("GET", "/v1/builds", .json(Examples.builds))

        await h.model.restore()
        #expect(h.model.refreshErrorCode == HostAPIError.timedOutCode)
        #expect(h.model.refreshError != nil)
        #expect(h.model.lastError == h.model.refreshError)

        let resetsBefore = h.transport.resetCount
        h.tunnel.set(.off)
        await h.waitUntil { h.model.tunnel == .off }
        h.tunnel.set(.connected)
        await h.waitUntil { h.model.buildsLoadedAt != nil }

        #expect(h.transport.resetCount > resetsBefore)
        #expect(h.model.builds.count == 1)
        #expect(h.model.refreshError == nil)
        #expect(h.model.refreshErrorCode == nil)
        #expect(h.model.lastError == nil)
    }

    @Test func stopPollingCancelsInFlightRefreshAndSkipsPostListSteps() async {
        let h = Harness(storedHost: Harness.pairedHost)
        h.serveHostInfoAndBuilds()
        h.transport.on("GET", "/v1/resources", .json(#"{"resources":[]}"#))
        h.transport.on("GET", "/v1/reviews", .json(#"{"reviews":[]}"#))
        h.transport.on("POST", "/v1/logs", .json(#"{"accepted":1}"#, status: 202))
        h.transport.hold("GET", "/v1/builds")
        h.model.log(.info, "app", "대기 중 로그")

        let refresh = Task { await h.model.restore() }
        await h.waitUntil { h.transport.waiting("GET", "/v1/builds") == 1 }
        #expect(h.model.isRefreshing)

        h.model.stopPolling()
        #expect(!h.model.isRefreshing)

        h.transport.release("GET", "/v1/builds")
        await refresh.value

        #expect(!h.model.isRefreshing)
        #expect(h.model.refreshError == nil)
        #expect(h.model.lastError == nil)
        #expect(h.transport.count("GET", "/v1/resources") == 0)
        #expect(h.transport.count("GET", "/v1/reviews") == 0)
        #expect(h.transport.count("POST", "/v1/logs") == 0)
    }

    @Test func refreshFailureLogsDiagnosticCodeWhileKeepingUIMessageClean() async {
        let h = Harness(storedHost: Harness.pairedHost)
        h.transport.on("GET", "/v1/info", .fail(.timedOut))
        await h.model.restore()

        #expect(h.model.refreshErrorCode == HostAPIError.timedOutCode)
        #expect(h.model.refreshError?.contains("[") != true)
        #expect(h.model.lastError?.contains("[") != true)
        #expect(h.model.logBook.recent.contains {
            $0.source == "builds" && $0.message.contains("[timed_out: URLError -1001]")
        })
    }
}
