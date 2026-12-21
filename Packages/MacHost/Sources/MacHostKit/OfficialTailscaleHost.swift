import Foundation
import Observation
import RDModels

/// Mac 공식 Tailscale 직접 전송 프록시 설정.
public struct OfficialTailscaleHostConfig: Codable, Sendable, Hashable {
    public var listen: String
    public var publicHost: String

    public init(listen: String, publicHost: String) {
        self.listen = listen
        self.publicHost = publicHost
    }
}

/// 루프백 공식 Tailscale 직접 전송 서버. 실제 구현은 MacHostCore의 `SwiftailOfficialTailscaleHost`다.
public protocol OfficialTailscaleHostServing: Sendable {
    func apply(_ config: OfficialTailscaleHostConfig) async throws -> String
}

/// Mac의 공식 Tailscale(`tailscale serve --https=53443`)으로 `/v1/*` API·스트리밍·설치를 직접 내주는 모델.
///
/// iPhone과 Mac이 모두 공식 Tailscale 망에 붙어 있을 때 내장 Swiftail 대신 Go `tailscaled` 커널/WireGuard 경로로 전송한다.
@MainActor
@Observable
public final class OfficialTailscaleHostModel {
    public static let defaultHTTPSPort = 53_443

    struct Settings: Codable, Sendable {
        var port: Int
        var httpsPort: Int
    }

    public private(set) var tailscale: UpdatePageModel.TailscaleState = .checking
    public private(set) var isRouted = false
    /// iPhone에 알릴 `<MagicDNS>:<포트>`(예: `mac.tailnet.ts.net:53443`). 경로가 열려 있을 때만 값이 있다.
    public private(set) var publicHost: String?
    public private(set) var isWorking = false
    public var lastError: String?

    @ObservationIgnored private let server: any OfficialTailscaleHostServing
    @ObservationIgnored private let cli: any TailscaleControlling
    @ObservationIgnored private let file: JSONFile<Settings>
    @ObservationIgnored private var settings: Settings?
    @ObservationIgnored private var monitor: Task<Void, Never>?

    public init(
        root: URL,
        server: any OfficialTailscaleHostServing,
        cli: any TailscaleControlling = TailscaleCLI()
    ) {
        self.server = server
        self.cli = cli
        self.file = JSONFile(url: root.appendingPathComponent("official-tailscale-host.json"))
    }

    public var httpsPort: Int { settings?.httpsPort ?? Self.defaultHTTPSPort }
    public var localAddress: String? { settings.map { "127.0.0.1:\($0.port)" } }

    public func start() async {
        if settings == nil {
            settings = (try? file.load()) ?? Settings(port: 0, httpsPort: Self.defaultHTTPSPort)
        }
        await apply()
        await refresh()
    }

    public func startMonitoring(every interval: Duration = .seconds(60)) {
        guard monitor == nil else { return }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                await self.refresh()
            }
        }
    }

    public func refresh() async {
        guard let status = await cli.run(["status", "--json"]) else {
            tailscale = .missing
            isRouted = false
            return await apply()
        }
        let json = (try? JSONSerialization.jsonObject(with: Data(status.output.utf8))) as? [String: Any]
        let state = json?["BackendState"] as? String ?? ""
        let dns = ((json?["Self"] as? [String: Any])?["DNSName"] as? String ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard state == "Running", !dns.isEmpty else {
            tailscale = .notConnected(state.isEmpty ? String(localized: "응답 없음") : state)
            isRouted = false
            return await apply()
        }
        tailscale = .connected(dnsName: dns)
        isRouted = await currentProxy(dns: dns) == localProxy
        await apply()
    }

    /// `tailscale serve --bg --yes --https=<포트> http://127.0.0.1:<로컬포트>`를 연다.
    public func enable() async {
        if settings == nil {
            settings = (try? file.load()) ?? Settings(port: 0, httpsPort: Self.defaultHTTPSPort)
            await apply()
        }
        guard let proxy = localProxy else { return }
        await runChange(["serve", "--bg", "--yes", "--https=\(httpsPort)", proxy])
    }

    /// `tailscale serve --https=<포트> off`로 닫는다.
    public func disable() async {
        await runChange(["serve", "--https=\(httpsPort)", "off"])
    }

    private func runChange(_ arguments: [String]) async {
        isWorking = true
        defer { isWorking = false }
        lastError = nil
        guard let result = await cli.run(arguments) else {
            tailscale = .missing
            return
        }
        if result.status != 0 {
            lastError = String(localized: "공식 Tailscale 설정을 바꾸지 못했습니다: \(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        await refresh()
    }

    private var localProxy: String? {
        guard let port = settings?.port, port > 0 else { return nil }
        return "http://127.0.0.1:\(port)"
    }

    private func currentProxy(dns: String) async -> String? {
        guard let result = await cli.run(["serve", "status", "--json"]), result.status == 0,
              let json = (try? JSONSerialization.jsonObject(with: Data(result.output.utf8))) as? [String: Any],
              let web = json["Web"] as? [String: Any],
              let site = web["\(dns):\(httpsPort)"] as? [String: Any],
              let handlers = site["Handlers"] as? [String: Any],
              let handler = handlers["/"] as? [String: Any]
        else { return nil }
        return (handler["Proxy"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private func apply() async {
        guard var s = settings else { return }
        var host = ""
        if isRouted, case .connected(let dns) = tailscale { host = "\(dns):\(s.httpsPort)" }
        let config = OfficialTailscaleHostConfig(listen: "127.0.0.1:\(s.port)", publicHost: host)
        do {
            let addr = try await server.apply(config)
            if s.port == 0, let port = addr.split(separator: ":").last.flatMap({ Int($0) }) {
                s.port = port
                settings = s
                try? file.save(s)
            } else if (try? file.load()) == nil {
                try? file.save(s)
            }
        } catch {
            lastError = String(localized: "공식 Tailscale 직접 전송 서버를 열지 못했습니다: \(HostErrorText.message(for: error))")
        }
        publicHost = host.isEmpty ? nil : host
    }
}
