import Foundation
import Synchronization
import Testing
@testable import MacHostKit

private final class FakeOfficialTailscaleServer: OfficialTailscaleHostServing {
    let configs = Mutex<[OfficialTailscaleHostConfig]>([])
    func apply(_ config: OfficialTailscaleHostConfig) async throws -> String {
        configs.withLock { $0.append(config) }
        return config.listen.hasSuffix(":0") ? "127.0.0.1:53999" : config.listen
    }
    var last: OfficialTailscaleHostConfig? { configs.withLock { $0.last } }
}

private final class FakeOfficialTailscaleCLI: TailscaleControlling {
    struct State {
        var installed = true
        var backend = "Running"
        var routes: [Int: String] = [:]
    }
    let state = Mutex(State())

    func run(_ arguments: [String]) async -> (status: Int32, output: String)? {
        state.withLock { s in
            guard s.installed else { return nil }
            switch Array(arguments.prefix(2)) {
            case ["status", "--json"]:
                return (0, #"{"BackendState":"\#(s.backend)","Self":{"DNSName":"mac.example.ts.net."}}"#)
            case ["serve", "status"]:
                let entries = s.routes.map { port, proxy in
                    #""mac.example.ts.net:\#(port)":{"Handlers":{"/":{"Proxy":"\#(proxy)"}}}"#
                }.joined(separator: ",")
                return (0, #"{"Web":{\#(entries)}}"#)
            default:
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
