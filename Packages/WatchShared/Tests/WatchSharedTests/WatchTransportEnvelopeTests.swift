import Foundation
import XCTest
@testable import WatchShared

final class WatchTransportEnvelopeTests: XCTestCase {
    func testDictionaryRoundTrip() throws {
        let summary = TestFixtures.summary(captureID: UUID())
        let envelope = try WatchTransportEnvelope.encode(summary, type: .resultSummary)

        let dictionary = envelope.asDictionary()
        let restored = WatchTransportEnvelope(dictionary: dictionary)

        XCTAssertEqual(restored, envelope)
        XCTAssertEqual(
            try restored?.decode(WatchResultSummary.self),
            summary
        )
    }

    func testDictionaryBridgeRejectsMalformedDictionaries() {
        XCTAssertNil(WatchTransportEnvelope(dictionary: [:]))
        XCTAssertNil(WatchTransportEnvelope(dictionary: [
            WatchTransportKeys.schemaVersion: 1,
            WatchTransportKeys.payloadType: "not-a-real-type",
            WatchTransportKeys.body: Data()
        ]))
        XCTAssertNil(WatchTransportEnvelope(dictionary: [
            WatchTransportKeys.schemaVersion: 1,
            WatchTransportKeys.payloadType: WatchPayloadType.manifest.rawValue
            // missing body
        ]))
    }

    func testEveryPayloadTypeSurvivesTheDictionaryBridge() {
        XCTAssertTrue(WatchPayloadType.allCases.contains(.remoteCommandAck))
        XCTAssertTrue(WatchPayloadType.allCases.contains(.historySync))
        for type in WatchPayloadType.allCases {
            let envelope = WatchTransportEnvelope(type: type, body: Data([0x01]))
            XCTAssertEqual(
                WatchTransportEnvelope(dictionary: envelope.asDictionary()),
                envelope,
                "payload type \(type) must round-trip"
            )
        }
    }

    func testRemoteCommandAckSurvivesDictionaryBridge() throws {
        let ack = WatchRemoteCommandAck(
            commandID: UUID(),
            captureID: UUID(),
            action: .startRecording,
            accepted: true,
            reason: .started,
            availability: WatchPhoneAvailability(
                isReachable: true,
                microphoneReadiness: .recorderBusy,
                activeCaptureID: UUID()
            )
        )
        let envelope = try WatchTransportEnvelope.encode(ack, type: .remoteCommandAck)
        let restored = WatchTransportEnvelope(dictionary: envelope.asDictionary())

        XCTAssertEqual(restored, envelope)
        XCTAssertEqual(try restored?.decode(WatchRemoteCommandAck.self), ack)
    }
}
