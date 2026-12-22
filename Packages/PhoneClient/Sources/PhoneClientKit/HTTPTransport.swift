import Foundation
import Synchronization

/// HTTP 요청 하나를 보내고 응답을 받는다. 테스트는 가짜 구현을 넣는다.
/// 구현은 `URLRequest.timeoutInterval` 동안 아무것도 오지 않으면 `URLError(.timedOut)`으로 끊는다. 받는 중인 응답은 끊지 않는다.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
    /// 본문을 임시 파일로 받는다. 돌려준 파일은 부른 쪽이 옮기거나 지운다.
    /// `key`가 같은 이전 전송이 끊겼으면 이어 받는다. `progress`는 받은 바이트와 전체 바이트를 알린다.
    func download(_ request: URLRequest, key: String, context: Data?, progress: @escaping FileDownloader.Progress) async throws -> (URL, HTTPURLResponse)
    /// 유휴 keep-alive 연결을 비운다. VPN 재연결이나 네트워크 변경 뒤에 낡은 소켓을 쓰지 않도록 부른다.
    func resetConnections() async
}

extension HTTPTransport {
    public func resetConnections() async {}

    /// 기본 구현은 `send`로 받은 본문을 임시 파일에 쓴다(시험용 가짜 전송).
    public func download(_ request: URLRequest, key: String, context: Data?, progress: @escaping FileDownloader.Progress) async throws -> (URL, HTTPURLResponse) {
        let (data, response) = try await send(request)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rd-download-\(UUID().uuidString)")
        try data.write(to: url)
        progress(Int64(data.count), Int64(data.count))
        return (url, response)
    }
}

/// 실제 전송. 임시(ephemeral) 세션, 쿠키·캐시 없음, 리다이렉트를 따르지 않는다.
/// 제한 시간은 요청마다 `URLRequest.timeoutInterval`로 정한다(`HostAPI.Timeouts`). 그동안 헤더도 본문도 오지 않으면 `URLError(.timedOut)`을
/// 던지고, 계속 오고 있으면 `maximumTimeout`까지 받는다. GET·HEAD는 멈추거나 끊기면 새 연결로 한 번 다시 보낸다.
public final class URLSessionTransport: HTTPTransport {
    private let session: URLSession
    private let delegate = ProgressNoRedirectDelegate()
    private let maximumTimeout: TimeInterval

    /// - Parameter maximumTimeout: 요청 하나에 허용하는 최대 시간(초, 재시도 포함). 계속 받는 중이어도 이 값에서 끊는다.
    public init(maximumTimeout: TimeInterval = 120) {
        self.maximumTimeout = maximumTimeout
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = maximumTimeout
        config.timeoutIntervalForResource = maximumTimeout
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.waitsForConnectivity = false
        session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    /// 시스템 백그라운드 세션(`FileDownloader.shared`)으로 받는다. 앱이 백그라운드로 가도 이어 간다.
    public func download(_ request: URLRequest, key: String, context: Data?, progress: @escaping FileDownloader.Progress) async throws -> (URL, HTTPURLResponse) {
        try await FileDownloader.shared.download(request, key: key, context: context, progress: progress)
    }

    /// 끝나지 않은 요청 수(시험용).
    var activeRequestCount: Int { delegate.tracker.activeCount }

    public func resetConnections() async {
        await session.reset()
    }

    static func canRetryMethod(_ method: String?) -> Bool {
        let normalized = (method ?? "GET").uppercased()
        return normalized == "GET" || normalized == "HEAD"
    }

    static func isRetryableTransientError(_ error: URLError) -> Bool {
        switch error.code {
        case .networkConnectionLost, .cannotFindHost, .cannotConnectToHost,
             .dnsLookupFailed, .notConnectedToInternet, .secureConnectionFailed:
            true
        default:
            false
        }
    }

    private static func seconds(until deadline: ContinuousClock.Instant, from now: ContinuousClock.Instant) -> TimeInterval {
        let remaining = now.duration(to: deadline)
        return TimeInterval(remaining.components.seconds) + TimeInterval(remaining.components.attoseconds) / 1e18
    }

    /// GET 첫 시도에서 진행 없이 기다리는 시간. 낡은 연결에 걸렸을 때 새 연결로 다시 해 볼 시간을 남긴다.
    static func firstStallTimeout(limit: TimeInterval) -> TimeInterval {
        limit >= 10 ? min(limit * 0.5, 15) : limit
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let limit = min(max(request.timeoutInterval, 1), maximumTimeout)
        let clock = ContinuousClock()
        let start = clock.now
        let deadline = start.advanced(by: .seconds(limit))
        let totalDeadline = start.advanced(by: .seconds(maximumTimeout))
        guard Self.canRetryMethod(request.httpMethod) else {
            return try await sendOnce(request, stallTimeout: limit, totalDeadline: totalDeadline)
        }
        do {
            return try await sendOnce(request, stallTimeout: Self.firstStallTimeout(limit: limit), totalDeadline: totalDeadline)
        } catch let error as URLError where Self.isRetryableTransientError(error) || error.code == .timedOut {
            let remainingBeforeWait = Self.seconds(until: deadline, from: clock.now)
            guard remainingBeforeWait >= 2.0, !Task.isCancelled else { throw error }
            await session.reset()
            try await Task.sleep(for: .milliseconds(300))
            let remaining = Self.seconds(until: deadline, from: clock.now)
            guard remaining >= 1.0, !Task.isCancelled else { throw error }
            return try await sendOnce(request, stallTimeout: remaining, totalDeadline: totalDeadline)
        }
    }

    private func sendOnce(_ request: URLRequest, stallTimeout: TimeInterval,
                          totalDeadline: ContinuousClock.Instant) async throws -> (Data, HTTPURLResponse) {
        try await delegate.tracker.send(request, on: session, stallTimeout: stallTimeout,
                                        maximumTimeout: maximumTimeout, totalDeadline: totalDeadline)
    }
}

/// 데이터 작업마다 받은 본문과 마지막 진행 시각을 적고, 진행이 멈추면 끊는다.
/// 세션 대리자가 데이터 작업의 콜백을 그대로 넘긴다. 모르는 작업(내려받기 등)의 콜백은 무시한다.
final class ProgressTaskTracker: Sendable {
    typealias Output = (Data, HTTPURLResponse)

    private struct Entry {
        var continuation: CheckedContinuation<Output, any Error>
        var lastProgress: ContinuousClock.Instant
        var watchdog: Task<Void, Never>?
        var response: HTTPURLResponse?
        var data = Data()
    }

    private let clock = ContinuousClock()
    private let entries = Mutex<[Int: Entry]>([:])

    /// 지켜보는 중인 작업 수(시험용).
    var activeCount: Int { entries.withLock { $0.count } }

    /// 요청 하나를 보낸다. `stallTimeout` 동안 아무것도 오지 않거나 `totalDeadline`을 넘기면 `URLError(.timedOut)`,
    /// 부른 쪽이 취소하면 `CancellationError`를 던진다. 그래서 `URLError(.cancelled)`는 대리자나 시스템이 끊은 경우에만 나온다.
    func send(_ request: URLRequest, on session: URLSession, stallTimeout: TimeInterval, maximumTimeout: TimeInterval,
              totalDeadline: ContinuousClock.Instant) async throws -> Output {
        var taskRequest = request
        // 멈춤은 아래 감시가 판정한다. CFNetwork가 진행 중인 전송을 먼저 끊지 않게 한다.
        taskRequest.timeoutInterval = maximumTimeout
        let task = session.dataTask(with: taskRequest)
        let id = task.taskIdentifier
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                entries.withLock { $0[id] = Entry(continuation: continuation, lastProgress: clock.now) }
                let watchdog = Task { await self.watch(task, stallTimeout: stallTimeout, totalDeadline: totalDeadline) }
                entries.withLock { $0[id]?.watchdog = watchdog }
                // 등록하기 전에 취소됐으면 `onCancel`이 지나갔을 수 있다.
                guard !Task.isCancelled else {
                    stop(task, throwing: CancellationError())
                    watchdog.cancel()
                    return
                }
                task.resume()
            }
        } onCancel: {
            stop(task, throwing: CancellationError())
        }
    }

    private func watch(_ task: URLSessionDataTask, stallTimeout: TimeInterval, totalDeadline: ContinuousClock.Instant) async {
        let interval = Duration.seconds(min(0.25, stallTimeout / 4))
        while true {
            do { try await Task.sleep(for: interval) } catch { return }
            guard let last = entries.withLock({ $0[task.taskIdentifier]?.lastProgress }) else { return }
            let now = clock.now
            if now >= totalDeadline || last.duration(to: now) >= .seconds(stallTimeout) {
                stop(task, throwing: URLError(.timedOut))
                return
            }
        }
    }

    /// 결과를 먼저 정하고 작업을 끊는다. 뒤따라오는 `didCompleteWithError(.cancelled)`는 무시된다.
    private func stop(_ task: URLSessionDataTask, throwing error: any Error) {
        finish(task.taskIdentifier) { _ in .failure(error) }
        task.cancel()
    }

    private func finish(_ id: Int, _ result: (Entry) -> Result<Output, any Error>) {
        guard let entry = entries.withLock({ $0.removeValue(forKey: id) }) else { return }
        entry.watchdog?.cancel()
        entry.continuation.resume(with: result(entry))
    }

    // MARK: 세션 대리자가 넘기는 콜백

    func received(_ response: URLResponse, for task: URLSessionTask) {
        let now = clock.now
        entries.withLock {
            $0[task.taskIdentifier]?.response = response as? HTTPURLResponse
            $0[task.taskIdentifier]?.lastProgress = now
        }
    }

    func received(_ chunk: Data, for task: URLSessionTask) {
        let now = clock.now
        entries.withLock {
            $0[task.taskIdentifier]?.data.append(chunk)
            $0[task.taskIdentifier]?.lastProgress = now
        }
    }

    func completed(_ task: URLSessionTask, error: (any Error)?) {
        finish(task.taskIdentifier) { entry in
            if let error { return .failure(error) }
            guard let response = entry.response else { return .failure(URLError(.badServerResponse)) }
            return .success((entry.data, response))
        }
    }
}

/// 받는 진행을 `tracker`에 알리고, 다른 주소로 요청이 넘어가지 않게 리다이렉트를 막는다(3xx 응답을 그대로 돌려준다).
private final class ProgressNoRedirectDelegate: NSObject, URLSessionDataDelegate, Sendable {
    let tracker = ProgressTaskTracker()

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

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}
