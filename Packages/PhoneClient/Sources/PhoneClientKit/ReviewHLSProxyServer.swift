import CryptoKit
import Foundation
import Network
import RDModels
import Synchronization

/// `AVPlayer`가 네이티브 HLS ABR(`master.m3u8` + 바이트 범위 CMAF fMP4)을
/// 인증된 RemoteDebug 전송(`RD-Device` / 공식 Tailscale / 내장 Swiftail) 위에서 재생하도록 중계하는 루프백 HTTP/1.1 프록시.
///
/// - 반드시 `127.0.0.1`(임시 포트)에만 바인딩하며, 세션마다 128비트 무작위 토큰 경로(`/<token>/<asset>`)를 요구한다.
/// - `GET`·`HEAD`와 단일 `Range: bytes=a-b`만 처리해 `200`/`206`을 돌려주므로 CoreMedia의 실제 대역폭 측정과 세그먼트 경계 무끊김 전환이 그대로 동작한다.
public final class ReviewHLSProxyServer: @unchecked Sendable {
    public typealias AssetFetcher = @Sendable (_ asset: String, _ range: Range<Int64>?) async throws -> ReviewStreamFetchResult
    public typealias ActivityHandler = @Sendable (_ busy: Bool, _ generation: Int) -> Void
    public typealias TransferHandler = @Sendable (_ bytes: Int64, _ durationSeconds: Double) -> Void
    public typealias RetryableErrorHandler = @Sendable () -> Void

    public static let shared = ReviewHLSProxyServer()

    private final class SessionBox: @unchecked Sendable {
        let token: String
        let fetcher: AssetFetcher
        let onActivity: ActivityHandler
        let onTransfer: TransferHandler
        let onRetryableError: RetryableErrorHandler
        let cache = ProxyByteCache(maxBytes: 12 * 1024 * 1024)
        private let state = Mutex<(active: Int, busy: Bool, generation: Int)>((0, false, 0))

        init(
            token: String,
            fetcher: @escaping AssetFetcher,
            onActivity: @escaping ActivityHandler,
            onTransfer: @escaping TransferHandler,
            onRetryableError: @escaping RetryableErrorHandler
        ) {
            self.token = token
            self.fetcher = fetcher
            self.onActivity = onActivity
            self.onTransfer = onTransfer
            self.onRetryableError = onRetryableError
        }

        func beginRequest() {
            let change: (Bool, Int)? = state.withLock { st in
                st.active += 1
                guard !st.busy else { return nil }
                st.busy = true
                st.generation += 1
                return (true, st.generation)
            }
            if let change { onActivity(change.0, change.1) }
        }

        func endRequest() {
            let change: (Bool, Int)? = state.withLock { st in
                st.active = max(0, st.active - 1)
                guard st.active == 0, st.busy else { return nil }
                st.busy = false
                st.generation += 1
                return (false, st.generation)
            }
            if let change { onActivity(change.0, change.1) }
        }
    }

    private struct ServerState {
        var listener: NWListener?
        var port: UInt16 = 0
        var sessions: [String: SessionBox] = [:]
    }

    private let queue = DispatchQueue(label: "com.oozoofrog.remotedebug.hls-proxy", qos: .userInitiated)
    private let state = Mutex<ServerState>(ServerState())

    public init() {}

    /// 새 스트림 세션을 등록하고 `http://127.0.0.1:<port>/<token>/master.m3u8` URL을 돌려준다.
    public func registerSession(
        initialMasterData: Data? = nil,
        fetcher: @escaping AssetFetcher,
        onActivity: @escaping ActivityHandler = { _, _ in },
        onTransfer: @escaping TransferHandler = { _, _ in },
        onRetryableError: @escaping RetryableErrorHandler = {}
    ) async throws -> (token: String, masterURL: URL) {
        let port = try await ensureListening()
        let token = Self.randomToken()
        let box = SessionBox(
            token: token,
            fetcher: fetcher,
            onActivity: onActivity,
            onTransfer: onTransfer,
            onRetryableError: onRetryableError
        )
        if let initialMasterData, !initialMasterData.isEmpty {
            box.cache.storeFull(asset: ReviewStreamAsset.masterPlaylistName, data: initialMasterData, contentType: ReviewStreamAsset.m3u8ContentType)
        }
        state.withLock { $0.sessions[token] = box }
        guard let url = URL(string: "http://127.0.0.1:\(port)/\(token)/\(ReviewStreamAsset.masterPlaylistName)") else {
            state.withLock { _ = $0.sessions.removeValue(forKey: token) }
            throw MediaStreamError.invalidResponse
        }
        return (token, url)
    }

    public func unregisterSession(token: String) {
        let removed = state.withLock { $0.sessions.removeValue(forKey: token) }
        removed?.cache.clear()
    }

    public func stop() {
        let listener = state.withLock { st -> NWListener? in
            let current = st.listener
            st.listener = nil
            st.port = 0
            st.sessions.removeAll()
            return current
        }
        listener?.cancel()
    }

    private func ensureListening() async throws -> UInt16 {
        let existing = state.withLock { $0.port }
        if existing != 0 { return existing }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let settled = Mutex(false)
            listener.stateUpdateHandler = { [weak self] newState in
                switch newState {
                case .ready:
                    let port = listener.port?.rawValue ?? 0
                    guard port != 0 else { return }
                    self?.state.withLock { st in
                        if st.listener == nil {
                            st.listener = listener
                            st.port = port
                        }
                    }
                    if settled.withLock({ let was = $0; $0 = true; return !was }) {
                        continuation.resume(returning: port)
                    }
                case .failed(let error):
                    listener.cancel()
                    if settled.withLock({ let was = $0; $0 = true; return !was }) {
                        continuation.resume(throwing: error)
                    }
                case .cancelled:
                    if settled.withLock({ let was = $0; $0 = true; return !was }) {
                        continuation.resume(throwing: CancellationError())
                    }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: queue)
        }
        return boundPort
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        readRequestHeaders(connection: connection, buffer: Data())
    }

    private func readRequestHeaders(connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            if error != nil {
                connection.cancel()
                return
            }
            var next = buffer
            if let data { next.append(data) }
            if next.count > 32_768 {
                self.sendSimple(connection, status: 431, reason: "Request Header Fields Too Large")
                return
            }
            if let headerEnd = next.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = next.subdata(in: next.startIndex..<headerEnd.lowerBound)
                self.handleHTTPRequest(headerData: headerData, connection: connection)
                return
            }
            if isComplete {
                connection.cancel()
                return
            }
            self.readRequestHeaders(connection: connection, buffer: next)
        }
    }

    private func handleHTTPRequest(headerData: Data, connection: NWConnection) {
        guard let parsed = Self.parseHTTPRequest(headerData) else {
            sendSimple(connection, status: 400, reason: "Bad Request")
            return
        }
        guard parsed.method == "GET" || parsed.method == "HEAD" else {
            sendSimple(connection, status: 405, reason: "Method Not Allowed")
            return
        }
        let segments = parsed.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard segments.count == 2 else {
            sendSimple(connection, status: 404, reason: "Not Found")
            return
        }
        let token = segments[0]
        let asset = segments[1]
        guard let expectedContentType = ReviewStreamAsset.contentType(for: asset),
              let session = state.withLock({ $0.sessions[token] }) else {
            sendSimple(connection, status: 404, reason: "Not Found")
            return
        }

        let range: Range<Int64>?
        if let rawRange = parsed.rangeHeader {
            guard let parsedRange = Self.parseSingleRangeHeader(rawRange) else {
                sendSimple(connection, status: 416, reason: "Range Not Satisfiable")
                return
            }
            range = parsedRange
        } else {
            range = nil
        }

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { connection.cancel(); return }
            await self.serve(
                session: session,
                method: parsed.method,
                asset: asset,
                expectedContentType: expectedContentType,
                range: range,
                connection: connection
            )
        }
    }

    private func serve(
        session: SessionBox,
        method: String,
        asset: String,
        expectedContentType: String,
        range: Range<Int64>?,
        connection: NWConnection
    ) async {
        // 캐시 히트 시 네트워크 요청 없이 바로 응답한다(루프·탐색 고속화).
        if let hit = session.cache.read(asset: asset, range: range) {
            sendPayload(
                connection,
                method: method,
                data: hit.data,
                contentType: hit.contentType ?? expectedContentType,
                range: range,
                startOffset: hit.startOffset,
                totalLength: hit.totalLength,
                isPartial: range != nil
            )
            return
        }

        session.beginRequest()
        defer { session.endRequest() }

        let maxRetries = 2
        var attempt = 0
        while true {
            let started = ContinuousClock.now
            do {
                let result = try await session.fetcher(asset, range)
                let elapsed = Self.seconds(from: started.duration(to: ContinuousClock.now))
                switch result {
                case .data(let payload, let contentType, let startOffset, let totalLength, let statusCode):
                    if range == nil && statusCode == 200 {
                        session.cache.storeFull(asset: asset, data: payload, contentType: contentType)
                    } else if !payload.isEmpty {
                        session.cache.storeRange(asset: asset, start: startOffset, totalLength: totalLength, data: payload, contentType: contentType)
                    }
                    session.onTransfer(Int64(payload.count), elapsed)
                    sendPayload(
                        connection,
                        method: method,
                        data: payload,
                        contentType: contentType.isEmpty ? expectedContentType : contentType,
                        range: range,
                        startOffset: startOffset,
                        totalLength: totalLength,
                        isPartial: statusCode == 206 || range != nil
                    )
                    return
                case .preparing:
                    sendSimple(connection, status: 503, reason: "Service Unavailable")
                    return
                case .unavailable:
                    sendSimple(connection, status: 404, reason: "Not Found")
                    return
                }
            } catch {
                if attempt < maxRetries, Self.isRetryable(error) {
                    attempt += 1
                    session.onRetryableError()
                    try? await Task.sleep(for: .milliseconds(200))
                    continue
                }
                sendSimple(connection, status: 502, reason: "Bad Gateway")
                return
            }
        }
    }

    private func sendPayload(
        _ connection: NWConnection,
        method: String,
        data: Data,
        contentType: String,
        range: Range<Int64>?,
        startOffset: Int64,
        totalLength: Int64,
        isPartial: Bool
    ) {
        let statusLine = isPartial ? "HTTP/1.1 206 Partial Content" : "HTTP/1.1 200 OK"
        var headers = [
            statusLine,
            "Content-Type: \(contentType)",
            "Content-Length: \(data.count)",
            "Accept-Ranges: bytes",
            "Cache-Control: no-store",
            "Connection: close",
        ]
        if isPartial, !data.isEmpty, totalLength > 0 {
            let last = startOffset + Int64(data.count) - 1
            headers.append("Content-Range: bytes \(startOffset)-\(last)/\(totalLength)")
        } else if let range, isPartial, totalLength > 0 {
            let last = max(range.lowerBound, min(range.upperBound - 1, totalLength - 1))
            headers.append("Content-Range: bytes \(range.lowerBound)-\(last)/\(totalLength)")
        }
        var packet = Data((headers.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        if method != "HEAD" {
            packet.append(data)
        }
        connection.send(content: packet, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func sendSimple(_ connection: NWConnection, status: Int, reason: String) {
        let text = "HTTP/1.1 \(status) \(reason)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    struct ParsedHTTPRequest: Equatable {
        var method: String
        var path: String
        var rangeHeader: String?
    }

    static func parseHTTPRequest(_ data: Data) -> ParsedHTTPRequest? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let target = String(parts[1])
        let pathOnly = String(target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        var rangeHeader: String?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            if name == "range" {
                rangeHeader = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        return ParsedHTTPRequest(method: method, path: pathOnly, rangeHeader: rangeHeader)
    }

    static func parseSingleRangeHeader(_ header: String) -> Range<Int64>? {
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = trimmed.dropFirst(6).trimmingCharacters(in: .whitespaces)
        guard !spec.contains(","), let dash = spec.firstIndex(of: "-") else { return nil }
        let startText = spec[..<dash].trimmingCharacters(in: .whitespaces)
        let endText = spec[spec.index(after: dash)...].trimmingCharacters(in: .whitespaces)
        guard let start = Int64(startText), start >= 0 else { return nil }
        guard let end = Int64(endText), end >= start else { return nil }
        let (upper, overflow) = end.addingReportingOverflow(1)
        guard !overflow else { return nil }
        return start..<upper
    }

    private static func isRetryable(_ error: any Error) -> Bool {
        if let api = error as? HostAPIError {
            return api.code == HostAPIError.timedOutCode || api.code == HostAPIError.connectionFailedCode
        }
        if let url = error as? URLError {
            return url.code == .timedOut || url.code == .networkConnectionLost
        }
        return false
    }

    private static func seconds(from duration: Duration) -> Double {
        let comps = duration.components
        return Double(comps.seconds) + Double(comps.attoseconds) / 1e18
    }

    private static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in bytes.indices {
            bytes[i] = UInt8.random(in: 0...255)
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

/// 세션별 HLS 재생목록·세그먼트 바이트 범위 LRU 캐시.
private final class ProxyByteCache: Sendable {
    struct Hit: Sendable {
        var data: Data
        var startOffset: Int64
        var totalLength: Int64
        var contentType: String?
    }

    private struct Key: Hashable {
        var asset: String
        var start: Int64
        var end: Int64
    }

    private struct Entry {
        var data: Data
        var startOffset: Int64
        var totalLength: Int64
        var contentType: String?
        var tick: UInt64
    }

    private struct State {
        var full: [String: Entry] = [:]
        var ranges: [Key: Entry] = [:]
        var totalBytes: Int = 0
        var tick: UInt64 = 0
    }

    private let maxBytes: Int
    private let state = Mutex<State>(State())

    init(maxBytes: Int) {
        self.maxBytes = max(0, maxBytes)
    }

    func read(asset: String, range: Range<Int64>?) -> Hit? {
        state.withLock { st in
            if let range {
                let key = Key(asset: asset, start: range.lowerBound, end: range.upperBound)
                if var entry = st.ranges[key] {
                    st.tick += 1
                    entry.tick = st.tick
                    st.ranges[key] = entry
                    return Hit(data: entry.data, startOffset: entry.startOffset, totalLength: entry.totalLength, contentType: entry.contentType)
                }
                if var full = st.full[asset], range.lowerBound >= 0, range.upperBound <= Int64(full.data.count) {
                    st.tick += 1
                    full.tick = st.tick
                    st.full[asset] = full
                    let slice = full.data.subdata(in: Int(range.lowerBound)..<Int(range.upperBound))
                    return Hit(data: slice, startOffset: range.lowerBound, totalLength: Int64(full.data.count), contentType: full.contentType)
                }
                return nil
            }
            guard var entry = st.full[asset] else { return nil }
            st.tick += 1
            entry.tick = st.tick
            st.full[asset] = entry
            return Hit(data: entry.data, startOffset: 0, totalLength: Int64(entry.data.count), contentType: entry.contentType)
        }
    }

    func storeFull(asset: String, data: Data, contentType: String?) {
        guard data.count <= maxBytes else { return }
        state.withLock { st in
            if let old = st.full.removeValue(forKey: asset) {
                st.totalBytes -= old.data.count
            }
            st.tick += 1
            st.full[asset] = Entry(data: data, startOffset: 0, totalLength: Int64(data.count), contentType: contentType, tick: st.tick)
            st.totalBytes += data.count
            evictIfNeeded(&st)
        }
    }

    func storeRange(asset: String, start: Int64, totalLength: Int64, data: Data, contentType: String?) {
        guard !data.isEmpty, data.count <= maxBytes else { return }
        let key = Key(asset: asset, start: start, end: start + Int64(data.count))
        state.withLock { st in
            if let old = st.ranges.removeValue(forKey: key) {
                st.totalBytes -= old.data.count
            }
            st.tick += 1
            st.ranges[key] = Entry(data: data, startOffset: start, totalLength: totalLength, contentType: contentType, tick: st.tick)
            st.totalBytes += data.count
            evictIfNeeded(&st)
        }
    }

    func clear() {
        state.withLock { st in
            st.full.removeAll()
            st.ranges.removeAll()
            st.totalBytes = 0
        }
    }

    private func evictIfNeeded(_ st: inout State) {
        while st.totalBytes > maxBytes {
            if let oldestRange = st.ranges.min(by: { $0.value.tick < $1.value.tick }) {
                st.totalBytes -= oldestRange.value.data.count
                st.ranges.removeValue(forKey: oldestRange.key)
            } else if let oldestFull = st.full.min(by: { $0.value.tick < $1.value.tick }) {
                st.totalBytes -= oldestFull.value.data.count
                st.full.removeValue(forKey: oldestFull.key)
            } else {
                break
            }
        }
    }
}
