import Foundation

/// 승인 대기 중인 페어링 요청. `kind`는 `"app"`(확인 코드 있음) 또는 `"browser"`(확인 코드 없음).
public struct PendingPairingRequest: Codable, Sendable, Equatable, Identifiable {
    public var id: String { requestId }
    public var requestId: String
    public var deviceName: String
    public var nodeName: String
    public var loginName: String
    public var expiresAt: Date
    public var confirmationCode: String?
    public var kind: String

    public init(requestId: String, deviceName: String, nodeName: String, loginName: String, expiresAt: Date,
                confirmationCode: String? = nil, kind: String? = nil) {
        self.requestId = requestId
        self.deviceName = deviceName
        self.nodeName = nodeName
        self.loginName = loginName
        self.expiresAt = expiresAt
        self.confirmationCode = confirmationCode
        self.kind = kind ?? (confirmationCode == nil ? "browser" : "app")
    }

    enum CodingKeys: String, CodingKey {
        case requestId, deviceName, nodeName, loginName, expiresAt, confirmationCode, kind
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let code = try c.decodeIfPresent(String.self, forKey: .confirmationCode)
        requestId = try c.decode(String.self, forKey: .requestId)
        deviceName = try c.decode(String.self, forKey: .deviceName)
        nodeName = try c.decode(String.self, forKey: .nodeName)
        loginName = try c.decode(String.self, forKey: .loginName)
        expiresAt = try c.decodeRDDate(forKey: .expiresAt)
        confirmationCode = code
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? (code == nil ? "browser" : "app")
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(requestId, forKey: .requestId)
        try c.encode(deviceName, forKey: .deviceName)
        try c.encode(nodeName, forKey: .nodeName)
        try c.encode(loginName, forKey: .loginName)
        try c.encodeRDDate(expiresAt, forKey: .expiresAt)
        try c.encodeIfPresent(confirmationCode, forKey: .confirmationCode)
        try c.encode(kind, forKey: .kind)
    }
}

public struct PairRequestsResponse: Codable, Sendable, Equatable {
    public var requests: [PendingPairingRequest]
    public var canApprove: Bool

    public init(requests: [PendingPairingRequest], canApprove: Bool) {
        self.requests = requests
        self.canApprove = canApprove
    }
}

public struct PairDecisionBody: Codable, Sendable, Equatable {
    /// `"approve"` 또는 `"deny"`.
    public var decision: String

    public init(decision: String) { self.decision = decision }
}

public struct PairDecisionResponse: Codable, Sendable, Equatable {
    public var ok: Bool
    public var requestId: String
    public var decision: String
    public var approvedByDeviceId: String?

    public init(ok: Bool, requestId: String, decision: String, approvedByDeviceId: String? = nil) {
        self.ok = ok
        self.requestId = requestId
        self.decision = decision
        self.approvedByDeviceId = approvedByDeviceId
    }
}

/// 대리 승인 권한이 있는 신뢰 기기가 새 기기 초대를 위해 연 키 없는 앱 페어링 응답(`POST /v1/pair-offers`).
public struct DelegatedPairingOfferResponse: Codable, Sendable, Equatable, CustomStringConvertible, CustomReflectable {
    public var ok: Bool
    public var link: String
    public var expiresAt: Date
    public var keyless: Bool
    public var issuedByDeviceId: String?

    public init(ok: Bool = true, link: String, expiresAt: Date, keyless: Bool = true, issuedByDeviceId: String? = nil) {
        self.ok = ok
        self.link = link
        self.expiresAt = expiresAt
        self.keyless = keyless
        self.issuedByDeviceId = issuedByDeviceId
    }

    enum CodingKeys: String, CodingKey {
        case ok, link, expiresAt, keyless, issuedByDeviceId
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decode(Bool.self, forKey: .ok)
        link = try c.decode(String.self, forKey: .link)
        expiresAt = try c.decodeRDDate(forKey: .expiresAt)
        keyless = try c.decode(Bool.self, forKey: .keyless)
        issuedByDeviceId = try c.decodeIfPresent(String.self, forKey: .issuedByDeviceId)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ok, forKey: .ok)
        try c.encode(link, forKey: .link)
        try c.encodeRDDate(expiresAt, forKey: .expiresAt)
        try c.encode(keyless, forKey: .keyless)
        try c.encodeIfPresent(issuedByDeviceId, forKey: .issuedByDeviceId)
    }

    public var description: String {
        "DelegatedPairingOfferResponse(ok: \(ok), keyless: \(keyless), expiresAt: \(expiresAt), issuedByDeviceId: \(issuedByDeviceId ?? "nil"), link: <redacted>)"
    }

    public var customMirror: Mirror {
        Mirror(self, children: [
            "ok": ok,
            "keyless": keyless,
            "expiresAt": expiresAt,
            "issuedByDeviceId": issuedByDeviceId as Any,
            "link": "<redacted>"
        ])
    }
}
