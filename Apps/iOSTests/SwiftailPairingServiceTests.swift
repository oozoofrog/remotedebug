import CoreImage
import Foundation
import PhoneClientKit
import RDModels
import SwiftailPairing
import Testing
@testable import RemoteDebug

/// `SwiftailPairing`을 `PairingService`로 잇는 어댑터. 실제 링크 읽기와 오류 옮기기를 본다.
/// 짝 맺기 자체(`PairingJoiner`)는 실제 tailnet이 필요해 여기서 돌리지 않는다.
@Suite("SwiftailPairingService") struct SwiftailPairingServiceTests {
    private let host = "rd-mac-ab12cd34.example-tailnet.ts.net"
    private let authKey = "tskey-auth-kTest1CNTRL-abc123"

    /// 32바이트 비밀(0, 1, 2 …)의 채움 없는 base64url 43자.
    private var secret: String {
        Data((0..<32).map { UInt8($0) }).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func link(key: String? = nil, port: Int = 7443, expires: Int = 1_794_390_000) -> String {
        var text = "remotedebug://pair#v=1&h=\(host)&p=\(port)&s=\(secret)&e=\(expires)"
        if let key { text += "&k=\(key)" }
        return text
    }

    @Test func 새_링크를_읽는다() throws {
        let proposal = try SwiftailPairingService().read(link: link(key: authKey))
        #expect(proposal.host == host)
        #expect(proposal.expires == Date(timeIntervalSince1970: 1_794_390_000))
        #expect(proposal.authKey == authKey)
        #expect(proposal.payload is PairingOffer)
        let withoutKey = try SwiftailPairingService().read(link: link())
        #expect(withoutKey.authKey == nil)
    }

    @Test func 앱의_입구를_거쳐도_읽는다() throws {
        let proposal = try PairingInput.read(link(key: authKey), with: SwiftailPairingService(), policy: .tailnetOnly)
        #expect(proposal.host == host)
        // 같은 글자는 같은 제안이고 다른 글자는 다른 제안이다(비밀을 견주지 않고 지문으로).
        let again = try PairingInput.read(link(key: authKey), with: SwiftailPairingService(), policy: .tailnetOnly)
        let other = try PairingInput.read(link(key: authKey, port: 7444), with: SwiftailPairingService(), policy: .tailnetOnly)
        #expect(proposal == again)
        #expect(proposal != other)
    }

    @Test func 예전_링크와_잘못된_링크의_안내() {
        let service = SwiftailPairingService()
        #expect(throws: PairingOfferIssue.legacyLink) {
            try PairingInput.read("remotedebug://pair?host=\(host)&code=K7M29QXD", with: service, policy: .tailnetOnly)
        }
        #expect(throws: PairingOfferIssue.notAnOffer) {
            try PairingInput.read("https://example.com/pair#v=1", with: service, policy: .tailnetOnly)
        }
        // 라이브러리가 거절한 것: 모르는 판, 짧은 비밀, 감싼 키.
        #expect(throws: PairingOfferIssue.notAnOffer) {
            try PairingInput.read(link().replacingOccurrences(of: "v=1", with: "v=2"), with: service, policy: .tailnetOnly)
        }
        #expect(throws: PairingOfferIssue.invalidSecret) {
            try PairingInput.read(link().replacingOccurrences(of: secret, with: "AAAA"), with: service, policy: .tailnetOnly)
        }
        #expect(throws: PairingOfferIssue.wrappedAuthKey) {
            try PairingInput.read(link(key: "tskey-auth-kTest1CNTRL-abc--TLtail"), with: service, policy: .tailnetOnly)
        }
        #expect(throws: PairingOfferIssue.invalidAuthKey) {
            try PairingInput.read(link(key: "tskey-api-nope"), with: service, policy: .tailnetOnly)
        }
        // .ts.net 밖의 주소는 앱의 정책이 거른다.
        #expect(throws: PairingOfferIssue.hostNotAllowed) {
            try PairingInput.read(link().replacingOccurrences(of: host, with: "mac.example.com"), with: service, policy: .tailnetOnly)
        }
    }

    @Test func 연결_도메인_링크를_실제_라이브러리로_읽는다() throws {
        let base = try #require(PairingLinkBase("https://example.com/remotedebug/pair"))
        let service = SwiftailPairingService()
        let https = link(key: authKey).replacingOccurrences(of: "remotedebug://pair", with: "https://example.com/remotedebug/pair")
        let proposal = try PairingInput.read(https, with: service, policy: .tailnetOnly, linkBase: base)
        #expect(proposal.host == host && proposal.authKey == authKey)
        // 사용자 지정 스킴도 계속 읽는다.
        #expect(try PairingInput.read(link(), with: service, policy: .tailnetOnly, linkBase: base).host == host)
        // 다른 주소의 제안은 설정이 어긋났다고 알린다.
        #expect(throws: PairingOfferIssue.linkBaseMismatch) {
            try PairingInput.read(https.replacingOccurrences(of: "example.com", with: "other.example.com"), with: service,
                                  policy: .tailnetOnly, linkBase: base)
        }
        #expect(throws: PairingOfferIssue.linkBaseNotConfigured) {
            try PairingInput.read(https, with: service, policy: .tailnetOnly)
        }
        #expect(throws: PairingOfferIssue.notAnOffer) {
            try PairingInput.read(https.replacingOccurrences(of: "https://", with: "http://"), with: service,
                                  policy: .tailnetOnly, linkBase: base)
        }
    }

    /// 이 빌드의 Info.plist `RDPairLinkBase`는 비어 있거나(RD_PAIR_LINK_HOST 없음) 올바른 https 주소다.
    @Test func 앱의_링크_주소_설정은_비었거나_올바르다() throws {
        let value = try #require(Bundle.main.object(forInfoDictionaryKey: PairingLinkBase.infoKey) as? String)
        #expect(value.isEmpty || PairingLinkBase(value) != nil)
    }

    /// 손으로 고치는 두 권한 파일이 연결 도메인 권한만 다르다(RemoteDebug.xcodeproj).
    @Test func 연결_도메인_권한_파일은_기본_파일에_applinks만_더한다() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "iOS")
        func plist(_ name: String) throws -> [String: Any] {
            let data = try Data(contentsOf: folder.appending(path: name))
            return try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        }
        var links = try plist("RemoteDebugPhone+Links.entitlements")
        let plain = try plist("RemoteDebugPhone.entitlements")
        #expect(links.removeValue(forKey: "com.apple.developer.associated-domains") as? [String] == ["applinks:$(RD_PAIR_LINK_HOST)"])
        #expect(plain["com.apple.developer.associated-domains"] == nil)
        #expect(NSDictionary(dictionary: links).isEqual(to: plain))
    }

    @Test func 제안은_비밀과_인증_키를_드러내지_않는다() throws {
        let proposal = try SwiftailPairingService().read(link: link(key: authKey))
        var dumped = ""
        dump(proposal, to: &dumped)
        for text in [String(describing: proposal), String(reflecting: proposal), dumped] {
            #expect(!text.contains(authKey))
            #expect(!text.contains("tskey"))
            #expect(!text.contains(secret))
        }
        if let offer = proposal.payload as? PairingOffer {
            var offerDump = ""
            dump(offer, to: &offerDump)
            #expect(!offerDump.contains(secret) && !offerDump.contains(authKey))
            #expect(!String(describing: offer).contains(secret))
        }
    }

    @Test func 제안_오류를_앱_쪽_이유로_옮긴다() {
        let pairs: [(PairingOfferError, PairingOfferIssue)] = [
            (.notAnOffer, .notAnOffer), (.invalidHost, .invalidHost), (.invalidPort, .invalidPort),
            (.invalidSecret, .invalidSecret), (.invalidExpiry, .invalidExpiry),
            (.invalidAuthKey, .invalidAuthKey), (.wrappedAuthKey, .wrappedAuthKey),
        ]
        for (error, issue) in pairs { #expect(SwiftailPairingService.issue(for: error) == issue) }
    }

    @Test func 짝_맺기_오류를_앱_쪽_이유로_옮긴다() {
        let pairs: [(PairingError, PairingFailure)] = [
            (.unreachable, .unreachable), (.notOnTailnet, .notOnTailnet), (.rejected, .rejected), (.denied, .denied),
            (.timedOut, .timedOut), (.hostNotVerified, .hostNotVerified), (.protocolViolation, .protocolViolation),
            (.cancelled, .cancelled),
            // 들어오는 쪽에서 나오지 않는 것
            (.invalidConfiguration("x"), .unexpected), (.invalidAuthKey, .unexpected), (.notRunning, .unexpected),
            (.storeUnreadable, .unexpected), (.storeInUse, .unexpected), (.storeWriteFailed, .unexpected),
        ]
        for (error, failure) in pairs { #expect(SwiftailPairingService.failure(for: error) == failure) }
        // 사용자가 그만둔 것만 문구가 없다.
        #expect(PairingFailure.cancelled.userMessage == nil)
        #expect(PairingFailure.rejected.userMessage?.isEmpty == false)
    }

    @Test func 다른_제안으로_짝을_맺지_않는다() async {
        let foreign = PairingProposal(link: "x", host: host, expires: .now, authKey: nil, payload: "not an offer")
        await #expect(throws: PairingFailure.unexpected) {
            try await SwiftailPairingService().join(foreign, deviceName: "iPhone") { _ in }
        }
    }

    @Test func 터널_주소에서_IPv4와_IPv6_주소를_모두_추린다() async throws {
        let parsed = SwiftailPairingService.tailnetAddresses(in: [
            "100.64.0.1", "fd7a:115c:a1e0::1", "not-an-ip", "",
        ])
        #expect(parsed.count == 2)
        #expect(parsed.contains(where: { $0.isIPv4 }))
        #expect(parsed.contains(where: { !$0.isIPv4 }))
        #expect(SwiftailPairingService.tailnetAddresses(in: ["fd7a:115c:a1e0::2"]).count == 1)
        #expect(SwiftailPairingService.tailnetAddresses(in: ["not-an-ip", ""]).isEmpty)

        let proposal = try SwiftailPairingService().read(link: link())
        let empty = SwiftailPairingService(localAddresses: { [] })
        await #expect(throws: PairingFailure.notOnTailnet) {
            try await empty.join(proposal, deviceName: "iPad") { _ in }
        }
        // tailnet 밖 주소는 다이얼링 전에 PairingJoiner가 거부한다.
        let nonTailnet = SwiftailPairingService(localAddresses: { ["192.168.1.5"] })
        await #expect(throws: PairingFailure.unexpected) {
            try await nonTailnet.join(proposal, deviceName: "iPad") { _ in }
        }
    }

    @Test func 붙여넣은_링크_검증은_대상_호스트와_인증키_경고를_준비한다() throws {
        let future = Date(timeIntervalSince1970: 1_800_000_000)
        let now = Date(timeIntervalSince1970: 1_799_000_000)
        let withKey = link(key: authKey, expires: Int(future.timeIntervalSince1970))
        let plain = link(key: nil, expires: Int(future.timeIntervalSince1970))

        guard case .valid(let keyProposal) = PastedPairingLink.validate(withKey, linkBase: nil, now: now) else {
            Issue.record("expected valid proposal with auth key")
            return
        }
        #expect(keyProposal.host == host)
        #expect(keyProposal.hasAuthKey)
        #expect(keyProposal.confirmationMessage.contains(host))
        #expect(keyProposal.confirmationMessage.contains("Tailscale"))
        #expect(!keyProposal.confirmationMessage.contains(authKey))
        #expect(!keyProposal.confirmationMessage.contains(secret))

        var dumped = ""
        dump(keyProposal, to: &dumped)
        for text in [String(describing: keyProposal), String(reflecting: keyProposal), dumped] {
            #expect(!text.contains(authKey))
            #expect(!text.contains(secret))
            #expect(!text.contains("remotedebug://"))
        }

        guard case .valid(let plainProposal) = PastedPairingLink.validate(plain, linkBase: nil, now: now) else {
            Issue.record("expected valid proposal without auth key")
            return
        }
        #expect(plainProposal.host == host)
        #expect(!plainProposal.hasAuthKey)
        #expect(plainProposal.confirmationMessage.contains(host))
        #expect(!plainProposal.confirmationMessage.contains("Tailscale"))
    }

    @Test func 붙여넣은_링크_검증은_만료_도메인_불일치_형식오류를_원본없이_반환한다() throws {
        let past = 1_700_000_000
        let now = Date(timeIntervalSince1970: 1_799_000_000)
        let expired = link(key: authKey, expires: past)
        guard case .invalid(let expiredMsg) = PastedPairingLink.validate(expired, linkBase: nil, now: now) else {
            Issue.record("expected expired link to fail")
            return
        }
        #expect(expiredMsg == PastedPairingLink.expiredMessage)
        #expect(!expiredMsg.contains(secret) && !expiredMsg.contains(authKey))

        let base = try #require(PairingLinkBase("https://example.com/remotedebug/pair"))
        let wrongDomain = link(key: authKey, expires: 1_800_000_000)
            .replacingOccurrences(of: "remotedebug://pair", with: "https://other.example.com/remotedebug/pair")
        guard case .invalid(let mismatchMsg) = PastedPairingLink.validate(wrongDomain, linkBase: base, now: now) else {
            Issue.record("expected mismatched universal link domain to fail")
            return
        }
        #expect(mismatchMsg == PairingOfferIssue.linkBaseMismatch.userMessage)
        #expect(!mismatchMsg.contains(secret) && !mismatchMsg.contains(authKey))

        guard case .invalid(let invalidMsg) = PastedPairingLink.validate("not-a-link-\(secret)", linkBase: base, now: now) else {
            Issue.record("expected invalid format to fail")
            return
        }
        #expect(invalidMsg == PairingOfferIssue.notAnOffer.userMessage)
        #expect(!invalidMsg.contains(secret))
    }
}

/// 정해진 결과를 돌려주고 받은 안내 문구를 남기는 가짜 본인 확인.
private actor FakeOwnerAuthenticator: DeviceOwnerAuthenticating {
    let outcome: OwnerAuthOutcome
    private(set) var reasons: [String] = []

    init(_ outcome: OwnerAuthOutcome) { self.outcome = outcome }

    func authenticate(reason: String) async -> OwnerAuthOutcome {
        reasons.append(reason)
        return outcome
    }
}

extension SwiftailPairingServiceTests {
    /// 페어링 대리 승인 관문: 허용은 본인 확인을 거치고, 거부는 바로 보낸다.
    @MainActor
    @Suite("DelegatedApprovalGate") struct DelegatedApprovalGateTests {
        private let request = PendingPairingRequest(
            requestId: "req-1", deviceName: "iPad Pro", nodeName: "ipad-pro", loginName: "owner@example.com",
            expiresAt: Date().addingTimeInterval(300), confirmationCode: "482915"
        )

        @Test func 본인_확인을_통과하면_허용을_보낸다() async {
            let authenticator = FakeOwnerAuthenticator(.authenticated)
            var performed: [Bool] = []
            let message = await DelegatedApprovalGate.decide(request: request, approve: true, authenticator: authenticator) { sent, approve in
                #expect(sent == request)
                performed.append(approve)
                return nil
            }
            #expect(message == nil)
            #expect(performed == [true])
            let reasons = await authenticator.reasons
            #expect(reasons.count == 1)
            #expect(reasons.first?.contains("iPad Pro") == true)
        }

        @Test func 허용_결과의_오류를_그대로_돌려준다() async {
            let message = await DelegatedApprovalGate.decide(
                request: request, approve: true, authenticator: FakeOwnerAuthenticator(.authenticated)
            ) { _, _ in "이미 처리되었거나 만료된 요청입니다." }
            #expect(message == "이미 처리되었거나 만료된 요청입니다.")
        }

        @Test func 본인_확인을_취소하면_보내지_않고_안내도_없다() async {
            let authenticator = FakeOwnerAuthenticator(.cancelled)
            var performed = false
            let message = await DelegatedApprovalGate.decide(request: request, approve: true, authenticator: authenticator) { _, _ in
                performed = true
                return nil
            }
            #expect(message == nil)
            #expect(!performed)
            #expect(await authenticator.reasons.count == 1)
        }

        @Test func 본인_확인을_할_수_없으면_보내지_않고_안내를_돌려준다() async {
            let authenticator = FakeOwnerAuthenticator(.unavailable("기기 암호가 없습니다."))
            var performed = false
            let message = await DelegatedApprovalGate.decide(request: request, approve: true, authenticator: authenticator) { _, _ in
                performed = true
                return nil
            }
            #expect(message == "기기 암호가 없습니다.")
            #expect(!performed)
        }

        @Test func 거부는_본인_확인_없이_바로_보낸다() async {
            let authenticator = FakeOwnerAuthenticator(.unavailable("묻지 않아야 한다"))
            var performed: [Bool] = []
            let message = await DelegatedApprovalGate.decide(request: request, approve: false, authenticator: authenticator) { _, approve in
                performed.append(approve)
                return nil
            }
            #expect(message == nil)
            #expect(performed == [false])
            #expect(await authenticator.reasons.isEmpty)
        }
    }

    /// 새 기기 초대 QR 그림.
    @Suite("PairingQRCode") struct PairingQRCodeTests {
        @Test func 키_없는_링크로_정사각형_QR을_만든다() throws {
            // Mac이 대리 승인용으로 돌려주는 링크와 같은 모양(`k=` 없음).
            let link = "remotedebug://pair#v=1&h=rd-mac-ab12cd34.example-tailnet.ts.net&p=7443"
                + "&s=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8&e=1794390000"
            let image = try #require(PairingQRCode.makeImage(from: link))
            #expect(image.width == image.height)
            #expect(image.width > 0)
            #expect(image.width % PairingQRCode.moduleScale == 0)
        }

        @Test func 만든_QR을_읽으면_원래_링크가_나온다() throws {
            let link = "remotedebug://pair#v=1&h=rd-mac-ab12cd34.example-tailnet.ts.net&p=7443"
                + "&s=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8&e=1794390000"
            let image = try #require(PairingQRCode.makeImage(from: link))
            let detector = try #require(CIDetector(
                ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
            ))
            let features = detector.features(in: CIImage(cgImage: image)).compactMap { $0 as? CIQRCodeFeature }
            #expect(features.count == 1)
            #expect(features.first?.messageString == link)
        }

        @Test func 빈_글자는_QR을_만들지_않는다() {
            #expect(PairingQRCode.makeImage(from: "") == nil)
        }
    }
}
