import CryptoKit
import Foundation

// 검토 결과를 요청·협업 에이전트(Paseo, Orca)에 토큰 낭비 없이 푸시 전달하는 규격(docs/protocol-addenda.md U.9).

/// Paseo 에이전트 전달 동작. Mac 앱에서 보낼 때는 기본값이 `queue`(실행 중인 턴을 끊지 않음)다.
public enum ReviewNotifyBehavior: String, Codable, Sendable, Hashable, CaseIterable {
    case queue
    case steer
    case interrupt
}

/// Orca 메시지 종류. `status`(봇을 깨우지 않음)와 `worker_done`(작업 완료 위조)은 허용하지 않는다.
public enum ReviewOrcaMessageType: String, Codable, Sendable, Hashable, CaseIterable {
    case handoff
    case question
    case decisionGate = "decision_gate"
}

/// 검토 결과가 났을 때 Mac 앱이 푸시로 깨울 에이전트 대상 하나. iPhone으로 보내는 `ReviewItem`에는 넣지 않는다.
public enum ReviewNotifyTarget: Codable, Sendable, Hashable {
    case paseo(agentId: String, home: String? = nil, behavior: ReviewNotifyBehavior = .queue, onHold: Bool = false)
    case orca(target: String, chat: String? = nil, item: Int? = nil, messageType: ReviewOrcaMessageType = .handoff, onHold: Bool = false)

    public var kindName: String {
        switch self {
        case .paseo: "paseo"
        case .orca: "orca"
        }
    }

    public var onHold: Bool {
        switch self {
        case .paseo(_, _, _, let onHold), .orca(_, _, _, _, let onHold): onHold
        }
    }

    /// 이 결정에서 에이전트를 깨울지 여부. 기본값은 최종 결정(`approve`, `revise`)만 깨우고 `hold`는 토큰을 아끼기 위해 건너뛴다.
    public func triggers(for decision: ReviewDecisionKind) -> Bool {
        switch decision {
        case .approve, .revise: true
        case .hold: onHold
        }
    }

    /// 같은 대상을 중복 등록하거나 부분 실패 시 재시도 대상을 구분하는 안정적인 키.
    public var deliveryKey: String {
        switch self {
        case .paseo(let agentId, let home, _, _):
            if let home, !home.isEmpty { return "paseo:\(agentId)@\(home)" }
            return "paseo:\(agentId)"
        case .orca(let target, let chat, let item, _, _):
            var parts = ["orca:\(target)"]
            if let chat, !chat.isEmpty { parts.append("chat=\(chat)") }
            if let item { parts.append("item=\(item)") }
            return parts.joined(separator: ";")
        }
    }

    /// 외부 CLI 멱등 키(`--retry-request`)에 넣을 ASCII 짧은 해시.
    public var deliveryHash: String {
        let digest = SHA256.hash(data: Data(deliveryKey.utf8))
        return digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// Mac UI에 표시할 짧은 대상 이름(토큰이나 민감 경로를 노출하지 않는다).
    public var displayLabel: String {
        switch self {
        case .paseo(let agentId, _, _, _):
            return "Paseo · \(agentId)"
        case .orca(let target, let chat, let item, _, _):
            var suffix: [String] = []
            if let chat, !chat.isEmpty { suffix.append("chat:\(chat)") }
            if let item { suffix.append("#\(item)") }
            return suffix.isEmpty ? "Orca · \(target)" : "Orca · \(target) (\(suffix.joined(separator: ", ")))"
        }
    }

    enum CodingKeys: String, CodingKey {
        case kind
        case agentId, agentIdSnake = "agent_id"
        case home
        case behavior
        case target, to
        case chat
        case item
        case messageType, messageTypeSnake = "message_type", type
        case onHold, onHoldSnake = "on_hold", notifyOnHold, notifyOnHoldSnake = "notify_on_hold"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func text(_ keys: CodingKeys...) throws -> String? {
            for key in keys {
                if let raw = try c.decodeIfPresent(String.self, forKey: key) {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
            return nil
        }
        let kind = (try text(.kind) ?? "").lowercased()
        let onHold = try c.decodeIfPresent(Bool.self, forKey: .onHold)
            ?? c.decodeIfPresent(Bool.self, forKey: .onHoldSnake)
            ?? c.decodeIfPresent(Bool.self, forKey: .notifyOnHold)
            ?? c.decodeIfPresent(Bool.self, forKey: .notifyOnHoldSnake)
            ?? false

        switch kind {
        case "paseo":
            let agentId = try text(.agentId, .agentIdSnake, .target) ?? ""
            let home = try text(.home)
            let behavior: ReviewNotifyBehavior
            if let rawBehavior = try text(.behavior) {
                guard let parsed = ReviewNotifyBehavior(rawValue: rawBehavior) else {
                    throw DecodingError.dataCorruptedError(forKey: .behavior, in: c, debugDescription: "Invalid paseo behavior: \(rawBehavior)")
                }
                behavior = parsed
            } else {
                behavior = .queue
            }
            self = .paseo(agentId: agentId, home: home, behavior: behavior, onHold: onHold)
        case "orca":
            let target = try text(.target, .to) ?? ""
            let chat = try text(.chat)
            let item = try c.decodeIfPresent(Int.self, forKey: .item)
            let messageType: ReviewOrcaMessageType
            if let rawType = try text(.messageType, .messageTypeSnake, .type) {
                guard let parsed = ReviewOrcaMessageType(rawValue: rawType) else {
                    throw DecodingError.dataCorruptedError(forKey: .messageType, in: c, debugDescription: "Invalid orca message type: \(rawType)")
                }
                messageType = parsed
            } else {
                messageType = .handoff
            }
            self = .orca(target: target, chat: chat, item: item, messageType: messageType, onHold: onHold)
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "Unsupported notify kind: \(kind)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .paseo(let agentId, let home, let behavior, let onHold):
            try c.encode("paseo", forKey: .kind)
            try c.encode(agentId, forKey: .agentId)
            try c.encodeIfPresent(home, forKey: .home)
            if behavior != .queue { try c.encode(behavior, forKey: .behavior) }
            if onHold { try c.encode(true, forKey: .onHold) }
        case .orca(let target, let chat, let item, let messageType, let onHold):
            try c.encode("orca", forKey: .kind)
            try c.encode(target, forKey: .target)
            try c.encodeIfPresent(chat, forKey: .chat)
            try c.encodeIfPresent(item, forKey: .item)
            if messageType != .handoff { try c.encode(messageType, forKey: .messageType) }
            if onHold { try c.encode(true, forKey: .onHold) }
        }
    }
}

/// `notify` 배열의 원소 하나: `"auto"`(호출자 환경 자동 감지) 또는 명시적 대상.
public enum ReviewNotifyDirective: Codable, Sendable, Hashable {
    case auto
    case target(ReviewNotifyTarget)

    public init(from decoder: any Decoder) throws {
        if let single = try? decoder.singleValueContainer(), let keyword = try? single.decode(String.self) {
            let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed == "auto" {
                self = .auto
                return
            }
            throw DecodingError.dataCorruptedError(in: single, debugDescription: "Unsupported notify directive string: \(keyword)")
        }
        self = .target(try ReviewNotifyTarget(from: decoder))
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .auto:
            var single = encoder.singleValueContainer()
            try single.encode("auto")
        case .target(let target):
            try target.encode(to: encoder)
        }
    }
}

/// `ReviewSpec.notify` 입력 형식: `"auto"`, `"none"`, 단일 대상 객체, 또는 배열(`["auto", {...}]`, `[]`).
public enum ReviewNotifySpec: Codable, Sendable, Hashable {
    case auto
    case disabled
    case list([ReviewNotifyDirective])

    public init(from decoder: any Decoder) throws {
        if let single = try? decoder.singleValueContainer(), let keyword = try? single.decode(String.self) {
            switch keyword.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "auto":
                self = .auto
                return
            case "none":
                self = .disabled
                return
            default:
                throw DecodingError.dataCorruptedError(in: single, debugDescription: "Unsupported notify value: \(keyword)")
            }
        }
        if let array = try? [ReviewNotifyDirective](from: decoder) {
            self = array.isEmpty ? .disabled : .list(array)
            return
        }
        self = .list([.target(try ReviewNotifyTarget(from: decoder))])
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .auto:
            var single = encoder.singleValueContainer()
            try single.encode("auto")
        case .disabled:
            var single = encoder.singleValueContainer()
            try single.encode("none")
        case .list(let directives):
            try directives.encode(to: encoder)
        }
    }
}

public extension ReviewRules {
    static let maxNotifyTargets = 4
    static let maxNotifyIdentifierBytes = 128
    static let maxNotifyPathBytes = 1024

    static func isValidPaseoAgentID(_ text: String) -> Bool {
        !text.isEmpty && !text.hasPrefix("-") && text.utf8.count <= maxNotifyIdentifierBytes && text.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0))
        }
    }

    static func isValidPaseoHome(_ text: String) -> Bool {
        guard text.hasPrefix("/"), !text.hasPrefix("-"), text.utf8.count <= maxNotifyPathBytes, !hasControl(text) else { return false }
        let components = text.split(separator: "/", omittingEmptySubsequences: true)
        return !components.contains("..")
    }

    static func isValidOrcaTarget(_ text: String) -> Bool {
        guard !text.isEmpty, !text.hasPrefix("-"), !text.hasPrefix("@"),
              text.utf8.count <= maxNotifyIdentifierBytes, !hasControl(text)
        else { return false }
        if text.hasPrefix("bot:") {
            let name = String(text.dropFirst(4))
            return !name.isEmpty && name == name.trimmingCharacters(in: .whitespacesAndNewlines) && !hasControl(name)
        }
        for prefix in ["orca_session_id:", "dispatch:", "run:"] {
            if text.hasPrefix(prefix) {
                let value = String(text.dropFirst(prefix.count))
                return !value.isEmpty && !value.hasPrefix("-") && value.unicodeScalars.allSatisfy {
                    $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._:-".unicodeScalars.contains($0))
                }
            }
        }
        // Orca 터미널 핸들(예: `term_...` 또는 ASCII 식별자). 공백·슬래시·제어 문자·선두 `-`/`@` 금지.
        return text.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._:-".unicodeScalars.contains($0))
        }
    }

    static func isValidOrcaChat(_ text: String) -> Bool {
        guard !text.isEmpty, !text.hasPrefix("-"), text.utf8.count <= maxNotifyIdentifierBytes else { return false }
        return text.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0))
        }
    }

    /// 푸시 알림 대상 하나의 형식 검사. 정상이면 nil.
    static func validateNotifyTarget(_ target: ReviewNotifyTarget) -> String? {
        switch target {
        case .paseo(let agentId, let home, _, _):
            guard isValidPaseoAgentID(agentId) else {
                return "notify(paseo)의 agentId가 올바르지 않습니다: \(agentId)"
            }
            if let home, !isValidPaseoHome(home) {
                return "notify(paseo)의 home은 안전한 절대 경로여야 합니다: \(home)"
            }
            return nil
        case .orca(let destination, let chat, let item, _, _):
            guard isValidOrcaTarget(destination) else {
                return "notify(orca)의 target이 올바르지 않습니다: \(destination)"
            }
            if let chat, !isValidOrcaChat(chat) {
                return "notify(orca)의 chat이 올바르지 않습니다: \(chat)"
            }
            if let item, item < 1 {
                return "notify(orca)의 item은 1 이상이어야 합니다."
            }
            return nil
        }
    }
}
