import Darwin
import Foundation
import Observation
import RDModels
import Synchronization

/// 업데이트 페이지 설정 입력(docs/protocol-addenda.md I. 예전 Go 코어의 `rd_update_page_set`과 같은 JSON).
public struct UpdatePageConfig: Codable, Sendable, Hashable {
    public struct Build: Codable, Sendable, Hashable {
        public var bundleId: String
        public var title: String
        public var version: String
        public var buildNumber: String
        public var minOS: String
        public var size: Int64
        public var sha256: String
        public var publishedAt: String
        public var ipaPath: String
        public var icon: Data?
    }

    public var listen: String
    public var publicURL: String
    public var page: Build?
}

/// 루프백 업데이트 페이지 서버. 실제 구현은 MacHostCore의 `SwiftailUpdatePage`다.
public protocol UpdatePageServing: Sendable {
    /// 적용하고 듣는 주소(`127.0.0.1:P`)를 돌려준다.
    func apply(_ config: UpdatePageConfig) async throws -> String
}

/// 이 Mac의 공식 Tailscale 명령.
public protocol TailscaleControlling: Sendable {
    /// 명령을 찾지 못하면 nil.
    func run(_ arguments: [String]) async -> (status: Int32, output: String)?
}

/// `/Applications/Tailscale.app`이나 PATH의 `tailscale`을 실행한다.
public struct TailscaleCLI: TailscaleControlling {
    public static let candidates = [
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/opt/homebrew/bin/tailscale",
        "/usr/local/bin/tailscale",
    ]

    public static let timedOutStatus: Int32 = 124
    public let timeout: Duration
    public let candidates: [String]

    public init(timeout: Duration = .seconds(10), candidates: [String] = Self.candidates) {
        self.timeout = timeout
        self.candidates = candidates
    }

    private struct RunState {
        typealias Continuation = CheckedContinuation<(status: Int32, output: String)?, Never>

        var continuation: Continuation?
        let reader: DispatchSourceRead
        let timer: DispatchSourceTimer
        var data = Data()

        // 자손이 쓰기 끝을 물고 있어도 EOF를 기다리지 않는다. 계속 써도 한 번에 파이프
        // 용량보다 넉넉한 1 MiB까지만 읽고 잠금을 풀어 타이머가 끼어들 수 있게 한다.
        mutating func drain(_ fd: Int32) {
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            let start = data.count
            while data.count - start < 1024 * 1024 {
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                data.append(buffer, count: count)
            }
        }

        mutating func claim(draining fd: Int32? = nil) -> Continuation? {
            guard let continuation else { return nil }
            self.continuation = nil
            timer.cancel()
            if let fd { drain(fd) }
            reader.cancel()
            return continuation
        }
    }

    public func run(_ arguments: [String]) async -> (status: Int32, output: String)? {
        guard let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        return await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            // Tailscale.app 실행 파일은 터미널 밖(TERM 없음)에서 띄우면 CLI가 아니라 GUI로 시작하려 한다.
            var environment = ProcessInfo.processInfo.environment
            environment["TAILSCALE_BE_CLI"] = "1"
            process.environment = environment
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            process.standardInput = FileHandle.nullDevice
            let queue = DispatchQueue.global(qos: .utility)
            let fd = pipe.fileHandleForReading.fileDescriptor
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
                let message = String(cString: strerror(errno))
                try? pipe.fileHandleForReading.close()
                try? pipe.fileHandleForWriting.close()
                continuation.resume(returning: (127, message))
                return
            }
            let state = Mutex(RunState(
                continuation: continuation,
                reader: DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue),
                timer: DispatchSource.makeTimerSource(queue: queue)
            ))
            state.withLock { run in
                run.reader.setEventHandler {
                    state.withLock { run in
                        if run.continuation != nil { run.drain(fd) }
                    }
                }
                // 마지막 읽기 콜백이 끝난 뒤에만 fd를 닫아 재사용된 fd를 읽지 않게 한다.
                run.reader.setCancelHandler {
                    try? pipe.fileHandleForReading.close()
                    try? pipe.fileHandleForWriting.close()
                }
                run.reader.activate()
                run.timer.setEventHandler {
                    guard let continuation = state.withLock({ $0.claim() }) else { return }
                    if process.isRunning {
                        process.terminate()
                        queue.asyncAfter(deadline: .now() + .milliseconds(200)) {
                            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                        }
                    }
                    continuation.resume(returning: (Self.timedOutStatus, "tailscale CLI timed out"))
                }
                run.timer.activate()
            }
            process.terminationHandler = { process in
                let result = state.withLock { run -> (RunState.Continuation, Data)? in
                    guard let continuation = run.claim(draining: fd) else { return nil }
                    return (continuation, run.data)
                }
                if let (continuation, data) = result {
                    continuation.resume(returning: (process.terminationStatus, String(decoding: data, as: UTF8.self)))
                }
            }
            do {
                try process.run()
                state.withLock { run in
                    if run.continuation != nil { run.timer.schedule(deadline: .now() + timeout / .seconds(1)) }
                }
            } catch {
                state.withLock { $0.claim() }?.resume(returning: (127, error.localizedDescription))
            }
        }
    }
}

enum TailscaleRouteLookup {
    case confirmed(UpdatePageModel.TailscaleState, isRouted: Bool)
    case failed(UpdatePageModel.TailscaleState)
}

private enum ProxyLookup {
    case proxy(String?)
    case failed
}

extension TailscaleControlling {
    func route(port: Int, path: String?, localProxy: String?) async -> TailscaleRouteLookup {
        guard let status = await run(["status", "--json"]) else {
            return .confirmed(.missing, isRouted: false)
        }
        guard status.status == 0,
              let json = (try? JSONSerialization.jsonObject(with: Data(status.output.utf8))) as? [String: Any] else {
            let reason = status.status == TailscaleCLI.timedOutStatus ? String(localized: "응답 시간 초과") : String(localized: "응답 없음")
            return .failed(.notConnected(reason))
        }
        let state = json["BackendState"] as? String ?? ""
        let dns = ((json["Self"] as? [String: Any])?["DNSName"] as? String ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard state == "Running", !dns.isEmpty else {
            return .confirmed(.notConnected(state.isEmpty ? String(localized: "응답 없음") : state), isRouted: false)
        }
        let connected = UpdatePageModel.TailscaleState.connected(dnsName: dns)
        guard let path, let localProxy else { return .confirmed(connected, isRouted: false) }
        switch await currentProxy(dns: dns, port: port, path: path) {
        case .proxy(let matched): return .confirmed(connected, isRouted: matched == localProxy)
        case .failed: return .failed(connected)
        }
    }

    private func currentProxy(dns: String, port: Int, path: String) async -> ProxyLookup {
        guard let result = await run(["serve", "status", "--json"]), result.status == 0,
              let json = (try? JSONSerialization.jsonObject(with: Data(result.output.utf8))) as? [String: Any]
        else { return .failed }
        let web = json["Web"] as? [String: Any]
        let site = web?["\(dns):\(port)"] as? [String: Any]
        let handlers = site?["Handlers"] as? [String: Any]
        let handler = handlers?[path] as? [String: Any]
        return .proxy((handler?["Proxy"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
    }
}

/// RemoteDebug iPhone 앱 자신의 업데이트를 공식 Tailscale로 내주는 페이지.
///
/// iOS는 앱을 바꾸는 동안 그 앱의 VPN(패킷 터널)을 멈춘다. 그래서 RemoteDebug 앱은 자기 VPN으로 자기 업데이트를 받을 수 없다.
/// Mac 앱이 루프백에 페이지를 열고, 공식 Tailscale의 `tailscale serve`가 비밀 경로를 그 페이지로 넘긴다.
/// 페이지는 Mac에 게시된 가장 최근 iPhone 앱 빌드를 자동으로 내준다.
@MainActor
@Observable
public final class UpdatePageModel {
    public enum TailscaleState: Sendable, Hashable {
        case checking
        /// 이 Mac에 공식 Tailscale 앱이 없다.
        case missing
        /// 앱은 있지만 연결돼 있지 않다(상태 문구).
        case notConnected(String)
        /// 연결됨. 이 Mac의 MagicDNS 이름.
        case connected(dnsName: String)
    }

    struct Settings: Codable, Sendable {
        var path: String
        var port: Int
    }

    public private(set) var tailscale: TailscaleState = .checking
    /// `tailscale serve`가 이 페이지로 넘기고 있다.
    public private(set) var isRouted = false
    /// iPhone이 Safari로 여는 주소. 공식 Tailscale 연결과 경로가 모두 준비돼야 있다.
    public private(set) var pageURL: URL?
    /// 페이지가 내주는 빌드.
    public private(set) var servedBuild: BuildDescriptor?
    public private(set) var isWorking = false
    public var lastError: String?

    public let phoneBundleID: String
    @ObservationIgnored private let server: any UpdatePageServing
    @ObservationIgnored private let cli: any TailscaleControlling
    @ObservationIgnored private let file: JSONFile<Settings>
    @ObservationIgnored private var settings: Settings?
    @ObservationIgnored private var page: UpdatePageConfig.Build?
    @ObservationIgnored private var monitor: Task<Void, Never>?

    public init(root: URL, server: any UpdatePageServing, cli: any TailscaleControlling = TailscaleCLI(),
                phoneBundleID: String = "com.oozoofrog.app.RemoteDebugPhone") {
        self.server = server
        self.cli = cli
        self.phoneBundleID = phoneBundleID
        self.file = JSONFile(url: root.appendingPathComponent("update-page.json"))
    }

    /// 경로 이름(`/remotedebug-update-<32자>`). 처음 부를 때 만든다.
    public var routePath: String? { settings?.path }
    public var localAddress: String? { settings.map { "127.0.0.1:\($0.port)" } }

    /// 페이지 서버를 열고 공식 Tailscale 상태를 읽는다.
    public func start() async {
        if settings == nil {
            settings = (try? file.load()) ?? Settings(path: "/remotedebug-update-" + Self.randomHex(16), port: 0)
        }
        await apply()
        await refresh()
    }

    /// 공식 Tailscale 연결이나 `tailscale serve` 설정이 앱 밖에서 바뀌어도 따라가게 주기적으로 다시 읽는다.
    public func startMonitoring(every interval: Duration = .seconds(60)) {
        guard monitor == nil else { return }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                await self.refresh()
            }
        }
    }

    /// 게시된 빌드가 바뀌었다. 가장 최근 iPhone 앱 빌드를 페이지에 올린다.
    public func sync(builds: [LibraryBuild], ipaURL: (String) -> URL) async {
        // 다른 팀으로 서명한 RemoteDebug는 번들 ID 앞부분이 다르다(`<앞부분>.RemoteDebugPhone`).
        let newest = builds.map(\.descriptor)
            .filter { $0.bundleId == phoneBundleID || $0.bundleId.hasSuffix(".RemoteDebugPhone") }
            .max { $0.publishedAt < $1.publishedAt }
        guard newest?.id != servedBuild?.id || (newest == nil) != (page == nil) else { return }
        servedBuild = newest
        page = newest.map { d in
            UpdatePageConfig.Build(bundleId: d.bundleId, title: d.displayName, version: d.version, buildNumber: d.buildNumber,
                                   minOS: d.minOS, size: d.ipa.size, sha256: d.ipa.sha256, publishedAt: RDTimestamp.string(d.publishedAt),
                                   ipaPath: ipaURL(d.id).path, icon: d.icon)
        }
        if settings != nil { await apply() }
    }

    /// 공식 Tailscale 연결과 경로를 다시 읽는다.
    public func refresh() async {
        switch await cli.route(port: 443, path: settings?.path, localProxy: localProxy) {
        case .confirmed(let state, let routed):
            tailscale = state
            isRouted = routed
        case .failed(let state):
            if isRouted, settings != nil { return }
            tailscale = state
            isRouted = false
        }
        await apply()
    }

    /// `tailscale serve`에 경로를 더한다(이 Mac의 tailnet 안에서만 열린다).
    public func enable() async {
        guard let path = settings?.path, let proxy = localProxy else { return }
        await runChange(["serve", "--bg", "--yes", "--set-path", path, proxy])
    }

    /// `tailscale serve`에서 경로를 뺀다.
    public func disable() async {
        guard let path = settings?.path else { return }
        await runChange(["serve", "--https=443", "--set-path", path, "off"])
    }

    private func runChange(_ arguments: [String]) async {
        isWorking = true
        defer { isWorking = false }
        lastError = nil
        guard let result = await cli.run(arguments) else {
            tailscale = .missing
            return
        }
        if result.status != 0 {
            lastError = String(localized: "공식 Tailscale 설정을 바꾸지 못했습니다: \(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        await refresh()
    }

    private var localProxy: String? {
        guard let port = settings?.port, port > 0 else { return nil }
        return "http://127.0.0.1:\(port)"
    }

    private func apply() async {
        guard var s = settings else { return }
        var publicURL = ""
        if isRouted, case .connected(let dns) = tailscale { publicURL = "https://\(dns)\(s.path)/" }
        let config = UpdatePageConfig(listen: "127.0.0.1:\(s.port)", publicURL: publicURL, page: page)
        do {
            let addr = try await server.apply(config)
            if s.port == 0, let port = addr.split(separator: ":").last.flatMap({ Int($0) }) {
                s.port = port
                settings = s
                try? file.save(s)
            } else if (try? file.load()) == nil {
                try? file.save(s)
            }
        } catch {
            lastError = String(localized: "업데이트 페이지를 열지 못했습니다: \(HostErrorText.message(for: error))")
        }
        pageURL = page != nil && !publicURL.isEmpty ? URL(string: publicURL) : nil
    }

    static func randomHex(_ bytes: Int) -> String {
        var g = SystemRandomNumberGenerator()
        return (0..<bytes).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &g)) }.joined()
    }
}
