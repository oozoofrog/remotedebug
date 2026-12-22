import Foundation

/// 호스트 REST 호출 실패. 호스트 오류 본문(protocol §8)이면 `status`·`code`·`message`가 그대로 들어 있고,
/// 클라이언트에서 판정한 실패(연결 실패 등)는 `status == 0`이다.
public struct HostAPIError: Error, Equatable, Sendable {
    public var status: Int
    public var code: String
    /// 호스트가 보낸 설명(디버깅용). 화면에는 `userMessage`를 쓴다.
    public var message: String

    public init(status: Int, code: String, message: String) {
        self.status = status
        self.code = code
        self.message = message
    }

    // 클라이언트 판정 코드
    public static let connectionFailedCode = "connection_failed"
    public static let protocolMismatchCode = "protocol_mismatch"
    public static let invalidResponseCode = "invalid_response"
    /// 제한 시간 안에 응답이 오지 않았다. 연결 실패의 한 종류로 다룬다(`isConnectionFailure`).
    public static let timedOutCode = "timed_out"
    /// 받은 파일의 크기나 SHA-256이 목록과 다르다.
    public static let fileMismatchCode = "file_mismatch"
    /// 다른 앱의 VPN으로 보낸 요청을 Mac이 거절했고, 그 노드를 이 기기에 묶지 못했다(docs/protocol-addenda.md S).
    /// `message`에는 묶지 못한 이유(호스트 오류 코드 등)가 들어 있다.
    public static let otherVPNUnlinkedCode = "other_vpn_unlinked"

    static func connectionFailed(_ detail: String) -> HostAPIError {
        HostAPIError(status: 0, code: connectionFailedCode, message: detail)
    }

    static func timedOut(_ detail: String) -> HostAPIError {
        HostAPIError(status: 0, code: timedOutCode, message: detail)
    }

    static func protocolMismatch(_ detail: String) -> HostAPIError {
        HostAPIError(status: 0, code: protocolMismatchCode, message: detail)
    }

    static func invalidResponse(status: Int, _ detail: String) -> HostAPIError {
        HostAPIError(status: status, code: invalidResponseCode, message: detail)
    }

    /// 연결 실패나 응답 시간 초과. 진행 확인(폴링)은 이 오류를 일시적인 것으로 보고 다시 시도한다.
    public var isConnectionFailure: Bool { code == Self.connectionFailedCode || code == Self.timedOutCode }

    /// 사용자에게 보여 줄 한국어 안내(사실 + 다음 행동).
    public var userMessage: String {
        switch code {
        case "not_paired":
            String(localized: "이 iPhone은 Mac에서 승인되지 않았습니다. 다시 페어링하세요.")
        case Self.otherVPNUnlinkedCode:
            String(localized: "다른 앱의 VPN(공식 Tailscale 앱 등)으로는 이 Mac에 연결하지 못했습니다. 위쪽의 Mac 이름을 누른 뒤 ‘이 앱으로 VPN 가져오기’를 누르세요.")
        case "node_login_mismatch":
            String(localized: "다른 앱의 VPN이 Mac과 다른 Tailscale 계정으로 로그인되어 있습니다. 같은 계정으로 로그인하거나, 위쪽의 Mac 이름을 누른 뒤 ‘이 앱으로 VPN 가져오기’를 누르세요.")
        case "account_join_off":
            String(localized: "이 Mac은 같은 Tailscale 계정의 기기를 페어링 없이 받지 않습니다. Mac 앱 설정 > 고급에서 ‘같은 Tailscale 계정의 기기는 페어링 없이 연결’을 켜거나, Mac의 QR 코드로 페어링하세요.")
        case "account_join_blocked":
            String(localized: "Mac의 기기 목록에서 이 기기를 제거했습니다. 다시 쓰려면 Mac의 QR 코드로 페어링하세요.")
        case "account_mismatch":
            String(localized: "이 기기와 Mac의 Tailscale 계정이 다르거나, 둘 중 하나가 태그가 붙은 노드입니다. Mac의 QR 코드로 페어링하세요.")
        case "pair_code_invalid":
            String(localized: "페어링 코드가 맞지 않거나 만료되었습니다. Mac에 표시된 코드를 확인하고 다시 입력하세요.")
        case "too_many_attempts":
            String(localized: "코드를 너무 많이 틀렸습니다. Mac에서 새 페어링 코드를 연 뒤 다시 시도하세요.")
        case "token_invalid":
            String(localized: "설치 세션을 확인할 수 없습니다. 다시 설치하세요.")
        case "session_expired":
            String(localized: "설치 세션이 만료되었습니다. 다시 설치하세요.")
        case "build_not_found":
            String(localized: "Mac에 이 빌드가 없습니다. 목록을 새로고침하세요.")
        case "resource_not_found":
            String(localized: "Mac에서 이 파일을 지웠습니다. 목록을 새로고침하세요.")
        case Self.fileMismatchCode:
            String(localized: "받은 파일이 Mac의 파일과 다릅니다. 다시 받으세요.")
        case "build_changed":
            String(localized: "Mac에서 빌드가 바뀌었습니다. 목록을 새로고침하세요.")
        case "not_debug_build":
            String(localized: "디버그 빌드가 아니라서 설치할 수 없습니다. Mac에서 Debug 빌드를 게시하세요.")
        case "not_found", "method_not_allowed", "bad_request":
            String(localized: "Mac 앱이 이 요청을 처리하지 못했습니다. iPhone 앱과 Mac 앱을 최신 버전으로 맞추세요.")
        case "internal":
            String(localized: "Mac 앱에서 오류가 났습니다. 잠시 뒤 다시 시도하세요.")
        case Self.connectionFailedCode, Self.timedOutCode:
            String(localized: "Mac에 연결할 수 없습니다. iPhone의 VPN이 켜져 있는지, Mac 앱이 공유 중인지 확인하세요.")
        case Self.protocolMismatchCode:
            String(localized: "Mac 앱과 앱 버전이 맞지 않습니다. iPhone 앱과 Mac 앱을 최신 버전으로 맞추세요.")
        default:
            String(localized: "Mac에서 알 수 없는 응답을 받았습니다. 잠시 뒤 다시 시도하세요.")
        }
    }

    public static let reachableConnectionFailedMessage = String(localized: "Mac에 연결할 수 없습니다. Mac이 깨어 있고 공유 중인지 확인한 뒤 다시 시도하세요.")
    public static let reachableTimedOutMessage = String(localized: "제한 시간 안에 Mac 응답을 다 받지 못했습니다. 네트워크가 느리거나 Mac이 잠들어 있을 수 있으니 잠시 뒤 다시 시도하세요.")

    /// 이미 VPN이나 직접 연결이 살아 있을 때는 "iPhone의 VPN이 켜져 있는지" 안내 대신 Mac 상태 확인을 권한다.
    public static func displayMessage(for message: String, code: String? = nil, isHostReachable: Bool) -> String {
        guard isHostReachable else { return message }
        if code == timedOutCode { return reachableTimedOutMessage }
        let genericConnection = HostAPIError(status: 0, code: connectionFailedCode, message: "").userMessage
        if code == connectionFailedCode || message == genericConnection {
            return reachableConnectionFailedMessage
        }
        return message
    }
}

extension HostAPIError: LocalizedError {
    /// `localizedDescription`과 SwiftUI 알림이 `userMessage`를 보이게 한다.
    public var errorDescription: String? { userMessage }
}
