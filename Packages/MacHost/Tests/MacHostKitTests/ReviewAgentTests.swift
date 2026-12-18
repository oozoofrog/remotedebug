import Foundation
import RDModels
import Testing
@testable import MacHostKit

/// 에이전트 통로의 검토 명령(`rd review…`, MCP `remotedebug_review_*`). 답을 정하는 명령은 없다.
@MainActor
@Suite("검토 요청 에이전트 통로")
struct ReviewAgentTests {
    func projects(_ w: ReviewDeskWorld) -> ProjectsModel {
        ProjectsModel(root: w.tmp.path("state"), hostStatus: { .init(sharing: true, installPage: nil) },
                      reviewChannel: .desk(w.desk)) { url, _ in .accepted(LibraryBuild(descriptor: sampleDescriptor(bundleId: "com.example.app"), sourcePath: url.path)) }
    }

    func object(_ response: ProjectsModel.AgentResponse) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(response)) as? [String: Any])
    }

    @Test func reviewCommandsRegisterListShowWithdrawAndRedeliver() async throws {
        let w = try ReviewDeskWorld()
        w.desk.load()
        let model = projects(w)
        let specURL = w.tmp.path("bot/spec.json")
        try JSONEncoder().encode(try w.bundleSpec()).write(to: specURL)
        let registered = await model.handleAgentRequest("review\n\(specURL.path)\n\n")
        #expect(registered.ok, "\(registered.error ?? "")")
        let review = try #require(try object(registered)["review"] as? [String: Any])
        let id = try #require(review["id"] as? String)
        #expect(review["revision"] as? Int == 1 && review["hasCallbackToken"] as? Bool == true && review["callbackToken"] == nil)
        // 한 줄 JSON(MCP가 넘기는 모양)도 받는다.
        let inline = try String(decoding: JSONSerialization.data(withJSONObject: [
            "title": "링크만", "mode": "choice", "review_url": "https://example.com/r", "item_id": "LINK-1", "source_bot": "러니",
            "option_groups": [["id": "pick", "title": "선택", "required": true, "options": [["id": "a", "label": "A"], ["id": "b", "label": "B"]]]]]), as: UTF8.self)
        let inlineResp = await model.handleAgentRequest("review\n\n\(inline)\n")
        #expect(inlineResp.ok)
        let inlineReview = try #require(try object(inlineResp)["review"] as? [String: Any])
        #expect(inlineReview["mode"] as? String == "choice")
        let listed = try object(await model.handleAgentRequest("reviews\npending\n스위프티\n"))
        #expect((listed["reviews"] as? [[String: Any]])?.map { $0["id"] as? String } == [id])
        #expect(await model.handleAgentRequest("review-show\nSE-0010\n\n").ok)
        let noAnswer = await model.handleAgentRequest("review-redeliver\n\(id)\n\n")
        #expect(!noAnswer.ok && noAnswer.error == "아직 받은 답이 없습니다.")
        #expect(await model.handleAgentRequest("review-withdraw\n\(id)\n\n").ok)
        #expect(try object(await model.handleAgentRequest("reviews\nall\n\n"))["reviews"].map { ($0 as? [Any])?.count } == 2)
        let missing = await model.handleAgentRequest("review\n\(w.tmp.path("none.json").path)\n\n")
        #expect(!missing.ok)
        let badProject = await model.handleAgentRequest("review\n\n{\"title\":\"x\",\"review_url\":\"https://e.com\",\"project\":\"없는 프로젝트\"}\n")
        #expect(!badProject.ok)
        // http:// 와 안전 스킴 앱 딥 링크(앱스킴://…)는 허용하고 위험 스킴(javascript:, file:)은 거절한다.
        let deepLinkInline = try String(decoding: JSONSerialization.data(withJSONObject: [
            "title": "딥 링크", "review_url": "oozoofrog://debug/open?id=1", "item_id": "DEEPLINK-1"]), as: UTF8.self)
        let localWebInline = try String(decoding: JSONSerialization.data(withJSONObject: [
            "title": "로컬 HTTP", "review_url": "http://127.0.0.1:8080/test", "item_id": "HTTP-1"]), as: UTF8.self)
        #expect(await model.handleAgentRequest("review\n\n\(deepLinkInline)\n").ok)
        #expect(await model.handleAgentRequest("review\n\n\(localWebInline)\n").ok)
        for dangerous in ["javascript:alert(1)", "file:///etc/passwd"] {
            let badURLInline = try String(decoding: JSONSerialization.data(withJSONObject: [
                "title": "차단 링크", "review_url": dangerous]), as: UTF8.self)
            #expect(await !model.handleAgentRequest("review\n\n\(badURLInline)\n").ok)
        }
        // 답을 정하는 명령은 없다.
        for command in ["review-approve", "review-decide", "approve-review"] {
            #expect(await !model.handleAgentRequest("\(command)\n\(id)\n\n").ok)
        }
    }

    @Test func mcpToolsPassArgumentsAndHaveNoDecideTool() async throws {
        let sent = SentCommands()
        let server = AgentMCPServer { command, path, scheme, project in
            sent.append([command, path, scheme, project])
            return Data(#"{"ok":true}"#.utf8)
        }
        let names = AgentMCPServer.tools.compactMap { $0["name"] as? String }
        #expect(names.suffix(4) == ["remotedebug_review_request", "remotedebug_reviews", "remotedebug_review_withdraw", "remotedebug_review_redeliver"])
        #expect(!names.contains { $0.contains("decide") && $0.contains("review") })
        let request = try #require(AgentMCPServer.tools.first { $0["name"] as? String == "remotedebug_review_request" })
        let properties = try #require((request["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])
        #expect(Set(properties.keys) == ["title", "summary", "mode", "review_url", "metadata", "media", "checklist", "option_groups",
                                         "item_id", "source_bot", "project", "callback_url", "callback_token", "decision_file", "notify"])
        let mediaSchema = try #require((properties["media"] as? [String: Any])?["items"] as? [String: Any])
        let mediaProps = try #require(mediaSchema["properties"] as? [String: Any])
        #expect(mediaProps["entry_point"] != nil)
        _ = await server.handle(Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"remotedebug_review_request","arguments":{"title":"SE-0010","mode":"choice","media":[{"file_path":"/a.mp4","label":"본편\n16:9"},{"file_path":"/dist","entry_point":"index.html"}],"checklist":[{"id":"c1","title":"오탈자 확인","required":true}],"option_groups":[{"id":"g1","title":"썸네일","required":true,"options":[{"id":"a","label":"안 A"},{"id":"b","label":"안 B"}]}],"item_id":"SE-0010"}}}"#.utf8))
        _ = await server.handle(Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"remotedebug_reviews","arguments":{"state":"done","source_bot":"스위프티"}}}"#.utf8))
        _ = await server.handle(Data(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"remotedebug_reviews","arguments":{"id":"SE-0010"}}}"#.utf8))
        _ = await server.handle(Data(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"remotedebug_review_withdraw","arguments":{"id":"rv_1"}}}"#.utf8))
        _ = await server.handle(Data(#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"remotedebug_review_redeliver","arguments":{"id":"rv_1"}}}"#.utf8))
        let calls = sent.all
        #expect(calls.map(\.[0]) == ["review", "reviews", "review-show", "review-withdraw", "review-redeliver"])
        #expect(!calls[0][2].contains("\n"))
        let spec = try JSONDecoder().decode(ReviewSpec.self, from: Data(calls[0][2].utf8))
        #expect(spec.mode == .choice)
        #expect(spec.title == "SE-0010" && spec.itemId == "SE-0010" && spec.media.first?.label == "본편\n16:9")
        #expect(spec.media.last?.entryPoint == "index.html")
        #expect(spec.checklist.count == 1 && spec.checklist[0].required)
        #expect(spec.optionGroups.count == 1 && spec.optionGroups[0].options.count == 2)
        #expect(calls[1] == ["reviews", "done", "스위프티", ""])
        #expect(calls[2] == ["review-show", "SE-0010", "", ""])
    }

    @Test func mcpForwardsCallerContextAndResponseIncludesWaitGuidance() async throws {
        let w = try ReviewDeskWorld()
        w.desk.load()
        let model = projects(w)

        // Paseo 호출자 환경 자동 감지 확인
        let sent = SentCommands()
        let server = AgentMCPServer(environment: ["PASEO_AGENT_ID": "agent_paseo_1"]) { command, path, scheme, project in
            sent.append([command, path, scheme, project])
            let response = await model.handleAgentRequest("\(command)\n\(path)\n\(scheme)\n\(project)\n")
            return (try? JSONEncoder().encode(response)) ?? Data()
        }
        let paseoRaw = try #require(await server.handle(Data(#"{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"remotedebug_review_request","arguments":{"title":"Paseo 자동 푸시","review_url":"https://example.com/p"}}}"#.utf8)))
        let caller = ReviewCallerContext.decode(try #require(sent.all.first?[3]))
        #expect(caller?.paseoAgentId == "agent_paseo_1")
        let paseoJSON = try #require(String(data: paseoRaw, encoding: .utf8))
        #expect(paseoJSON.contains(#"\"autoDelivery\":true"#) && paseoJSON.contains(#"\"deliveryMode\":\"push\""#))

        let paseoReview = try #require(w.desk.reviews.first)
        #expect(paseoReview.notifyTargets == [.paseo(agentId: "agent_paseo_1")])

        // Orca 구조화 세션(ORCA_AGENT_SESSION_ID) 자동 감지 확인
        let orcaServer = AgentMCPServer(environment: ["ORCA_AGENT_SESSION_ID": "260ded5a-b849-415a-b955-ea30f1e3d48a"]) { command, path, scheme, project in
            let response = await model.handleAgentRequest("\(command)\n\(path)\n\(scheme)\n\(project)\n")
            return (try? JSONEncoder().encode(response)) ?? Data()
        }
        _ = await orcaServer.handle(Data(#"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"remotedebug_review_request","arguments":{"title":"Orca 자동 푸시","review_url":"https://example.com/o"}}}"#.utf8))
        let orcaReview = try #require(w.desk.reviews.first)
        #expect(orcaReview.notifyTargets == [.orca(target: "orca_session_id:260ded5a-b849-415a-b955-ea30f1e3d48a")])

        // 구버전 MCP·rd가 빈 호출자 환경을 보냈을 때 요청 id의 PID에서 상위 프로세스 환경을 복구한다.
        let paseoHome = w.tmp.path("paseo-home")
        try FileManager.default.createDirectory(at: paseoHome, withIntermediateDirectories: true)
        let pidModel = ProjectsModel(
            root: w.tmp.path("state-pid"),
            hostStatus: { .init(sharing: true, installPage: nil) },
            reviewChannel: .desk(w.desk),
            callerContextForPID: { pid in
                pid == 42424 ? ReviewCallerContext(paseoAgentId: "agent_recovered_from_parent", paseoHome: paseoHome.path) : nil
            }
        ) { url, _ in .accepted(LibraryBuild(descriptor: sampleDescriptor(bundleId: "com.example.app"), sourcePath: url.path)) }
        let recovered = await pidModel.handleAgentRequest(
            "review\n\n{\"title\":\"상위 프로세스 복구\",\"review_url\":\"https://example.com/r\"}\n\n",
            requestId: "1797600000-42424-deadbeef"
        )
        #expect(recovered.ok)
        #expect(recovered.autoDelivery == true)
        #expect(recovered.deliveryMode == "push")
        #expect(recovered.review?.stored.notifyTargets == [.paseo(agentId: "agent_recovered_from_parent", home: paseoHome.path)])

        // 단독 환경(호출자 환경 없음)은 autoDelivery=false, deliveryMode="background_wait", waitCommand와 폴링 금지 안내를 돌려준다.
        let standalone = await model.handleAgentRequest("review\n\n{\"title\":\"단독 검토\",\"review_url\":\"https://example.com/s\"}\n\n")
        #expect(standalone.ok)
        #expect(standalone.autoDelivery == false)
        #expect(standalone.deliveryMode == "background_wait")
        #expect(standalone.waitCommand?.contains("review-wait ") == true)
        #expect(standalone.decisionFile?.hasSuffix(".json") == true)
        #expect(standalone.deliveryGuidance?.contains("waitCommand") == true)
    }

    @Test func scriptsAndSkillNameTheReviewCommands() {
        let script = AgentScript.text(agentDir: "/tmp/agent", bundleID: "com.example.rd", executablePath: "/Applications/RemoteDebug.app/Contents/MacOS/RemoteDebug")
        #expect(script.contains("review <검토 JSON 파일> | reviews [pending|held|done|all] [봇]"))
        #expect(script.contains("review-wait"))
        #expect(script.contains("exec \"$app\" --review-wait \"$@\""))
        #expect(script.contains("ORCA_AGENT_SESSION_ID"))
        #expect(script.contains("  review) case \"$path\" in"))
        let skill = AgentScript.globalSkill(script: "/tmp/rd")
        #expect(skill.contains("remotedebug_review_request") && skill.contains("review-redeliver <검토 id>") && skill.contains("review-wait <검토 id>"))
        #expect(skill.contains("ORCA_AGENT_SESSION_ID") && skill.contains("autoDelivery"))
    }
}

final class SentCommands: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [[String]] = []
    func append(_ value: [String]) { lock.withLock { values.append(value) } }
    var all: [[String]] { lock.withLock { values } }
}
