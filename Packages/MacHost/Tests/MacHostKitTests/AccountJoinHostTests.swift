import Foundation
import RDModels
import Synchronization
import Testing
@testable import MacHostKit

// docs/protocol-addenda.md W: 같은 Tailscale 계정 기기의 페어링 없는 연결(Mac 모델 쪽).

@MainActor
@Suite("같은 계정 기기 연결 설정")
struct AccountJoinHostTests {
    struct Harness {
        let tmp: TempDir
        let core: FakeHostCore
        let model: HostModel
        let paths: HostPaths
    }

    func makeHarness(_ label: String, devices: [DeviceEntry] = [], blocked: [String]? = nil) throws -> Harness {
        let tmp = try TempDir(label)
        let paths = HostPaths(root: tmp.path("host"))
        try paths.prepare()
        if !devices.isEmpty || blocked != nil {
            try JSONFile<StoredDeviceList>(url: paths.devicesFile)
                .save(StoredDeviceList(controlURL: "", devices: devices, blockedAccountNodes: blocked))
        }
        let core = FakeHostCore()
        let model = HostModel(core: core, paths: paths, inspector: FakeInspector(), packager: FakePackager(), bookmarks: FakeBookmarks(),
                              watcherOptions: .init(useFileEvents: false), id8: "ab12cd34", hostDisplayName: "작업용 Mac", appVersion: "0.1.0",
                              tailscaleClients: MemoryTailscaleClientStore())
        return Harness(tmp: tmp, core: core, model: model, paths: paths)
    }

    func saved(_ paths: HostPaths) throws -> StoredDeviceList? {
        try JSONFile<StoredDeviceList>(url: paths.devicesFile).load()
    }

    func joined(_ n: Int) -> DeviceEntry {
        var d = sampleDevice(n)
        d.accountJoined = true
        return d
    }

    // MARK: 설정

    @Test func settingDefaultsToOnAndIsSavedPerStateRoot() {
        let defaults = InMemoryDefaults()
        let fresh = LaunchOptions(defaults: defaults, environment: [:], arguments: [:])
        #expect(fresh.accountJoin, "저장한 적이 없으면 켠다")
        #expect(fresh.savedAccountJoinKey == LaunchOptions.accountJoinKey)
        defaults.set(false, forKey: fresh.savedAccountJoinKey)
        #expect(!LaunchOptions(defaults: defaults, environment: [:], arguments: [:]).accountJoin)
    }

    @Test func startPushesTheSavedPolicyAfterTheAllowList() async throws {
        let h = try makeHarness("start", devices: [sampleDevice(1)], blocked: ["nGone"])
        h.model.accountJoinEnabled = true
        await h.model.start()
        #expect(h.model.blockedAccountNodes == ["nGone"])
        #expect(h.core.accountPolicies == [AccountJoinPolicy(enabled: true, blockedNodes: ["nGone"])])
        // 허용 목록이 먼저 들어간 뒤에 켠다.
        #expect(h.core.state.withLock { $0.setDevicesCountAtAccountPolicy } == [1])
    }

    @Test func onByDefaultAndTogglingAppliesAtOnce() async throws {
        let h = try makeHarness("toggle")
        await h.model.start()
        #expect(h.core.accountPolicies == [AccountJoinPolicy(enabled: true)])
        await h.model.setAccountJoinEnabled(false)
        #expect(!h.model.accountJoinEnabled)
        #expect(h.core.accountPolicies.last == .off)
        await h.model.setAccountJoinEnabled(true)
        #expect(h.core.accountPolicies.last == AccountJoinPolicy(enabled: true))
    }

    @Test func togglingBeforeSharingWaitsForStart() async throws {
        let h = try makeHarness("before")
        await h.model.setAccountJoinEnabled(true)
        #expect(h.core.accountPolicies.isEmpty)
        await h.model.start()
        #expect(h.core.accountPolicies == [AccountJoinPolicy(enabled: true)])
    }

    @Test func failureToApplyIsReported() async throws {
        let h = try makeHarness("fail")
        await h.model.start()
        h.core.state.withLock { $0.failSetAccountJoin = true }
        await h.model.setAccountJoinEnabled(true)
        #expect(h.model.lastError?.contains("같은 계정 기기 연결") == true)
    }

    // MARK: 계정으로 들어온 기기

    @Test func accountJoinedDeviceIsStoredWithItsOwnActivity() async throws {
        let h = try makeHarness("joined")
        h.model.accountJoinEnabled = true
        await h.model.start()
        h.model.handle(.deviceAdded(joined(1)))
        #expect(h.model.devices == [joined(1)])
        #expect(try saved(h.paths)?.devices.first?.accountJoined == true)
        let line = try #require(h.model.activity.first?.text)
        #expect(line.contains("페어링 없이") && line.contains("user@example.com") && line.contains("rd-phone-1"))
        // 코어가 이미 넣은 항목이다. 목록을 다시 보내지 않는다.
        #expect(h.core.setDevicesCalls == [[]])
    }

    @Test func pairedDeviceKeepsTheUsualActivity() async throws {
        let h = try makeHarness("paired")
        await h.model.start()
        h.model.handle(.deviceAdded(sampleDevice(1)))
        let line = try #require(h.model.activity.first?.text)
        #expect(!line.contains("페어링 없이"))
    }

    // MARK: 막은 노드

    @Test func removingADeviceBlocksItsNodeBeforeTheAllowListChanges() async throws {
        let h = try makeHarness("remove", devices: [joined(1), sampleDevice(2)])
        h.model.accountJoinEnabled = true
        await h.model.start()
        await h.model.removeDevice("d_1")

        #expect(h.model.devices == [sampleDevice(2)])
        #expect(h.model.blockedAccountNodes == ["nStable1"])
        #expect(h.core.accountPolicies.last == AccountJoinPolicy(enabled: true, blockedNodes: ["nStable1"]))
        #expect(h.core.setDevicesCalls == [[joined(1), sampleDevice(2)], [sampleDevice(2)]])
        // 시작 때(목록 1번 뒤)와 제거 때(아직 1번뿐: 막는 것이 목록 변경보다 먼저다).
        #expect(h.core.state.withLock { $0.setDevicesCountAtAccountPolicy } == [1, 1])
        let file = try #require(try saved(h.paths))
        #expect(file.devices == [sampleDevice(2)] && file.blockedAccountNodes == ["nStable1"])
    }

    @Test func removalWhileNotSharingIsRememberedForTheNextStart() async throws {
        let h = try makeHarness("offline", devices: [joined(1)])
        h.model.accountJoinEnabled = true
        await h.model.load()
        await h.model.removeDevice("d_1")
        #expect(h.core.accountPolicies.isEmpty)
        #expect(try saved(h.paths)?.blockedAccountNodes == ["nStable1"])
        await h.model.start()
        #expect(h.core.accountPolicies == [AccountJoinPolicy(enabled: true, blockedNodes: ["nStable1"])])
    }

    @Test func failedRemovalBlocksNothing() async throws {
        let h = try makeHarness("remove-fail", devices: [joined(1)])
        await h.model.start()
        h.core.state.withLock { $0.failSetDevices = true }
        await h.model.removeDevice("d_1")
        #expect(h.model.devices == [joined(1)])
        #expect(h.model.blockedAccountNodes.isEmpty)
        #expect(try saved(h.paths)?.blockedAccountNodes == nil)
        #expect(h.model.lastError != nil)
    }

    @Test func cleaningUpAnOlderEntryOfTheSamePhoneDoesNotBlock() async throws {
        let h = try makeHarness("superseded", devices: [sampleDevice(1)])
        await h.model.start()
        await h.model.removeDevice("d_1", blockAccountRejoin: false)
        #expect(h.model.devices.isEmpty && h.model.blockedAccountNodes.isEmpty)
        #expect(h.core.accountPolicies == [AccountJoinPolicy(enabled: true)])
    }

    @Test func pairingAgainUnblocksTheNode() async throws {
        let h = try makeHarness("unblock", blocked: ["nStable1", "nOther"])
        h.model.accountJoinEnabled = true
        await h.model.start()
        // 계정으로 들어온 것으로는 풀리지 않는다(코어가 막으므로 오지 않지만, 와도 목록은 그대로다).
        h.model.handle(.deviceAdded(joined(1)))
        #expect(h.model.blockedAccountNodes == ["nStable1", "nOther"])
        // 사람이 페어링으로 다시 허용하면 푼다.
        h.model.handle(.deviceAdded(sampleDevice(1)))
        #expect(h.model.blockedAccountNodes == ["nOther"])
        #expect(try saved(h.paths)?.blockedAccountNodes == ["nOther"])
    }

    @Test func logoutKeepsBlockedNodes() async throws {
        let h = try makeHarness("logout", devices: [sampleDevice(1)], blocked: ["nGone"])
        await h.model.start()
        #expect(await h.model.logout())
        #expect(h.model.devices.isEmpty)
        #expect(h.model.blockedAccountNodes == ["nGone"])
        #expect(try saved(h.paths)?.blockedAccountNodes == ["nGone"])
    }

    @Test func blockedListIsBoundedAndKeepsTheNewest() {
        let old = (0..<HostModel.blockedAccountNodeLimit).map { "n\($0)" }
        let next = HostModel.blocking(["nNew", ""], in: old)
        #expect(next.count == HostModel.blockedAccountNodeLimit)
        #expect(next.last == "nNew" && next.first == "n1")
        #expect(HostModel.blocking(["n5"], in: ["n5", "n6"]) == ["n6", "n5"])
    }

    @Test func olderDeviceFilesHaveNoBlockedNodes() throws {
        let old = #"{"controlURL":"","devices":[]}"#
        let list = try RDJSON.decoder().decode(StoredDeviceList.self, from: Data(old.utf8))
        #expect(list.blockedAccountNodes == nil)
        let data = try RDJSON.encoder().encode(StoredDeviceList(controlURL: "", devices: [], blockedAccountNodes: nil))
        #expect(!String(decoding: data, as: UTF8.self).contains("blockedAccountNodes"))
    }

    // MARK: 이 Mac의 계정

    @Test func loginNameOfATaggedMacIsNotAnAccount() async throws {
        let h = try makeHarness("login")
        await h.model.start()
        h.model.handle(.state(CoreStatus(backendState: .running, loginName: "user@example.com")))
        #expect(h.model.accountJoinLoginName == "user@example.com")
        h.model.handle(.state(CoreStatus(backendState: .running, loginName: "tagged-devices")))
        #expect(h.model.accountJoinLoginName == nil)
        h.model.handle(.state(CoreStatus(backendState: .running)))
        #expect(h.model.accountJoinLoginName == nil)
    }
}
