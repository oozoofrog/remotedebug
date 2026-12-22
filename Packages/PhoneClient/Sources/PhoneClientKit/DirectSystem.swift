import CryptoKit
import Foundation
import Network
import Security

// 같은 네트워크 직접 연결(docs/protocol-addenda.md O)이 시스템에 닿는 부분:
// Keychain 보관, Bonjour 찾기, 네트워크 경로, 공개 키를 고정한 TLS 전송.

// MARK: 공개 키 고정

/// 인증서의 SubjectPublicKeyInfo SHA-256(base64). Mac의 직접 연결 키는 P-256이다.
public enum SPKIPin {
    /// P-256 공개 키의 SubjectPublicKeyInfo 머리(뒤에 65바이트 점이 붙는다).
    private static let p256Header: [UInt8] = [
        0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
        0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00,
    ]

    /// P-256 키가 아니면 `nil`(고정 값과 맞을 수 없다).
    public static func hash(of certificate: SecCertificate) -> String? {
        guard let key = SecCertificateCopyKey(certificate),
              let attributes = SecKeyCopyAttributes(key) as? [CFString: Any],
              attributes[kSecAttrKeyType] as? String == (kSecAttrKeyTypeECSECPrimeRandom as String),
              attributes[kSecAttrKeySizeInBits] as? Int == 256,
              let point = SecKeyCopyExternalRepresentation(key, nil) as Data?, point.count == 65
        else { return nil }
        return Data(SHA256.hash(data: Data(p256Header) + point)).base64EncodedString()
    }

    /// 서버가 낸 인증서(체인의 첫째)의 공개 키가 `pin`과 같은가. 이름·만료·시스템 신뢰는 보지 않는다.
    public static func matches(_ trust: SecTrust, pin: String) -> Bool {
        guard !pin.isEmpty, let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
              let found = hash(of: leaf) else { return false }
        // 길이가 같은 두 base64 문자열을 시간 차 없이 비교한다.
        let a = Array(found.utf8), b = Array(pin.utf8)
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

/// 공개 키가 고정 값과 같을 때만 TLS 연결을 받아들인다. 다르면 연결 단계에서 끊으므로 요청 헤더(토큰)는 나가지 않는다.
private final class PinnedDelegate: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    let pin: String
    /// `send`의 데이터 작업. 작업별 대리자를 쓰지 않으므로 고정 값 확인은 늘 이 대리자가 한다.
    let tracker = ProgressTaskTracker()
    private let lock = NSLock()
    private var progress: [Int: FileDownloader.Progress] = [:]

    init(pin: String) { self.pin = pin }

    func setProgress(_ handler: FileDownloader.Progress?, for task: URLSessionTask) {
        lock.withLock { progress[task.taskIdentifier] = handler }
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust, SPKIPin.matches(trust, pin: pin)
        else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        tracker.received(response, for: dataTask)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        tracker.received(data, for: dataTask)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        tracker.completed(task, error: error)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        lock.withLock { progress[downloadTask.taskIdentifier] }?(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}

/// 직접 연결용 전송. `https://<LAN IP>:<포트>`에 연결하고 공개 키 고정만으로 서버를 확인한다(TLS 1.3).
///
/// 파일은 앱이 떠 있는 동안만 받는 세션으로 받는다. 시스템 백그라운드 세션은 앱이 멈춘 사이의
/// 서버 신뢰 확인을 이 고정 값으로 처리한다고 보장할 수 없어서 쓰지 않는다. 끊긴 전송은 같은 `key`로
/// 다시 받을 때 이어 받는다(Range).
public final class PinnedURLSessionTransport: HTTPTransport, @unchecked Sendable {
    private let session: URLSession
    private let delegate: PinnedDelegate
    private let maximumTimeout: TimeInterval
    private let lock = NSLock()
    private var resumeData: [String: Data] = [:]

    public init(pin: String, maximumTimeout: TimeInterval = 120) {
        self.maximumTimeout = maximumTimeout
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = maximumTimeout
        config.timeoutIntervalForResource = 6 * 60 * 60
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.waitsForConnectivity = false
        // 직접 연결은 같은 네트워크에서만 쓴다. 셀룰러로 사설 주소에 나가지 않는다.
        config.allowsCellularAccess = false
        config.tlsMinimumSupportedProtocolVersion = .TLSv13
        // 시스템 프록시(다른 VPN 앱의 프록시 설정 등)로 토큰이 나가지 않게 한다.
        config.connectionProxyDictionary = [:]
        delegate = PinnedDelegate(pin: pin)
        session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let limit = min(max(request.timeoutInterval, 0.2), maximumTimeout)
        do {
            return try await delegate.tracker.send(request, on: session, stallTimeout: limit, maximumTimeout: maximumTimeout,
                                                   totalDeadline: ContinuousClock.now.advanced(by: .seconds(maximumTimeout)))
        } catch let error as URLError where error.code == .cancelled && !Task.isCancelled {
            // 부른 쪽도 멈춤 감시도 취소하지 않았는데 취소로 끝났다: 공개 키가 고정 값과 달라 연결을 끊은 것이다.
            // 취소가 아니라 연결 실패로 알려야 VPN 경로로 넘어간다.
            throw URLError(.serverCertificateUntrusted)
        }
    }

    public func download(_ request: URLRequest, key: String, context: Data?, progress: @escaping FileDownloader.Progress) async throws -> (URL, HTTPURLResponse) {
        let resume = lock.withLock { resumeData.removeValue(forKey: key) }
        let task = resume.map { session.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: request)
        delegate.setProgress(progress, for: task)
        defer { delegate.setProgress(nil, for: task) }
        let cancelled = CancelFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(URL, HTTPURLResponse), any Error>) in
                let kept = FileManager.default.temporaryDirectory.appendingPathComponent("rd-download-\(UUID().uuidString)")
                let box = DownloadBox(kept: kept, cancelled: cancelled, continuation: continuation) { [weak self] data in
                    guard let self, let data else { return }
                    self.lock.withLock { self.resumeData[key] = data }
                }
                task.delegate = box
                task.resume()
            }
        } onCancel: {
            cancelled.set()
            task.cancel { [weak self] data in
                guard let self, let data else { return }
                self.lock.withLock { self.resumeData[key] = data }
            }
        }
    }
}

/// 부른 쪽이 내려받기를 취소했는가. 공개 키가 달라 끊긴 것(이것도 "취소"로 온다)과 구분한다.
private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

/// 내려받기 하나의 끝을 기다린다. 파일은 완료 콜백 안에서 옮겨야 남는다.
private final class DownloadBox: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let kept: URL
    private let keepResume: @Sendable (Data?) -> Void
    private let cancelled: CancelFlag
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(URL, HTTPURLResponse), any Error>?
    private var moved = false

    init(kept: URL, cancelled: CancelFlag, continuation: CheckedContinuation<(URL, HTTPURLResponse), any Error>,
         keepResume: @escaping @Sendable (Data?) -> Void) {
        self.kept = kept
        self.cancelled = cancelled
        self.continuation = continuation
        self.keepResume = keepResume
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let ok = (try? FileManager.default.moveItem(at: location, to: kept)) != nil
        lock.withLock { moved = ok }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        (session.delegate as? PinnedDelegate)?.urlSession(session, downloadTask: downloadTask, didWriteData: bytesWritten,
                                                          totalBytesWritten: totalBytesWritten, totalBytesExpectedToWrite: totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        // 작업별 대리자가 있어도 고정 값 확인은 세션 대리자와 같아야 한다.
        guard let pinned = session.delegate as? PinnedDelegate else { return (.cancelAuthenticationChallenge, nil) }
        return await pinned.urlSession(session, didReceive: challenge)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard let pinned = session.delegate as? PinnedDelegate else { return (.cancelAuthenticationChallenge, nil) }
        return await pinned.urlSession(session, didReceive: challenge)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (continuation, moved) = lock.withLock { () -> (CheckedContinuation<(URL, HTTPURLResponse), any Error>?, Bool) in
            defer { self.continuation = nil }
            return (self.continuation, self.moved)
        }
        guard let continuation else { return }
        if let error {
            if moved { try? FileManager.default.removeItem(at: kept) }
            keepResume((error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data)
            if (error as? URLError)?.code == .cancelled {
                // 부른 쪽의 취소가 아니면 공개 키가 달라 끊은 것이다(연결 실패로 알린다).
                continuation.resume(throwing: cancelled.isSet ? CancellationError() : URLError(.serverCertificateUntrusted))
            } else {
                continuation.resume(throwing: error)
            }
        } else if moved, let response = task.response as? HTTPURLResponse {
            continuation.resume(returning: (kept, response))
        } else {
            if moved { try? FileManager.default.removeItem(at: kept) }
            continuation.resume(throwing: URLError(.badServerResponse))
        }
    }
}

/// 공개 키를 고정한 `URLSession` 전송을 만든다.
public struct PinnedTransportFactory: DirectTransportMaking {
    public init() {}
    public func transport(pin: String) -> any HTTPTransport { PinnedURLSessionTransport(pin: pin) }
}

// MARK: Keychain

/// 등록 값을 Keychain에 둔다(`AfterFirstUnlockThisDeviceOnly`: 백업·다른 기기로 옮겨지지 않는다).
///
/// `accessGroup`(App Group 이름)을 주면 두 iPhone 앱이 같은 항목을 쓴다. 그 그룹을 쓸 수 없는 빌드
/// (권한 없음, 시뮬레이터)에서는 이 앱만의 항목으로 저장한다.
public struct KeychainDirectCredentialStore: DirectCredentialStoring {
    public static let service = "RemoteDebug.direct"
    private static let account = "credential"
    private let accessGroup: String?

    public init(accessGroup: String? = nil) {
        self.accessGroup = accessGroup
    }

    private func query(group: String?) -> [CFString: Any] {
        var q: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: Self.service,
            kSecAttrAccount: Self.account,
            kSecUseDataProtectionKeychain: true,
        ]
        if let group { q[kSecAttrAccessGroup] = group }
        return q
    }

    /// 공용 그룹을 먼저, 없으면 이 앱만의 항목을 본다.
    private var groups: [String?] { accessGroup == nil ? [nil] : [accessGroup, nil] }

    public func load() -> DirectCredential? {
        for group in groups {
            var q = query(group: group)
            q[kSecReturnData] = true
            q[kSecMatchLimit] = kSecMatchLimitOne
            var out: CFTypeRef?
            guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data,
                  let value = try? JSONDecoder().decode(DirectCredential.self, from: data) else { continue }
            return value
        }
        return nil
    }

    public func save(_ credential: DirectCredential) {
        guard let data = try? JSONEncoder().encode(credential) else { return }
        for group in groups {
            let q = query(group: group)
            let attributes: [CFString: Any] = [kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
            var status = SecItemUpdate(q as CFDictionary, attributes as CFDictionary)
            if status == errSecItemNotFound {
                status = SecItemAdd(q.merging(attributes) { $1 } as CFDictionary, nil)
            }
            if status == errSecSuccess { return }
        }
    }

    public func clear() {
        for group in groups { SecItemDelete(query(group: group) as CFDictionary) }
    }
}

// MARK: 네트워크 경로

/// Wi-Fi(또는 유선)에 붙어 있는지, 케이블이 꽂혀 있는지 지켜본다. 바뀌면 `onChange`를 부른다.
public final class LocalNetworkMonitor: LocalNetworkChecking, @unchecked Sendable {
    private let wifi = NWPathMonitor(requiredInterfaceType: .wifi)
    private let wired = NWPathMonitor(requiredInterfaceType: .wiredEthernet)
    private let lock = NSLock()
    private var wifiUp = false
    private var wiredUp = false
    private var cable = false
    private var started = false
    private var handler: (@Sendable () -> Void)?

    public init() {}

    deinit {
        wifi.cancel()
        wired.cancel()
    }

    public var isOnLocalNetwork: Bool { lock.withLock { !started || wifiUp || wiredUp } }
    public var isCablePlugged: Bool { lock.withLock { cable } }

    /// 지켜보기 시작한다. 첫 결과가 오기 전에는 붙어 있다고 본다(찾아보고 없으면 VPN 경로로 간다).
    public func start(onChange: @escaping @Sendable () -> Void) {
        lock.withLock { handler = onChange }
        let queue = DispatchQueue(label: "RemoteDebug.direct.path")
        wifi.pathUpdateHandler = { [weak self] path in self?.update(wifi: path.status == .satisfied, wired: nil) }
        wired.pathUpdateHandler = { [weak self] path in self?.update(wifi: nil, wired: path.status == .satisfied) }
        wifi.start(queue: queue)
        wired.start(queue: queue)
    }

    /// 케이블을 꽂거나 뽑았다(앱이 충전 상태로 알아낸다). 바뀌면 `onChange`를 부른다:
    /// 꽂으면 케이블 경로를 찾고, 뽑으면 쓰던 케이블 경로를 버린다.
    public func setCablePlugged(_ plugged: Bool) {
        let handler = lock.withLock { () -> (@Sendable () -> Void)? in
            guard cable != plugged else { return nil }
            cable = plugged
            return self.handler
        }
        handler?()
    }

    private func update(wifi: Bool?, wired: Bool?) {
        // 붙어 있는지가 바뀔 때만 알린다(같은 상태의 반복 알림으로 찾은 경로를 버리지 않는다).
        let handler = lock.withLock { () -> (@Sendable () -> Void)? in
            let before = started ? (wifiUp || wiredUp) : nil
            started = true
            if let wifi { wifiUp = wifi }
            if let wired { wiredUp = wired }
            return before == (wifiUp || wiredUp) ? nil : self.handler
        }
        handler?()
    }
}

// MARK: Bonjour

/// `_remotedebug._tcp`에서 저장해 둔 식별자의 광고만 찾는다. 로컬 네트워크 권한이 없으면 조용히 `nil`.
///
/// 광고가 USB 케이블의 인터페이스에도 보이면 그쪽으로 먼저 연결해 본다(Wi-Fi가 꺼져 있어도 된다).
public struct BonjourDirectBrowser: DirectBrowsing {
    public static let serviceType = "_remotedebug._tcp"

    public init() {}

    public func find(directId: String, timeout: Duration) async -> DirectEndpoint? {
        let search = BonjourSearch(directId: directId)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                search.start(timeout: timeout, continuation: continuation)
            }
        } onCancel: {
            search.finish(nil)
        }
    }
}

extension DirectInterface {
    init(_ interface: NWInterface) {
        let kind: DirectInterfaceKind = switch interface.type {
        case .wifi: .wifi
        case .wiredEthernet: .wired
        case .cellular: .cellular
        case .loopback: .loopback
        default: .other
        }
        self.init(name: interface.name, kind: kind)
    }
}

private final class BonjourSearch: @unchecked Sendable {
    /// 광고를 처음 본 뒤 다른 인터페이스의 결과(케이블)가 더 오기를 기다리는 시간.
    private static let settle = 0.2
    /// 케이블 인터페이스 하나에 연결해 보는 시간.
    private static let cableAttempt = 0.7

    private let directId: String
    private let queue = DispatchQueue(label: "RemoteDebug.direct.browse")
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var continuation: CheckedContinuation<DirectEndpoint?, Never>?
    private var done = false
    /// 광고의 최신 결과(서비스 이름과 보이는 인터페이스).
    private var match: NWBrowser.Result?
    private var resolving = false

    init(directId: String) { self.directId = directId }

    func start(timeout: Duration, continuation: CheckedContinuation<DirectEndpoint?, Never>) {
        queue.async {
            if self.done { return continuation.resume(returning: nil) }
            self.continuation = continuation
            let browser = NWBrowser(for: .bonjour(type: BonjourDirectBrowser.serviceType, domain: nil), using: .tcp)
            self.browser = browser
            browser.stateUpdateHandler = { [weak self] state in
                switch state {
                case .failed, .cancelled: self?.complete(nil)
                // 권한이 없으면(정책 거부) 기다려도 결과가 오지 않는다.
                case .waiting: self?.complete(nil)
                default: break
                }
            }
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                guard let self, !self.done, !self.resolving else { return }
                for result in results {
                    if case .service(let name, _, _, _) = result.endpoint, name == self.directId {
                        let first = self.match == nil
                        self.match = result
                        // 인터페이스마다 결과가 따로 온다. 잠깐 모은 뒤 케이블부터 연결해 본다.
                        if first { self.queue.asyncAfter(deadline: .now() + Self.settle) { [weak self] in self?.resolveMatch() } }
                        return
                    }
                }
            }
            browser.start(queue: self.queue)
            let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
            self.queue.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.complete(nil) }
        }
    }

    private func resolveMatch() {
        guard !done, !resolving, let match, case .service(let name, let type, let domain, _) = match.endpoint else { return }
        resolving = true
        let wanted = Set(DirectResolution.cableCandidates(match.interfaces.map(DirectInterface.init)).map(\.name))
        let cables = match.interfaces.filter { wanted.contains($0.name) }.sorted { $0.name < $1.name }
        attempt(cables: cables[...], name: name, type: type, domain: domain, fallback: match.endpoint)
    }

    /// 케이블 인터페이스를 차례로 시도하고, 다 안 되면 인터페이스를 고르지 않고 IPv4로 연결한다(같은 네트워크).
    private func attempt(cables: ArraySlice<NWInterface>, name: String, type: String, domain: String, fallback: NWEndpoint) {
        guard !done else { return }
        guard let interface = cables.first else {
            resolve(fallback, interface: nil) { [weak self] in self?.complete(nil) }
            return
        }
        let endpoint = NWEndpoint.service(name: name, type: type, domain: domain, interface: interface)
        let token = resolve(endpoint, interface: interface) { [weak self] in
            self?.attempt(cables: cables.dropFirst(), name: name, type: type, domain: domain, fallback: fallback)
        }
        queue.asyncAfter(deadline: .now() + Self.cableAttempt) { [weak self] in
            // 그사이 끝나지 않았으면 이 시도를 버리고 다음으로 간다(취소가 실패로 이어진다).
            guard let self, !self.done, self.connection === token else { return }
            token.cancel()
        }
    }

    /// 서비스 이름을 주소와 포트로 바꾼다(TCP 연결만 열었다 닫는다. 아무것도 보내지 않는다).
    /// `interface`를 주면 그 인터페이스로만 연결한다(케이블). 아니면 IPv4로만 연결한다.
    @discardableResult
    private func resolve(_ endpoint: NWEndpoint, interface: NWInterface?, onFailure: @escaping @Sendable () -> Void) -> NWConnection {
        let parameters = NWParameters.tcp
        parameters.prohibitedInterfaceTypes = [.cellular]
        if let interface {
            parameters.requiredInterface = interface
        } else {
            (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        }
        let connection = NWConnection(to: endpoint, using: parameters)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.connection === connection else { return }
            switch state {
            case .ready:
                let used = interface ?? connection.currentPath?.availableInterfaces.first
                if let found = Self.endpoint(of: connection, interface: used) {
                    self.complete(found)
                } else {
                    self.connection = nil
                    connection.cancel()
                    onFailure()
                }
            case .failed, .cancelled:
                self.connection = nil
                connection.cancel()
                onFailure()
            default:
                break
            }
        }
        connection.start(queue: queue)
        return connection
    }

    private static func endpoint(of connection: NWConnection, interface: NWInterface?) -> DirectEndpoint? {
        guard case .hostPort(let host, let port)? = connection.currentPath?.remoteEndpoint else { return nil }
        let address: String
        switch host {
        // "192.168.0.10%en0"처럼 인터페이스가 붙으면 뗀다. 케이블의 IPv6 주소에는 규칙이 다시 붙인다.
        case .ipv4(let value): address = "\(value)".split(separator: "%").first.map(String.init) ?? ""
        case .ipv6(let value): address = "\(value)".split(separator: "%").first.map(String.init) ?? ""
        default: return nil
        }
        return DirectResolution.endpoint(address: address, port: Int(port.rawValue), interface: interface.map(DirectInterface.init))
    }

    func finish(_ value: DirectEndpoint?) {
        queue.async { self.complete(value) }
    }

    private func complete(_ value: DirectEndpoint?) {
        guard !done else { return }
        done = true
        browser?.cancel()
        let open = connection
        connection = nil
        open?.cancel()
        browser = nil
        continuation?.resume(returning: value)
        continuation = nil
    }
}
