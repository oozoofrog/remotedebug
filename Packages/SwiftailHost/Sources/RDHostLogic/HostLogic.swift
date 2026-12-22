import CryptoKit
import Foundation
import RDModels

// 공개 접점: HostLogic(options:), handle(_:), publish(_:), unpublish(buildID:), publishResource(_:),
// unpublishResource(id:), publishReview(_:), unpublishReview(id:), setAgentBoard(_:), setDevices(_:), openPairing(ttlSeconds:),
// decidePairing(requestID:allow:), counts(), deviceStableIDs(), sweep(), close().
// JSON 입력 접점: publish(json:), publishResource(json:), setDevices(json:).
// 전송 중 취소·진행률·읽기 오류는 HostFileTransferMonitoring의 추가 접점으로 알린다.
// Options의 사건 콜백은 순서대로 동기 호출된다. 콜백에서는 오래 기다리거나 다른 스레드의 호스트 호출을 기다리지 않는다.
public final class HostLogic: HostRequestHandling, @unchecked Sendable {
    public struct Info: Sendable {
        public var hostID: String
        public var hostName: String
        public var fqDN: String
        public var appVersion: String
        public init(hostID: String, hostName: String, fqDN: String, appVersion: String) {
            (self.hostID, self.hostName, self.fqDN, self.appVersion) = (hostID, hostName, fqDN, appVersion)
        }
    }

    public struct DirectInfo: Sendable {
        public var id: String
        public var port: Int
        public var spki: String
        public init(id: String, port: Int, spki: String) { (self.id, self.port, self.spki) = (id, port, spki) }
    }

    public struct Limits: Sendable {
        public var pairRequestTTL: TimeInterval
        public var pairMaxFailures: Int
        public var sessionTTL: TimeInterval
        public var sessionMaxTTL: TimeInterval
        public var manifestMaxFetches: Int
        /// USB 케이블 설치 하나가 끝나기를 기다리는 시간(초). 넘으면 세션을 실패로 끝내고 사본을 지운다.
        /// 큰 앱은 풀고 옮기는 데 오래 걸리므로 넉넉하게 둔다. Mac 앱의 도구 기한(`CableInstaller`)은 이보다 짧다.
        public var cableInstallTimeout: TimeInterval
        public static let defaultCableInstallTimeout: TimeInterval = 1800
        public init(pairRequestTTL: TimeInterval = 120, pairMaxFailures: Int = 5,
                    sessionTTL: TimeInterval = 180, sessionMaxTTL: TimeInterval = 600, manifestMaxFetches: Int = 5,
                    cableInstallTimeout: TimeInterval = Limits.defaultCableInstallTimeout) {
            self.cableInstallTimeout = cableInstallTimeout <= 0 ? Limits.defaultCableInstallTimeout : cableInstallTimeout
            self.pairRequestTTL = pairRequestTTL == 0 ? 120 : pairRequestTTL
            self.pairMaxFailures = pairMaxFailures == 0 ? 5 : pairMaxFailures
            self.sessionTTL = sessionTTL == 0 ? 180 : sessionTTL
            self.sessionMaxTTL = sessionMaxTTL == 0 ? 600 : sessionMaxTTL
            self.manifestMaxFetches = manifestMaxFetches == 0 ? 5 : manifestMaxFetches
        }
    }

    public enum ReviewStreamAssetLookup: Sendable, Equatable {
        case ready(path: String, contentType: String)
        case preparing
        case unavailable
    }

    public struct Options: Sendable {
        public var now: @Sendable () -> Date
        public var publishDirectory: String
        public var info: @Sendable () -> Info
        public var baseURL: @Sendable () -> String
        public var limits: Limits
        public var direct: @Sendable () -> DirectInfo?
        public var events: @Sendable (CoreEvent) -> Void
        public var updatePageURL: @Sendable () -> String
        public var eventDetails: (@Sendable (EmittedEvent) -> Void)?
        /// USB 케이블 설치(protocol-addenda R). nil이면 그 경로는 `404 not_found`다.
        public var cableInstaller: (any HostCableInstalling)?
        /// 번들 ID의 확인 목록 JSON(docs/protocol-addenda.md L.4). 없으면 `nil`.
        public var feedbackChecklist: @Sendable (String) -> Data? = { _ in nil }
        /// 이 호스트 노드를 만든 계정의 로그인 이름(docs/protocol-addenda.md W). 모르면 빈 문자열이고, 그때는 계정 연결을 받지 않는다.
        public var selfLoginName: @Sendable () -> String = { "" }
        /// Mac의 공식 Tailscale HTTPS 호스트(`<MagicDNS>:<포트>`). 비어 있으면 `/v1/info`에 싣지 않는다.
        public var officialTailscaleHost: @Sendable () -> String = { "" }
        /// 검토 동영상의 적응형(ABR) HLS 자산 조회(`sha256`, `asset`, `sourcePath`).
        public var reviewStreamAsset: @Sendable (_ sha256: String, _ asset: String, _ sourcePath: String) -> ReviewStreamAssetLookup = { _, _, _ in .unavailable }
        public init(publishDirectory: String, info: @escaping @Sendable () -> Info,
                    baseURL: @escaping @Sendable () -> String, now: @escaping @Sendable () -> Date = { Date() },
                    limits: Limits = Limits(), direct: @escaping @Sendable () -> DirectInfo? = { nil },
                    events: @escaping @Sendable (CoreEvent) -> Void,
                    updatePageURL: @escaping @Sendable () -> String = { "" },
                    eventDetails: (@Sendable (EmittedEvent) -> Void)? = nil,
                    cableInstaller: (any HostCableInstalling)? = nil,
                    feedbackChecklist: @escaping @Sendable (String) -> Data? = { _ in nil },
                    selfLoginName: @escaping @Sendable () -> String = { "" },
                    officialTailscaleHost: @escaping @Sendable () -> String = { "" },
                    reviewStreamAsset: @escaping @Sendable (_ sha256: String, _ asset: String, _ sourcePath: String) -> ReviewStreamAssetLookup = { _, _, _ in .unavailable }) {
            self.feedbackChecklist = feedbackChecklist
            self.selfLoginName = selfLoginName
            self.officialTailscaleHost = officialTailscaleHost
            self.reviewStreamAsset = reviewStreamAsset
            self.publishDirectory = publishDirectory
            self.info = info
            self.baseURL = baseURL
            self.now = now
            self.limits = limits
            self.direct = direct
            self.events = events
            self.updatePageURL = updatePageURL
            self.eventDetails = eventDetails
            self.cableInstaller = cableInstaller
        }
    }

    public struct PairingCode: Sendable {
        public var code: String
        public var expiresAt: Date
        public var displayCode: String { HostIDs.displayPairCode(code) }
    }

    let options: Options
    let publishDirectory: String
    let snapshotDirectory: String
    // 모든 가변 상태와 사건 순서는 이 잠금으로 보호한다. 본문 읽기 동안은 잠그지 않는다.
    let lock = NSRecursiveLock()
    var closed = false
    var devices: [String: DeviceEntry] = [:]
    /// docs/protocol-addenda.md S: 묶인 노드의 StableID → 그 노드를 묶은 기기 항목의 `nodeStableId`.
    /// `devices`를 바꾼 뒤에는 `rebuildNodeLinks()`로 다시 만든다.
    var nodeLinks: [String: String] = [:]
    var deviceWireDates: [String: String] = [:]
    var pairCode: PairCode?
    var pairRequests: [String: PairRequest] = [:]
    var builds: [String: Build] = [:]
    var resources: [String: Resource] = [:]
    /// 검토 요청(addenda U). 키는 검토 id다.
    var reviews: [String: Review] = [:]
    var sessions: [String: Session] = [:]
    var tokens: [String: Session] = [:]
    var fileTransfers: [String: FileTransfer] = [:]
    var denials: [String: Denial] = [:]
    var directFailures: [String: DirectFailure] = [:]
    /// 노드 묶기(S절)에서 토큰이 틀린 횟수. 키는 요청한 노드의 StableID다.
    var linkFailures: [String: DirectFailure] = [:]
    /// 케이블 설치가 돌고 있는 iPhone(UDID). 한 기기에는 한 번에 하나만 설치한다.
    var cableInstalls: Set<String> = []
    var agentBoard = Data(#"{"enabled":false,"projects":[],"agents":[],"requests":[]}"#.utf8)
    var agentEnabled = false
    var delegatedPairingHandler: (any DelegatedPairingHandler)?
    var remoteManagementHandler: (any RemoteManagementHandler)?
    /// docs/protocol-addenda.md W: 같은 계정의 노드를 페어링 없이 받는가. 기본은 켜짐이다.
    var accountJoinEnabled = true
    /// 계정이 같아도 받지 않는 노드(Mac에서 허용 목록에서 뺀 노드의 StableID).
    var blockedAccountNodes: Set<String> = []

    public init(options: Options) throws {
        self.options = options
        let fm = FileManager.default
        guard !options.publishDirectory.isEmpty else { throw HostErrors.make("invalid_config", "publishDir가 필요합니다.") }
        let directory = URL(fileURLWithPath: options.publishDirectory).standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: directory.path, isDirectory: &isDirectory) else {
            throw HostErrors.make("invalid_config", "publishDir를 찾을 수 없습니다.")
        }
        guard isDirectory.boolValue else { throw HostErrors.make("invalid_config", "publishDir가 폴더가 아닙니다.") }
        publishDirectory = directory.path
        snapshotDirectory = directory.appendingPathComponent(".rd-snapshots").path
        do {
            if (try? fm.attributesOfItem(atPath: snapshotDirectory)) != nil { try fm.removeItem(atPath: snapshotDirectory) }
        } catch { throw HostErrors.make("invalid_config", "게시 폴더의 .rd-snapshots를 비울 수 없습니다.") }
        do { try fm.createDirectory(atPath: snapshotDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        catch { throw HostErrors.make("invalid_config", "게시 폴더에 .rd-snapshots를 만들 수 없습니다.") }
    }

    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// `varyHeaders`는 응답 본문을 바꾸는 요청 헤더다. 200과 304 모두 `Vary`에 싣는다.
    func conditionalJSON(_ response: HostResponse, request: HostRequest, varyHeaders: [String] = []) -> HostResponse {
        guard response.status == 200, case .bytes(let bytes) = response.body else { return response }
        let digest = SHA256.hash(data: bytes)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let etag = "\"\(hex)\""
        let vary = varyHeaders.isEmpty ? [] : [("Vary", varyHeaders.joined(separator: ", "))]
        if let ifNoneMatch = request.header("if-none-match"), Self.weakETagMatches(ifNoneMatch, etag: etag) {
            return HostResponse(status: 304, headers: [("ETag", etag), ("Cache-Control", "no-store")] + vary, body: .none)
        }
        var updated = response
        updated.headers += [("ETag", etag)] + vary
        return updated
    }

    static func weakETagMatches(_ header: String, etag: String) -> Bool {
        let target = etag.hasPrefix("W/") ? String(etag.dropFirst(2)) : etag
        return header.split(separator: ",").contains { part in
            let tag = part.trimmingCharacters(in: .whitespaces)
            if tag == "*" { return true }
            let normalized = tag.hasPrefix("W/") ? String(tag.dropFirst(2)) : tag
            return normalized == target
        }
    }

    func emit(_ event: CoreEvent, receivedAt: Date? = nil, nodeName: String? = nil, deviceID: String? = nil) {
        options.events(event)
        let wireDate: String?
        switch event {
        case .deviceAdded(let device), .deviceUpdated(let device):
            wireDate = deviceWireDates[device.nodeStableId].flatMap { $0 == hostTimestamp(device.pairedAt) ? nil : $0 }
        default: wireDate = nil
        }
        options.eventDetails?(EmittedEvent(event: event, receivedAt: receivedAt, nodeName: nodeName, deviceID: deviceID, devicePairedAt: wireDate))
    }

    public func counts() -> (builds: Int, devices: Int) { locked { (builds.count, devices.count) } }
    public func deviceStableIDs() -> [String] { locked { Array(devices.keys) } }

    public func setDevices(_ entries: [DeviceEntry]) throws {
        var next: [String: DeviceEntry] = [:]
        for entry in entries {
            guard !entry.nodeStableId.isEmpty else { throw HostErrors.make("bad_request", "nodeStableId가 비어 있습니다.") }
            next[entry.nodeStableId] = entry
        }
        locked {
            devices = next
            rebuildNodeLinks()
            deviceWireDates.removeAll()
            for session in sessions.values where next[session.peer.stableID] == nil { failSession(session) }
        }
    }

    public func openPairing(ttlSeconds: Int) throws -> PairingCode {
        guard ttlSeconds <= 3600 else { throw HostErrors.make("bad_request", "ttl_seconds는 3600 이하여야 합니다.") }
        return locked {
            let value = PairingCode(code: HostIDs.newPairCode(), expiresAt: options.now().addingTimeInterval(ttlSeconds <= 0 ? 300 : Double(ttlSeconds)))
            pairCode = PairCode(value: value)
            return value
        }
    }

    public func decidePairing(requestID: String, allow: Bool) throws -> DeviceEntry? {
        try locked {
            guard let request = pairRequests[requestID] else { throw HostErrors.make("bad_request", "알 수 없는 페어링 요청입니다.") }
            expirePair(request, now: options.now())
            guard request.state == .pending else {
                throw HostErrors.make("bad_request", "이미 처리되었거나 만료된 페어링 요청입니다: " + request.state.rawValue)
            }
            request.state = allow ? .approved : .denied
            var device: DeviceEntry?
            if allow {
                let existing = devices[request.peer.stableID]
                let entry = DeviceEntry(id: existing?.id ?? HostIDs.newID("d_"), name: request.name,
                                        nodeStableId: request.peer.stableID, nodeName: request.peer.nodeName,
                                        loginName: request.peer.loginName, pairedAt: options.now())
                devices[entry.nodeStableId] = entry
                deviceWireDates.removeValue(forKey: entry.nodeStableId)
                unblockAccountNode(entry.nodeStableId)
                device = entry
                emit(.deviceAdded(entry))
                // 따로 페어링한 노드는 다른 기기에 묶어 두지 않는다(S절). 다시 페어링한 항목에는 묶인 노드가 없다.
                unlinkNode(entry.nodeStableId, keeping: nil)
                rebuildNodeLinks()
            }
            emit(.pairDecided(.init(requestId: request.id, state: request.state)))
            return device
        }
    }

    func expirePair(_ request: PairRequest, now: Date) {
        if request.state == .pending && now >= request.expires {
            request.state = .expired
            emit(.pairDecided(.init(requestId: request.id, state: .expired)))
        }
    }

    public func setAgentBoard(_ board: Data) throws {
        guard board.count <= 2 << 20 else { throw HostErrors.make("bad_request", "에이전트 상태 JSON이 너무 큽니다(최대 2MiB).") }
        let object: HostJSON
        do { object = try HostJSON(data: board, singleValue: true) }
        catch { throw HostErrors.make("bad_request", "에이전트 상태 JSON을 읽지 못했습니다.") }
        let enabled: Bool
        do { enabled = try object.bool("enabled") }
        catch { throw HostErrors.make("bad_request", "에이전트 상태 JSON을 읽지 못했습니다.") }
        locked { agentBoard = board; agentEnabled = enabled }
    }

    public func sweep() {
        locked {
            let now = options.now()
            for (id, request) in pairRequests {
                expirePair(request, now: now)
                if request.state != .pending && now.timeIntervalSince(request.expires) > 3600 { pairRequests.removeValue(forKey: id) }
            }
            for (id, session) in sessions {
                expireSession(session, now: now)
                if session.terminal && session.inflight == 0 && now.timeIntervalSince(session.expires) > 3600 {
                    sessions.removeValue(forKey: id)
                    tokens.removeValue(forKey: session.token)
                }
            }
            denials = denials.filter { $0.value.suppressed != 0 || now.timeIntervalSince($0.value.last) < 5 }
            directFailures = directFailures.filter { now.timeIntervalSince($0.value.first) < 60 }
            linkFailures = linkFailures.filter { now.timeIntervalSince($0.value.first) < 60 }
        }
    }

    public func close() {
        locked {
            closed = true
            for session in sessions.values { failSession(session) }
            for build in builds.values { try? FileManager.default.removeItem(atPath: build.file.path) }
            for resource in resources.values { if let file = resource.file { try? FileManager.default.removeItem(atPath: file.path) } }
            for review in reviews.values {
                for file in review.files.values { try? FileManager.default.removeItem(atPath: file.path) }
                for map in review.revisionFiles.values {
                    for file in map.values { try? FileManager.default.removeItem(atPath: file.path) }
                }
            }
            builds.removeAll()
            resources.removeAll()
            reviews.removeAll()
        }
    }

    struct Denial { var last: Date; var suppressed = 0 }
    struct DirectFailure { var first: Date; var count: Int }
    final class PairCode {
        var value: PairingCode
        var failures = 0
        var burned = false
        init(value: PairingCode) { self.value = value }
    }
    final class PairRequest {
        let id: String
        let peer: HostPeer
        let name: String
        let expires: Date
        var state = PairState.pending
        init(id: String, peer: HostPeer, name: String, expires: Date) {
            (self.id, self.peer, self.name, self.expires) = (id, peer, name, expires)
        }
    }
}
