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

    func testFastFileFrameRoundTripAndZeroBase64Overhead() throws {
        let captureID = UUID()
        let audio = TestFixtures.segmentData(index: 2, bytes: 4_096)
        let descriptor = TestFixtures.descriptor(captureID: captureID, index: 2, data: audio, isFinal: true)
        let envelope = try WatchTransportEnvelope.encode(descriptor, type: .segmentDescriptor)

        let encoded = try WatchFastFileFrame.encode(envelope: envelope, fileData: audio)
        XCTAssertEqual(encoded.prefix(4), WatchFastFileFrame.magic)

        let decoded = try XCTUnwrap(WatchFastFileFrame.decode(encoded))
        XCTAssertEqual(decoded.envelope, envelope)
        XCTAssertEqual(decoded.fileData, audio)
        XCTAssertEqual(try decoded.envelope.decode(WatchAudioSegmentDescriptor.self), descriptor)

        // Ensure decoding works on a Data slice with a non-zero startIndex.
        var padded = Data([0xFF, 0xFE, 0xFD])
        padded.append(encoded)
        let slice = padded[3...]
        XCTAssertEqual(WatchFastFileFrame.decode(slice), decoded)
    }

    func testFastFileFrameRejectsOversizedAndMalformedInputs() throws {
        let descriptor = TestFixtures.descriptor(
            captureID: UUID(),
            index: 0,
            data: TestFixtures.segmentData(index: 0)
        )
        let envelope = try WatchTransportEnvelope.encode(descriptor, type: .segmentDescriptor)

        // Oversized audio payload is rejected at encode time.
        let oversized = Data(repeating: 0xAB, count: WatchFastFileFrame.maxFastPathSegmentBytes + 1)
        XCTAssertThrowsError(try WatchFastFileFrame.encode(envelope: envelope, fileData: oversized)) { error in
            XCTAssertEqual(error as? WatchTransportError, .payloadTooLarge)
        }

        // Exact ceiling encodes and decodes cleanly.
        let maxSized = Data(repeating: 0xCD, count: WatchFastFileFrame.maxFastPathSegmentBytes)
        let maxFrame = try WatchFastFileFrame.encode(envelope: envelope, fileData: maxSized)
        XCTAssertEqual(WatchFastFileFrame.decode(maxFrame)?.fileData.count, WatchFastFileFrame.maxFastPathSegmentBytes)

        // Malformed inputs return nil.
        XCTAssertNil(WatchFastFileFrame.decode(Data()))
        XCTAssertNil(WatchFastFileFrame.decode(Data("MWF1".utf8))) // truncated header
        XCTAssertNil(WatchFastFileFrame.decode(Data("XXXX\u{00}\u{00}\u{00}\u{02}{}".utf8))) // bad magic
        XCTAssertNil(WatchFastFileFrame.decode(Data("MWF1\u{00}\u{00}\u{00}\u{00}".utf8))) // zero length
        XCTAssertNil(WatchFastFileFrame.decode(Data("MWF1\u{00}\u{00}\u{01}\u{00}{}".utf8))) // truncated envelope
        XCTAssertNil(WatchFastFileFrame.decode(Data("MWF1\u{00}\u{00}\u{00}\u{03}abc".utf8))) // invalid JSON
        XCTAssertNil(WatchFastFileFrame.decode(Data("MWF1\u{7F}\u{FF}\u{FF}\u{FF}".utf8))) // huge length
    }

    func testFastFileFrameEnvelopeReplyCodecRoundTrip() throws {
        let receipt = WatchTransferReceipt(
            subject: .segment(captureID: UUID(), index: 0),
            verdict: .accepted,
            reason: .verified
        )
        let envelope = try WatchTransportEnvelope.encode(receipt, type: .receipt)
        let replyData = try WatchFastFileFrame.encodeEnvelope(envelope)
        XCTAssertEqual(WatchFastFileFrame.decodeEnvelope(replyData), envelope)
        XCTAssertNil(WatchFastFileFrame.decodeEnvelope(Data()))
        XCTAssertNil(WatchFastFileFrame.decodeEnvelope(Data("not-json".utf8)))
    }
}
