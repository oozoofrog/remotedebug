import Foundation
import RDModels

// 검토 결정을 Paseo·Orca 에이전트에 토큰 낭비 없이 푸시 전달한다(docs/protocol-addenda.md U.9).

/// 검토 요청을 보낸 호출자 프로세스(MCP 서버 또는 `rd` 스크립트)의 환경 정보.
/// Mac 앱은 호출자의 환경 변수를 물려받지 않으므로 요청 줄에 실어 보낸다.
public struct ReviewCallerContext: Codable, Sendable, Hashable {
    public var paseoAgentId: String?
    public var paseoHome: String?
    public var orcaTerminalHandle: String?
    public var orcaSessionId: String?
    public var orcaBotName: String?
    public var orcaChatId: String?

    public init(
        paseoAgentId: String? = nil,
        paseoHome: String? = nil,
        orcaTerminalHandle: String? = nil,
        orcaSessionId: String? = nil,
        orcaBotName: String? = nil,
        orcaChatId: String? = nil
    ) {
        self.paseoAgentId = Self.clean(paseoAgentId)
        self.paseoHome = Self.clean(paseoHome)
        self.orcaTerminalHandle = Self.clean(orcaTerminalHandle)
        self.orcaSessionId = Self.clean(orcaSessionId)
        self.orcaBotName = Self.clean(orcaBotName)
        self.orcaChatId = Self.clean(orcaChatId)
    }

    enum CodingKeys: String, CodingKey {
        case paseoAgentId, paseoHome, orcaTerminalHandle, orcaSessionId, orcaBotName, orcaChatId
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            paseoAgentId: try c.decodeIfPresent(String.self, forKey: .paseoAgentId),
            paseoHome: try c.decodeIfPresent(String.self, forKey: .paseoHome),
            orcaTerminalHandle: try c.decodeIfPresent(String.self, forKey: .orcaTerminalHandle),
            orcaSessionId: try c.decodeIfPresent(String.self, forKey: .orcaSessionId),
            orcaBotName: try c.decodeIfPresent(String.self, forKey: .orcaBotName),
            orcaChatId: try c.decodeIfPresent(String.self, forKey: .orcaChatId)
        )
    }

    public static func current(environment: [String: String] = ProcessInfo.processInfo.environment) -> ReviewCallerContext {
        ReviewCallerContext(
            paseoAgentId: environment["PASEO_AGENT_ID"],
            paseoHome: environment["PASEO_HOME"],
            orcaTerminalHandle: environment["ORCA_TERMINAL_HANDLE"],
            orcaSessionId: environment["ORCA_SESSION_ID"],
            orcaBotName: environment["ORCA_BOT_NAME"],
            orcaChatId: environment["ORCA_CHAT_ID"]
        )
    }

    public var isEmpty: Bool {
        paseoAgentId == nil && orcaSessionId == nil && orcaBotName == nil && orcaTerminalHandle == nil
    }

    /// 호출자 환경에서 자동 감지한 푸시 대상 하나. 유효하지 않거나 감지할 수 없으면 nil.
    public func autoTarget() -> ReviewNotifyTarget? {
        if let agentId = paseoAgentId, ReviewRules.isValidPaseoAgentID(agentId) {
            let validHome = paseoHome.flatMap { ReviewRules.isValidPaseoHome($0) ? $0 : nil }
            return .paseo(agentId: agentId, home: validHome, behavior: .queue, onHold: false)
        }
        if let rawSession = orcaSessionId {
            let prefixed = rawSession.hasPrefix("orca_session_id:") ? rawSession : "orca_session_id:\(rawSession)"
            if ReviewRules.isValidOrcaTarget(prefixed) {
                return .orca(target: prefixed, chat: nil, item: nil, messageType: .handoff, onHold: false)
            }
        }
        if let botName = orcaBotName {
            let prefixed = botName.hasPrefix("bot:") ? botName : "bot:\(botName)"
            if ReviewRules.isValidOrcaTarget(prefixed) {
                let validChat = orcaChatId.flatMap { ReviewRules.isValidOrcaChat($0) ? $0 : nil }
                return .orca(target: prefixed, chat: validChat, item: nil, messageType: .handoff, onHold: false)
            }
        }
        if let handle = orcaTerminalHandle, ReviewRules.isValidOrcaTarget(handle) {
            return .orca(target: handle, chat: nil, item: nil, messageType: .handoff, onHold: false)
        }
        return nil
    }

    /// `ReviewSpec.notify`와 호출자 환경을 합쳐 중복 없는 최종 푸시 대상 목록을 만든다.
    /// - `notify`가 비어 있고 `callbackUrl`도 없으면 호출자 환경을 자동 감지(`"auto"`와 같음)한다.
    /// - `notify`가 비어 있고 `callbackUrl`이 있으면 기존 웹훅 동작을 유지해 중복 전달하지 않는다.
    public static func resolve(spec: ReviewSpec, caller: ReviewCallerContext?) -> [ReviewNotifyTarget] {
        let directives: [ReviewNotifyDirective]
        switch spec.notify {
        case nil:
            directives = spec.callbackUrl == nil ? [.auto] : []
        case .disabled:
            directives = []
        case .auto:
            directives = [.auto]
        case .list(let items):
            directives = items
        }
        var seen: Set<String> = []
        var resolved: [ReviewNotifyTarget] = []
        for directive in directives {
            let candidate: ReviewNotifyTarget?
            switch directive {
            case .auto: candidate = caller?.autoTarget()
            case .target(let explicit): candidate = explicit
            }
            guard let candidate, seen.insert(candidate.deliveryKey).inserted else { continue }
            resolved.append(candidate)
        }
        return resolved
    }

    public func encodedOneLine() -> String {
        guard !isEmpty, let data = try? RDJSON.encoder().encode(self) else { return "" }
        return String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    public static func decode(_ raw: String) -> ReviewCallerContext? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 4096 else { return nil }
        return try? RDJSON.decoder().decode(ReviewCallerContext.self, from: Data(trimmed.utf8))
    }

    private static func clean(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Mac 앱 내부 `agent/review-decisions/<reviewId>.json`에 쓰는 표준 상태·결정 스냅샷.
/// `rd review-wait`(kqueue)와 푸시 깨우기의 상세 읽기 경로가 함께 쓴다.
public struct ReviewDecisionStateSnapshot: Codable, Sendable, Hashable {
    public var type = "rd.review.state"
    public var version = 1
    public var reviewId: String
    public var itemId: String?
    public var sourceBot: String?
    public var title: String
    public var revision: Int
    public var state: ReviewState
    public var updatedAt: String
    public var decision: ReviewDecisionDocument?

    public init(item: ReviewItem, decision: ReviewDecision? = nil) {
        self.reviewId = item.id
        self.itemId = item.itemId
        self.sourceBot = item.sourceBot
        self.title = item.title
        self.revision = item.revision
        self.state = item.state
        self.updatedAt = item.updatedAt
        let effectiveDecision = decision ?? item.decision
        self.decision = effectiveDecision.map { ReviewDecisionDocument(item: item, decision: $0) }
    }

    public func encoded() -> Data {
        (try? RDJSON.encoder(pretty: true).encode(self)) ?? Data()
    }
}

/// 에이전트를 깨울 때 전달하는 토큰 절약형 요약 메시지.
/// 전체 주석·체크리스트는 `decisionFile`이나 `remotedebug_reviews`에서 필요할 때만 읽도록 점진적 공개를 유지한다.
public enum ReviewNotifyMessage {
    static let maxSubjectChars = 140
    static let maxNoteChars = 600
    static let maxChecklistItems = 8
    static let maxAnnotations = 5
    static let maxAnnotationChars = 120

    public static func subject(for document: ReviewDecisionDocument) -> String {
        let label = decisionLabel(document.decision)
        let ref = document.itemId.map { "\($0) · " } ?? ""
        let raw = "[RemoteDebug 검토 \(label)] \(ref)\(document.title) (rev \(document.revision))"
        return clip(raw.replacingOccurrences(of: "\n", with: " "), limit: maxSubjectChars)
    }

    public static func body(for document: ReviewDecisionDocument, decisionFilePath: String?) -> String {
        let label = decisionLabel(document.decision)
        var lines: [String] = []
        lines.append("[RemoteDebug 검토 결과] \(label) — \(document.title)")
        var meta = ["reviewId: \(document.reviewId)"]
        if let itemId = document.itemId, !itemId.isEmpty { meta.append("itemId: \(itemId)") }
        meta.append("revision: \(document.revision)")
        meta.append("decision: \(document.decision.rawValue)")
        meta.append("decisionId: \(document.decisionId)")
        lines.append(meta.joined(separator: " | "))
        lines.append("decidedBy: \(document.device.name) (\(document.via.rawValue)) at \(document.decidedAt)")

        let trimmedNote = document.note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNote.isEmpty {
            lines.append("--- 검토자 메모 ---")
            lines.append(clip(trimmedNote, limit: maxNoteChars))
        }

        if let checklist = document.checklist, !checklist.isEmpty {
            let needsAttention = checklist.filter { $0.state != .passed }
            let passedCount = checklist.count - needsAttention.count
            var summary = "체크리스트: 통과 \(passedCount)/\(checklist.count)"
            if !needsAttention.isEmpty {
                let items = needsAttention.prefix(maxChecklistItems).map { entry -> String in
                    let note = entry.note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    return note.isEmpty ? "\(entry.id)=\(entry.state.rawValue)" : "\(entry.id)=\(entry.state.rawValue)(\(clip(note, limit: 80)))"
                }
                let more = needsAttention.count > maxChecklistItems ? " 외 \(needsAttention.count - maxChecklistItems)건" : ""
                summary += " · 확인 필요: \(items.joined(separator: ", "))\(more)"
            }
            lines.append(summary)
        }

        if let selections = document.selections, !selections.isEmpty {
            let pairs = selections.keys.sorted().compactMap { key -> String? in
                guard let chosen = selections[key], !chosen.isEmpty else { return nil }
                return "\(key)=[\(chosen.joined(separator: ", "))]"
            }
            if !pairs.isEmpty {
                lines.append("선택: \(pairs.joined(separator: "; "))")
            }
        }

        if let mediaDecisions = document.mediaDecisions, !mediaDecisions.isEmpty {
            let parts = mediaDecisions.map { entry -> String in
                let note = entry.note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return note.isEmpty ? "\(entry.mediaId)=\(entry.verdict.rawValue)" : "\(entry.mediaId)=\(entry.verdict.rawValue)(\(clip(note, limit: 80)))"
            }
            lines.append("첨부 판정: \(parts.joined(separator: ", "))")
        }

        if let annotations = document.annotations, !annotations.isEmpty {
            let preview = annotations.prefix(maxAnnotations).map { ann in
                let target = ann.mediaId ?? "general"
                return "[\(target)] \(clip(ann.body.replacingOccurrences(of: "\n", with: " "), limit: maxAnnotationChars))"
            }
            let more = annotations.count > maxAnnotations ? " (외 \(annotations.count - maxAnnotations)건)" : ""
            lines.append("주석 \(annotations.count)건\(more): \(preview.joined(separator: " / "))")
        }

        lines.append("---")
        if let decisionFilePath, !decisionFilePath.isEmpty {
            lines.append("decisionFile: \(decisionFilePath)")
        }
        lines.append("전체 상세 조회: remotedebug_reviews(id: \"\(document.reviewId)\")")
        return lines.joined(separator: "\n")
    }

    private static func decisionLabel(_ kind: ReviewDecisionKind) -> String {
        switch kind {
        case .approve: "승인"
        case .revise: "수정 요청"
        case .hold: "보류"
        }
    }

    private static func clip(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "…"
    }
}

/// 에이전트 푸시 전달 추상화. 테스트는 가짜를 주입한다.
public protocol ReviewNotifyTransport: Sendable {
    /// 성공하면 `nil`, 실패하면 iPhone·Mac UI에 노출해도 안전한 짧은 오류 문구를 돌려준다.
    func deliver(
        _ target: ReviewNotifyTarget,
        document: ReviewDecisionDocument,
        decisionFilePath: String?,
        idempotencyKey: String
    ) async -> String?
}

/// 실제 Mac 프로세스 실행 전달기(`paseo` / `orca` CLI를 셸 없이 직접 실행한다).
public struct ProcessReviewNotifyTransport: ReviewNotifyTransport {
    public static let timeout: TimeInterval = 20
    static let maxCapturedOutputBytes = 16 << 10

    private let homeDirectory: String
    private let timeout: TimeInterval

    public init(homeDirectory: String = NSHomeDirectory(), timeout: TimeInterval = ProcessReviewNotifyTransport.timeout) {
        self.homeDirectory = homeDirectory
        self.timeout = timeout
    }

    public func deliver(
        _ target: ReviewNotifyTarget,
        document: ReviewDecisionDocument,
        decisionFilePath: String?,
        idempotencyKey: String
    ) async -> String? {
        if ReviewRules.validateNotifyTarget(target) != nil {
            return String(localized: "알림 대상 형식이 올바르지 않음")
        }
        let body = ReviewNotifyMessage.body(for: document, decisionFilePath: decisionFilePath)
        guard let bodyFile = Self.writeTempBodyFile(body) else {
            return String(localized: "전달 임시 파일을 만들지 못했습니다")
        }
        defer { try? FileManager.default.removeItem(at: bodyFile) }

        switch target {
        case .paseo(let agentId, let home, let behavior, _):
            guard let executable = resolveExecutable(named: "paseo") else {
                return String(localized: "paseo를 찾지 못함")
            }
            var args = ["send", agentId, "--prompt-file", bodyFile.path, "--behavior", behavior.rawValue, "--no-wait"]
            if let home, !home.isEmpty {
                args += ["--home", home]
            }
            return await runTool(label: "paseo", executable: executable, arguments: args)

        case .orca(let destination, let chat, let item, let messageType, _):
            guard let executable = resolveExecutable(named: "orca") else {
                return String(localized: "orca를 찾지 못함")
            }
            let subject = ReviewNotifyMessage.subject(for: document)
            var args = [
                "orchestration", "send",
                "--to", destination,
                "--type", messageType.rawValue,
                "--subject", subject,
                "--body-file", bodyFile.path,
                "--retry-request", idempotencyKey,
                "--environment", "local",
                "--json",
            ]
            if let chat, !chat.isEmpty {
                args += ["--chat", chat]
            }
            if let item {
                args += ["--item", String(item)]
            }
            return await runTool(label: "orca", executable: executable, arguments: args)
        }
    }

    func resolveExecutable(named name: String) -> String? {
        let fm = FileManager.default
        let candidates: [String]
        switch name {
        case "paseo":
            candidates = [
                "\(homeDirectory)/.local/bin/paseo",
                "/Applications/Paseo.app/Contents/Resources/bin/paseo",
                "/opt/homebrew/bin/paseo",
                "/usr/local/bin/paseo",
                "\(homeDirectory)/Applications/Paseo.app/Contents/Resources/bin/paseo",
            ]
        case "orca":
            candidates = [
                "/usr/local/bin/orca",
                "/Applications/Orca.app/Contents/Resources/bin/orca",
                "/opt/homebrew/bin/orca",
                "\(homeDirectory)/.local/bin/orca",
                "\(homeDirectory)/Applications/Orca.app/Contents/Resources/bin/orca",
            ]
        default:
            candidates = []
        }
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    func sanitizedEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        // 래퍼 스크립트 하이재킹·원격 라우팅·사람/에이전트 기본 동작 오염을 막기 위해 민감 환경 변수를 제거한다.
        for key in ["ORCA_CLI_COMMAND", "ORCA_CLI_HANDOFF", "ORCA_ENVIRONMENT", "ORCA_PAIRING_CODE", "PASEO_HOST", "PASEO_AGENT_ID"] {
            env.removeValue(forKey: key)
        }
        let standardPath = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin:\(homeDirectory)/.local/bin"
        if let existing = env["PATH"], !existing.isEmpty {
            env["PATH"] = "\(standardPath):\(existing)"
        } else {
            env["PATH"] = standardPath
        }
        env["HOME"] = homeDirectory
        return env
    }

    private static func writeTempBodyFile(_ text: String) -> URL? {
        let dir = FileManager.default.temporaryDirectory
        let url = dir.appendingPathComponent("rd-notify-\(UUID().uuidString).txt")
        guard FileManager.default.createFile(atPath: url.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else {
            return nil
        }
        return url
    }

    private final class ProcessBox: @unchecked Sendable {
        let process = Process()
        private let lock = NSLock()
        private var cancelled = false
        private var timedOut = false
        private var exited = false
        private var killWorkItem: DispatchWorkItem?

        func start() throws -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if cancelled { return false }
            try process.run()
            return true
        }

        func markExited() {
            lock.lock()
            exited = true
            let item = killWorkItem
            killWorkItem = nil
            lock.unlock()
            item?.cancel()
        }

        func cancel(isTimeout: Bool = false) {
            let shouldTerminate: Bool = lock.withLock {
                cancelled = true
                if isTimeout { timedOut = true }
                return !exited && process.isRunning
            }
            guard shouldTerminate else { return }
            process.terminate()
            let pid = process.processIdentifier
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let stillAlive: Bool = self.lock.withLock { !self.exited && self.process.isRunning }
                if stillAlive { kill(pid, SIGKILL) }
            }
            lock.withLock {
                if !exited {
                    killWorkItem?.cancel()
                    killWorkItem = work
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 1, execute: work)
        }

        var didTimeOut: Bool { lock.withLock { timedOut } }
        var wasCancelled: Bool { lock.withLock { cancelled } }
    }

    private func runTool(label: String, executable: String, arguments: [String]) async -> String? {
        let box = ProcessBox()
        let process = box.process
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = sanitizedEnvironment()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let timeoutSeconds = self.timeout
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    do {
                        guard try box.start() else {
                            continuation.resume(returning: String(localized: "전달 취소됨"))
                            return
                        }
                    } catch {
                        continuation.resume(returning: "\(label) 실행 오류")
                        return
                    }

                    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
                    timer.schedule(deadline: .now() + timeoutSeconds)
                    timer.setEventHandler { box.cancel(isTimeout: true) }
                    timer.resume()

                    process.waitUntilExit()
                    box.markExited()
                    timer.cancel()

                    if box.didTimeOut {
                        continuation.resume(returning: "\(label) 시간 초과")
                    } else if box.wasCancelled {
                        continuation.resume(returning: String(localized: "전달 취소됨"))
                    } else if process.terminationStatus == 0 {
                        continuation.resume(returning: nil)
                    } else {
                        continuation.resume(returning: "\(label) 종료 코드 \(process.terminationStatus)")
                    }
                }
            }
        } onCancel: {
            box.cancel()
        }
    }
}
