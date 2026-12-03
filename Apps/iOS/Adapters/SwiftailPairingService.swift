import Foundation
import OSLog
import PhoneClientKit
import SwiftailBase
import SwiftailPairing

/// `PairingService`를 `SwiftailPairing`으로 구현한다.
///
/// 이 앱의 tailnet 노드는 터널 확장에 있고 터널 확장은 `SwiftailPairing`을 링크하지 않는다.
/// 그래서 앱은 OS 소켓 판 `PairingJoiner`로 들어온다(터널이 연결된 뒤. 이름은 터널의 MagicDNS가 푼다).
struct SwiftailPairingService: PairingService {
    /// 이 앱의 터널 확장이 알려 준 이 기기의 tailnet 주소들(노드의 `status.addresses`). 짝 앱이 VPN을 쥐고 있으면 비어 있다.
    var localAddresses: @Sendable () async -> [String] = { [] }
    /// 페어링 소켓 진단 로그(`Swiftail/pairing`, 비밀 없음)를 앱의 기기 로그로 넘긴다.
    var onDiagnosticLog: (@Sendable (String) -> Void)? = nil

    func read(link: String) throws(PairingOfferIssue) -> PairingProposal {
        let offer: PairingOffer
        do throws(PairingOfferError) {
            offer = try PairingOffer(link: link)
        } catch {
            throw Self.issue(for: error)
        }
        // 비밀은 `PairingOffer` 안에 있고 앱에는 내보내지 않는다. 앱 값에는 주소·만료·인증 키만 옮긴다.
        return PairingProposal(link: link, host: offer.host, expires: offer.expires, authKey: offer.authKey, payload: offer)
    }

    func join(
        _ proposal: PairingProposal, deviceName: String,
        awaitingApproval: @escaping @Sendable (String) -> Void
    ) async throws(PairingFailure) -> JoinedHost {
        guard let offer = proposal.payload as? PairingOffer else { throw .unexpected }
        // 연결의 이쪽 끝이 터널의 tailnet 주소(IPv4·IPv6 모두)인지 라이브러리가 견준다. OS의 인터페이스 목록에서 짐작하지 않는다.
        let addresses = Self.tailnetAddresses(in: await localAddresses())
        guard !addresses.isEmpty else { throw .notOnTailnet }
        let ipv4Count = addresses.count(where: \.isIPv4)
        let ipv6Count = addresses.count - ipv4Count
        onDiagnosticLog?("페어링 소켓 시작(로컬 tailnet 주소: IPv4 \(ipv4Count)개, IPv6 \(ipv6Count)개)")
        let startedAt = Date()
        defer { Self.flushPairingDiagnostics(since: startedAt, to: onDiagnosticLog) }
        do throws(PairingError) {
            let paired = try await PairingJoiner.pair(
                with: offer, deviceName: deviceName, localAddresses: addresses, awaitingApproval: awaitingApproval)
            return JoinedHost(host: paired.host, stableID: paired.stableID, name: paired.name, pairedAt: paired.pairedAt)
        } catch {
            throw Self.failure(for: error)
        }
    }

    /// 터널이 알려 준 IPv4·IPv6 주소를 모두 파싱한다(tailnet 범위 검증은 `PairingJoiner`가 맡는다).
    static func tailnetAddresses(in addresses: [String]) -> [IPAddress] {
        addresses.compactMap { IPAddress($0) }
    }

    /// 이 프로세스의 `Swiftail/pairing` OSLog(상태·경로·오류 코드, 비밀 없음)를 앱 기기 로그로 옮긴다.
    private static func flushPairingDiagnostics(since: Date, to sink: (@Sendable (String) -> Void)?) {
        guard let sink, let store = try? OSLogStore(scope: .currentProcessIdentifier) else { return }
        let position = store.position(date: since.addingTimeInterval(-1))
        let predicate = NSPredicate(format: "subsystem == %@ AND category == %@", "Swiftail", "pairing")
        guard let entries = try? store.getEntries(at: position, matching: predicate) else { return }
        var lines: [String] = []
        for case let entry as OSLogEntryLog in entries where entry.date >= since {
            let message = entry.composedMessage.trimmingCharacters(in: .whitespacesAndNewlines)
            if !message.isEmpty { lines.append("[Swiftail pairing] \(message.prefix(240))") }
        }
        for line in lines.suffix(12) {
            sink(line)
        }
    }

    /// `PairingOfferError` → 앱 쪽 이유.
    static func issue(for error: PairingOfferError) -> PairingOfferIssue {
        switch error {
        case .notAnOffer: .notAnOffer
        case .invalidHost: .invalidHost
        case .invalidPort: .invalidPort
        case .invalidSecret: .invalidSecret
        case .invalidExpiry: .invalidExpiry
        case .invalidAuthKey: .invalidAuthKey
        case .wrappedAuthKey: .wrappedAuthKey
        }
    }

    /// `PairingError` → 앱 쪽 이유. 들어오는 쪽에서 나오지 않는 것(여는 쪽·짝 목록의 오류)은 `.unexpected`다.
    static func failure(for error: PairingError) -> PairingFailure {
        switch error {
        case .unreachable: .unreachable
        case .notOnTailnet: .notOnTailnet
        case .rejected: .rejected
        case .denied: .denied
        case .timedOut: .timedOut
        case .hostNotVerified: .hostNotVerified
        case .protocolViolation: .protocolViolation
        case .cancelled: .cancelled
        case .invalidConfiguration, .invalidAuthKey, .notRunning, .storeUnreadable, .storeInUse, .storeWriteFailed: .unexpected
        }
    }
}
