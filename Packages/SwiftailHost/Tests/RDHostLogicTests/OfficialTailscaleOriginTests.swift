import Foundation
import RDModels
import Testing
@testable import RDHostLogic

@Suite("공식 Tailscale 프록시 출처")
struct OfficialTailscaleOriginTests {
    static let login = "user@example.com"
    static let publicOrigin = "https://mac.example.ts.net:53443"

    @Test("기기 토큰으로 /v1/*·세션 생성을 인증하고, 매니페스트·IPA는 공식 Tailscale 주소와 세션 토큰으로 제공한다")
    func 공식TailscaleAPI및OTA세션() async throws {
        let directory = HostLogic.resourceRoot.deletingLastPathComponent().appendingPathComponent("host-ts-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let clock = TestClock()
        let host = try HostLogic(options: .init(
            publishDirectory: directory.path,
            info: { .init(hostID: "h_1", hostName: "Mac", fqDN: "rd-mac-1.example.ts.net", appVersion: "0.2.0") },
            baseURL: { "https://rd-mac-1.example.ts.net" },
            now: { clock.now() },
            direct: { .init(id: "0123456789abcdef", port: 49152, spki: "c3BraQ==") },
            events: { _ in },
            selfLoginName: { Self.login },
            officialTailscaleHost: { "mac.example.ts.net:53443" }
        ))
        defer { host.close() }

        let paired = DeviceEntry(id: "d_1", name: "내 iPhone", nodeStableId: "n_phone", nodeName: "rd-phone-1",
                                 loginName: Self.login, pairedAt: clock.now())
        try host.setDevices([paired])
        let peer = HostPeer(stableID: "n_phone", nodeName: "rd-phone-1", loginName: Self.login)

        // /v1/info가 tailscaleHost를 알린다.
        let infoResp = await host.handle(HostRequest(method: "GET", target: "/v1/info", headers: [], body: nil, contentLength: 0, origin: .tailnet(peer)))
        let info: InfoResponse = try decode(infoResp)
        #expect(info.tailscaleHost == "mac.example.ts.net:53443")

        // 기기 토큰 등록
        let enrollResp = await host.handle(HostRequest(method: "POST", target: "/v1/direct/enroll", headers: [], body: nil, contentLength: 0, origin: .tailnet(peer)))
        let enrollment: DirectEnrollment = try decode(enrollResp)
        let deviceAuth = auth(enrollment)

        let officialOrigin = HostOrigin.officialTailscale(remoteIP: "127.0.0.1", publicOrigin: Self.publicOrigin, loginName: Self.login)
        let wrongUserOrigin = HostOrigin.officialTailscale(remoteIP: "127.0.0.1", publicOrigin: Self.publicOrigin, loginName: "other@example.com")

        // 같은 Tailscale 계정 헤더가 있으면 기기 토큰 없이도 /v1/builds에 접근한다.
        let sameAccountNoAuth = await host.handle(HostRequest(method: "GET", target: "/v1/builds", headers: [], body: nil, contentLength: 0, origin: officialOrigin))
        #expect(sameAccountNoAuth.status == 200)

        // 다른 계정이나 로그인 이름 없는 요청은 토큰 없이 403 not_paired
        let wrongNoAuth = await host.handle(HostRequest(method: "GET", target: "/v1/builds", headers: [], body: nil, contentLength: 0, origin: wrongUserOrigin))
        #expect(try wrongNoAuth.status == 403 && errorCode(wrongNoAuth) == "not_paired")
        let anonOrigin = HostOrigin.officialTailscale(remoteIP: "127.0.0.1", publicOrigin: Self.publicOrigin, loginName: "")
        let anonNoAuth = await host.handle(HostRequest(method: "GET", target: "/v1/builds", headers: [], body: nil, contentLength: 0, origin: anonOrigin))
        #expect(try anonNoAuth.status == 403 && errorCode(anonNoAuth) == "not_paired")

        // 페어링·등록·설치 웹 페이지는 공식 Tailscale 프록시에서 열지 않는다.
        let rootPage = await host.handle(HostRequest(method: "GET", target: "/", headers: [("authorization", deviceAuth)], body: nil, contentLength: 0, origin: officialOrigin))
        #expect(rootPage.status == 404)
        let enrollDenied = await host.handle(HostRequest(method: "POST", target: "/v1/direct/enroll", headers: [("authorization", deviceAuth)], body: nil, contentLength: 0, origin: officialOrigin))
        #expect(enrollDenied.status == 404)

        // 빌드 게시 후 공식 Tailscale로 세션 생성
        let ipaURL = directory.appendingPathComponent("app.ipa")
        let ipaData = Data("0123456789abcdef".utf8)
        try ipaData.write(to: ipaURL)
        let buildID = try host.publish(PublishRequest(
            build: BuildDescriptor(
                id: "", bundleId: "com.oozoofrog.app.RemoteDebugPhone", displayName: "RemoteDebug",
                version: "0.2.0", buildNumber: "93", minOS: "26.0", debug: true,
                configuration: "Debug", configurationEvidence: .path,
                signing: .init(teamId: "T", profileName: "P", profileExpires: clock.now().addingTimeInterval(3600),
                               provisionedDeviceCount: 1, getTaskAllow: true),
                ipa: .init(size: Int64(ipaData.count), sha256: digest(ipaData)),
                publishedAt: clock.now()
            ),
            ipaPath: ipaURL.path
        ))

        let createResp = await host.handle(HostRequest(
            method: "POST",
            target: "/v1/builds/\(buildID)/sessions",
            headers: [("authorization", deviceAuth)],
            body: nil, contentLength: 0,
            origin: officialOrigin
        ))
        #expect(createResp.status == 201)
        let session: SessionResponse = try decode(createResp)
        #expect(session.manifestUrl.absoluteString.hasPrefix("\(Self.publicOrigin)/i/"))

        let manifestPath = session.manifestUrl.path
        let ipaPath = manifestPath.replacingOccurrences(of: "/manifest.plist", with: "/app.ipa")

        // 다른 Tailscale 계정 헤더가 오면 세션 토큰이 맞아도 거절한다.
        let wrongManifest = await host.handle(HostRequest(method: "GET", target: manifestPath, headers: [], body: nil, contentLength: 0, origin: wrongUserOrigin))
        #expect(try wrongManifest.status == 403 && errorCode(wrongManifest) == "token_invalid")

        // 같은 계정 헤더면 Authorization 없이(iOS appstored와 동일) 매니페스트와 IPA를 받는다.
        let manifestResp = await host.handle(HostRequest(method: "GET", target: manifestPath, headers: [], body: nil, contentLength: 0, origin: officialOrigin))
        #expect(manifestResp.status == 200)
        #expect(try String(decoding: responseData(manifestResp), as: UTF8.self).contains("\(Self.publicOrigin)\(ipaPath)"))

        let ipaResp = await host.handle(HostRequest(method: "GET", target: ipaPath, headers: [], body: nil, contentLength: 0, origin: officialOrigin))
        #expect(ipaResp.status == 200)
        #expect(try responseData(ipaResp) == ipaData)
        ipaResp.onFinished?(UInt64(ipaData.count), true)

        // /update/는 같은 계정 로그인 이름이면 공식 Tailscale 주소로 매니페스트를 생성한다.
        let updateManifest = await host.handle(HostRequest(method: "GET", target: "/update/manifest.plist", headers: [], body: nil, contentLength: 0, origin: officialOrigin))
        #expect(updateManifest.status == 200)
        #expect(try String(decoding: responseData(updateManifest), as: UTF8.self).contains("\(Self.publicOrigin)/update/RemoteDebug.ipa"))

        let deniedUpdate = await host.handle(HostRequest(method: "GET", target: "/update/", headers: [], body: nil, contentLength: 0, origin: wrongUserOrigin))
        #expect(try deniedUpdate.status == 403 && errorCode(deniedUpdate) == "account_mismatch")
    }

    @Test("공식 Tailscale로 만든 같은 계정 세션은 새 기기 합류와 내장 Swiftail 경로 전환 뒤에도 조회된다")
    func 같은계정세션경로전환및기기합류() async throws {
        let directory = HostLogic.resourceRoot.deletingLastPathComponent().appendingPathComponent("host-ts-session-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let clock = TestClock()
        let host = try HostLogic(options: .init(
            publishDirectory: directory.path,
            info: { .init(hostID: "h_1", hostName: "Mac", fqDN: "rd-mac-1.example.ts.net", appVersion: "0.2.0") },
            baseURL: { "https://rd-mac-1.example.ts.net" },
            now: { clock.now() },
            direct: { .init(id: "0123456789abcdef", port: 49152, spki: "c3BraQ==") },
            events: { _ in },
            selfLoginName: { Self.login },
            officialTailscaleHost: { "mac.example.ts.net:53443" }
        ))
        defer { host.close() }

        let ipad = DeviceEntry(id: "d_ipad", name: "iPad", nodeStableId: "n_ipad", nodeName: "rd-ipad-1",
                               loginName: Self.login, pairedAt: clock.now())
        let guest = DeviceEntry(id: "d_guest", name: "Guest", nodeStableId: "n_guest", nodeName: "rd-guest-1",
                                loginName: "guest@example.com", pairedAt: clock.now().addingTimeInterval(5))
        try host.setDevices([ipad, guest])

        let ipaURL = directory.appendingPathComponent("app.ipa")
        let ipaData = Data("0123456789abcdef".utf8)
        try ipaData.write(to: ipaURL)
        let buildID = try host.publish(PublishRequest(
            build: BuildDescriptor(
                id: "", bundleId: "com.oozoofrog.app.RemoteDebugPhone", displayName: "RemoteDebug",
                version: "0.2.0", buildNumber: "97", minOS: "26.0", debug: true,
                configuration: "Debug", configurationEvidence: .path,
                signing: .init(teamId: "T", profileName: "P", profileExpires: clock.now().addingTimeInterval(3600),
                               provisionedDeviceCount: 1, getTaskAllow: true),
                ipa: .init(size: Int64(ipaData.count), sha256: digest(ipaData)),
                publishedAt: clock.now()
            ),
            ipaPath: ipaURL.path
        ))

        let officialOrigin = HostOrigin.officialTailscale(remoteIP: "127.0.0.1", publicOrigin: Self.publicOrigin, loginName: Self.login)
        let createResp = await host.handle(HostRequest(
            method: "POST",
            target: "/v1/builds/\(buildID)/sessions",
            headers: [],
            body: nil, contentLength: 0,
            origin: officialOrigin
        ))
        #expect(createResp.status == 201)
        let session: SessionResponse = try decode(createResp)

        // 같은 계정의 iPhone이 내장 Swiftail로 처음 합류하면서 진행 상태를 조회해도 성공한다.
        clock.advance(60)
        let phonePeer = HostPeer(stableID: "n_phone", nodeName: "rd-phone-1", loginName: Self.login)
        let tailnetStatusResp = await host.handle(HostRequest(
            method: "GET",
            target: "/v1/sessions/\(session.sessionId)",
            headers: [],
            body: nil, contentLength: 0,
            origin: .tailnet(phonePeer)
        ))
        #expect(tailnetStatusResp.status == 200)
        let tailnetStatus: SessionStatus = try decode(tailnetStatusResp)
        #expect(tailnetStatus.sessionId == session.sessionId)

        // 새 기기(n_phone)가 합류한 뒤에도 공식 Tailscale 경로(:53443)에서 세션 조회가 계속 성공한다.
        let officialStatusResp = await host.handle(HostRequest(
            method: "GET",
            target: "/v1/sessions/\(session.sessionId)",
            headers: [],
            body: nil, contentLength: 0,
            origin: officialOrigin
        ))
        #expect(officialStatusResp.status == 200)

        // 다른 계정의 페어링된 기기는 이 세션을 조회할 수 없다.
        let guestPeer = HostPeer(stableID: "n_guest", nodeName: "rd-guest-1", loginName: "guest@example.com")
        let guestResp = await host.handle(HostRequest(
            method: "GET",
            target: "/v1/sessions/\(session.sessionId)",
            headers: [],
            body: nil, contentLength: 0,
            origin: .tailnet(guestPeer)
        ))
        #expect(try guestResp.status == 403 && errorCode(guestResp) == "token_invalid")

        // 막은 노드는 같은 계정이어도 세션을 조회할 수 없다.
        host.setAccountJoin(AccountJoinPolicy(enabled: true, blockedNodes: ["n_phone"]))
        let blockedResp = await host.handle(HostRequest(
            method: "GET",
            target: "/v1/sessions/\(session.sessionId)",
            headers: [],
            body: nil, contentLength: 0,
            origin: .tailnet(phonePeer)
        ))
        #expect(try blockedResp.status == 403 && errorCode(blockedResp) == "token_invalid")
    }
}
