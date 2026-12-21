import Foundation
import RDModels
import Testing
@testable import RDHostLogic

/// docs/protocol-addenda.md W: 같은 Tailscale 계정의 기기를 페어링 없이 허용 목록에 넣는다.
@Suite("같은 계정 기기의 페어링 없는 연결")
struct AccountJoinTests {
    static let login = "user@example.com"
    static let path = "/v1/pair/account"
    static let phone = HostPeer(stableID: "n_phone", nodeName: "rd-phone-00000001", loginName: login)
    static let body = #"{"deviceName":"내 iPhone","platform":"iOS 27.2","clientVersion":"0.2.0"}"#

    func fixture(enabled: Bool = true, selfLogin: String = login, blocked: [String] = []) throws -> HostFixture {
        let fixture = try HostFixture(paired: false, selfLogin: selfLogin)
        fixture.host.setAccountJoin(AccountJoinPolicy(enabled: enabled, blockedNodes: blocked))
        return fixture
    }

    func join(_ fixture: HostFixture, from peer: HostPeer = phone, body: String = body) async -> HostResponse {
        await fixture.request("POST", Self.path, body: body, origin: .tailnet(peer))
    }

    func added(_ events: [CoreEvent]) -> [DeviceEntry] {
        events.compactMap { if case .deviceAdded(let device) = $0 { return device }; return nil }
    }

    @Test("같은 계정의 노드는 첫 요청이나 계정 연결 요청으로 즉시 허용 목록에 들어간다")
    func 같은계정() async throws {
        let fixture = try fixture()
        // POST /v1/pair/account 호출 시 지정한 기기 이름으로 등록된다.
        let response = await join(fixture)
        #expect(response.status == 200)
        #expect(header(response, "Cache-Control") == "no-store")
        let joined: AccountJoinResponse = try decode(response)
        #expect(joined.state == .approved)
        #expect(joined.host == HostSummary(hostId: "h_1", hostName: "Mac", fqdn: "rd-mac-1.example.ts.net"))

        let devices = added(fixture.drain())
        #expect(devices.count == 1)
        let device = try #require(devices.first)
        #expect(device.id == joined.deviceId && device.accountJoined)
        #expect(device.name == "내 iPhone" && device.nodeStableId == Self.phone.stableID)
        #expect(device.nodeName == Self.phone.nodeName && device.loginName == Self.login)

        #expect(await fixture.request("GET", "/v1/builds", origin: .tailnet(Self.phone)).status == 200)
        // 다시 불러도 같은 항목이고 사건을 다시 내지 않는다.
        let again: AccountJoinResponse = try decode(await join(fixture))
        #expect(again.deviceId == joined.deviceId)
        #expect(added(fixture.drain()).isEmpty)
    }

    @Test("같은 계정의 공식 Tailscale 등 미등록 노드가 일반 /v1 요청을 보내도 즉시 자동 허용된다")
    func 같은계정자동허용() async throws {
        let fixture = try fixture()
        let officialNode = HostPeer(stableID: "n_official_phone", nodeName: "iphone", loginName: Self.login)
        let resp = await fixture.request("GET", "/v1/builds", origin: .tailnet(officialNode))
        #expect(resp.status == 200)
        let devices = added(fixture.drain())
        #expect(devices.count == 1)
        #expect(devices.first?.nodeStableId == officialNode.stableID)
        #expect(devices.first?.accountJoined == true)

        // 다른 계정이나 태그 노드는 자동 허용하지 않는다.
        let stranger = HostPeer(stableID: "n_stranger", nodeName: "other", loginName: "other@example.com")
        let denied = await fixture.request("GET", "/v1/builds", origin: .tailnet(stranger))
        #expect(try denied.status == 403 && errorCode(denied) == "not_paired")

        let tagged = HostPeer(stableID: "n_tag", nodeName: "bot", loginName: "tagged-devices")
        let taggedDenied = await fixture.request("GET", "/v1/builds", origin: .tailnet(tagged))
        #expect(try taggedDenied.status == 403 && errorCode(taggedDenied) == "not_paired")
    }

    @Test("기본은 켜져 있고, 명시적으로 끄면 받지 않는다")
    func 꺼짐() async throws {
        let untouched = try HostFixture(paired: false, selfLogin: Self.login)
        let first = await join(untouched)
        #expect(first.status == 200)

        let fixture = try fixture(enabled: false)
        let response = await join(fixture)
        #expect(try response.status == 403 && errorCode(response) == "account_join_off")
        let builds = await fixture.request("GET", "/v1/builds", origin: .tailnet(Self.phone))
        #expect(try builds.status == 403 && errorCode(builds) == "not_paired")
        #expect(added(fixture.drain()).isEmpty)
        #expect(fixture.host.counts().devices == 0)
    }

    @Test("다른 계정, 태그 노드, 계정을 모르는 노드는 받지 않는다", arguments: [
        ("other@example.com", login), ("", login), ("tagged-devices", login), ("user", login),
        (login, ""), (login, "tagged-devices"), ("tagged-devices", "tagged-devices"), ("", ""), ("user", "user"),
    ])
    func 계정불일치(peerLogin: String, hostLogin: String) async throws {
        let fixture = try fixture(selfLogin: hostLogin)
        let peer = HostPeer(stableID: "n_x", nodeName: "rd-phone-000000aa", loginName: peerLogin)
        let response = await join(fixture, from: peer)
        #expect(try response.status == 403 && errorCode(response) == "account_mismatch")
        #expect(fixture.host.counts().devices == 0)
        #expect(fixture.drain().contains { if case .denied(let e) = $0 { return e.reason == "account_mismatch" }; return false })
    }

    @Test("로그인 이름의 대소문자는 가리지 않는다")
    func 대소문자() async throws {
        let fixture = try fixture(selfLogin: "User@Example.com")
        #expect(await join(fixture).status == 200)
    }

    @Test("Mac에서 뺀 노드는 계정이 같아도 받지 않고, 페어링하면 다시 받는다")
    func 막은노드() async throws {
        let fixture = try fixture(blocked: [Self.phone.stableID])
        let response = await join(fixture)
        #expect(try response.status == 403 && errorCode(response) == "account_join_blocked")
        #expect(fixture.host.counts().devices == 0)

        // 코드 페어링으로 사람이 허용하면 막은 목록에서 빠진다.
        let code = try fixture.host.openPairing(ttlSeconds: 300)
        let request: PairRequestState = try decode(await fixture.request(
            "POST", "/v1/pair/request",
            body: #"{"code":"\#(code.code)","deviceName":"내 iPhone","platform":"iOS","clientVersion":"1"}"#,
            origin: .tailnet(Self.phone)))
        let paired = try #require(try fixture.host.decidePairing(requestID: request.requestId, allow: true))
        #expect(!paired.accountJoined)
        #expect(fixture.host.accountJoin().blockedNodes.isEmpty)
    }

    @Test("이미 페어링한 기기는 설정과 무관하게 그 항목으로 답하고 바꾸지 않는다")
    func 이미페어링() async throws {
        let fixture = try fixture(enabled: false, selfLogin: "")
        try fixture.host.setDevices([DeviceEntry(id: "d_9", name: "페어링한 iPhone", nodeStableId: Self.phone.stableID,
                                                 nodeName: Self.phone.nodeName, loginName: "tagged-devices", pairedAt: fixture.clock.now())])
        let joined: AccountJoinResponse = try decode(await join(fixture))
        #expect(joined.deviceId == "d_9")
        let device = try #require(fixture.host.locked { fixture.host.devices[Self.phone.stableID] })
        #expect(device.name == "페어링한 iPhone" && !device.accountJoined)
        #expect(added(fixture.drain()).isEmpty)
    }

    @Test("이름이 비면 노드 이름을 쓰고, 긴 필드와 틀린 본문은 거절한다")
    func 본문() async throws {
        let fixture = try fixture()
        let long = await join(fixture, body: #"{"deviceName":"\#(String(repeating: "가", count: 80))"}"#)
        #expect(try long.status == 400 && errorCode(long) == "bad_request")
        let text = await fixture.request("POST", Self.path, body: "{}", headers: [("content-type", "text/plain")], origin: .tailnet(Self.phone))
        #expect(try text.status == 415 && errorCode(text) == "unsupported_media_type")
        #expect(fixture.host.counts().devices == 0)

        #expect(await join(fixture, body: #"{"deviceName":"  "}"#).status == 200)
        #expect(added(fixture.drain()).first?.name == Self.phone.nodeName)
    }

    @Test("tailnet 리스너의 POST만 받고, 직접 연결과 다른 출처는 받지 않는다")
    func 경로() async throws {
        let fixture = try fixture()
        let get = await fixture.request("GET", Self.path, origin: .tailnet(Self.phone))
        #expect(try get.status == 405 && errorCode(get) == "method_not_allowed")
        let cross = await fixture.request("POST", Self.path, body: Self.body, headers: [("sec-fetch-site", "cross-site")], origin: .tailnet(Self.phone))
        #expect(try cross.status == 403 && errorCode(cross) == "origin_not_allowed")
        let direct = await fixture.request("POST", Self.path, body: Self.body, origin: .direct(remoteIP: "192.168.0.9", interface: nil))
        #expect(direct.status == 403 || direct.status == 404)
        #expect(fixture.host.counts().devices == 0)
    }

    @Test("들어온 뒤에 끄거나 막아도 허용 목록의 항목은 남는다")
    func 끈뒤() async throws {
        let fixture = try fixture()
        #expect(await join(fixture).status == 200)
        fixture.host.setAccountJoin(AccountJoinPolicy(enabled: false, blockedNodes: [Self.phone.stableID]))
        #expect(await fixture.request("GET", "/v1/builds", origin: .tailnet(Self.phone)).status == 200)
        // 화면이 허용 목록에서 빼면 그때 막힌다.
        try fixture.host.setDevices([])
        let after = await fixture.request("GET", "/v1/builds", origin: .tailnet(Self.phone))
        #expect(try after.status == 403 && errorCode(after) == "not_paired")
        let rejoin = await join(fixture)
        #expect(try rejoin.status == 403 && errorCode(rejoin) == "account_join_off")
    }
}

@Suite("계정 판정")
struct AccountIdentityTests {
    @Test func 사람계정() {
        #expect(AccountIdentity.isUserLogin("user@example.com"))
        #expect(AccountIdentity.isUserLogin("user@github"))
        for name in ["", "tagged-devices", "Tagged-Devices", "user", "@example.com", "user@", " user@example.com", "user@example.com\n"] {
            #expect(!AccountIdentity.isUserLogin(name), "\(name)")
        }
        #expect(AccountIdentity.isSameAccount("user@example.com", "USER@example.com"))
        #expect(!AccountIdentity.isSameAccount("user@example.com", "other@example.com"))
        #expect(!AccountIdentity.isSameAccount("tagged-devices", "tagged-devices"))
    }

    @Test func Mac이름() {
        #expect(AccountHost.make(fqdn: "RD-Mac-ab12cd34.Tail0001.ts.net.") == AccountHost(fqdn: "rd-mac-ab12cd34.tail0001.ts.net", nodeName: "rd-mac-ab12cd34"))
        #expect(AccountHost.make(fqdn: "rd-mac-ab12cd34-1.tail0001.ts.net")?.nodeName == "rd-mac-ab12cd34-1")
        for name in ["rd-phone-ab12cd34.tail0001.ts.net", "rd-mac-.tail0001.ts.net", "rd-mac-ab12cd34", "", "my-rd-mac-1.tail0001.ts.net"] {
            #expect(AccountHost.make(fqdn: name) == nil, "\(name)")
        }
    }
}
