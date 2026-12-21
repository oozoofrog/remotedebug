import Foundation
import RDModels

/// 페어링을 마친 호스트. `fqdn`은 페어링 요청을 보낸(정책을 통과한) 주소이며, 이후 모든 요청은 이 주소로만 간다.
public struct PairedHost: Codable, Hashable, Sendable {
    public var hostId: String
    public var hostName: String
    public var fqdn: String
    public var pairedAt: Date
    /// 이 앱 자신의 업데이트 페이지(공식 Tailscale 주소). Mac이 마지막으로 알려 준 값.
    public var updatePage: URL?
    /// Mac의 공식 Tailscale HTTPS 호스트(`<MagicDNS>:<포트>`). Mac이 공식 Tailscale 직접 전송을 켰을 때만 있다.
    public var tailscaleHost: String?

    public init(hostId: String, hostName: String, fqdn: String, pairedAt: Date, updatePage: URL? = nil, tailscaleHost: String? = nil) {
        self.hostId = hostId
        self.hostName = hostName
        self.fqdn = fqdn
        self.pairedAt = pairedAt
        self.updatePage = updatePage
        self.tailscaleHost = Self.validTailscaleHost(tailscaleHost)
    }

    enum CodingKeys: String, CodingKey { case hostId, hostName, fqdn, pairedAt, updatePage, tailscaleHost }

    /// 다른 기기에 전달할 Tailscale용 웹 RemoteDebug 설치 페이지 주소.
    /// Mac이 알려 준 업데이트 페이지(`updatePage`: 공식 Tailscale 공개 경로 또는 내장 Swiftail `/update/`)를 우선 쓰고,
    /// 아직 받지 못했으면 공식 Tailscale 호스트(`https://<tailscaleHost>/update/`)나 내장 주소(`https://<fqdn>/update/`)를 돌려준다.
    public var webInstallURL: URL? {
        if let updatePage { return updatePage }
        if let tailscaleHost, let url = URL(string: "https://\(tailscaleHost)/update/") { return url }
        guard let validFQDN = HostPolicy.tailnetOnly.validatedHost(fqdn) else { return nil }
        return URL(string: "https://\(validFQDN)/update/")
    }

    /// https 주소만 받는다.
    public static func validUpdatePage(_ text: String?) -> URL? {
        guard let text, let url = URL(string: text), url.scheme == "https", url.host?.isEmpty == false else { return nil }
        return url
    }

    /// `<MagicDNS>:<포트>` 형식이고 `.ts.net` 호스트일 때만 받는다(기기 토큰을 tailnet 밖으로 보내지 않는다).
    public static func validTailscaleHost(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              !text.contains(where: { $0.isWhitespace }),
              let parts = URLComponents(string: "https://\(text)"),
              let host = parts.host?.lowercased(), !host.isEmpty,
              host.hasSuffix(".ts.net"),
              HostPolicy.tailnetOnly.validatedHost(host) != nil,
              parts.user == nil, parts.password == nil,
              parts.path.isEmpty, parts.query == nil, parts.fragment == nil,
              let port = parts.port, (1...65535).contains(port) else {
            return nil
        }
        return "\(host):\(port)"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hostId = try c.decode(String.self, forKey: .hostId)
        hostName = try c.decode(String.self, forKey: .hostName)
        fqdn = try c.decode(String.self, forKey: .fqdn)
        let text = try c.decode(String.self, forKey: .pairedAt)
        guard let date = RDTimestamp.parse(text) else {
            throw DecodingError.dataCorruptedError(forKey: .pairedAt, in: c, debugDescription: "ISO-8601 시각이 아닙니다")
        }
        pairedAt = date
        updatePage = Self.validUpdatePage(try c.decodeIfPresent(String.self, forKey: .updatePage))
        tailscaleHost = Self.validTailscaleHost(try c.decodeIfPresent(String.self, forKey: .tailscaleHost))
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(hostId, forKey: .hostId)
        try c.encode(hostName, forKey: .hostName)
        try c.encode(fqdn, forKey: .fqdn)
        try c.encode(RDTimestamp.string(pairedAt), forKey: .pairedAt)
        try c.encodeIfPresent(updatePage?.absoluteString, forKey: .updatePage)
        try c.encodeIfPresent(tailscaleHost, forKey: .tailscaleHost)
    }
}

/// 페어링한 호스트 하나를 보관한다.
@MainActor
public protocol PairedHostStoring: AnyObject {
    func load() -> PairedHost?
    func save(_ host: PairedHost) throws
    func clear()
}

/// `UserDefaults`에 JSON으로 저장한다(비밀이 아니므로 Keychain을 쓰지 않는다).
///
/// 두 iPhone 앱(RemoteDebug와 업데이트 앱)이 같은 Mac을 보도록 App Group의 공용 설정을 `defaults`로 준다.
@MainActor
public final class UserDefaultsPairedHostStore: PairedHostStoring {
    public static let defaultKey = "RemoteDebug.pairedHost"
    /// 예전 저장소의 값을 공용 설정으로 한 번 옮겼는가.
    public static let migratedKey = "RemoteDebug.pairedHostMigrated"
    private let defaults: UserDefaults
    private let key: String

    /// `legacy`(RemoteDebug 앱만의 예전 저장소)에 페어링한 Mac이 있으면 처음 한 번 `defaults`로 옮긴다.
    /// 옮긴 뒤에는 `defaults`만 쓴다. 업데이트 앱은 예전 저장소가 없으므로 `legacy`를 주지 않는다.
    public init(defaults: UserDefaults = .standard, legacy: UserDefaults? = nil, key: String = UserDefaultsPairedHostStore.defaultKey) {
        self.defaults = defaults
        self.key = key
        guard let legacy, legacy !== defaults, !defaults.bool(forKey: Self.migratedKey) else { return }
        defaults.set(true, forKey: Self.migratedKey)
        // 공용 설정에 이미 값이 있으면(새 빌드에서 페어링함) 그 값을 둔다.
        if defaults.data(forKey: key) == nil, let data = legacy.data(forKey: key) { defaults.set(data, forKey: key) }
    }

    public func load() -> PairedHost? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? RDJSON.decoder().decode(PairedHost.self, from: data)
    }

    public func save(_ host: PairedHost) throws {
        defaults.set(try RDJSON.encoder().encode(host), forKey: key)
    }

    public func clear() {
        defaults.removeObject(forKey: key)
    }
}

/// 메모리 보관(테스트·미리보기용).
@MainActor
public final class InMemoryPairedHostStore: PairedHostStoring {
    public private(set) var host: PairedHost?

    public init(host: PairedHost? = nil) {
        self.host = host
    }

    public func load() -> PairedHost? { host }
    public func save(_ host: PairedHost) throws { self.host = host }
    public func clear() { host = nil }
}
