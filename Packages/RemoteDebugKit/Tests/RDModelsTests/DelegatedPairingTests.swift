import Foundation
import Testing
@testable import RDModels

@Suite struct DelegatedPairingTests {
    private let oldDevice = #"{"id":"d_1","name":"n","nodeStableId":"s","nodeName":"rd-phone-1","loginName":"","pairedAt":"2026-11-11T09:05:00Z"}"#
    private let expires = Date(timeIntervalSince1970: 1_800_000_000)

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try RDJSON.decoder().decode(T.self, from: RDJSON.encoder().encode(value))
    }

    @Test func missingCanApprovePairingReadsAsFalse() throws {
        let d = try RDJSON.decoder().decode(DeviceEntry.self, from: Data(oldDevice.utf8))
        #expect(!d.canApprovePairing)
        let json = try String(decoding: RDJSON.encoder().encode(d), as: UTF8.self)
        #expect(!json.contains("canApprovePairing"))
    }

    @Test func explicitTrueRoundTripsAndMalformedReadsFalse() throws {
        let d = DeviceEntry(id: "d_1", name: "n", nodeStableId: "s", nodeName: "x", loginName: "", pairedAt: Date(timeIntervalSince1970: 0), canApprovePairing: true)
        let back = try RDJSON.decoder().decode(DeviceEntry.self, from: RDJSON.encoder().encode(d))
        #expect(back.canApprovePairing)
        let bad = String(oldDevice.dropLast()) + #","canApprovePairing":"yes"}"#
        #expect(!(try RDJSON.decoder().decode(DeviceEntry.self, from: Data(bad.utf8)).canApprovePairing))
    }

    @Test func pairingCategory() {
        #expect(PushCategory.pairing.rawValue == "rd.pairing")
    }

    @Test func appRequestRoundTrips() throws {
        let r = PendingPairingRequest(requestId: "r1", deviceName: "iPad", nodeName: "n", loginName: "u", expiresAt: expires, confirmationCode: "123456")
        #expect(r.kind == "app")
        #expect(r.id == "r1")
        #expect(try roundTrip(r) == r)
    }

    @Test func browserRequestRoundTrips() throws {
        let r = PendingPairingRequest(requestId: "r2", deviceName: "Mac", nodeName: "n", loginName: "u", expiresAt: expires)
        #expect(r.kind == "browser")
        let back = try roundTrip(r)
        #expect(back == r)
        #expect(back.confirmationCode == nil)
    }

    @Test func responsesAndBodyRoundTrip() throws {
        let req = PendingPairingRequest(requestId: "r1", deviceName: "iPad", nodeName: "n", loginName: "u", expiresAt: expires, confirmationCode: "654321")
        let list = PairRequestsResponse(requests: [req], canApprove: true)
        #expect(try roundTrip(list) == list)
        let body = PairDecisionBody(decision: "approve")
        #expect(try roundTrip(body) == body)
        let ok = PairDecisionResponse(ok: true, requestId: "r1", decision: "approve", approvedByDeviceId: "d_1")
        #expect(try roundTrip(ok) == ok)
        let deny = PairDecisionResponse(ok: true, requestId: "r1", decision: "deny")
        #expect(try roundTrip(deny) == deny)
        let offer = DelegatedPairingOfferResponse(
            link: "remotedebug://pair#v=1&h=mac.ts.net&p=4747&s=secretToken123&e=1800000000",
            expiresAt: expires,
            keyless: true,
            issuedByDeviceId: "d_1"
        )
        #expect(try roundTrip(offer) == offer)
        #expect(!String(describing: offer).contains("secretToken123"))
    }
}
