import Foundation
import Synchronization
import Testing
@testable import MacHostKit

private final class FakeOfficialTailscaleServer: OfficialTailscaleHostServing, UpdatePageServing {
    let configs = Mutex<[OfficialTailscaleHostConfig]>([])
    func apply(_ config: OfficialTailscaleHostConfig) async throws -> String {
        configs.withLock { $0.append(config) }
        return config.listen.hasSuffix(":0") ? "127.0.0.1:53999" : config.listen
    }
    var last: OfficialTailscaleHostConfig? { configs.withLock { $0.last } }
    let pageConfigs = Mutex<[UpdatePageConfig]>([])
    func apply(_ config: UpdatePageConfig) async throws -> String {
        pageConfigs.withLock { $0.append(config) }
        return config.listen.hasSuffix(":0") ? "127.0.0.1:50123" : config.listen
    }
}

private final class FakeOfficialTailscaleCLI: TailscaleControlling {
    struct State {
        var installed = true
        var backend = "Running"
        var routes: [Int: String] = [:]
        var pagePath: String?
        var status: (Int32, String)?
        var serveStatus: (Int32, String)?
    }
    let state = Mutex(State())

    func run(_ arguments: [String]) async -> (status: Int32, output: String)? {
        state.withLock { s in
            guard s.installed else { return nil }
            switch Array(arguments.prefix(2)) {
            case ["status", "--json"]:
                if let status = s.status { return status }
                return (0, #"{"BackendState":"\#(s.backend)","Self":{"DNSName":"mac.example.ts.net."}}"#)
            case ["serve", "status"]:
                if let status = s.serveStatus { return status }
                let entries = s.routes.map { port, proxy in
                    let path = port == 443 ? s.pagePath ?? "/" : "/"
                    return #""mac.example.ts.net:\#(port)":{"Handlers":{"\#(path)":{"Proxy":"\#(proxy)"}}}"#
                }.joined(separator: ",")
                return (0, #"{"Web":{\#(entries)}}"#)
            default:
                if let index = arguments.firstIndex(of: "--set-path") {
                    s.pagePath = arguments[index + 1]
                    s.routes[443] = arguments.last == "off" ? nil : arguments.last
                    return (0, "")
                }
                guard arguments.first == "serve",
                      let flag = arguments.first(where: { $0.hasPrefix("--https=") }),
                      let port = Int(flag.dropFirst("--https=".count)),
                      let target = arguments.last else { return (1, "bad") }
                if target == "off" { s.routes[port] = nil } else { s.routes[port] = target }
                return (0, "")
            }
        }
    }
}

@MainActor
@Suite struct OfficialTailscaleHostTests {
    enum Removal: CaseIterable {
        case stopped, emptyDNS, noProxy, missingCLI
    }

    @Test(arguments: Removal.allCases)
    func bothMonitorsKeepRoutesUntilRemovalIsConfirmed(_ removal: Removal) async throws {
        let dir = try TempDir()
        let server = FakeOfficialTailscaleServer()
        let cli = FakeOfficialTailscaleCLI()
        let host = OfficialTailscaleHostModel(root: dir.url, server: server, cli: cli)
        let page = UpdatePageModel(root: dir.url, server: server, cli: cli)
        await host.start()
        await page.start()
        let build = LibraryBuild(descriptor: sampleDescriptor(bundleId: page.phoneBundleID), sourcePath: "/x")
        await page.sync(builds: [build]) { _ in dir.path("phone.ipa") }
        await host.enable()
        await page.enable()
        let publicHost = "mac.example.ts.net:53443"
        let publicURL = "https://mac.example.ts.net\(try #require(page.routePath))/"
        try #require(host.publicHost == publicHost && host.isRouted)
        try #require(page.pageURL?.absoluteString == publicURL && page.isRouted)
        server.configs.withLock { $0.removeAll() }
        server.pageConfigs.withLock { $0.removeAll() }

        let failures: [(Int32, String)] = [(TailscaleCLI.timedOutStatus, ""), (1, "{}"), (0, "{"), (0, "[]")]
        for failure in failures {
            for serve in [false, true] {
                cli.state.withLock {
                    $0.status = serve ? nil : failure
                    $0.serveStatus = serve ? failure : nil
                }
                await host.refresh()
                await page.refresh()
                #expect(host.tailscale == .connected(dnsName: "mac.example.ts.net"))
                #expect(page.tailscale == host.tailscale)
                #expect(host.isRouted && host.publicHost == publicHost)
                #expect(page.isRouted && page.pageURL?.absoluteString == publicURL)
            }
        }
        #expect(server.configs.withLock { $0.allSatisfy { $0.publicHost == publicHost } })
        #expect(server.pageConfigs.withLock { $0.allSatisfy { $0.publicURL == publicURL } })

        cli.state.withLock {
            $0.serveStatus = nil
            switch removal {
            case .stopped: $0.backend = "Stopped"
            case .emptyDNS: $0.status = (0, #"{"BackendState":"Running","Self":{"DNSName":""}}"#)
            case .noProxy: $0.serveStatus = (0, "{}")
            case .missingCLI: $0.installed = false
            }
        }
        await host.refresh()
        await page.refresh()
        #expect(!host.isRouted && host.publicHost == nil)
        #expect(!page.isRouted && page.pageURL == nil)
        #expect(server.last?.publicHost == "")
        #expect(server.pageConfigs.withLock { $0.last?.publicURL } == "")
    }

    @Test func bothMonitorsReportTimeoutWithoutARoute() async throws {
        let dir = try TempDir()
        let server = FakeOfficialTailscaleServer()
        let cli = FakeOfficialTailscaleCLI()
        cli.state.withLock { $0.status = (TailscaleCLI.timedOutStatus, "") }
        let host = OfficialTailscaleHostModel(root: dir.url, server: server, cli: cli)
        let page = UpdatePageModel(root: dir.url, server: server, cli: cli)
        await host.start()
        await page.start()
        #expect(host.tailscale == .notConnected("응답 시간 초과"))
        #expect(page.tailscale == .notConnected("응답 시간 초과"))
        #expect(!host.isRouted && !page.isRouted)
    }

    @Test func enablesPersistsAndDisablesDedicatedHTTPSRoute() async throws {
        let dir = try TempDir("official-ts-host")
        let server = FakeOfficialTailscaleServer()
        let cli = FakeOfficialTailscaleCLI()
        let model = OfficialTailscaleHostModel(root: dir.url, server: server, cli: cli)

        await model.start()
        #expect(model.tailscale == .connected(dnsName: "mac.example.ts.net"))
        #expect(!model.isRouted)
        #expect(model.publicHost == nil)
        #expect(model.localAddress == "127.0.0.1:53999")

        await model.enable()
        #expect(model.isRouted)
        #expect(model.publicHost == "mac.example.ts.net:\(OfficialTailscaleHostModel.defaultHTTPSPort)")
        #expect(server.last?.publicHost == "mac.example.ts.net:\(OfficialTailscaleHostModel.defaultHTTPSPort)")

        let reopened = OfficialTailscaleHostModel(root: dir.url, server: server, cli: cli)
        await reopened.start()
        #expect(reopened.isRouted)
        #expect(reopened.localAddress == "127.0.0.1:53999")
        #expect(reopened.publicHost == "mac.example.ts.net:\(OfficialTailscaleHostModel.defaultHTTPSPort)")

        await model.disable()
        #expect(!model.isRouted)
        #expect(model.publicHost == nil)
    }
}
