import Foundation
import Network
import Security
import Synchronization
import Testing

@testable import PhoneClientKit

/// 루프백 HTTP 서버. 연결마다 요청 머리말을 받은 뒤 `respond(연결 번호, 연결)`을 부른다.
private final class LoopbackServer: Sendable {
    private let listener: NWListener
    private let connections = Mutex<[NWConnection]>([])
    let port: UInt16
    var connectionCount: Int { connections.withLock { $0.count } }

    init(tls: NWProtocolTLS.Options? = nil, respond: @escaping @Sendable (Int, NWConnection) async -> Void) async throws {
        let parameters = tls.map { NWParameters(tls: $0) } ?? .tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        let accepted = Mutex(0)
        let sink = Mutex<(@Sendable (NWConnection) -> Void)?>(nil)
        listener.newConnectionHandler = { connection in
            let index = accepted.withLock { value in defer { value += 1 }; return value }
            sink.withLock { $0 }?(connection)
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                guard data != nil else { return }
                Task { await respond(index, connection) }
            }
        }
        let (states, continuation) = AsyncStream<NWListener.State>.makeStream()
        listener.stateUpdateHandler = { continuation.yield($0) }
        listener.start(queue: .global())
        for await state in states {
            if case .ready = state { break }
            if case .failed(let error) = state { throw error }
        }
        port = try #require(listener.port?.rawValue)
        sink.withLock { $0 = { [weak self] connection in self?.connections.withLock { $0.append(connection) } } }
    }

    deinit {
        listener.cancel()
        for connection in connections.withLock({ $0 }) { connection.cancel() }
    }

    func request(_ method: String = "GET", timeout: TimeInterval, scheme: String = "http") -> URLRequest {
        var request = URLRequest(url: URL(string: "\(scheme)://127.0.0.1:\(port)/v1/builds")!)
        request.httpMethod = method
        request.timeoutInterval = timeout
        return request
    }
}

private func write(_ text: String, to connection: NWConnection) {
    connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in })
}

private func head(length: Int) -> String {
    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nX-RD-Protocol: 1\r\nContent-Length: \(length)\r\nConnection: close\r\n\r\n"
}

@Suite("진행 기준 제한 시간", .timeLimit(.minutes(1)))
struct ProgressTransportTests {
    /// 0.4초마다 한 조각씩 `count`개를 보낸다.
    private static func trickle(_ count: Int, to connection: NWConnection) async {
        write(head(length: count * 4), to: connection)
        for index in 0..<count {
            try? await Task.sleep(for: .milliseconds(400))
            write(String(format: "%04d", index), to: connection)
        }
    }

    @Test func trickledResponseOutlivesTheTimeoutInterval() async throws {
        let server = try await LoopbackServer { _, connection in await Self.trickle(7, to: connection) }
        let transport = URLSessionTransport(maximumTimeout: 20)
        let started = ContinuousClock.now
        let (data, response) = try await transport.send(server.request(timeout: 1.5))
        #expect(response.statusCode == 200)
        #expect(String(decoding: data, as: UTF8.self) == "0000000100020003000400050006")
        #expect(started.duration(to: .now) > .seconds(2.2))
        #expect(server.connectionCount == 1)
        #expect(transport.activeRequestCount == 0)
    }

    @Test func stalledResponseTimesOut() async throws {
        let server = try await LoopbackServer { _, connection in write(head(length: 100) + "partial", to: connection) }
        let transport = URLSessionTransport(maximumTimeout: 20)
        let started = ContinuousClock.now
        let error = await #expect(throws: URLError.self) { try await transport.send(server.request(timeout: 1.5)) }
        #expect(error?.code == .timedOut)
        #expect(started.duration(to: .now) < .seconds(10))
        #expect(transport.activeRequestCount == 0)
    }

    @Test func maximumTimeoutEndsAnEndlessTrickle() async throws {
        let server = try await LoopbackServer { _, connection in await Self.trickle(40, to: connection) }
        let transport = URLSessionTransport(maximumTimeout: 2)
        let error = await #expect(throws: URLError.self) { try await transport.send(server.request(timeout: 1.5)) }
        #expect(error?.code == .timedOut)
        #expect(transport.activeRequestCount == 0)
    }

    @Test func stalledFirstConnectionIsReplacedOnce() async throws {
        let server = try await LoopbackServer { index, connection in
            if index > 0 { write(head(length: 2) + "ok", to: connection) }
        }
        let transport = URLSessionTransport(maximumTimeout: 20)
        let (data, _) = try await transport.send(server.request(timeout: 10))
        #expect(String(decoding: data, as: UTF8.self) == "ok")
        #expect(server.connectionCount == 2)
        #expect(transport.activeRequestCount == 0)
    }

    @Test func firstStallWindowLeavesRoomForARetry() {
        #expect(URLSessionTransport.firstStallTimeout(limit: 1.5) == 1.5)
        #expect(URLSessionTransport.firstStallTimeout(limit: 10) == 5)
        #expect(URLSessionTransport.firstStallTimeout(limit: 30) == 15)
        #expect(URLSessionTransport.firstStallTimeout(limit: 60) == 15)
    }

    @Test func postIsNotSentAgain() async throws {
        let server = try await LoopbackServer { _, connection in connection.cancel() }
        let transport = URLSessionTransport(maximumTimeout: 20)
        await #expect(throws: URLError.self) { try await transport.send(server.request("POST", timeout: 10)) }
        #expect(server.connectionCount == 1)
    }

    @Test func cancellingTheCallerStopsTheRequestAtOnce() async throws {
        let server = try await LoopbackServer { _, _ in }
        let transport = URLSessionTransport(maximumTimeout: 20)
        let request = server.request(timeout: 20)
        let started = ContinuousClock.now
        let task = Task { try await transport.send(request) }
        while server.connectionCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(transport.activeRequestCount == 1)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(started.duration(to: .now) < .seconds(5))
        #expect(transport.activeRequestCount == 0)
    }

    #if os(macOS)
    /// 진행 감시로 바꾼 뒤에도 공개 키 고정이 모든 요청에 걸리는지 실제 TLS로 확인한다.
    @Test func pinnedTransportStillChecksTheKeyAndStalls() async throws {
        let (tls, pin) = try Self.selfSignedTLS()
        let server = try await LoopbackServer(tls: tls) { index, connection in
            if index == 0 { write(head(length: 2) + "ok", to: connection) }
        }
        let request = server.request(timeout: 1, scheme: "https")
        let good = PinnedURLSessionTransport(pin: pin, maximumTimeout: 20)
        let (data, _) = try await good.send(request)
        #expect(String(decoding: data, as: UTF8.self) == "ok")
        let stalled = await #expect(throws: URLError.self) { try await good.send(request) }
        #expect(stalled?.code == .timedOut)

        let bad = PinnedURLSessionTransport(pin: Data(count: 32).base64EncodedString(), maximumTimeout: 20)
        let refused = await #expect(throws: URLError.self) { try await bad.send(request) }
        #expect(refused?.code == .serverCertificateUntrusted)
    }

    /// 시험할 때마다 새로 만드는 자체 서명 P-256 인증서. Keychain에는 넣지 않는다.
    private static func selfSignedTLS() throws -> (NWProtocolTLS.Options, pin: String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rd-tls-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func openssl(_ arguments: String...) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            process.arguments = arguments
            process.currentDirectoryURL = dir
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }
        try openssl("ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", "key.pem")
        try openssl("req", "-x509", "-new", "-key", "key.pem", "-subj", "/CN=rd-test", "-days", "2", "-out", "cert.pem")
        try openssl("pkcs12", "-export", "-inkey", "key.pem", "-in", "cert.pem", "-passout", "pass:test", "-out", "id.p12")
        var items: CFArray?
        let options: [CFString: Any] = [kSecImportExportPassphrase: "test", kSecImportToMemoryOnly: true]
        try #require(SecPKCS12Import(try Data(contentsOf: dir.appendingPathComponent("id.p12")) as CFData, options as CFDictionary, &items) == errSecSuccess)
        let first = try #require((items as? [[CFString: Any]])?.first)
        let identity = first[kSecImportItemIdentity] as! SecIdentity
        var certificate: SecCertificate?
        SecIdentityCopyCertificate(identity, &certificate)
        let tls = NWProtocolTLS.Options()
        let localIdentity = try #require(sec_identity_create(identity))
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, localIdentity)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        let leaf = try #require(certificate)
        return (tls, try #require(SPKIPin.hash(of: leaf)))
    }
    #endif
}
