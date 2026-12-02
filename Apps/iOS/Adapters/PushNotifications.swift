import Observation
import PhoneClientKit
import RDModels
import UIKit
import UserNotifications

/// 새 빌드·파일 알림(docs/protocol-addenda.md P)의 iOS 쪽: 권한, 원격 알림 등록, 알림 대리자.
///
/// 앱 대리자가 받은 기기 토큰과 알림을 누른 목적지를 들고 있다가, 화면과 모델이 준비되면 넘긴다
/// (앱이 꺼진 상태에서 알림을 눌러 시작하면 화면보다 먼저 온다).
@MainActor
@Observable
final class PushNotifications: NSObject {
    static let shared = PushNotifications()

    /// 알림이나 동작 버튼을 눌러 할 일. 화면이 받아 처리하면 `nil`로 돌린다.
    var pendingOpen: PushOpen?
    /// 누른 페어링 요청 알림(`rd.kind == "pairing"`). 화면이 승인 시트를 열고 `nil`로 돌린다.
    var pendingPairingOpen: PairingPushOpen?
    /// 받은 기기 토큰(16진수). 받는 쪽이 정해지기 전에 오면 들고 있다.
    @ObservationIgnored private var pendingToken: String?
    /// 기기 토큰을 받을 곳(모델).
    @ObservationIgnored var onToken: (@MainActor (String) -> Void)? {
        didSet { deliverToken() }
    }
    /// 앱이 앞에 있을 때 알림이 왔다.
    @ObservationIgnored var onForeground: (@MainActor () -> Void)?
    /// 진단 로그에 남길 줄.
    @ObservationIgnored var onLog: (@MainActor (String) -> Void)?
    /// 잠금 화면의 승인·보류 버튼(docs/protocol-addenda.md U.7). 앱을 열지 않고 Mac에 답을 보낸다.
    @ObservationIgnored var onBackgroundDecision: (@MainActor (PushOpen) async -> ReviewSubmitOutcome)? {
        didSet { deliverBackgroundDecisions() }
    }
    /// 받는 쪽이 정해지기 전에 온 버튼(앱이 꺼져 있다 깨어난 경우).
    @ObservationIgnored private var pendingDecisions: [(PushOpen, String, () -> Void)] = []

    /// 알림 권한을 묻는다. 이미 정해졌으면 묻지 않고 그 값을 돌려준다. 허용(임시 허용 포함)이면 `true`.
    func requestAuthorization() async -> Bool {
        let center = UNUserNotificationCenter.current()
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .denied:
            return false
        case .notDetermined:
            return (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        @unknown default:
            return false
        }
    }

    /// 권한을 묻지 않고 지금 허용돼 있는지만 본다.
    func isAuthorized() async -> Bool {
        switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral: true
        default: false
        }
    }

    /// 사용자가 iOS 설정에서 알림을 거부했다.
    func isDenied() async -> Bool {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
    }

    /// iOS에 원격 알림 등록을 요청한다. 토큰은 앱 대리자로 온다(앱을 시작할 때마다 바뀔 수 있다).
    func registerForRemoteNotifications() {
        UIApplication.shared.registerForRemoteNotifications()
    }

    /// 앱 대리자가 받은 기기 토큰.
    func receive(deviceToken: Data) {
        pendingToken = deviceToken.map { String(format: "%02x", $0) }.joined()
        deliverToken()
    }

    /// iOS가 원격 알림 등록에 실패했다(시뮬레이터, 프로비저닝에 알림 권한이 없음 등). 진단 로그에만 남긴다.
    func registrationFailed(_ error: any Error) {
        onLog?("원격 알림 등록 실패: \(error.localizedDescription)")
    }

    private func deliverToken() {
        guard let token = pendingToken, let onToken else { return }
        pendingToken = nil
        onToken(token)
    }

    fileprivate func open(_ open: PushOpen) {
        pendingOpen = open
    }

    fileprivate func openPairing(_ open: PairingPushOpen) {
        pendingPairingOpen = open
    }

    /// 분류마다 동작 버튼을 등록한다. 모두 앱을 앞으로 가져온다(설치 창과 링크 열기는 앱이 앞에 있어야 한다).
    func registerCategories() {
        func action(_ id: PushActionID, _ title: String) -> UNNotificationAction {
            UNNotificationAction(identifier: id.rawValue, title: title, options: [.foreground])
        }
        func category(_ id: PushCategory, _ actions: [UNNotificationAction]) -> UNNotificationCategory {
            UNNotificationCategory(identifier: id.rawValue, actions: actions, intentIdentifiers: [], options: [])
        }
        // 분류를 빠뜨리지 않도록 모든 분류를 switch로 돈다.
        let categories = PushCategory.allCases.map { id -> UNNotificationCategory in
            switch id {
            case .build:
                category(.build, [action(.install, String(localized: "설치")), action(.show, String(localized: "빌드 목록 보기"))])
            case .link:
                category(.link, [action(.openLink, String(localized: "링크 열기")), action(.show, String(localized: "파일 목록 보기"))])
            case .file:
                category(.file, [action(.download, String(localized: "받기")), action(.show, String(localized: "파일 목록 보기"))])
            // 승인·보류는 잠금을 푼 뒤(Face ID·암호) 앱을 열지 않고 보낸다. 수정 요청은 메모가 필요해 앱에서 한다.
            case .review:
                category(.review, [
                    action(.reviewOpen, String(localized: "검토 열기")),
                    UNNotificationAction(identifier: PushActionID.reviewApprove.rawValue, title: String(localized: "승인"), options: [.authenticationRequired]),
                    UNNotificationAction(identifier: PushActionID.reviewHold.rawValue, title: String(localized: "보류"), options: [.authenticationRequired]),
                ])
            // 필수 체크리스트·후보 선택이 있는 검토는 잠금 화면 원탭 승인을 빼고 앱에서 확인하도록 유도한다.
            case .reviewInspect:
                category(.reviewInspect, [
                    action(.reviewOpen, String(localized: "검토 열기")),
                    UNNotificationAction(identifier: PushActionID.reviewHold.rawValue, title: String(localized: "보류"), options: [.authenticationRequired]),
                ])
            // 페어링 허용은 새 기기 화면의 확인 숫자와 견줘야 하므로 잠금 화면에서 바로 허용하지 않고 앱에서 한다.
            case .pairing:
                category(.pairing, [action(.show, String(localized: "페어링 요청 보기"))])
            }
        }
        UNUserNotificationCenter.current().setNotificationCategories(Set(categories))
    }

    fileprivate func arrivedInForeground() {
        onForeground?()
    }

    /// 백그라운드 답을 보낸다. iOS가 앱을 멈추기 전에 끝내도록 백그라운드 작업으로 감싸고, 끝나면 결과를 알림으로 보인다.
    fileprivate func decideInBackground(_ open: PushOpen, notificationID: String, done: @escaping () -> Void) {
        guard let handler = onBackgroundDecision else {
            pendingDecisions.append((open, notificationID, done))
            return
        }
        var task = UIBackgroundTaskIdentifier.invalid
        var completed = false
        @MainActor func finish() {
            guard !completed else { return }
            completed = true
            done()
            if task != .invalid {
                UIApplication.shared.endBackgroundTask(task)
                task = .invalid
            }
        }
        task = UIApplication.shared.beginBackgroundTask(withName: "rd.review.decision") {
            if Thread.isMainThread {
                MainActor.assumeIsolated { finish() }
            } else {
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated { finish() }
                }
            }
        }
        Task { @MainActor in
            let outcome = await handler(open)
            await Self.report(outcome, open: open, notificationID: notificationID)
            finish()
        }
    }

    private func deliverBackgroundDecisions() {
        guard onBackgroundDecision != nil else { return }
        let waiting = pendingDecisions
        pendingDecisions = []
        for (open, id, done) in waiting { decideInBackground(open, notificationID: id, done: done) }
    }

    /// 결과 알림. 보냈으면 원래 알림을 지운다.
    private static func report(_ outcome: ReviewSubmitOutcome, open: PushOpen, notificationID: String) async {
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.threadIdentifier = "rd.review"
        content.userInfo = ["rd": ["kind": "review", "id": open.id ?? ""]]
        switch outcome {
        case .sent(let item):
            center.removeDeliveredNotifications(withIdentifiers: [notificationID])
            content.title = open.action == .approve ? String(localized: "승인했습니다") : String(localized: "보류했습니다")
            content.body = item.title
        case .queued:
            content.title = String(localized: "Mac에 보내지 못했습니다")
            content.body = String(localized: "앱을 열면 다시 보냅니다.")
        case .changed:
            content.title = String(localized: "검토 항목이 바뀌었습니다")
            content.body = String(localized: "앱에서 새 수정본을 확인하세요.")
        case .closed:
            content.title = String(localized: "이미 처리된 검토입니다")
        case .verificationIncomplete(let detail):
            content.title = String(localized: "앱에서 확인이 필요합니다")
            content.body = detail
        case .draftConflict:
            content.title = String(localized: "초안이 변경되었습니다")
            content.body = String(localized: "앱에서 최신 내용을 확인하세요.")
        case .notPaired:
            content.title = String(localized: "이 iPhone은 Mac의 허용 목록에 없습니다")
        case .failed(let message):
            content.title = String(localized: "답을 보내지 못했습니다")
            content.body = message
        }
        let request = UNNotificationRequest(identifier: "rd.review.result." + (open.id ?? UUID().uuidString), content: content, trigger: nil)
        try? await center.add(request)
    }
}

extension PushNotifications: UNUserNotificationCenterDelegate {
    // 완료 처리기 형태를 쓴다. `async` 형태는 Swift가 완료 처리기를 메인 스레드 밖에서 불러 UIKit이 앱을 종료시킨다.

    /// 앱이 앞에 있어도 배너·알림 목록·소리를 띄우고 목록을 새로 받는다.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        nonisolated(unsafe) let done = completionHandler
        DispatchQueue.main.async {
            self.arrivedInForeground()
            done([.banner, .list, .sound])
        }
    }

    /// 알림이나 동작 버튼을 눌렀다. `rd.kind`에 맞는 탭으로 가고, 버튼이면 그 일을 한다.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        let pairing = PairingPushOpen(userInfo: userInfo)
        let open = PushOpen(userInfo: userInfo, actionIdentifier: response.actionIdentifier)
        let notificationID = response.notification.request.identifier
        nonisolated(unsafe) let done = completionHandler
        DispatchQueue.main.async {
            // 페어링 요청: 승인 시트를 연다.
            if let pairing {
                self.openPairing(pairing)
                done()
                return
            }
            // 승인·보류: 앱을 앞으로 가져오지 않는다. 일이 끝난 뒤에 완료 처리기를 부른다.
            if open.action.isBackgroundDecision {
                self.decideInBackground(open, notificationID: notificationID, done: done)
                return
            }
            self.open(open)
            done()
        }
    }
}

/// 페어링 요청 알림(`rd.kind == "pairing"`, issue #1)을 눌러 할 일. `requestID`는 `rd.id`(없을 수 있다).
struct PairingPushOpen: Equatable, Sendable {
    var requestID: String?

    /// 페어링 요청 알림이 아니면 `nil`.
    init?(userInfo: [AnyHashable: Any]) {
        let rd = userInfo["rd"] as? [AnyHashable: Any]
        guard rd?["kind"] as? String == "pairing" else { return nil }
        requestID = (rd?["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }
}
