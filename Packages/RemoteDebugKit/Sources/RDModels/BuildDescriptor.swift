import CryptoKit
import Foundation

/// protocol §4.1. 호스트가 게시한 개발 서명 IPA 한 개의 메타데이터.
public struct BuildDescriptor: Codable, Sendable, Hashable, Identifiable {
    public enum ConfigurationEvidence: String, Codable, Sendable, Hashable {
        case path
        case debugDylib = "debug-dylib"
        case userConfirmed = "user-confirmed"
    }

    public struct Signing: Codable, Sendable, Hashable {
        public var teamId: String
        public var profileName: String
        public var profileExpires: Date
        public var provisionedDeviceCount: Int
        public var getTaskAllow: Bool

        public init(teamId: String, profileName: String, profileExpires: Date, provisionedDeviceCount: Int, getTaskAllow: Bool) {
            self.teamId = teamId
            self.profileName = profileName
            self.profileExpires = profileExpires
            self.provisionedDeviceCount = provisionedDeviceCount
            self.getTaskAllow = getTaskAllow
        }

        enum CodingKeys: String, CodingKey {
            case teamId, profileName, profileExpires, provisionedDeviceCount, getTaskAllow
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            teamId = try c.decode(String.self, forKey: .teamId)
            profileName = try c.decode(String.self, forKey: .profileName)
            profileExpires = try c.decodeRDDate(forKey: .profileExpires)
            provisionedDeviceCount = try c.decode(Int.self, forKey: .provisionedDeviceCount)
            getTaskAllow = try c.decode(Bool.self, forKey: .getTaskAllow)
        }

        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(teamId, forKey: .teamId)
            try c.encode(profileName, forKey: .profileName)
            try c.encodeRDDate(profileExpires, forKey: .profileExpires)
            try c.encode(provisionedDeviceCount, forKey: .provisionedDeviceCount)
            try c.encode(getTaskAllow, forKey: .getTaskAllow)
        }
    }

    public struct IPAInfo: Codable, Sendable, Hashable {
        public var size: Int64
        public var sha256: String

        public init(size: Int64, sha256: String) {
            self.size = size
            self.sha256 = sha256
        }
    }

    public var id: String
    public var bundleId: String
    public var displayName: String
    public var version: String
    public var buildNumber: String
    public var minOS: String
    public var debug: Bool
    public var configuration: String
    public var configurationEvidence: ConfigurationEvidence
    public var signing: Signing
    public var ipa: IPAInfo
    public var publishedAt: Date
    /// 앱 아이콘 PNG(선택, docs/protocol-addenda.md F). JSON에는 base64 문자열로 담긴다.
    /// 값을 넣으면 `iconHash`도 맞춘다. 지울 때는 해시를 남긴다(목록에서 아이콘만 뺀 모양과 같다).
    public var icon: Data? {
        didSet { if let hash = Self.computeIconHash(icon) { iconHash = hash } }
    }

    /// `icon` PNG의 SHA-256(소문자 16진수 64자, 선택). 목록이 아이콘을 빼고 와도 이 값으로 받아 둔 아이콘을 찾는다.
    public var iconHash: String?

    /// `icon`의 최대 크기(바이트). 코어도 같은 값으로 거부한다.
    public static let maxIconBytes = 64 * 1024

    /// 아이콘이 있으면 SHA-256을 소문자 16진수 64자로 돌려준다. 없거나 비었으면 `nil`.
    public static func computeIconHash(_ data: Data?) -> String? {
        guard let data, !data.isEmpty else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// ASCII 16진수 정확히 64자인지. 파일 이름으로도 쓰므로 다른 글자는 받지 않는다.
    public static func isValidIconHash(_ value: String?) -> Bool {
        guard let value, value.utf8.count == 64 else { return false }
        return value.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }

    /// 게시한 사람이 적은 업데이트 내역(선택, docs/protocol-addenda.md T). 여러 줄 일반 글이다.
    public var releaseNotes: String?

    /// `releaseNotes`의 최대 크기(UTF-8 바이트). 코어도 같은 값으로 거부한다.
    public static let maxReleaseNotesBytes = 4 * 1024

    /// 줄바꿈을 `\n`으로 맞추고 앞뒤 공백을 뗀다. 남는 글이 없으면 `nil`.
    public static func cleanReleaseNotes(_ text: String?) -> String? {
        guard let text else { return nil }
        let cleaned = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    public init(
        id: String,
        bundleId: String,
        displayName: String,
        version: String,
        buildNumber: String,
        minOS: String,
        debug: Bool,
        configuration: String,
        configurationEvidence: ConfigurationEvidence,
        signing: Signing,
        ipa: IPAInfo,
        publishedAt: Date,
        icon: Data? = nil,
        iconHash: String? = nil,
        releaseNotes: String? = nil
    ) {
        self.id = id
        self.bundleId = bundleId
        self.displayName = displayName
        self.version = version
        self.buildNumber = buildNumber
        self.minOS = minOS
        self.debug = debug
        self.configuration = configuration
        self.configurationEvidence = configurationEvidence
        self.signing = signing
        self.ipa = ipa
        self.publishedAt = publishedAt
        self.icon = icon
        self.iconHash = Self.computeIconHash(icon) ?? (Self.isValidIconHash(iconHash) ? iconHash?.lowercased() : nil)
        self.releaseNotes = releaseNotes
    }

    enum CodingKeys: String, CodingKey {
        case id, bundleId, displayName, version, buildNumber, minOS, debug
        case configuration, configurationEvidence, signing, ipa, publishedAt, icon, iconHash, releaseNotes
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        bundleId = try c.decode(String.self, forKey: .bundleId)
        displayName = try c.decode(String.self, forKey: .displayName)
        version = try c.decode(String.self, forKey: .version)
        buildNumber = try c.decode(String.self, forKey: .buildNumber)
        minOS = try c.decode(String.self, forKey: .minOS)
        debug = try c.decode(Bool.self, forKey: .debug)
        configuration = try c.decode(String.self, forKey: .configuration)
        configurationEvidence = try c.decode(ConfigurationEvidence.self, forKey: .configurationEvidence)
        signing = try c.decode(Signing.self, forKey: .signing)
        ipa = try c.decode(IPAInfo.self, forKey: .ipa)
        publishedAt = try c.decodeRDDate(forKey: .publishedAt)
        // 아이콘은 꾸밈이다. 형식이 틀리거나 너무 크면 빌드는 받고 아이콘만 버린다.
        if let data = try? c.decodeIfPresent(Data.self, forKey: .icon), data.count <= Self.maxIconBytes, Self.isPNG(data) {
            icon = data
            iconHash = Self.computeIconHash(data)
        } else {
            icon = nil
            let hash = try? c.decodeIfPresent(String.self, forKey: .iconHash)
            iconHash = Self.isValidIconHash(hash) ? hash?.lowercased() : nil
        }
        // 내역도 꾸밈이다. 문자열이 아니거나 너무 길면 빌드는 받고 내역만 버린다.
        if let text = Self.cleanReleaseNotes(try? c.decodeIfPresent(String.self, forKey: .releaseNotes)),
           text.utf8.count <= Self.maxReleaseNotesBytes {
            releaseNotes = text
        } else {
            releaseNotes = nil
        }
    }

    /// PNG 파일 서명으로 시작하는지.
    public static func isPNG(_ data: Data) -> Bool {
        data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(bundleId, forKey: .bundleId)
        try c.encode(displayName, forKey: .displayName)
        try c.encode(version, forKey: .version)
        try c.encode(buildNumber, forKey: .buildNumber)
        try c.encode(minOS, forKey: .minOS)
        try c.encode(debug, forKey: .debug)
        try c.encode(configuration, forKey: .configuration)
        try c.encode(configurationEvidence, forKey: .configurationEvidence)
        try c.encode(signing, forKey: .signing)
        try c.encode(ipa, forKey: .ipa)
        try c.encodeRDDate(publishedAt, forKey: .publishedAt)
        try c.encodeIfPresent(icon, forKey: .icon)
        try c.encodeIfPresent(Self.computeIconHash(icon) ?? iconHash, forKey: .iconHash)
        try c.encodeIfPresent(releaseNotes, forKey: .releaseNotes)
    }

    /// protocol §4.1: `"b_"` + `sha256(bundleId + "\n" + ipaSHA256)`의 앞 8자리 16진수.
    public static func makeID(bundleId: String, ipaSHA256: String) -> String {
        let digest = SHA256.hash(data: Data((bundleId + "\n" + ipaSHA256).utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "b_" + hex.prefix(8)
    }

    /// IPA 크기·해시를 채우고 `id`를 다시 계산한 복사본.
    public func withIPA(size: Int64, sha256: String) -> BuildDescriptor {
        var copy = self
        copy.ipa = IPAInfo(size: size, sha256: sha256)
        copy.id = Self.makeID(bundleId: bundleId, ipaSHA256: sha256)
        return copy
    }
}

/// 게시 입력(protocol §9, 예전 Go 코어의 `rd_host_publish`와 같은 JSON): `BuildDescriptor`의 필드를 그대로 펼치고 `ipaPath`를 더한 객체.
/// 예전 Go 코어의 `host.PublishRequest`가 받던 모양과 같다. `ipaPath`는 호스트 내부 경로라서 클라이언트에 보내는 형식(§4)에는 쓰지 않는다.
public struct PublishRequest: Codable, Sendable, Hashable {
    public var build: BuildDescriptor
    /// `publishDir` 안의 일반 파일을 가리키는 절대 경로.
    public var ipaPath: String

    public init(build: BuildDescriptor, ipaPath: String) {
        self.build = build
        self.ipaPath = ipaPath
    }

    enum CodingKeys: String, CodingKey { case ipaPath }

    public init(from decoder: any Decoder) throws {
        build = try BuildDescriptor(from: decoder)
        ipaPath = try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .ipaPath)
    }

    public func encode(to encoder: any Encoder) throws {
        try build.encode(to: encoder)
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ipaPath, forKey: .ipaPath)
    }
}
