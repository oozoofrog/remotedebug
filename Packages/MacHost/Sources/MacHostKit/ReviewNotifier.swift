import Darwin
import Foundation
import RDModels

// 검토 결정을 Paseo·Orca 에이전트에 토큰 낭비 없이 푸시 전달한다(docs/protocol-addenda.md U.9).

/// 같은 사용자의 프로세스(호출자 MCP·`rd` 또는 그 상위 에이전트 프로세스) 환경에서
/// Paseo·Orca 식별자만 안전하게 읽어 온다. Codex처럼 MCP 자식 프로세스의 환경 변수를 정리하는
/// 호스트에서도 상위 `codex app-server`·`agy`·`claude`의 `PASEO_AGENT_ID`·`ORCA_AGENT_SESSION_ID`를 복구한다.
enum ProcessEnvironmentInspector {
    static let maxDepth = 8
    static let allowedKeys: Set<String> = [
        "PASEO_AGENT_ID",
        "PASEO_HOME",
        "ORCA_AGENT_SESSION_ID",
        "ORCA_SESSION_ID",
        "ORCA_TERMINAL_HANDLE",
        "ORCA_BOT_NAME",
        "ORCA_CHAT_ID",
    ]

    /// `startingPID`부터 상위 프로세스로 올라가며 처음으로 유효한 `ReviewCallerContext`를 가진 환경을 반환한다.
    static func callerContext(startingPID: pid_t, includeStartingPID: Bool = true) -> ReviewCallerContext? {
        guard startingPID > 1 else { return nil }
        let myUID = getuid()
        var currentPID: pid_t = includeStartingPID ? startingPID : (parentPID(of: startingPID, expectedUID: myUID) ?? 0)
        var visited: Set<pid_t> = []
        var depth = 0
        while currentPID > 1, depth < maxDepth, visited.insert(currentPID).inserted {
            guard let info = processInfo(for: currentPID), info.uid == myUID else { break }
            if let env = environmentVariables(for: currentPID, allowedKeys: allowedKeys) {
                let context = ReviewCallerContext.current(environment: env)
                if !context.isEmpty {
                    return context
                }
            }
            currentPID = info.ppid
            depth += 1
        }
        return nil
    }

    static func parentPID(of pid: pid_t, expectedUID: uid_t = getuid()) -> pid_t? {
        guard let info = processInfo(for: pid), info.uid == expectedUID, info.ppid > 1 else { return nil }
        return info.ppid
    }

    private struct ProcSummary {
        var ppid: pid_t
        var uid: uid_t
    }

    private static func processInfo(for pid: pid_t) -> ProcSummary? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        let rc = mib.withUnsafeMutableBufferPointer { buf in
            sysctl(buf.baseAddress, u_int(buf.count), &info, &size, nil, 0)
        }
        guard rc == 0, size >= MemoryLayout<kinfo_proc>.stride else { return nil }
        return ProcSummary(ppid: info.kp_eproc.e_ppid, uid: info.kp_eproc.e_ucred.cr_uid)
    }

    static func environmentVariables(for pid: pid_t, allowedKeys: Set<String>) -> [String: String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        let probe = mib.withUnsafeMutableBufferPointer { buf in
            sysctl(buf.baseAddress, u_int(buf.count), nil, &size, nil, 0)
        }
        guard probe == 0, size > MemoryLayout<Int32>.size, size <= 4 << 20 else { return nil }
        var data = Data(count: size)
        let rc = data.withUnsafeMutableBytes { raw in
            mib.withUnsafeMutableBufferPointer { buf in
                sysctl(buf.baseAddress, u_int(buf.count), raw.baseAddress, &size, nil, 0)
            }
        }
        guard rc == 0, size > MemoryLayout<Int32>.size else { return nil }
        return parseProcArgs2(data.prefix(size), allowedKeys: allowedKeys)
    }

    /// `KERN_PROCARGS2` 버퍼 구조: `[Int32 argc][exec_path\0][\0 padding][argv[0]\0...argv[argc-1]\0][env[0]\0...]`
    static func parseProcArgs2(_ data: Data, allowedKeys: Set<String>) -> [String: String] {
        guard data.count > MemoryLayout<Int32>.size else { return [:] }
        var argcValue: Int32 = 0
        _ = withUnsafeMutableBytes(of: &argcValue) { dst in
            data.copyBytes(to: dst, from: data.startIndex..<data.index(data.startIndex, offsetBy: MemoryLayout<Int32>.size))
        }
        let argc = Int(argcValue)
        guard argc >= 0, argc <= 65_536 else { return [:] }

        let bytes = [UInt8](data)
        var i = MemoryLayout<Int32>.size

        // 1. exec_path 건너뛰기
        while i < bytes.count && bytes[i] != 0 { i += 1 }
        // 2. exec_path 뒤 NUL 패딩 건너뛰기
        while i < bytes.count && bytes[i] == 0 { i += 1 }
        // 3. argv[0..<argc] 건너뛰기
        var skippedArgs = 0
        while i < bytes.count && skippedArgs < argc {
            while i < bytes.count && bytes[i] != 0 { i += 1 }
            if i < bytes.count { i += 1 }
            skippedArgs += 1
        }
        // 4. 환경 변수 KEY=VALUE 파싱(허용 목록만 수집)
        var env: [String: String] = [:]
        while i < bytes.count {
            if bytes[i] == 0 {
                i += 1
                continue
            }
            let start = i
            while i < bytes.count && bytes[i] != 0 { i += 1 }
            if let entry = String(bytes: bytes[start..<i], encoding: .utf8),
               let eq = entry.firstIndex(of: "=") {
                let key = String(entry[..<eq])
                if allowedKeys.contains(key) {
                    env[key] = String(entry[entry.index(after: eq)...])
                }
            }
            if i < bytes.count { i += 1 }
        }
        return env
    }
}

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
        let session = Self.clean(environment["ORCA_AGENT_SESSION_ID"]) ?? Self.clean(environment["ORCA_SESSION_ID"])
        return ReviewCallerContext(
            paseoAgentId: environment["PASEO_AGENT_ID"],
            paseoHome: environment["PASEO_HOME"],
            orcaTerminalHandle: environment["ORCA_TERMINAL_HANDLE"],
            orcaSessionId: session,
            orcaBotName: environment["ORCA_BOT_NAME"],
            orcaChatId: environment["ORCA_CHAT_ID"]
        )
    }

    /// 현재 프로세스 환경에서 호출자 식별자를 찾지 못하면(예: Codex가 MCP 자식 환경을 비운 경우)
    /// 같은 사용자의 상위 프로세스 환경을 조회해 Paseo·Orca 식별자를 복구한다.
    public static func currentIncludingAncestors(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        startingPID: pid_t = getpid()
    ) -> ReviewCallerContext {
        let direct = current(environment: environment)
        if !direct.isEmpty { return direct }
        return ProcessEnvironmentInspector.callerContext(startingPID: startingPID, includeStartingPID: false) ?? direct
    }

    /// 살아 있는 호출자 PID(예: `.req` 파일 이름에 담긴 기존 MCP·`rd` PID)와 그 상위 프로세스에서 호출자 환경을 복구한다.
    public static func fromProcessTree(startingPID: pid_t) -> ReviewCallerContext? {
        ProcessEnvironmentInspector.callerContext(startingPID: startingPID, includeStartingPID: true)
    }

    /// `AgentChannel` (`<unix>-<pid>-<uuid>`) 및 `rd` (`<unix>-<pid>`) 요청 id에서 호출자 PID를 추출한다.
    public static func callerPID(fromRequestID requestID: String, excludingPID: pid_t = getpid()) -> pid_t? {
        let parts = requestID.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count >= 2, let raw = Int32(parts[1]), raw > 1, raw != excludingPID else { return nil }
        return raw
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

    struct CommandResult: Sendable {
        var exitCode: Int32
        var stdout: Data
        var stderr: Data
        var transportError: String?

        var isSuccess: Bool { transportError == nil && exitCode == 0 }
    }

    typealias CommandRunner = @Sendable (_ label: String, _ executable: String, _ arguments: [String]) async -> CommandResult
    typealias ExecutableResolver = @Sendable (_ name: String) -> String?

    private let homeDirectory: String
    private let timeout: TimeInterval
    private let runner: CommandRunner?
    private let executableResolver: ExecutableResolver?

    public init(homeDirectory: String = NSHomeDirectory(), timeout: TimeInterval = ProcessReviewNotifyTransport.timeout) {
        self.homeDirectory = homeDirectory
        self.timeout = timeout
        self.runner = nil
        self.executableResolver = nil
    }

    init(
        homeDirectory: String = NSHomeDirectory(),
        timeout: TimeInterval = ProcessReviewNotifyTransport.timeout,
        executableResolver: ExecutableResolver? = nil,
        runner: CommandRunner? = nil
    ) {
        self.homeDirectory = homeDirectory
        self.timeout = timeout
        self.executableResolver = executableResolver
        self.runner = runner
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

        switch target {
        case .paseo(let agentId, let home, let behavior, _):
            guard let executable = resolveExecutable(named: "paseo") else {
                return String(localized: "paseo를 찾지 못함")
            }
            guard let bodyFile = Self.writeTempBodyFile(body) else {
                return String(localized: "전달 임시 파일을 만들지 못했습니다")
            }
            defer { try? FileManager.default.removeItem(at: bodyFile) }
            var args = ["send", agentId, "--prompt-file", bodyFile.path, "--behavior", behavior.rawValue, "--no-wait"]
            if let home, !home.isEmpty {
                args += ["--home", home]
            }
            let result = await execute(label: "paseo", executable: executable, arguments: args)
            return Self.errorMessage(label: "paseo", result: result)

        case .orca(let destination, let chat, let item, _, _):
            guard let executable = resolveExecutable(named: "orca") else {
                return String(localized: "orca를 찾지 못함")
            }
            return await deliverOrca(
                executable: executable,
                destination: destination,
                chat: chat,
                item: item,
                body: body
            )
        }
    }

    /// Mac 앱은 Orca 터미널 바깥에서 실행되므로 `orca orchestration send`(발신 터미널 필수) 대신
    /// 외부 호출자가 직접 전달할 수 있는 `orca agent send` · `orca terminal send`로 라우팅한다.
    private func deliverOrca(
        executable: String,
        destination: String,
        chat: String?,
        item: Int?,
        body: String
    ) async -> String? {
        if destination.hasPrefix("orca_session_id:") {
            let result = await sendOrcaAgent(executable: executable, sessionTarget: destination, body: body)
            return Self.errorMessage(label: "orca", result: result)
        }

        if destination.hasPrefix("bot:") {
            let botName = String(destination.dropFirst(4))
            return await deliverOrcaBot(
                executable: executable,
                botName: botName,
                chat: chat,
                item: item,
                body: body
            )
        }

        if destination.hasPrefix("dispatch:") {
            let dispatchID = String(destination.dropFirst("dispatch:".count))
            return await deliverOrcaDispatch(executable: executable, dispatchID: dispatchID, body: body)
        }

        if destination.hasPrefix("run:") {
            let runID = String(destination.dropFirst("run:".count))
            return await deliverOrcaRun(executable: executable, runID: runID, body: body)
        }

        // 그 밖의 대상은 Orca 터미널 핸들(`term_...` 등)로 직접 입력한다.
        let result = await sendOrcaTerminal(executable: executable, handle: destination, body: body)
        return Self.errorMessage(label: "orca", result: result)
    }

    private func deliverOrcaBot(
        executable: String,
        botName: String,
        chat: String?,
        item: Int?,
        body: String
    ) async -> String? {
        var resolvedChatID: String?
        var targetedHomeChat = false

        if let chat, !chat.isEmpty, chat.lowercased() != "new" {
            resolvedChatID = Self.stripSessionPrefix(chat)
        } else if let item {
            if let itemChatID = await lookupOrcaItemChatID(executable: executable, itemNumber: item) {
                resolvedChatID = itemChatID
            }
        }

        if resolvedChatID == nil {
            guard let homeChatID = await lookupOrcaBotHomeChatID(executable: executable, botName: botName) else {
                return "orca: bot_chat_not_found"
            }
            resolvedChatID = homeChatID
            targetedHomeChat = true
        }

        guard let chatID = resolvedChatID else { return "orca: bot_chat_not_found" }
        let first = await sendOrcaAgent(executable: executable, sessionTarget: "orca_session_id:\(chatID)", body: body)
        if Self.errorMessage(label: "orca", result: first) == nil {
            return nil
        }
        // 이미 반영됐을 가능성이 있으면 중복 전달하지 않는다.
        guard Self.effectsApplied(from: first) != true else {
            return Self.errorMessage(label: "orca", result: first)
        }

        // 닫혔거나 탭이 내려간 봇 채팅이면 탭을 다시 연 뒤 한 번 재시도한다.
        if !targetedHomeChat {
            let reopened = await execute(
                label: "orca",
                executable: executable,
                arguments: ["bot", "chats", "open", chatID, "--bot", botName, "--environment", "local", "--json"]
            )
            if Self.errorMessage(label: "orca", result: reopened) == nil {
                let retry = await sendOrcaAgent(executable: executable, sessionTarget: "orca_session_id:\(chatID)", body: body)
                if Self.errorMessage(label: "orca", result: retry) == nil {
                    return nil
                }
                if Self.effectsApplied(from: retry) == true {
                    return Self.errorMessage(label: "orca", result: retry)
                }
            }
            // 그래도 대상 채팅에 닿지 못하면 봇의 Home Chat으로 폴백한다.
            if let homeChatID = await lookupOrcaBotHomeChatID(executable: executable, botName: botName),
               homeChatID != chatID {
                let fallback = await sendOrcaAgent(executable: executable, sessionTarget: "orca_session_id:\(homeChatID)", body: body)
                return Self.errorMessage(label: "orca", result: fallback)
            }
        }

        return Self.errorMessage(label: "orca", result: first)
    }

    private func deliverOrcaDispatch(executable: String, dispatchID: String, body: String) async -> String? {
        let info = await execute(
            label: "orca",
            executable: executable,
            arguments: ["orchestration", "worker-show", "--dispatch", dispatchID, "--environment", "local", "--json"]
        )
        if let failure = Self.errorMessage(label: "orca", result: info) {
            return failure
        }
        guard let root = Self.parseJSONObject(info.stdout),
              let result = root["result"] as? [String: Any]
        else {
            return "orca: dispatch_not_found"
        }
        if let sessionID = Self.cleanIdentifier(result["orcaSessionId"] as? String) {
            let target = sessionID.hasPrefix("orca_session_id:") ? sessionID : "orca_session_id:\(sessionID)"
            let sent = await sendOrcaAgent(executable: executable, sessionTarget: target, body: body)
            return Self.errorMessage(label: "orca", result: sent)
        }
        if let terminal = Self.cleanIdentifier(result["terminal"] as? String),
           (result["terminalState"] as? String) != "released",
           (result["liveness"] as? String) != "exited" {
            let sent = await sendOrcaTerminal(executable: executable, handle: terminal, body: body)
            return Self.errorMessage(label: "orca", result: sent)
        }
        return "orca: dispatch_not_running"
    }

    private func deliverOrcaRun(executable: String, runID: String, body: String) async -> String? {
        let info = await execute(
            label: "orca",
            executable: executable,
            arguments: ["orchestration", "run-show", "--id", runID, "--environment", "local", "--json"]
        )
        if let failure = Self.errorMessage(label: "orca", result: info) {
            return failure
        }
        guard let root = Self.parseJSONObject(info.stdout),
              let result = root["result"] as? [String: Any]
        else {
            return "orca: run_not_found"
        }
        let coordinator = (result["coordinator"] as? [String: Any]) ?? [:]
        if let sessionID = Self.cleanIdentifier(
            (result["coordinatorSessionId"] as? String)
                ?? (result["orcaSessionId"] as? String)
                ?? (coordinator["orcaSessionId"] as? String)
        ) {
            let target = sessionID.hasPrefix("orca_session_id:") ? sessionID : "orca_session_id:\(sessionID)"
            let sent = await sendOrcaAgent(executable: executable, sessionTarget: target, body: body)
            return Self.errorMessage(label: "orca", result: sent)
        }
        if let handle = Self.cleanIdentifier(
            (result["coordinatorHandle"] as? String)
                ?? (result["terminal"] as? String)
                ?? (coordinator["handle"] as? String)
        ) {
            if handle.hasPrefix("orca_session_id:") {
                let sent = await sendOrcaAgent(executable: executable, sessionTarget: handle, body: body)
                return Self.errorMessage(label: "orca", result: sent)
            }
            let sent = await sendOrcaTerminal(executable: executable, handle: handle, body: body)
            return Self.errorMessage(label: "orca", result: sent)
        }
        return "orca: run_coordinator_unavailable"
    }

    private func sendOrcaAgent(executable: String, sessionTarget: String, body: String) async -> CommandResult {
        await execute(
            label: "orca",
            executable: executable,
            arguments: ["agent", "send", "--id", sessionTarget, "--text", body, "--environment", "local", "--json"]
        )
    }

    private func sendOrcaTerminal(executable: String, handle: String, body: String) async -> CommandResult {
        await execute(
            label: "orca",
            executable: executable,
            arguments: ["terminal", "send", "--terminal", handle, "--text", body, "--enter", "--environment", "local", "--json"]
        )
    }

    private func lookupOrcaItemChatID(executable: String, itemNumber: Int) async -> String? {
        let result = await execute(
            label: "orca",
            executable: executable,
            arguments: ["bot", "item", "show", String(itemNumber), "--environment", "local", "--json"]
        )
        guard Self.errorMessage(label: "orca", result: result) == nil,
              let root = Self.parseJSONObject(result.stdout),
              let res = root["result"] as? [String: Any],
              let item = res["item"] as? [String: Any],
              let chat = item["chat"] as? [String: Any],
              let rawID = chat["id"] as? String
        else { return nil }
        return Self.stripSessionPrefix(rawID)
    }

    private func lookupOrcaBotHomeChatID(executable: String, botName: String) async -> String? {
        let result = await execute(
            label: "orca",
            executable: executable,
            arguments: ["bot", "chats", "--bot", botName, "--environment", "local", "--json"]
        )
        guard Self.errorMessage(label: "orca", result: result) == nil,
              let root = Self.parseJSONObject(result.stdout),
              let res = root["result"] as? [String: Any],
              let chats = res["chats"] as? [[String: Any]]
        else { return nil }
        if let home = chats.first(where: { ($0["home"] as? Bool) == true && ($0["closed"] as? Bool) != true }),
           let id = home["id"] as? String {
            return Self.stripSessionPrefix(id)
        }
        if let firstOpen = chats.first(where: { ($0["closed"] as? Bool) != true }),
           let id = firstOpen["id"] as? String {
            return Self.stripSessionPrefix(id)
        }
        return nil
    }

    private static func stripSessionPrefix(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("chat:") { text = String(text.dropFirst(5)) }
        if text.hasPrefix("orca_session_id:") { text = String(text.dropFirst("orca_session_id:".count)) }
        return cleanIdentifier(text)
    }

    private static func cleanIdentifier(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("-"), trimmed.utf8.count <= ReviewRules.maxNotifyIdentifierBytes else { return nil }
        guard trimmed.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._:-".unicodeScalars.contains($0)) }) else {
            return nil
        }
        return trimmed
    }

    private static func parseJSONObject(_ data: Data) -> [String: Any]? {
        guard !data.isEmpty else { return nil }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj
        }
        // JSON 뒤에 경고나 일반 텍스트 줄이 붙은 경우 첫 JSON 객체를 찾는다.
        guard let text = String(data: data, encoding: .utf8),
              let firstBrace = text.firstIndex(of: "{"),
              let lastBrace = text.lastIndex(of: "}"),
              firstBrace < lastBrace
        else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text[firstBrace...lastBrace].utf8)) as? [String: Any]
    }

    private static func effectsApplied(from result: CommandResult) -> Bool? {
        guard let obj = parseJSONObject(result.stdout) ?? parseJSONObject(result.stderr),
              let err = obj["error"] as? [String: Any],
              let data = err["data"] as? [String: Any]
        else { return nil }
        return data["effectsApplied"] as? Bool
    }

    static func errorMessage(label: String, result: CommandResult) -> String? {
        if let transportError = result.transportError {
            return transportError
        }
        let parsed = parseJSONObject(result.stdout) ?? parseJSONObject(result.stderr)
        let jsonOK = parsed?["ok"] as? Bool
        if result.exitCode == 0 && jsonOK != false {
            return nil
        }
        if let err = parsed?["error"] as? [String: Any],
           let code = err["code"] as? String,
           let safeCode = sanitizeErrorCode(code) {
            return "\(label): \(safeCode)"
        }
        return "\(label) 종료 코드 \(result.exitCode)"
    }

    private static func sanitizeErrorCode(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 48 else { return nil }
        guard trimmed.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }) else {
            return nil
        }
        return trimmed
    }

    func resolveExecutable(named name: String) -> String? {
        if let executableResolver {
            return executableResolver(name)
        }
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
        for key in [
            "ORCA_CLI_COMMAND", "ORCA_CLI_HANDOFF", "ORCA_ENVIRONMENT", "ORCA_PAIRING_CODE",
            "ORCA_TERMINAL_HANDLE", "ORCA_AGENT_SESSION_ID", "ORCA_SESSION_ID",
            "PASEO_HOST", "PASEO_AGENT_ID",
        ] {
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

    private static func readBounded(_ handle: FileHandle, limit: Int) -> Data {
        var collected = Data()
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            if collected.count < limit {
                let remaining = limit - collected.count
                collected.append(chunk.prefix(remaining))
            }
        }
        return collected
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

    private final class OutputBox: @unchecked Sendable {
        var stdout = Data()
        var stderr = Data()
    }

    private func execute(label: String, executable: String, arguments: [String]) async -> CommandResult {
        if let runner {
            return await runner(label, executable, arguments)
        }
        let box = ProcessBox()
        let process = box.process
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = sanitizedEnvironment()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outPipe
        process.standardError = errPipe

        let timeoutSeconds = self.timeout
        let limit = Self.maxCapturedOutputBytes
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    do {
                        guard try box.start() else {
                            continuation.resume(returning: CommandResult(exitCode: -1, stdout: Data(), stderr: Data(), transportError: String(localized: "전달 취소됨")))
                            return
                        }
                    } catch {
                        continuation.resume(returning: CommandResult(exitCode: -1, stdout: Data(), stderr: Data(), transportError: "\(label) 실행 오류"))
                        return
                    }

                    let outputs = OutputBox()
                    let ioGroup = DispatchGroup()
                    ioGroup.enter()
                    DispatchQueue.global().async {
                        outputs.stdout = Self.readBounded(outPipe.fileHandleForReading, limit: limit)
                        ioGroup.leave()
                    }
                    ioGroup.enter()
                    DispatchQueue.global().async {
                        outputs.stderr = Self.readBounded(errPipe.fileHandleForReading, limit: limit)
                        ioGroup.leave()
                    }

                    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
                    timer.schedule(deadline: .now() + timeoutSeconds)
                    timer.setEventHandler { box.cancel(isTimeout: true) }
                    timer.resume()

                    process.waitUntilExit()
                    box.markExited()
                    timer.cancel()
                    ioGroup.wait()

                    if box.didTimeOut {
                        continuation.resume(returning: CommandResult(exitCode: -1, stdout: outputs.stdout, stderr: outputs.stderr, transportError: "\(label) 시간 초과"))
                    } else if box.wasCancelled {
                        continuation.resume(returning: CommandResult(exitCode: -1, stdout: outputs.stdout, stderr: outputs.stderr, transportError: String(localized: "전달 취소됨")))
                    } else {
                        continuation.resume(returning: CommandResult(exitCode: process.terminationStatus, stdout: outputs.stdout, stderr: outputs.stderr, transportError: nil))
                    }
                }
            }
        } onCancel: {
            box.cancel()
        }
    }
}
