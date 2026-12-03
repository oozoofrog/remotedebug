import Foundation
import RDModels

/// `RemoteDebug --review-wait` 헤드리스 대기기.
/// LLM 폴링 없이 kqueue(`DispatchSource`)로 `agent/review-decisions/`를 감시해 결정이 떨어지면 즉시 JSON을 출력하고 종료한다.
/// Mac 앱이 재시작돼도 디스크 스냅샷만 감시하므로 끊어지지 않는다.
public enum ReviewDecisionWaiter {
    public static let argument = "--review-wait"

    public struct Options: Sendable, Hashable {
        public var reviewKey: String
        public var expectedRevision: Int?
        public var afterDecisionId: String?
        public var includeHold: Bool
        public var timeoutSeconds: TimeInterval?

        public init(
            reviewKey: String,
            expectedRevision: Int? = nil,
            afterDecisionId: String? = nil,
            includeHold: Bool = false,
            timeoutSeconds: TimeInterval? = nil
        ) {
            self.reviewKey = reviewKey
            self.expectedRevision = expectedRevision
            self.afterDecisionId = afterDecisionId
            self.includeHold = includeHold
            self.timeoutSeconds = timeoutSeconds
        }
    }

    public struct Output: Codable, Sendable, Hashable {
        public var ok: Bool
        public var reviewId: String?
        public var itemId: String?
        public var revision: Int?
        public var state: ReviewState?
        public var withdrawn: Bool?
        public var timedOut: Bool?
        public var decisionFile: String?
        public var decision: ReviewDecisionDocument?
        public var error: String?

        public init(
            ok: Bool,
            reviewId: String? = nil,
            itemId: String? = nil,
            revision: Int? = nil,
            state: ReviewState? = nil,
            withdrawn: Bool? = nil,
            timedOut: Bool? = nil,
            decisionFile: String? = nil,
            decision: ReviewDecisionDocument? = nil,
            error: String? = nil
        ) {
            self.ok = ok
            self.reviewId = reviewId
            self.itemId = itemId
            self.revision = revision
            self.state = state
            self.withdrawn = withdrawn
            self.timedOut = timedOut
            self.decisionFile = decisionFile
            self.decision = decision
            self.error = error
        }
    }

    public struct WaitResult: Sendable, Hashable {
        public var exitCode: Int32
        public var output: Output

        public init(exitCode: Int32, output: Output) {
            self.exitCode = exitCode
            self.output = output
        }
    }

    public static let usage = "사용법: rd review-wait <검토 id|item_id> [--revision <번호>] [--after-decision <decisionId>] [--include-hold] [--timeout <초>]"

    /// 인자 파싱. 잘못된 인자면 오류 문구.
    public static func parse(arguments: [String]) -> Result<Options, ReviewDeskFailure> {
        var reviewKey: String?
        var expectedRevision: Int?
        var afterDecisionId: String?
        var includeHold = false
        var timeoutSeconds: TimeInterval?

        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--revision":
                index += 1
                guard index < arguments.count, let rev = Int(arguments[index]), rev >= 1 else {
                    return .failure(ReviewDeskFailure("--revision에는 1 이상의 정수가 필요합니다."))
                }
                expectedRevision = rev
            case "--after-decision":
                index += 1
                guard index < arguments.count, !arguments[index].isEmpty else {
                    return .failure(ReviewDeskFailure("--after-decision에는 decisionId가 필요합니다."))
                }
                afterDecisionId = arguments[index]
            case "--include-hold":
                includeHold = true
            case "--timeout":
                index += 1
                guard index < arguments.count, let sec = Double(arguments[index]), sec.isFinite, sec > 0, sec <= 30 * 24 * 3600 else {
                    return .failure(ReviewDeskFailure("--timeout에는 0보다 크고 30일 이하인 초 숫자가 필요합니다."))
                }
                timeoutSeconds = sec
            case "-h", "--help":
                return .failure(ReviewDeskFailure(usage))
            default:
                if arg.hasPrefix("-") {
                    return .failure(ReviewDeskFailure("알 수 없는 옵션입니다: \(arg). \(usage)"))
                }
                guard reviewKey == nil else {
                    return .failure(ReviewDeskFailure("검토 id는 하나만 줄 수 있습니다. \(usage)"))
                }
                reviewKey = arg.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            index += 1
        }
        guard let reviewKey, !reviewKey.isEmpty else {
            return .failure(ReviewDeskFailure(usage))
        }
        return .success(Options(
            reviewKey: reviewKey,
            expectedRevision: expectedRevision,
            afterDecisionId: afterDecisionId,
            includeHold: includeHold,
            timeoutSeconds: timeoutSeconds
        ))
    }

    /// CLI 진입점(`RemoteDebug --review-wait ...`). stdout에 JSON 한 줄을 출력하고 종료 코드를 돌려준다.
    public static func runCLI(arguments: [String], paths: HostPaths) -> Int32 {
        let result: WaitResult
        switch parse(arguments: arguments) {
        case .failure(let failure):
            result = WaitResult(exitCode: 2, output: Output(ok: false, error: failure.message))
        case .success(let options):
            result = waitBlocking(options: options, paths: paths)
        }
        if let data = try? RDJSON.encoder().encode(result.output) {
            FileHandle.standardOutput.write(data + Data("\n".utf8))
        }
        return result.exitCode
    }

    /// `kqueue`로 `paths.reviewDecisionsDir`를 감시하며 조건에 맞는 결정이나 철회를 기다린다.
    public static func waitBlocking(options: Options, paths: HostPaths) -> WaitResult {
        let fm = FileManager.default
        try? fm.createDirectory(at: paths.reviewDecisionsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        guard let resolvedID = resolveReviewID(key: options.reviewKey, paths: paths) else {
            return WaitResult(exitCode: 1, output: Output(ok: false, error: "검토 항목이 없습니다: \(options.reviewKey)"))
        }

        let semaphore = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "remotedebug.review-wait")
        let state = WaitState()

        let finish: @Sendable (WaitResult) -> Void = { result in
            if state.tryFinish(result) {
                semaphore.signal()
            }
        }

        let decisionPath = paths.reviewDecisionURL(forID: resolvedID).path
        let evaluate: @Sendable () -> Void = {
            guard let snapshot = loadSnapshot(reviewID: resolvedID, paths: paths) else { return }
            if let matched = match(snapshot: snapshot, options: options, filePath: decisionPath) {
                finish(matched)
            }
        }

        // kqueue 감시기를 먼저 건 뒤 초기 상태를 확인해 경쟁 조건(lost wakeup)을 없앤다.
        let fd = open(paths.reviewDecisionsDir.path, O_EVTONLY)
        var fsSource: DispatchSourceFileSystemObject?
        if fd >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .extend, .attrib], queue: queue)
            source.setEventHandler(handler: evaluate)
            source.setCancelHandler { close(fd) }
            source.resume()
            fsSource = source
        }

        // 디렉터리 재생성이나 예전 버전 `reviews.json` 갱신에 대비한 저부하 안전 타이머(2초).
        let safetyTimer = DispatchSource.makeTimerSource(queue: queue)
        safetyTimer.schedule(deadline: .now() + 2, repeating: 2)
        safetyTimer.setEventHandler(handler: evaluate)
        safetyTimer.resume()

        var timeoutTimer: DispatchSourceTimer?
        if let seconds = options.timeoutSeconds {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + seconds)
            timer.setEventHandler {
                finish(WaitResult(exitCode: 124, output: Output(ok: false, reviewId: resolvedID, timedOut: true, error: "대기 시간이 지났습니다.")))
            }
            timer.resume()
            timeoutTimer = timer
        }

        // 감시기 등록 직후 초기 상태 점검.
        queue.async(execute: evaluate)

        semaphore.wait()
        fsSource?.cancel()
        safetyTimer.cancel()
        timeoutTimer?.cancel()

        return state.result ?? WaitResult(exitCode: 1, output: Output(ok: false, error: "대기를 마쳤습니다."))
    }

    private final class WaitState: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: WaitResult?

        func tryFinish(_ value: WaitResult) -> Bool {
            lock.withLock {
                if stored != nil { return false }
                stored = value
                return true
            }
        }

        var result: WaitResult? { lock.withLock { stored } }
    }

    public static func wait(options: Options, paths: HostPaths) async -> WaitResult {
        await Task.detached {
            waitBlocking(options: options, paths: paths)
        }.value
    }

    static func resolveReviewID(key: String, paths: HostPaths) -> String? {
        if ReviewRules.isValidReviewID(key), FileManager.default.fileExists(atPath: paths.reviewDecisionURL(forID: key).path) {
            return key
        }
        if let reviews = try? JSONFile<[StoredReview]>(url: paths.reviewsFile).load() {
            if let match = reviews.first(where: { $0.id == key }) ?? reviews.first(where: { $0.item.itemId == key }) {
                return match.id
            }
        }
        // `rv_...` id가 아직 파일에 쓰이기 전이어도 형식이 맞으면 대기할 수 있게 허용한다.
        return ReviewRules.isValidReviewID(key) ? key : nil
    }

    static func loadSnapshot(reviewID: String, paths: HostPaths) -> ReviewDecisionStateSnapshot? {
        let url = paths.reviewDecisionURL(forID: reviewID)
        if let data = try? Data(contentsOf: url),
           let snapshot = try? RDJSON.decoder().decode(ReviewDecisionStateSnapshot.self, from: data) {
            return snapshot
        }
        // 업그레이드 이전에 저장된 항목은 `reviews.json`에서 호환 읽기한다.
        if let reviews = try? JSONFile<[StoredReview]>(url: paths.reviewsFile).load(),
           let stored = reviews.first(where: { $0.id == reviewID }) {
            return ReviewDecisionStateSnapshot(item: stored.item)
        }
        return nil
    }

    static func match(snapshot: ReviewDecisionStateSnapshot, options: Options, filePath: String) -> WaitResult? {
        if snapshot.state == .withdrawn {
            return WaitResult(
                exitCode: 0,
                output: Output(
                    ok: true,
                    reviewId: snapshot.reviewId,
                    itemId: snapshot.itemId,
                    revision: snapshot.revision,
                    state: .withdrawn,
                    withdrawn: true,
                    decisionFile: FileManager.default.fileExists(atPath: filePath) ? filePath : nil
                )
            )
        }
        guard let decision = snapshot.decision else { return nil }
        if let expectedRevision = options.expectedRevision, decision.revision < expectedRevision {
            return nil
        }
        if let afterDecisionId = options.afterDecisionId, decision.decisionId == afterDecisionId {
            return nil
        }
        if decision.decision == .hold && !options.includeHold {
            return nil
        }
        return WaitResult(
            exitCode: 0,
            output: Output(
                ok: true,
                reviewId: snapshot.reviewId,
                itemId: snapshot.itemId,
                revision: decision.revision,
                state: snapshot.state,
                decisionFile: FileManager.default.fileExists(atPath: filePath) ? filePath : nil,
                decision: decision
            )
        )
    }
}
