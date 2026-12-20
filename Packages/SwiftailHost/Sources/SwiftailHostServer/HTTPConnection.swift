import Darwin
import Foundation
import Network
import RDHostLogic
import Synchronization
import zlib

/// HTTP/1.1 서버 한 리스너의 한도. 시간은 초.
public struct HTTPServerLimits: Sendable {
    /// 받은 연결이 `.ready`가 되기까지(다리 framer의 토큰 5초 + TLS 핸드셰이크).
    public var readyTimeout: Double = 20
    /// 요청의 첫 바이트부터 머리가 다 오기까지.
    public var headTimeout: Double = 20
    /// 응답을 다 보낸 뒤 다음 요청을 기다리는 시간(keep-alive 유휴).
    public var idleTimeout: Double = 30
    /// 본문을 받거나 응답을 보내는 동안 진전이 없어도 되는 시간.
    public var progressTimeout: Double = 60
    /// 이 리스너의 열린 연결이 이 수를 넘으면 응답에 `Connection: close`를 붙여 유휴 연결을 남기지 않는다.
    /// 다리의 상한(256)보다 한참 낮게 둔다: 유휴 연결이 새 연결을 막지 않게 한다.
    public var keepAliveConnections: Int = 48
    /// 연결 하나에서 받는 요청 수.
    public var requestsPerConnection: Int = 1_000
    /// 받는 본문의 상한. 넘으면 413으로 답하고 닫는다. 경로별 한도는 로직이 정한다.
    public var requestBody: UInt64 = 1 << 30
    /// 로직이 읽지 않고 남긴 본문을 이만큼까지는 읽어 버리고 연결을 이어 쓴다. 넘으면 응답 뒤 닫는다.
    public var drainBody: UInt64 = 65_536
    public var parser: HTTPRequestParser.Limits = .standard

    public init() {}
}

/// NWConnection 하나로 HTTP/1.1 요청을 차례로 받아 로직에 넘기고 응답을 보낸다. 상대 확인은 부른 쪽이 끝냈다.
///
/// 접점(`RDHostLogic/HostHTTP.swift`)의 전송 쪽 몫: 머리 이름을 소문자로 넘기고, `Content-Length`·`Connection`·`Date`를
/// 붙이고, `HEAD`는 본문을 빼고, chunked 요청 본문은 411로 거절하고, `onFinished`를 한 번 부른다.
/// 처리기가 `HostFileTransferMonitoring`도 따르면 파일 본문을 보내는 동안 세션 상태·기한·진행률·읽기 오류를 로직에 묻고 알린다.
enum HTTPConnectionServer {
    static let sendChunk = 262_144
    static let receiveChunk = 65_536

    /// 연결이 끝나면 돌아온다. 연결을 닫고 놓는 일은 부른 쪽이 한다.
    static func serve(_ connection: NWConnection, origin: HostOrigin, handler: any HostRequestHandling, limits: HTTPServerLimits,
                      watchdog: Watchdog, openConnections: @escaping @Sendable () -> Int) async {
        var buffer: [UInt8] = []
        var served = 0
        let monitor = handler as? any HostFileTransferMonitoring
        watchdog.extend(seconds: limits.idleTimeout)
        while true {
            // 머리.
            var outcome = HTTPRequestParser.parse(buffer, limits: limits.parser)
            while outcome == .needMore {
                guard case .bytes(let more) = await ConnectionIO.receive(connection, maximum: receiveChunk) else { return }
                if buffer.isEmpty { watchdog.extend(seconds: limits.headTimeout) }
                buffer += more
                outcome = HTTPRequestParser.parse(buffer, limits: limits.parser)
            }
            watchdog.extend(seconds: limits.progressTimeout)
            let head: HTTPRequestHead
            switch outcome {
            case .needMore:
                return
            case .reject(let status):
                await ResponseWriter.sendError(connection, status: status, watchdog: watchdog)
                return
            case .request(let parsed, let consumed):
                head = parsed
                buffer.removeFirst(consumed)
            }
            if head.contentLength > limits.requestBody {
                await ResponseWriter.sendError(connection, status: 413, watchdog: watchdog)
                return
            }

            // 본문: 이미 받은 바이트에서 본문 몫을 떼고, 나머지(다음 요청)는 버퍼에 남긴다.
            let inBuffer = Int(min(UInt64(buffer.count), head.contentLength))
            let pending = Array(buffer.prefix(inBuffer))
            buffer.removeFirst(inBuffer)
            let reader = ConnectionBodyReader(connection: connection, pending: pending,
                                              remaining: head.contentLength - UInt64(inBuffer), watchdog: watchdog,
                                              progressTimeout: limits.progressTimeout)
            let request = HostRequest(method: head.method, target: head.target,
                                      headers: head.headers.map { (name: $0.name, value: $0.value) },
                                      body: head.contentLength > 0 ? reader : nil, contentLength: head.contentLength,
                                      origin: origin)
            // 로직이 도는 동안은 기한을 멈춘다(본문을 읽을 때만 진전 기한이 선다).
            watchdog.pause()
            let response = await handler.handle(request)
            watchdog.extend(seconds: limits.progressTimeout)
            reader.close()

            // 남은 본문: 작으면 읽어 버리고, 크면 응답 뒤 닫는다.
            var bodyIntact = true
            let unread = reader.unreadCount
            if unread > 0 {
                if unread <= limits.drainBody {
                    bodyIntact = await reader.drain()
                } else {
                    bodyIntact = false
                }
            }
            served += 1
            let keepAlive = head.keepAlive && bodyIntact && served < limits.requestsPerConnection
                && openConnections() <= limits.keepAliveConnections
            let sent = await ResponseWriter.send(response, to: connection, isHead: head.method == "HEAD", keepAlive: keepAlive,
                                                 acceptsGzip: ResponseCompression.acceptsGzip(head.header("accept-encoding")),
                                                 watchdog: watchdog, progressTimeout: limits.progressTimeout, monitor: monitor)
            guard sent, keepAlive else {
                if sent { await ResponseWriter.closeGracefully(connection, watchdog: watchdog) }
                return
            }
            watchdog.extend(seconds: limits.idleTimeout)
        }
    }
}

/// 요청 본문을 연결에서 읽는다. `Content-Length`를 넘겨 읽지 않는다(다음 요청의 바이트는 연결에 남는다).
final class ConnectionBodyReader: HostBodyReader, Sendable {
    enum Failure: Error, Equatable {
        /// 본문이 다 오기 전에 연결이 끝났다.
        case truncated
        /// 같은 본문을 둘이 함께 읽으려 했다.
        case concurrentRead
        /// 로직의 처리가 끝난 뒤의 읽기.
        case closed
    }

    private struct State {
        var pending: [UInt8]
        var remaining: UInt64
        var reading = false
        var closed = false
        var failed = false
    }

    private let connection: NWConnection
    private let watchdog: Watchdog
    private let progressTimeout: Double
    private let state: Mutex<State>

    init(connection: NWConnection, pending: [UInt8], remaining: UInt64, watchdog: Watchdog, progressTimeout: Double) {
        self.connection = connection
        self.watchdog = watchdog
        self.progressTimeout = progressTimeout
        state = Mutex(State(pending: pending, remaining: remaining))
    }

    /// 아직 읽지 않은 본문 바이트(연결에서 받지 않은 것 포함). 읽기가 실패했으면 큰 값이다(연결을 이어 쓰지 않는다).
    var unreadCount: UInt64 {
        state.withLock { $0.failed ? .max : UInt64($0.pending.count) + $0.remaining }
    }

    func read(upTo count: Int) async throws -> [UInt8]? {
        guard count > 0 else { return [] }
        enum Step { case give([UInt8]), end, fetch(Int) }
        let step = try state.withLock { value throws -> Step in
            if value.closed { throw Failure.closed }
            if value.reading { throw Failure.concurrentRead }
            if value.failed { throw Failure.truncated }
            if !value.pending.isEmpty {
                let chunk = Array(value.pending.prefix(count))
                value.pending.removeFirst(chunk.count)
                return .give(chunk)
            }
            if value.remaining == 0 { return .end }
            value.reading = true
            return .fetch(Int(min(UInt64(min(count, HTTPConnectionServer.receiveChunk)), value.remaining)))
        }
        switch step {
        case .give(let chunk): return chunk
        case .end: return nil
        case .fetch(let maximum):
            watchdog.extend(seconds: progressTimeout)
            let received = await ConnectionIO.receive(connection, maximum: maximum)
            watchdog.pause()
            return try state.withLock { value throws -> [UInt8]? in
                value.reading = false
                guard case .bytes(let bytes) = received, !bytes.isEmpty else {
                    value.failed = true
                    throw Failure.truncated
                }
                value.remaining -= UInt64(bytes.count)
                return bytes
            }
        }
    }

    /// 로직이 돌려준 뒤에는 읽지 못하게 한다.
    func close() {
        state.withLock { $0.closed = true }
    }

    /// 남은 본문을 읽어 버린다. 다 읽었으면 참.
    func drain() async -> Bool {
        state.withLock { $0.pending = [] }
        while true {
            let remaining = state.withLock { $0.remaining }
            if remaining == 0 { return true }
            let received = await ConnectionIO.receive(connection, maximum: Int(min(remaining, UInt64(HTTPConnectionServer.receiveChunk))))
            guard case .bytes(let bytes) = received, !bytes.isEmpty else {
                state.withLock { $0.failed = true }
                return false
            }
            state.withLock { $0.remaining -= UInt64(bytes.count) }
        }
    }
}

/// 응답 보내기.
enum ResponseWriter {
    static let reasons: [Int: String] = [
        100: "Continue", 200: "OK", 201: "Created", 202: "Accepted", 204: "No Content", 206: "Partial Content",
        301: "Moved Permanently", 302: "Found", 303: "See Other", 304: "Not Modified", 307: "Temporary Redirect",
        400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed",
        409: "Conflict", 410: "Gone", 421: "Misdirected Request", 411: "Length Required", 412: "Precondition Failed", 413: "Content Too Large",
        414: "URI Too Long", 415: "Unsupported Media Type", 416: "Range Not Satisfiable", 422: "Unprocessable Content",
        429: "Too Many Requests", 431: "Request Header Fields Too Large", 500: "Internal Server Error",
        501: "Not Implemented", 502: "Bad Gateway", 503: "Service Unavailable", 505: "HTTP Version Not Supported",
    ]

    /// 전송이 붙이는 머리. 로직이 넣었으면 빼고 전송의 값을 쓴다.
    static let transportHeaders: Set<String> = ["content-length", "connection", "date", "transfer-encoding", "keep-alive"]

    /// 본문이 없어야 하는 상태(RFC 9110 6.4.1).
    static func forbidsBody(_ status: Int) -> Bool {
        (100..<200).contains(status) || status == 204 || status == 304
    }

    static func head(status: Int, headers: [(name: String, value: String)], contentLength: UInt64, keepAlive: Bool,
                     date: Date = Date()) -> [UInt8] {
        var lines = ["HTTP/1.1 \(status) \(reasons[status] ?? "Status")"]
        for header in headers where !transportHeaders.contains(header.name.lowercased()) {
            // 이름은 토큰 문자만, 값에는 CR·LF·NUL이 없어야 한다(바이트로 본다. "\r\n"은 Character 하나다).
            guard !header.name.isEmpty, header.name.utf8.allSatisfy(HTTPRequestParser.isTokenCharacter),
                  !header.value.utf8.contains(where: { $0 == 13 || $0 == 10 || $0 == 0 }) else { continue }
            lines.append("\(header.name): \(header.value)")
        }
        if !forbidsBody(status) { lines.append("Content-Length: \(contentLength)") }
        lines.append("Date: \(HTTPDate.string(date))")
        lines.append("Connection: \(keepAlive ? "keep-alive" : "close")")
        return Array((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }

    /// 전송이 만든 오류 응답(본문 없음)을 보내고 닫는다.
    static func sendError(_ connection: NWConnection, status: Int, watchdog: Watchdog) async {
        guard await ConnectionIO.send(connection, head(status: status, headers: [("Cache-Control", "no-store")], contentLength: 0, keepAlive: false)) else { return }
        await closeGracefully(connection, watchdog: watchdog)
    }

    /// 응답을 보낸다. 다 보냈으면 참. `onFinished`는 어느 길이든 한 번 부른다.
    ///
    /// 파일 본문이고 `monitor`가 그 파일의 전송 상태를 알려 주면(설치 세션의 IPA):
    /// - 머리를 보내기 전과 조각마다 상태를 묻고, 허용되지 않거나 기한이 지났으면 멈추고 연결을 끊는다.
    /// - 기한을 쓰기 기한으로도 건다: 막힌 쓰기도 기한에 끊긴다. 세션이 철회되면 막힌 쓰기도 0.25초 안에 끊긴다(감시 주기).
    /// - 온전히 보낸 조각마다 진행률을 알린다.
    /// - 파일을 열거나 읽지 못하면 `onFinished` 전에 읽기 오류를 알린다(Go `ipaReader.readErr` → 세션 `failed`).
    static func send(_ response: HostResponse, to connection: NWConnection, isHead: Bool, keepAlive: Bool,
                     acceptsGzip: Bool = false, watchdog: Watchdog,
                     progressTimeout: Double, monitor: (any HostFileTransferMonitoring)? = nil) async -> Bool {
        let finished = FinishOnce(response.onFinished)
        defer { finished.call(0, false) }
        let noBody = forbidsBody(response.status)
        switch response.body {
        case .none:
            guard await ConnectionIO.send(connection, head(status: response.status, headers: response.headers, contentLength: 0,
                                                           keepAlive: keepAlive)) else { return false }
            finished.call(0, true)
            return true
        case .bytes(let bytes):
            var headers = response.headers
            var wireBody = noBody ? Data() : Data(bytes)
            if !noBody, response.status == 200,
               ResponseCompression.isEligible(bytesCount: bytes.count, headers: headers)
            {
                headers = ResponseCompression.addingVaryAcceptEncoding(headers)
                if !isHead, acceptsGzip, let compressed = ResponseCompression.gzip(bytes), compressed.count < bytes.count {
                    wireBody = compressed
                    headers.append(("Content-Encoding", "gzip"))
                    headers = ResponseCompression.weakeningStrongETag(headers)
                }
            }
            let headBytes = head(status: response.status, headers: headers, contentLength: UInt64(wireBody.count),
                                 keepAlive: keepAlive)
            let payload: Data
            if isHead || wireBody.isEmpty {
                payload = Data(headBytes)
            } else {
                var combined = Data(capacity: headBytes.count + wireBody.count)
                combined.append(contentsOf: headBytes)
                combined.append(wireBody)
                payload = combined
            }
            guard await ConnectionIO.send(connection, payload) else { return false }
            finished.call(isHead ? 0 : UInt64(bytes.count), true)
            return true
        case .file(let path, let offset, let count):
            // HEAD는 본문을 보내지 않으니 세션 전송이 아니다(로직도 HEAD에는 전송을 등록하지 않는다).
            let transfer = isHead ? nil : monitor.flatMap { monitor in
                monitor.transferState(filePath: path).map { _ in TransferGuard(monitor: monitor, filePath: path) }
            }
            let source: FileSource
            do {
                source = try FileSource(path: path)
            } catch {
                transfer?.readFailed()
                _ = await ConnectionIO.send(connection, head(status: 500, headers: [], contentLength: 0, keepAlive: false))
                return false
            }
            let (end, overflow) = offset.addingReportingOverflow(count)
            guard !overflow, end <= source.length else {
                transfer?.readFailed()
                _ = await ConnectionIO.send(connection, head(status: 500, headers: [], contentLength: 0, keepAlive: false))
                return false
            }
            // 처리기가 답한 뒤 머리를 보내기 전에 세션이 끝났을 수 있다. 그러면 아무것도 보내지 않고 끊는다.
            if let transfer, !transfer.mayContinue() { return false }
            let length = noBody ? 0 : count
            if isHead || length == 0 {
                guard await ConnectionIO.send(connection, head(status: response.status, headers: response.headers,
                                                               contentLength: length, keepAlive: keepAlive)) else { return false }
                finished.call(0, true)
                return true
            }
            // 첫 조각을 먼저 읽어 머리와 한 번의 send로 합쳐 보낸다(첫 RTT 왕복 절약). 읽기 실패면 500을 깔끔하게 보낸다.
            let firstSize = Int(min(UInt64(HTTPConnectionServer.sendChunk), length))
            guard let firstChunk = try? source.readData(at: offset, count: firstSize) else {
                transfer?.readFailed()
                _ = await ConnectionIO.send(connection, head(status: 500, headers: [], contentLength: 0, keepAlive: false))
                return false
            }
            let headBytes = head(status: response.status, headers: response.headers, contentLength: length, keepAlive: keepAlive)
            var initial = Data(capacity: headBytes.count + firstChunk.count)
            initial.append(contentsOf: headBytes)
            initial.append(firstChunk)
            if let transfer { watchdog.watchTransfer(deadline: transfer.deadline(), abort: { !transfer.mayContinue() }) }
            defer { watchdog.watchTransfer(deadline: nil, abort: nil) }
            watchdog.extend(seconds: progressTimeout)
            guard await ConnectionIO.send(connection, initial) else {
                finished.call(0, false)
                return false
            }
            var sent = UInt64(firstSize)
            transfer?.progress(sent)
            while sent < length {
                if let transfer, !transfer.mayContinue() {
                    finished.call(sent, false)
                    return false
                }
                watchdog.extend(seconds: progressTimeout)
                let size = Int(min(UInt64(HTTPConnectionServer.sendChunk), length - sent))
                guard let chunk = try? source.readData(at: offset + sent, count: size) else {
                    transfer?.readFailed()
                    finished.call(sent, false)
                    return false
                }
                guard await ConnectionIO.send(connection, chunk) else {
                    finished.call(sent, false)
                    return false
                }
                sent += UInt64(size)
                transfer?.progress(sent)
            }
            finished.call(sent, true)
            return true
        }
    }

    /// 쓰기를 닫고(TLS는 close_notify) 상대가 닫기를 잠깐 기다린다. 마지막 바이트가 RST에 잘리지 않게 한다.
    static func closeGracefully(_ connection: NWConnection, watchdog: Watchdog) async {
        guard await ConnectionIO.send(connection, [], final: true) else { return }
        watchdog.extend(seconds: 2)
        while case .bytes = await ConnectionIO.receive(connection, maximum: HTTPConnectionServer.receiveChunk) {}
    }
}

/// 파일 전송 하나를 로직의 `HostFileTransferMonitoring`에 잇는다. 전송이 등록된 파일(설치 세션의 IPA)에만 만든다.
struct TransferGuard: Sendable {
    let monitor: any HostFileTransferMonitoring
    let filePath: String

    /// 세션이 아직 받을 수 있고 기한 전이면 참. 로직이 전송을 잊었으면(onFinished 뒤) 거짓.
    func mayContinue() -> Bool {
        guard let state = monitor.transferState(filePath: filePath) else { return false }
        return state.allowed && state.deadline > Date()
    }

    /// 쓰기 기한(연속 시계). 로직이 전송을 잊었으면 지금.
    func deadline() -> ContinuousClock.Instant {
        let remaining = monitor.transferState(filePath: filePath)?.deadline.timeIntervalSinceNow ?? 0
        return .now + .milliseconds(Int(max(0, min(remaining, 86_400)) * 1000))
    }

    func progress(_ sentBodyBytes: UInt64) { monitor.recordTransferProgress(filePath: filePath, sentBodyBytes: sentBodyBytes) }
    func readFailed() { monitor.recordTransferReadFailure(filePath: filePath) }
}

/// `onFinished`를 한 번만 부른다.
final class FinishOnce: Sendable {
    private let callback: Mutex<(@Sendable (UInt64, Bool) -> Void)?>

    init(_ callback: (@Sendable (UInt64, Bool) -> Void)?) { self.callback = Mutex(callback) }

    func call(_ sent: UInt64, _ completed: Bool) {
        callback.withLock { value in
            defer { value = nil }
            return value
        }?(sent, completed)
    }
}

/// RFC 9110 5.6.7 IMF-fixdate.
enum HTTPDate {
    private static let days = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    static func string(_ date: Date) -> String {
        var seconds = time_t(date.timeIntervalSince1970.rounded(.down))
        var parts = tm()
        gmtime_r(&seconds, &parts)
        return String(format: "%@, %02d %@ %04d %02d:%02d:%02d GMT", days[Int(parts.tm_wday)], parts.tm_mday,
                      months[Int(parts.tm_mon)], parts.tm_year + 1900, parts.tm_hour, parts.tm_min, parts.tm_sec)
    }
}

// MARK: - NWConnection의 비동기 감싸개

enum ConnectionIO {
    enum Received: Sendable, Equatable { case bytes([UInt8]), end }

    /// `.ready`가 되면 참. 준비 전에 `.failed`·`.cancelled`·`.waiting`이면 거짓.
    static func ready(_ connection: NWConnection, queue: DispatchQueue = DispatchQueue(label: "swiftail-host.connection")) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let once = Mutex<CheckedContinuation<Bool, Never>?>(continuation)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: once.withLock { $0.take() }?.resume(returning: true)
                case .failed, .cancelled, .waiting: once.withLock { $0.take() }?.resume(returning: false)
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }

    static func receive(_ connection: NWConnection, maximum: Int) async -> Received {
        await withCheckedContinuation { (continuation: CheckedContinuation<Received, Never>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: max(1, maximum)) { data, _, isComplete, error in
                if let data, !data.isEmpty { continuation.resume(returning: .bytes([UInt8](data))) }
                else if error != nil || isComplete { continuation.resume(returning: .end) }
                else { continuation.resume(returning: .bytes([])) }
            }
        }
    }

    /// 보내고 네트워크 스택이 받아 갈 때까지 기다린다. 실패하면 거짓. `final`이면 쓰기 방향을 닫는다.
    static func send(_ connection: NWConnection, _ bytes: [UInt8], final: Bool = false) async -> Bool {
        await send(connection, bytes.isEmpty ? Data() : Data(bytes), final: final)
    }

    static func send(_ connection: NWConnection, _ data: Data, final: Bool = false) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            connection.send(content: data.isEmpty ? nil : data, contentContext: final ? .finalMessage : .defaultMessage,
                            isComplete: true, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
    }
}

enum ResponseCompression {
    static let minimumBytes = 512
    private static let compressibleExactTypes: Set<String> = [
        "application/json", "application/xml", "application/javascript", "image/svg+xml",
    ]

    /// RFC 9110 `Accept-Encoding` 판정: `gzip`(또는 `x-gzip`), 혹은 `gzip;q=0`이 없는 `*`.
    static func acceptsGzip(_ header: String?) -> Bool {
        guard let header, !header.isEmpty else { return false }
        var gzipQuality: Double?
        var wildcardQuality: Double?
        for item in header.split(separator: ",") {
            let parts = item.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            guard let coding = parts.first, !coding.isEmpty else { continue }
            var quality = 1.0
            for parameter in parts.dropFirst() where parameter.hasPrefix("q=") {
                if let parsed = Double(parameter.dropFirst(2)) {
                    quality = parsed
                } else {
                    quality = 0
                }
            }
            if coding == "gzip" || coding == "x-gzip" {
                gzipQuality = quality
            } else if coding == "*" {
                wildcardQuality = quality
            }
        }
        return (gzipQuality ?? wildcardQuality ?? 0) > 0
    }

    static func isEligible(bytesCount: Int, headers: [(name: String, value: String)]) -> Bool {
        guard bytesCount >= minimumBytes else { return false }
        guard !headers.contains(where: { $0.name.lowercased() == "content-encoding" }) else { return false }
        guard let rawType = headers.first(where: { $0.name.lowercased() == "content-type" })?.value else { return false }
        let mediaType = rawType.split(separator: ";", maxSplits: 1)[0].trimmingCharacters(in: .whitespaces).lowercased()
        return mediaType.hasPrefix("text/") || compressibleExactTypes.contains(mediaType)
    }

    static func addingVaryAcceptEncoding(_ headers: [(name: String, value: String)]) -> [(name: String, value: String)] {
        var result = headers
        if let index = result.firstIndex(where: { $0.name.lowercased() == "vary" }) {
            let values = result[index].value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            if !values.contains("accept-encoding") && !values.contains("*") {
                result[index].value += ", Accept-Encoding"
            }
            return result
        }
        result.append(("Vary", "Accept-Encoding"))
        return result
    }

    /// RFC 9110 §8.8.3.3: 표현을 압축하면 강한 ETag를 약한 ETag(`W/"..."`)로 바꾼다.
    static func weakeningStrongETag(_ headers: [(name: String, value: String)]) -> [(name: String, value: String)] {
        headers.map { header in
            guard header.name.lowercased() == "etag" else { return header }
            let value = header.value.trimmingCharacters(in: .whitespaces)
            guard value.hasPrefix("\"") else { return header }
            return (header.name, "W/" + value)
        }
    }

    static func gzip(_ bytes: [UInt8], level: Int32 = 4) -> Data? {
        guard !bytes.isEmpty else { return nil }
        var stream = z_stream()
        let initStatus = deflateInit2_(
            &stream, level, Z_DEFLATED, MAX_WBITS + 16, 8, Z_DEFAULT_STRATEGY,
            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else { return nil }
        defer { deflateEnd(&stream) }

        let bound = Int(deflateBound(&stream, uLong(bytes.count)))
        var output = Data(count: max(64, bound))
        let status: Int32 = bytes.withUnsafeBytes { inputRaw in
            output.withUnsafeMutableBytes { outputRaw in
                stream.next_in = UnsafeMutablePointer(mutating: inputRaw.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(inputRaw.count)
                stream.next_out = outputRaw.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(outputRaw.count)
                return deflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END else { return nil }
        output.count = Int(stream.total_out)
        return output
    }
}

/// 기한이 지나면 연결을 끊는다. 진전이 있을 때마다 `extend`로 기한을 민다. 끊긴 연결의 받기·보내기는 곧바로 끝난다.
/// 파일 전송 중에는 `watchTransfer`로 건 절대 기한과 중단 조건도 같은 주기로 본다.
final class Watchdog: Sendable {
    private struct TransferWatch {
        var deadline: ContinuousClock.Instant
        var abort: @Sendable () -> Bool
    }

    private let deadline: Mutex<ContinuousClock.Instant?>
    private let transfer = Mutex<TransferWatch?>(nil)
    private let task: Mutex<Task<Void, Never>?>

    init(connection: NWConnection, seconds: Double) {
        deadline = Mutex(.now + .milliseconds(Int(seconds * 1000)))
        task = Mutex(nil)
        let watched = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self else { return }
                let now = ContinuousClock.now
                if let limit = self.deadline.withLock({ $0 }), now > limit {
                    connection.cancel()
                    return
                }
                if let watch = self.transfer.withLock({ $0 }), now > watch.deadline || watch.abort() {
                    connection.cancel()
                    return
                }
            }
        }
        task.withLock { $0 = watched }
    }

    func extend(seconds: Double) {
        deadline.withLock { $0 = .now + .milliseconds(Int(seconds * 1000)) }
    }

    /// 파일 전송의 절대 기한과 중단 조건을 건다. nil이면 푼다. 진전 기한(`extend`)과 따로 선다.
    func watchTransfer(deadline: ContinuousClock.Instant?, abort: (@Sendable () -> Bool)?) {
        transfer.withLock { value in
            if let deadline, let abort { value = TransferWatch(deadline: deadline, abort: abort) } else { value = nil }
        }
    }

    /// 기한을 멈춘다(로직이 도는 동안).
    func pause() {
        deadline.withLock { $0 = nil }
    }

    func stop() {
        task.withLock { $0?.cancel() }
    }
}

/// 받은 연결의 목록. 끝난 연결은 `cancel()`하고 참조를 놓는다(준비되지 않고 끝난 연결의 소켓은 놓아야 닫힌다. 동작 B7).
final class ConnectionRegistry: Sendable {
    private let connections = Mutex<[ObjectIdentifier: NWConnection]>([:])

    var count: Int { connections.withLock { $0.count } }

    func add(_ connection: NWConnection) {
        connections.withLock { $0[ObjectIdentifier(connection)] = connection }
    }

    func remove(_ connection: NWConnection) {
        connection.cancel()
        connection.stateUpdateHandler = nil
        _ = connections.withLock { $0.removeValue(forKey: ObjectIdentifier(connection)) }
    }

    func cancelAll() {
        let open = connections.withLock { Array($0.values) }
        for connection in open { connection.cancel() }
    }
}
