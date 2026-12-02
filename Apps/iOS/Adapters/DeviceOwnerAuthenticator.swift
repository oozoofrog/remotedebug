import LocalAuthentication
import RDModels
import SwiftUI

/// 기기 주인 확인(Face ID·Touch ID·기기 암호)의 결과.
enum OwnerAuthOutcome: Sendable, Equatable {
    case authenticated
    /// 사용자나 시스템이 확인 창을 닫았다. 오류 안내를 띄우지 않는다.
    case cancelled
    /// 확인할 수 없다. 화면에 보일 안내 문구를 담는다.
    case unavailable(String)
}

/// 기기 주인을 확인한다. 시험과 미리보기에서는 가짜로 바꿔 넣는다.
protocol DeviceOwnerAuthenticating: Sendable {
    func authenticate(reason: String) async -> OwnerAuthOutcome
}

/// `LocalAuthentication`으로 Face ID·Touch ID를 묻고, 안 되면 기기 암호로 넘어간다.
struct LocalDeviceOwnerAuthenticator: DeviceOwnerAuthenticating {
    func authenticate(reason: String) async -> OwnerAuthOutcome {
        let context = LAContext()
        do {
            _ = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return .authenticated
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .systemCancel, .appCancel:
                return .cancelled
            case .passcodeNotSet:
                #if targetEnvironment(simulator)
                // 시뮬레이터에는 기기 암호가 없다. 시험할 수 있게 통과시킨다.
                return .authenticated
                #else
                // 실제 기기에서 기기 암호가 없으면 대리 승인을 막는다.
                return .unavailable(String(localized: "기기 암호 또는 Face ID가 설정된 기기에서만 대리 승인할 수 있습니다."))
                #endif
            default:
                return .unavailable(String(localized: "본인 확인을 완료하지 못했습니다. 다시 시도하세요."))
            }
        } catch {
            return .unavailable(String(localized: "본인 확인을 완료하지 못했습니다. 다시 시도하세요."))
        }
    }
}

/// 페어링 대리 승인 결정의 관문. 허용은 기기 주인 확인을 통과해야 보내고, 거부는 바로 보낸다.
@MainActor
enum DelegatedApprovalGate {
    /// - Returns: 화면에 보일 안내 문구. 성공했거나 사용자가 확인을 취소하면 `nil`.
    static func decide(
        request: PendingPairingRequest,
        approve: Bool,
        authenticator: any DeviceOwnerAuthenticating,
        perform: @MainActor (PendingPairingRequest, Bool) async -> String?
    ) async -> String? {
        guard approve else { return await perform(request, false) }
        let reason = String(localized: "새 기기 '\(request.deviceName)'의 페어링을 허용합니다.")
        switch await authenticator.authenticate(reason: reason) {
        case .authenticated:
            return await perform(request, true)
        case .cancelled:
            return nil
        case .unavailable(let message):
            return message
        }
    }
}

extension EnvironmentValues {
    /// 페어링 허용 전에 기기 주인을 확인하는 객체.
    @Entry var ownerAuthenticator: any DeviceOwnerAuthenticating = LocalDeviceOwnerAuthenticator()
}
