import Foundation
import MacHostKit
import SwiftailHostServer

/// Mac 공식 Tailscale 직접 전송 루프백 프록시(`OfficialTailscaleServer.shared`)의 MacHostCore 어댑터.
public struct SwiftailOfficialTailscaleHost: OfficialTailscaleHostServing {
    let server: OfficialTailscaleServer

    public init() { server = .shared }

    init(server: OfficialTailscaleServer) { self.server = server }

    public func apply(_ config: OfficialTailscaleHostConfig) async throws -> String {
        do {
            return try await server.apply(
                OfficialTailscaleServer.Configuration(listen: config.listen, publicHost: config.publicHost)
            )
        } catch {
            throw OfficialTailscaleHostError(message: Self.message(error))
        }
    }

    static func message(_ failure: OfficialTailscaleServer.Failure) -> String {
        switch failure {
        case .invalidPublicHost: String(localized: "공식 Tailscale 호스트 형식이 올바르지 않습니다")
        case .notLoopback: String(localized: "listen은 루프백 주소여야 합니다")
        case .listenFailed(let address): String(localized: "\(address)에서 기다리지 못했습니다")
        }
    }
}

public struct OfficialTailscaleHostError: LocalizedError, Sendable {
    public var message: String
    public var errorDescription: String? { message }
}
