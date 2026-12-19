import Foundation
import Testing

@testable import RDModels

// docs/protocol-addenda.md W: 같은 Tailscale 계정 기기의 페어링 없는 연결에 쓰는 값.

@Suite("계정 연결 값")
struct AccountJoinModelTests {
    private func keys<T: Encodable>(_ value: T) throws -> Set<String> {
        let object = try JSONSerialization.jsonObject(with: RDJSON.encoder().encode(value)) as? [String: Any]
        return Set((object ?? [:]).keys)
    }

    private func device(accountJoined: Bool) -> DeviceEntry {
        DeviceEntry(id: "d_1", name: "n", nodeStableId: "s", nodeName: "rd-phone-1", loginName: "a@example.com",
                    pairedAt: Date(timeIntervalSince1970: 0), accountJoined: accountJoined)
    }

    @Test func deviceEntryWritesTheMarkOnlyWhenSet() throws {
        #expect(try !keys(device(accountJoined: false)).contains("accountJoined"))
        #expect(try keys(device(accountJoined: true)).contains("accountJoined"))
        let back = try RDJSON.decoder().decode(DeviceEntry.self, from: RDJSON.encoder().encode(device(accountJoined: true)))
        #expect(back.accountJoined && back == device(accountJoined: true))
    }

    @Test func olderDeviceListsReadAsPaired() throws {
        let old = #"{"id":"d_1","name":"n","nodeStableId":"s","nodeName":"rd-phone-1","loginName":"","pairedAt":"2026-01-01T00:00:00Z"}"#
        #expect(try !RDJSON.decoder().decode(DeviceEntry.self, from: Data(old.utf8)).accountJoined)
        let odd = old.replacingOccurrences(of: #""id":"d_1""#, with: #""id":"d_1","accountJoined":"yes""#)
        #expect(try !RDJSON.decoder().decode(DeviceEntry.self, from: Data(odd.utf8)).accountJoined)
    }

    @Test func statusCarriesLoginNameAndAccountHosts() throws {
        let plain = CoreStatus(backendState: .running)
        #expect(try keys(plain).isDisjoint(with: ["loginName", "accountHosts"]))

        let hosts = [AccountHost(fqdn: "rd-mac-ab12cd34.example-tailnet.ts.net", nodeName: "rd-mac-ab12cd34")]
        let status = CoreStatus(backendState: .running, loginName: "a@example.com", accountHosts: hosts)
        let back = try RDJSON.decoder().decode(CoreStatus.self, from: RDJSON.encoder().encode(status))
        #expect(back.loginName == "a@example.com" && back.accountHosts == hosts)

        // 모양이 틀린 값은 없는 것으로 읽는다(예전 앱·새 앱이 섞여도 상태 전체가 깨지지 않는다).
        let odd = #"{"backendState":"Running","loginName":7,"accountHosts":"x"}"#
        let read = try RDJSON.decoder().decode(CoreStatus.self, from: Data(odd.utf8))
        #expect(read.loginName == nil && read.accountHosts == nil)
    }

    @Test func policyDefaultsToOff() throws {
        #expect(AccountJoinPolicy.off == AccountJoinPolicy(enabled: false, blockedNodes: []))
        let policy = AccountJoinPolicy(enabled: true, blockedNodes: ["nA", "nB"])
        #expect(try RDJSON.decoder().decode(AccountJoinPolicy.self, from: RDJSON.encoder().encode(policy)) == policy)
    }

    @Test func requestAndResponseShapes() throws {
        #expect(try keys(AccountJoinBody(deviceName: "내 iPhone", platform: "iOS 26.0", clientVersion: "0.2.0"))
            == ["deviceName", "platform", "clientVersion"])
        let json = #"{"state":"approved","deviceId":"d_1","host":{"hostId":"h_1","hostName":"Mac","fqdn":"rd-mac-ab12cd34.example-tailnet.ts.net"}}"#
        let response = try RDJSON.decoder().decode(AccountJoinResponse.self, from: Data(json.utf8))
        #expect(response.state == .approved && response.deviceId == "d_1" && response.host.hostId == "h_1")
    }

    @Test func candidatesKeepOnlySameAccountMacs() {
        let peers: [(fqdn: String, loginName: String)] = [
            ("rd-mac-bbbbbbbb.example-tailnet.ts.net.", "A@Example.com"),
            ("rd-mac-aaaaaaaa.example-tailnet.ts.net", "a@example.com"),
            ("rd-mac-aaaaaaaa.example-tailnet.ts.net", "a@example.com"),
            ("rd-mac-cccccccc.example-tailnet.ts.net", "other@example.com"),
            ("rd-mac-dddddddd.example-tailnet.ts.net", "tagged-devices"),
            ("rd-phone-eeeeeeee.example-tailnet.ts.net", "a@example.com"),
            ("my-laptop.example-tailnet.ts.net", "a@example.com"),
        ]
        #expect(AccountHost.candidates(selfLogin: "a@example.com", peers: peers).map(\.nodeName)
            == ["rd-mac-aaaaaaaa", "rd-mac-bbbbbbbb"])
        // 이 노드가 태그 노드이거나 계정을 모르면 아무 Mac도 후보가 아니다.
        #expect(AccountHost.candidates(selfLogin: "tagged-devices", peers: [("rd-mac-dddddddd.example-tailnet.ts.net", "tagged-devices")]).isEmpty)
        #expect(AccountHost.candidates(selfLogin: "", peers: peers).isEmpty)
    }

    @Test func candidatesAreCapped() {
        let peers = (0..<20).map { (fqdn: String(format: "rd-mac-%08d.example-tailnet.ts.net", $0), loginName: "a@example.com") }
        #expect(AccountHost.candidates(selfLogin: "a@example.com", peers: peers).count == AccountHost.limit)
    }
}
