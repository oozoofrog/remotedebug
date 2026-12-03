import Foundation
import Testing
@testable import RDModels

@Suite("검토 에이전트 푸시 대상 모델과 검증")
struct ReviewNotifyTests {
    @Test func decodeShorthandSingleObjectAndMixedArray() throws {
        let autoSpec = try JSONDecoder().decode(ReviewSpec.self, from: Data(#"{"title":"T","review_url":"https://example.com","notify":"auto"}"#.utf8))
        #expect(autoSpec.notify == .auto)

        let noneSpec = try JSONDecoder().decode(ReviewSpec.self, from: Data(#"{"title":"T","review_url":"https://example.com","notify":"none"}"#.utf8))
        #expect(noneSpec.notify == .disabled)

        let emptySpec = try JSONDecoder().decode(ReviewSpec.self, from: Data(#"{"title":"T","review_url":"https://example.com","notify":[]}"#.utf8))
        #expect(emptySpec.notify == .disabled)

        let singleSpec = try JSONDecoder().decode(ReviewSpec.self, from: Data(#"""
            {"title":"T","review_url":"https://example.com","notify":{"kind":"paseo","agent_id":"agent_42","behavior":"steer","on_hold":true}}
            """#.utf8))
        #expect(singleSpec.notify == .list([.target(.paseo(agentId: "agent_42", home: nil, behavior: .steer, onHold: true))]))

        let mixedSpec = try JSONDecoder().decode(ReviewSpec.self, from: Data(#"""
            {"title":"T","review_url":"https://example.com","notify":["auto",{"kind":"orca","target":"bot:스위프티","chat":"dbbfcdff","item":3,"message_type":"question"}]}
            """#.utf8))
        #expect(mixedSpec.notify == .list([
            .auto,
            .target(.orca(target: "bot:스위프티", chat: "dbbfcdff", item: 3, messageType: .question, onHold: false)),
        ]))
    }

    @Test func rejectUnsupportedOrcaTypesAndMalformedTargets() {
        // `status`는 봇을 깨우지 않고 `worker_done`은 완료 위조 위험이 있어 거부한다.
        for badType in ["status", "worker_done", "dispatch"] {
            let json = #"{"kind":"orca","target":"bot:스위프티","message_type":"\#(badType)"}"#
            #expect((try? JSONDecoder().decode(ReviewNotifyTarget.self, from: Data(json.utf8))) == nil)
        }

        // 선두 `-` 옵션 주입, `@all` 브로드캐스트, 상위 경로 `..`, 제어 문자를 차단한다.
        #expect(!ReviewRules.isValidPaseoAgentID("--host"))
        #expect(!ReviewRules.isValidPaseoAgentID("agent 1"))
        #expect(ReviewRules.isValidPaseoAgentID("agent_abc-123.4"))

        #expect(!ReviewRules.isValidPaseoHome("relative/path"))
        #expect(!ReviewRules.isValidPaseoHome("/Users/me/../etc"))
        #expect(ReviewRules.isValidPaseoHome("/Users/me/.paseo"))

        #expect(!ReviewRules.isValidOrcaTarget("--to"))
        #expect(!ReviewRules.isValidOrcaTarget("@all"))
        #expect(!ReviewRules.isValidOrcaTarget("bot:"))
        #expect(!ReviewRules.isValidOrcaTarget("bot:스위프티\n악성"))
        #expect(ReviewRules.isValidOrcaTarget("bot:스위프티"))
        #expect(ReviewRules.isValidOrcaTarget("orca_session_id:1f77478d-787c-49ee-a79d-81e24a24d4a0"))
        #expect(ReviewRules.isValidOrcaTarget("dispatch:disp_123"))
        #expect(ReviewRules.isValidOrcaTarget("run:run_99"))
        #expect(ReviewRules.isValidOrcaTarget("term_abc123"))

        #expect(!ReviewRules.isValidOrcaChat("--chat"))
        #expect(ReviewRules.isValidOrcaChat("new"))
        #expect(ReviewRules.isValidOrcaChat("dbbfcdff-b96b-4bd0-9c3d-21257f6b3131"))

        let badItem = ReviewNotifyTarget.orca(target: "bot:스위프티", item: 0)
        #expect(ReviewRules.validateNotifyTarget(badItem) != nil)
    }

    @Test func triggerPolicySkipsHoldUnlessOptedIn() {
        let defaultTarget = ReviewNotifyTarget.paseo(agentId: "agent_1")
        #expect(defaultTarget.triggers(for: .approve))
        #expect(defaultTarget.triggers(for: .revise))
        #expect(!defaultTarget.triggers(for: .hold))

        let optInTarget = ReviewNotifyTarget.orca(target: "bot:스위프티", onHold: true)
        #expect(optInTarget.triggers(for: .hold))
    }
}
