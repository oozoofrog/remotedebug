#if DEBUG
import PhoneClientKit
import RDModels
import SwiftUI

// 상태별 미리보기. 이 파일의 값은 미리보기 전용이며 실제 화면에는 나오지 않는다.

@MainActor
enum PreviewFixtures {
    static let host = PairedHost(
        hostId: "h_preview",
        hostName: "미리보기 Mac",
        fqdn: "preview-mac.example.ts.net",
        pairedAt: Date(timeIntervalSince1970: 1_790_000_000)
    )

    static func build(_ id: String, name: String, version: String, number: String, size: Int64, expires: Date = .now.addingTimeInterval(86_400 * 200)) -> BuildDescriptor {
        BuildDescriptor(
            id: id,
            bundleId: "com.example.preview.\(id)",
            displayName: name,
            version: version,
            buildNumber: number,
            minOS: "26.0",
            debug: true,
            configuration: "Debug",
            configurationEvidence: .path,
            signing: .init(teamId: "PREVIEW000", profileName: "Preview Development", profileExpires: expires, provisionedDeviceCount: 3, getTaskAllow: true),
            ipa: .init(size: size, sha256: String(repeating: "0", count: 64)),
            publishedAt: .now.addingTimeInterval(-3600)
        )
    }

    static let buildA: BuildDescriptor = {
        var noted = build("b_aaaa0001", name: "미리보기 앱 A", version: "1.4.0", number: "52", size: 48_300_000)
        noted.releaseNotes = "로그인 화면의 키보드 가림 고침\n- 목록 정렬 기준 추가\n- 설정 > 알림에서 확인"
        return noted
    }()
    static let buildB = build("b_bbbb0002", name: "미리보기 앱 B", version: "0.9.1", number: "7", size: 12_800_000)

    static let actions = PhoneActions(
        handleScanned: { _ in nil },
        cancelPairing: {},
        confirmPending: {},
        dismissPending: {},
        refresh: {},
        install: { _ in },
        clearInstall: { _ in },
        reopenInstaller: { _ in },
        cancelInstall: { _ in },
        connectTunnel: {},
        disconnectTunnel: {},
        restartTunnel: {},
        openLogin: { _ in },
        connectWithAuthKey: { _ in },
        clearError: {}
    )

    static let settings = SettingsViewState(
        host: host,
        nodeHostname: "rd-phone-0a1b2c3d",
        vpnStatusLabel: "연결됨",
        reply: TunnelStatusReply(
            phase: .running,
            status: CoreStatus(
                backendState: .running,
                hostname: "rd-phone-0a1b2c3d",
                fqdn: "rd-phone-0a1b2c3d.example.ts.net",
                tailscaleIPs: ["100.64.0.11", "fd7a:115c:a1e0::b"],
                tunnel: TunnelStatus(addresses: ["100.64.0.11/32"], routes: ["100.64.0.10/32", "100.100.100.100/32"], mtu: 1280, peerCount: 1)
            ),
            physFootprintMiB: 33.2
        ),
        disconnectMessage: nil,
        controlURL: "",
        appVersion: "0.1.0 (1)",
        installedAt: Date(timeIntervalSince1970: 1_790_000_600)
    )

    static let settingsActions = SettingsActions(forgetHost: {}, saveControlURL: { _ in true })

    static func paired(_ tunnel: TunnelState = .connected, builds: [BuildDescriptor] = [], installs: [String: InstallState] = [:]) -> PhoneViewState {
        PhoneViewState(
            phase: .paired,
            host: host,
            builds: builds,
            buildsLoadedAt: .now.addingTimeInterval(-120),
            installs: installs,
            tunnel: tunnel
        )
    }
}

@MainActor
private func screen(_ state: PhoneViewState) -> some View {
    PhoneScreen(
        state: state,
        actions: PreviewFixtures.actions,
        settings: PreviewFixtures.settings,
        settingsActions: PreviewFixtures.settingsActions
    )
}

#Preview("① 미페어링") {
    screen(PhoneViewState(tunnel: .off))
}

#Preview("①-1 미페어링 · 페어링이 VPN을 기다림") {
    var state = PhoneViewState(tunnel: .off)
    state.queuedPairingHost = "preview-mac.example.ts.net"
    state.needsTunnel = true
    return screen(state)
}

#Preview("①-2 미페어링 · 같은 계정의 Mac") {
    var state = PhoneViewState(tunnel: .connected)
    state.accountHosts = [
        AccountHost(fqdn: "rd-mac-ab12cd34.example-tailnet.ts.net", nodeName: "rd-mac-ab12cd34"),
        AccountHost(fqdn: "rd-mac-ef56ab78.example-tailnet.ts.net", nodeName: "rd-mac-ef56ab78")
    ]
    return screen(state)
}

#Preview("② 승인 대기") {
    var state = PhoneViewState(
        phase: .waitingApproval(deviceName: "iPhone"),
        pairingExpiresAt: .now.addingTimeInterval(112),
        tunnel: .connected
    )
    state.confirmationCode = "482915"
    return screen(state)
}

#Preview("②-1 Mac에 연결하는 중") {
    screen(PhoneViewState(phase: .requestingPairing, tunnel: .connected))
}

#Preview("③ VPN 꺼짐") {
    var state = PreviewFixtures.paired(.off)
    state.buildsLoadedAt = nil
    state.needsTunnel = true
    return screen(state)
}

#Preview("④ VPN 연결 중") {
    var state = PreviewFixtures.paired(.connecting)
    state.buildsLoadedAt = nil
    return screen(state)
}

#Preview("⑤ VPN 로그인 필요") {
    var state = PreviewFixtures.paired(.needsLogin(authURL: URL(string: "https://login.example.com/a/preview")))
    state.buildsLoadedAt = nil
    return screen(state)
}

#Preview("⑥ 연결됨 · 빌드 없음") {
    screen(PreviewFixtures.paired())
}

#Preview("⑦ 연결됨 · 빌드 2개") {
    screen(PreviewFixtures.paired(builds: [PreviewFixtures.buildA, PreviewFixtures.buildB]))
}

#Preview("⑦-1 새 RemoteDebug 빌드 있음") {
    var state = PreviewFixtures.paired(builds: [PreviewFixtures.buildA, PreviewFixtures.buildB])
    state.vpnPair = VPNPairState(owner: .thisApp, installed: InstalledApp(version: "0.2.0", buildNumber: "20"), hasNewerStoreBuild: true)
    return screen(state)
}

#Preview("⑦-2 RD 업데이트 설치 전 VPN 가져오는 중") {
    var state = PreviewFixtures.paired(builds: [PreviewFixtures.buildA])
    state.vpnPair = VPNPairState(owner: .pairedApp)
    state.installPreparations = [PreviewFixtures.buildA.id: .working("VPN을 이 앱으로 옮기는 중")]
    return screen(state)
}

#Preview("⑦-3 RD 업데이트가 VPN을 쓰는 중") {
    var state = PreviewFixtures.paired(builds: [PreviewFixtures.buildA, PreviewFixtures.buildB])
    state.vpnPair = VPNPairState(owner: .pairedApp, installed: InstalledApp(version: "0.2.0", buildNumber: "20"))
    return screen(state)
}

#Preview("⑦-4 VPN 꺼짐 · 필요할 때 자동으로 켬") {
    var state = PreviewFixtures.paired(.off, builds: [PreviewFixtures.buildA, PreviewFixtures.buildB])
    state.vpnAutoStartReady = true
    return screen(state)
}

#Preview("⑦-5 연결 상세") {
    var state = PreviewFixtures.paired(builds: [PreviewFixtures.buildA])
    state.vpnPair = VPNPairState(owner: .pairedApp, installed: InstalledApp(version: "0.2.0", buildNumber: "20"))
    return NavigationStack {
        ConnectionDetailView(state: state, actions: PreviewFixtures.actions, pairAnotherMac: {})
    }
}

#Preview("⑧ 설치 진행") {
    screen(PreviewFixtures.paired(
        builds: [PreviewFixtures.buildA, PreviewFixtures.buildB],
        installs: [
            PreviewFixtures.buildA.id: .transferring(bytesServed: 20_100_000, size: 48_300_000),
            PreviewFixtures.buildB.id: .waitingForInstaller,
        ]
    ))
}

#Preview("⑨ 설치 완료 · 개발자 모드 안내") {
    screen(PreviewFixtures.paired(
        builds: [PreviewFixtures.buildA],
        installs: [PreviewFixtures.buildA.id: .completed]
    ))
}

#Preview("⑩ 설치 실패 · 만료") {
    screen(PreviewFixtures.paired(
        builds: [PreviewFixtures.buildA, PreviewFixtures.buildB],
        installs: [
            PreviewFixtures.buildA.id: .failed(message: ClientModel.sessionFailedMessage),
            PreviewFixtures.buildB.id: .expired,
        ]
    ))
}

#Preview("⑪ 다른 Mac 교체 확인") {
    var state = PreviewFixtures.paired(builds: [PreviewFixtures.buildA])
    state.pendingPairing = PendingPairingPrompt(host: "other-mac.example.ts.net", fromLink: false)
    return screen(state)
}

#Preview("⑪-2 링크로 연 페어링 확인") {
    var state = PhoneViewState(tunnel: .off)
    state.pendingPairing = PendingPairingPrompt(host: "preview-mac.example.ts.net", fromLink: true)
    return screen(state)
}

#Preview("⑪-1 다른 tailnet에 로그인") {
    var state = PreviewFixtures.paired(builds: [PreviewFixtures.buildA])
    state.nodeFQDN = "rd-phone-0a1b2c3d.other-tailnet.ts.net"
    return screen(state)
}

#Preview("⑫ 오류") {
    var state = PreviewFixtures.paired(builds: [PreviewFixtures.buildA])
    state.lastError = HostAPIError(status: 0, code: HostAPIError.connectionFailedCode, message: "").userMessage
    state.refreshError = state.lastError
    state.refreshErrorCode = HostAPIError.connectionFailedCode
    return screen(state)
}

#Preview("VPN 사용할 수 없음(시뮬레이터)") {
    screen(PhoneViewState(tunnel: .failed(message: TunnelStateMapping.simulatorUnavailableMessage), tunnelAvailable: false))
}

#Preview("VPN 끄는 중") {
    screen(PreviewFixtures.paired(.disconnecting, builds: [PreviewFixtures.buildA]))
}

#Preview("VPN 켜짐 · tailnet 오류") {
    var state = PreviewFixtures.paired(.failed(message: TunnelStateMapping.backendErrorMessage(cause: "unable to reach the control server")), builds: [PreviewFixtures.buildA])
    state.tunnelActive = true
    return screen(state)
}

#Preview("VPN 끊김 · 다시 연결 제안") {
    var state = PreviewFixtures.paired(.failed(message: TunnelEngineMessages.tunDeviceClosed + " 앱에서 VPN을 다시 켜세요."), builds: [PreviewFixtures.buildA])
    state.needsTunnel = true
    return screen(state)
}

#Preview("설정") {
    SettingsView(state: PreviewFixtures.settings, actions: PreviewFixtures.settingsActions)
}
#endif
