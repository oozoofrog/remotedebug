import Foundation
import RDHostLogic
import Synchronization

/// Mac의 공식 Tailscale `tailscale serve --https=<포트>` 뒤에서 도는 루프백 프록시 서버.
///
/// 공식 Tailscale 앱(Go `tailscaled`)이 TLS 종단과 tailnet 전송을 맡고, 이 서버는 `127.0.0.1`에서만 요청을 받아
/// `Host` 헤더를 대조한 뒤 현재 실행 중인 `HostLogic`에 `.officialTailscale` 출처로 넘긴다.
/// `/v1/*` API는 기기 토큰(`RD-Device`), `/i/<세션 토큰>/*`은 1회용 세션 토큰과 `Tailscale-User-Login`으로 보호된다.
public final class OfficialTailscaleServer: Sendable {
    public struct Configuration: Sendable, Equatable {
        /// 루프백 수신 주소(`127.0.0.1:0` 또는 `127.0.0.1:<포트>`). 비어 있으면 멈춘다.
        public var listen: String
        /// 공식 Tailscale HTTPS 호스트(`<MagicDNS>:<포트>`, 예: `mac.tailnet.ts.net:53443`). 비어 있으면 외부 노출 안 함.
        public var publicHost: String

        public init(listen: String, publicHost: String) {
            (self.listen, self.publicHost) = (listen, publicHost)
        }
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case invalidPublicHost
        case notLoopback
        case listenFailed(String)

        public var description: String {
            switch self {
            case .invalidPublicHost: "publicHost는 <MagicDNS>:<포트> 형식이어야 합니다"
            case .notLoopback: "listen은 루프백 주소여야 합니다"
            case .listenFailed(let address): "\(address)에서 기다리지 못했습니다"
            }
        }
    }

    public static let shared = OfficialTailscaleServer()

    private struct State: Sendable {
        var configuration = Configuration(listen: "", publicHost: "")
        var listener: HTTPListener?
        var handler: (any HostRequestHandling)?
    }

    private let state = Mutex(State())
    private let serial = SerialGate()

    public init() {}

    /// 실행 중인 `HostLogic`을 붙이거나(`SwiftailHostCore.start`) 뗀다(`stop`).
    public func attach(_ handler: (any HostRequestHandling)?) {
        state.withLock { $0.handler = handler }
    }

    /// 리스너를 띄우거나 옮기거나 멈춘다. 듣는 주소(`127.0.0.1:<포트>`, 멈췄으면 "")를 돌려준다.
    public func apply(_ configuration: Configuration) async throws(Failure) -> String {
        if !configuration.publicHost.isEmpty {
            guard Self.isValidPublicHost(configuration.publicHost) else { throw .invalidPublicHost }
        }
        await serial.lock()
        defer { serial.unlock() }
        if configuration.listen.isEmpty {
            let old = state.withLock { value -> HTTPListener? in
                defer {
                    value.configuration = configuration
                    value.listener = nil
                }
                return value.listener
            }
            old?.close()
            return ""
        }
        let (current, previous) = state.withLock { ($0.listener, $0.configuration) }
        if let current, configuration.listen == previous.listen || configuration.listen == "127.0.0.1:\(current.port)" {
            state.withLock { $0.configuration = configuration }
            return "127.0.0.1:\(current.port)"
        }
        guard let port = UpdatePageServer.loopbackPort(configuration.listen) else { throw .notLoopback }
        let listener: HTTPListener
        do {
            listener = try await HTTPListener.start(
                binding: .loopback(port: port),
                security: .plaintext,
                admission: .loopback,
                handler: OfficialTailscaleProxyHandler(server: self)
            )
        } catch {
            throw .listenFailed(configuration.listen)
        }
        current?.close()
        state.withLock { value in
            value.configuration = configuration
            value.listener = listener
        }
        return "127.0.0.1:\(listener.port)"
    }

    /// `/v1/info`에 실을 공식 Tailscale 호스트(`<MagicDNS>:<포트>`). 리스너·핸들러·호스트가 모두 준비됐을 때만 비지 않는다.
    public var publicHost: String {
        state.withLock { value in
            guard value.listener != nil, value.handler != nil else { return "" }
            return value.configuration.publicHost
        }
    }

    fileprivate func snapshot() -> (publicHost: String, handler: (any HostRequestHandling)?) {
        state.withLock { ($0.configuration.publicHost, $0.handler) }
    }

    func accepts(host: String?, publicHost: String) -> Bool {
        guard let host = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !host.isEmpty, !publicHost.isEmpty else { return false }
        let normalized = publicHost.lowercased()
        if host == normalized { return true }
        if normalized.hasSuffix(":443"), host == String(normalized.dropLast(4)) { return true }
        return false
    }

    static func isValidPublicHost(_ value: String) -> Bool {
        guard !value.isEmpty, !value.contains(where: { $0.isWhitespace }),
              let parsed = URLComponents(string: "https://\(value)"),
              let host = parsed.host, !host.isEmpty,
              parsed.user == nil, parsed.password == nil,
              parsed.path.isEmpty, parsed.query == nil, parsed.fragment == nil,
              let port = parsed.port, (1...65535).contains(port) else {
            return false
        }
        return host.lowercased().hasSuffix(".ts.net")
    }
}

private struct OfficialTailscaleProxyHandler: HostFileTransferMonitoring {
    let server: OfficialTailscaleServer

    func handle(_ request: HostRequest) async -> HostResponse {
        let (publicHost, handler) = server.snapshot()
        guard !publicHost.isEmpty, server.accepts(host: request.header("host"), publicHost: publicHost) else {
            return HostResponse(
                status: 421,
                headers: [("Cache-Control", "no-store"), ("Content-Type", "text/plain; charset=utf-8")],
                body: .bytes(Array("misdirected request\n".utf8))
            )
        }
        guard let handler else {
            return HostResponse(
                status: 503,
                headers: [("Cache-Control", "no-store"), ("Content-Type", "text/plain; charset=utf-8")],
                body: .bytes(Array("sharing is stopped\n".utf8))
            )
        }
        let remoteIP: String
        if case .direct(let ip, _) = request.origin { remoteIP = ip } else { remoteIP = "127.0.0.1" }
        let loginName = (request.header("tailscale-user-login") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let forwarded = HostRequest(
            method: request.method,
            target: request.target,
            headers: request.headers,
            body: request.body,
            contentLength: request.contentLength,
            origin: .officialTailscale(remoteIP: remoteIP, publicOrigin: "https://\(publicHost)", loginName: loginName)
        )
        return await handler.handle(forwarded)
    }

    func transferState(filePath: String) -> HostLogic.TransferState? {
        (server.snapshot().handler as? any HostFileTransferMonitoring)?.transferState(filePath: filePath)
    }

    func recordTransferProgress(filePath: String, sentBodyBytes: UInt64) {
        (server.snapshot().handler as? any HostFileTransferMonitoring)?.recordTransferProgress(filePath: filePath, sentBodyBytes: sentBodyBytes)
    }

    func recordTransferReadFailure(filePath: String) {
        (server.snapshot().handler as? any HostFileTransferMonitoring)?.recordTransferReadFailure(filePath: filePath)
    }
}
