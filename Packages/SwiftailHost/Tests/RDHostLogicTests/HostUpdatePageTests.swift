import Foundation
import RDModels
import Testing
@testable import RDHostLogic

/// docs/protocol-addenda.md I.4: 내장 Swiftail 노드의 업데이트 페이지(`/update/`).
@Suite("내장 Swiftail 업데이트 페이지")
struct HostUpdatePageTests {
    static let login = "user@example.com"
    static let sameAccountPeer = HostPeer(stableID: "n_eyepad_official", nodeName: "eyepad", loginName: login)
    static let samplePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01])

    func publishPhoneBuild(_ fixture: HostFixture, content: String = "0123456789abcdef",
                           bundleID: String = "com.oozoofrog.app.RemoteDebugPhone",
                           title: String = "Remote <Debug>", version: String = "0.2.0",
                           buildNumber: String = "92", icon: Data? = samplePNG) throws -> String {
        var request = try fixture.writeBuild(content, bundleID: bundleID)
        request.build.displayName = title
        request.build.version = version
        request.build.buildNumber = buildNumber
        request.build.minOS = "18.0"
        request.build.icon = icon
        return try fixture.host.publish(request)
    }

    @Test("같은 Tailscale 계정의 미페어링 기기가 accountJoin이 꺼져 있어도 /update/로 설치할 수 있다")
    func 같은계정미페어링설치() async throws {
        let fixture = try HostFixture(paired: false, selfLogin: Self.login)
        fixture.host.setAccountJoin(.off)
        #expect(!fixture.host.accountJoin().enabled)
        _ = try publishPhoneBuild(fixture)

        // /update → 301 /update/
        let redirect = await fixture.request("GET", "/update", origin: .tailnet(Self.sameAccountPeer))
        #expect(redirect.status == 301)
        #expect(header(redirect, "Location") == "/update/")
        #expect(header(redirect, "Cache-Control") == "no-store")

        // /update/ 및 /update/index.html
        for path in ["/update/", "/update/index.html"] {
            let page = await fixture.request("GET", path, origin: .tailnet(Self.sameAccountPeer))
            #expect(page.status == 200, "\(path)")
            #expect(header(page, "Content-Type") == "text/html; charset=utf-8")
            #expect(header(page, "X-Frame-Options") == "DENY")
            #expect(header(page, "Cache-Control") == "no-store")
            #expect(header(page, "Content-Security-Policy")?.hasPrefix("default-src 'none'") == true)
            let html = try String(decoding: responseData(page), as: UTF8.self)
            #expect(html.contains("Remote &lt;Debug&gt;"))
            #expect(html.contains("0.2.0 (92) · iOS 18.0 이상"))
            #expect(html.contains(#"<img src="icon.png" alt="">"#))
            #expect(html.contains("itms-services://?action=download-manifest&amp;url=https%3A%2F%2Frd-mac-1.example.ts.net%2Fupdate%2Fmanifest.plist"))
        }

        // /update/manifest.plist
        let manifest = await fixture.request("GET", "/update/manifest.plist", origin: .tailnet(Self.sameAccountPeer))
        #expect(manifest.status == 200)
        #expect(header(manifest, "Content-Type") == "application/xml")
        let xml = try String(decoding: responseData(manifest), as: UTF8.self)
        #expect(xml.contains("<string>https://rd-mac-1.example.ts.net/update/RemoteDebug.ipa</string>"))
        #expect(xml.contains("<string>com.oozoofrog.app.RemoteDebugPhone</string>"))
        #expect(xml.contains("<string>Remote &lt;Debug&gt;</string>"))

        // /update/RemoteDebug.ipa: 전체·HEAD·Range·416
        let full = await fixture.request("GET", "/update/RemoteDebug.ipa", origin: .tailnet(Self.sameAccountPeer))
        #expect(full.status == 200)
        #expect(header(full, "Accept-Ranges") == "bytes")
        #expect(try String(decoding: responseData(full), as: UTF8.self) == "0123456789abcdef")
        full.onFinished?(16, true)

        let head = await fixture.request("HEAD", "/update/RemoteDebug.ipa", origin: .tailnet(Self.sameAccountPeer))
        #expect(head.status == 200)
        head.onFinished?(0, true)

        let partial = await fixture.request("GET", "/update/RemoteDebug.ipa",
                                            headers: [("range", "bytes=4-7")],
                                            origin: .tailnet(Self.sameAccountPeer))
        #expect(partial.status == 206)
        #expect(header(partial, "Content-Range") == "bytes 4-7/16")
        #expect(try String(decoding: responseData(partial), as: UTF8.self) == "4567")
        partial.onFinished?(4, true)

        let badRange = await fixture.request("GET", "/update/RemoteDebug.ipa",
                                             headers: [("range", "bytes=999-1000")],
                                             origin: .tailnet(Self.sameAccountPeer))
        #expect(badRange.status == 416)

        // /update/icon.png
        let icon = await fixture.request("GET", "/update/icon.png", origin: .tailnet(Self.sameAccountPeer))
        #expect(icon.status == 200)
        #expect(header(icon, "Content-Type") == "image/png")
        #expect(try responseData(icon) == Self.samplePNG)

        // 허용 목록에 자동 추가하지 않는다(업데이트 페이지 접근은 /v1/* 권한과 분리된다).
        #expect(fixture.host.counts().devices == 0)
        let api = await fixture.request("GET", "/v1/builds", origin: .tailnet(Self.sameAccountPeer))
        #expect(try api.status == 403 && errorCode(api) == "not_paired")
    }

    @Test("로그인 이름 대소문자를 가리지 않고, 페어링·묶인 기기도 허용한다")
    func 대소문자와페어링기기() async throws {
        let fixture = try HostFixture(paired: false, selfLogin: "User@Example.com")
        _ = try publishPhoneBuild(fixture)

        // 대소문자 무시 같은 계정
        let upper = await fixture.request("GET", "/update/", origin: .tailnet(Self.sameAccountPeer))
        #expect(upper.status == 200)

        // 태그 노드로 페어링한 기기 + 묶인 노드
        var pairedDevice = fixture.device(id: "d_tagged", stableID: "n_tagged_phone")
        pairedDevice.loginName = "tagged-devices"
        pairedDevice.linkedNodes = [LinkedNode(nodeStableId: "n_linked_updater", nodeName: "rd-update-1", loginName: "tagged-devices", linkedAt: fixture.clock.now())]
        try fixture.host.setDevices([pairedDevice])

        let taggedPeer = HostPeer(stableID: "n_tagged_phone", nodeName: "rd-phone-tag", loginName: "tagged-devices")
        #expect(await fixture.request("GET", "/update/", origin: .tailnet(taggedPeer)).status == 200)

        let linkedPeer = HostPeer(stableID: "n_linked_updater", nodeName: "rd-update-1", loginName: "tagged-devices")
        #expect(await fixture.request("GET", "/update/manifest.plist", origin: .tailnet(linkedPeer)).status == 200)
    }

    @Test("다른 계정, 태그 노드, 계정 미상은 모든 /update 경로에서 403으로 거절한다", arguments: [
        ("other@example.com", login), ("", login), ("tagged-devices", login),
        (login, ""), (login, "tagged-devices"), ("tagged-devices", "tagged-devices"),
    ])
    func 미허용계정거절(peerLogin: String, hostLogin: String) async throws {
        let fixture = try HostFixture(paired: false, selfLogin: hostLogin)
        _ = try publishPhoneBuild(fixture)
        let stranger = HostPeer(stableID: "n_stranger", nodeName: "other-ipad", loginName: peerLogin)

        for path in ["/update", "/update/", "/update/index.html", "/update/manifest.plist", "/update/RemoteDebug.ipa", "/update/icon.png"] {
            let response = await fixture.request("GET", path, origin: .tailnet(stranger))
            #expect(try response.status == 403 && errorCode(response) == "account_mismatch", "\(path)")
            #expect(header(response, "Cache-Control") == "no-store")
        }
        #expect(fixture.drain().contains { if case .denied(let e) = $0 { return e.reason == "account_mismatch" }; return false })
    }

    @Test("직접 연결, 경로 이탈, 허용되지 않은 메서드를 거절한다")
    func 직접연결경로이탈메서드() async throws {
        let fixture = try HostFixture(paired: true, direct: true, selfLogin: Self.login)
        _ = try publishPhoneBuild(fixture)

        // 직접 연결(.direct)에서는 /update/를 열지 않는다.
        let enrollment = try await fixture.enroll()
        let direct = await fixture.request("GET", "/update/",
                                           headers: [("authorization", auth(enrollment))],
                                           origin: .direct(remoteIP: "192.168.0.9", interface: nil))
        #expect(direct.status == 404)

        // 경로 이탈(/update/../v1/info)은 업데이트 페이지가 아니라 일반 API 인증으로 간다.
        let traversal = await fixture.request("GET", "/update/../v1/info", origin: .tailnet(Self.sameAccountPeer))
        #expect(traversal.status == 301 || traversal.status == 403)
        if traversal.status == 301 {
            #expect(header(traversal, "Location") == "/v1/info")
        }

        // 허용된 상대의 POST는 405, 허용되지 않은 상대의 POST는 403
        let postAllowed = await fixture.request("POST", "/update/", origin: .tailnet(Self.sameAccountPeer))
        #expect(try postAllowed.status == 405 && errorCode(postAllowed) == "method_not_allowed")
        #expect(header(postAllowed, "Allow") == "GET, HEAD")

        let stranger = HostPeer(stableID: "n_stranger", nodeName: "other", loginName: "other@example.com")
        let postDenied = await fixture.request("POST", "/update/", origin: .tailnet(stranger))
        #expect(try postDenied.status == 403 && errorCode(postDenied) == "account_mismatch")
    }

    @Test("가장 최근 RemoteDebugPhone 빌드만 고르고, 빌드·아이콘 없음과 파일 변경을 처리한다")
    func 빌드선택과빈상태() async throws {
        let fixture = try HostFixture(paired: false, selfLogin: Self.login)

        // 빌드가 없을 때
        let emptyPage = await fixture.request("GET", "/update/", origin: .tailnet(Self.sameAccountPeer))
        #expect(emptyPage.status == 200)
        #expect(try String(decoding: responseData(emptyPage), as: UTF8.self).contains("게시된 RemoteDebug iPhone 빌드가 없습니다"))
        #expect(await fixture.request("GET", "/update/manifest.plist", origin: .tailnet(Self.sameAccountPeer)).status == 404)
        #expect(await fixture.request("GET", "/update/RemoteDebug.ipa", origin: .tailnet(Self.sameAccountPeer)).status == 404)
        #expect(await fixture.request("GET", "/update/icon.png", origin: .tailnet(Self.sameAccountPeer)).status == 404)

        // 이전 빌드 + 다른 앱 + 커스텀 접두사 최신 RemoteDebugPhone(아이콘 없음)
        _ = try publishPhoneBuild(fixture, content: "old-phone", buildNumber: "90")
        fixture.clock.advance(60)
        _ = try fixture.host.publish(try fixture.writeBuild("other-app", bundleID: "com.example.other"))
        fixture.clock.advance(60)
        let latestID = try publishPhoneBuild(fixture, content: "new-phone-custom",
                                             bundleID: "dev.team.RemoteDebugPhone",
                                             title: "Custom RD", version: "0.2.1", buildNumber: "93", icon: nil)

        let page = await fixture.request("GET", "/update/", origin: .tailnet(Self.sameAccountPeer))
        let html = try String(decoding: responseData(page), as: UTF8.self)
        #expect(html.contains("0.2.1 (93)"))
        #expect(!html.contains(#"<img src="icon.png""#))
        #expect(await fixture.request("GET", "/update/icon.png", origin: .tailnet(Self.sameAccountPeer)).status == 404)

        let ipa = await fixture.request("GET", "/update/RemoteDebug.ipa", origin: .tailnet(Self.sameAccountPeer))
        #expect(try String(decoding: responseData(ipa), as: UTF8.self) == "new-phone-custom")
        ipa.onFinished?(16, true)

        // 디스크의 스냅샷 파일이 바뀌면 410
        let snapshotPath = fixture.host.locked { fixture.host.builds[latestID]?.file.path }
        let path = try #require(snapshotPath)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        try Data("tampered-different-size".utf8).write(to: URL(fileURLWithPath: path))
        let changed = await fixture.request("GET", "/update/RemoteDebug.ipa", origin: .tailnet(Self.sameAccountPeer))
        #expect(changed.status == 410)
    }

    @Test("/v1/info의 updatePage는 공식 Tailscale 경로가 없을 때 내장 Swiftail 주소를 돌려준다")
    func info업데이트페이지대체() async throws {
        let fixture = try HostFixture(paired: true, selfLogin: Self.login)

        // RemoteDebugPhone 빌드가 없으면 nil
        let before: InfoResponse = try decode(await fixture.request("/v1/info"))
        #expect(before.updatePage == nil)

        // 게시하면 https://<fqdn>/update/ 자동 반환
        _ = try publishPhoneBuild(fixture)
        let after: InfoResponse = try decode(await fixture.request("/v1/info"))
        #expect(after.updatePage == "https://rd-mac-1.example.ts.net/update/")

        // 공식 Tailscale updatePageURL이 설정되어 있으면 그 값을 우선한다.
        let directory = HostLogic.resourceRoot.deletingLastPathComponent().appendingPathComponent("host-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let officialURL = "https://mac.example.ts.net/remotedebug-update-0123456789abcdef/"
        let officialHost = try HostLogic(options: .init(
            publishDirectory: directory.path,
            info: { .init(hostID: "h_1", hostName: "Mac", fqDN: "rd-mac-1.example.ts.net", appVersion: "1.0") },
            baseURL: { "https://rd-mac-1.example.ts.net" },
            events: { _ in },
            updatePageURL: { officialURL },
            selfLoginName: { Self.login }
        ))
        defer { officialHost.close() }
        try officialHost.setDevices([fixture.device()])
        let response = await officialHost.handle(HostRequest(method: "GET", target: "/v1/info", headers: [], body: nil, contentLength: 0, origin: .tailnet(HostFixture.peer)))
        let officialInfo: InfoResponse = try decode(response)
        #expect(officialInfo.updatePage == officialURL)
    }
}
