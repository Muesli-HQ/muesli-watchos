import Foundation
import XCTest
@testable import WatchShared

final class WatchCaptureContractsTests: XCTestCase {
    func testManifestRoundTripsThroughEnvelope() throws {
        let manifest = TestFixtures.manifest(
            captureID: UUID(),
            kind: .meeting,
            expectedSegments: 24
        )
        let envelope = try WatchTransportEnvelope.encode(manifest, type: .manifest)
        XCTAssertEqual(envelope.schemaVersion, WatchSchema.current)
        XCTAssertEqual(envelope.type, .manifest)

        let decoded = try envelope.decode(WatchCaptureManifest.self)
        XCTAssertEqual(decoded, manifest)
        XCTAssertEqual(decoded.source.recordingSessionSource, "watch")
    }

    func testSegmentDescriptorRoundTrips() throws {
        let data = TestFixtures.segmentData(index: 3)
        let descriptor = TestFixtures.descriptor(captureID: UUID(), index: 3, data: data, isFinal: true)
        let envelope = try WatchTransportEnvelope.encode(descriptor, type: .segmentDescriptor)
        XCTAssertEqual(try envelope.decode(WatchAudioSegmentDescriptor.self), descriptor)
    }

    func testReceiptRoundTrips() throws {
        let receipt = WatchTransferReceipt(
            subject: .segment(captureID: UUID(), index: 7),
            verdict: .rejected,
            reason: .integrityMismatch
        )
        let envelope = try WatchTransportEnvelope.encode(receipt, type: .receipt)
        XCTAssertEqual(try envelope.decode(WatchTransferReceipt.self), receipt)
    }

    func testRemoteCommandCarriesIdempotencyKey() throws {
        let commandID = UUID()
        let command = WatchRemoteCommand(
            commandID: commandID,
            captureID: UUID(),
            kind: .meeting,
            action: .stopRecording,
            title: "Standup"
        )
        let envelope = try WatchTransportEnvelope.encode(command, type: .remoteCommand)
        let decoded = try envelope.decode(WatchRemoteCommand.self)
        XCTAssertEqual(decoded.commandID, commandID)
        XCTAssertEqual(decoded.action, .stopRecording)
        XCTAssertEqual(decoded.title, "Standup")
    }

    func testRemoteCommandAckRoundTripsWithAvailabilityAndAllReasons() throws {
        let captureID = UUID()
        let availability = WatchPhoneAvailability(
            isReachable: true,
            microphoneReadiness: .recorderBusy,
            activeCaptureID: captureID
        )
        for reason in WatchRemoteCommandAck.Reason.allCases {
            let ack = WatchRemoteCommandAck(
                commandID: UUID(),
                captureID: captureID,
                action: .startRecording,
                accepted: reason == .started || reason == .duplicateAccepted,
                reason: reason,
                availability: availability
            )
            let envelope = try WatchTransportEnvelope.encode(ack, type: .remoteCommandAck)
            XCTAssertEqual(envelope.type, .remoteCommandAck)
            XCTAssertEqual(try envelope.decode(WatchRemoteCommandAck.self), ack)
        }
    }

    func testHistorySyncSortsNewestFirstAndCapsAtTwenty() throws {
        let summaries = (0..<25).map { idx in
            WatchResultSummary(
                captureID: UUID(),
                kind: idx.isMultiple(of: 2) ? .quickDictation : .meeting,
                source: idx.isMultiple(of: 3) ? .watchRemoteIPhone : .watch,
                terminalState: .completed,
                resolvedTitle: "Capture \(idx)",
                durationSeconds: Double(idx + 10),
                wordCount: idx * 5,
                transcriptPreview: "preview \(idx)",
                updatedAt: Date(timeIntervalSince1970: Double(1_000 + idx))
            )
        }
        let sync = WatchHistorySync(summaries: summaries.shuffled())
        XCTAssertEqual(sync.summaries.count, WatchResultSummary.watchHistoryLimit)
        XCTAssertEqual(sync.summaries.first?.resolvedTitle, "Capture 24")
        XCTAssertEqual(sync.summaries.last?.resolvedTitle, "Capture 5")

        let envelope = try WatchTransportEnvelope.encode(sync, type: .historySync)
        XCTAssertEqual(try envelope.decode(WatchHistorySync.self), sync)
    }

    func testSegmentTransferKeyDecodesFromEnvelopeAndMetadata() throws {
        let captureID = UUID()
        let data = TestFixtures.segmentData(index: 4)
        let descriptor = TestFixtures.descriptor(captureID: captureID, index: 4, data: data)
        let envelope = try WatchTransportEnvelope.encode(descriptor, type: .segmentDescriptor)

        let expected = WatchSegmentTransferKey(captureID: captureID, index: 4)
        XCTAssertEqual(WatchSegmentTransferKey(envelope: envelope), expected)
        XCTAssertEqual(WatchSegmentTransferKey(metadata: envelope.asDictionary()), expected)

        let manifestEnvelope = try WatchTransportEnvelope.encode(
            TestFixtures.manifest(captureID: captureID, expectedSegments: 1),
            type: .manifest
        )
        XCTAssertNil(WatchSegmentTransferKey(envelope: manifestEnvelope))
        XCTAssertNil(WatchSegmentTransferKey(metadata: [:]))
    }

    func testPhoneAvailabilityGatesRemoteMicrophone() {
        let ready = WatchPhoneAvailability(isReachable: true, microphoneReadiness: .ready)
        XCTAssertTrue(ready.canOfferRemoteMicrophone)

        let busy = WatchPhoneAvailability(
            isReachable: true,
            microphoneReadiness: .recorderBusy
        )
        XCTAssertFalse(busy.canOfferRemoteMicrophone)

        let offline = WatchPhoneAvailability(isReachable: false, microphoneReadiness: .ready)
        XCTAssertFalse(offline.canOfferRemoteMicrophone)

        let active = WatchPhoneAvailability(
            isReachable: true,
            microphoneReadiness: .ready,
            activeCaptureID: UUID()
        )
        XCTAssertFalse(active.canOfferRemoteMicrophone)
    }

    func testResultSummaryBoundsVoiceNotePreviewTo600Characters() {
        let longTranscript = String(repeating: "a", count: 900)
        let summary = WatchResultSummary(
            captureID: UUID(),
            kind: .quickDictation,
            source: .watch,
            terminalState: .completed,
            resolvedTitle: "Quick Dictation",
            durationSeconds: 42,
            wordCount: 900,
            transcriptPreview: longTranscript
        )
        XCTAssertEqual(summary.transcriptPreview.count, WatchResultSummary.transcriptPreviewLimit)
    }

    func testResultSummaryCarriesNoTranscriptBodyForMeetings() {
        let summary = WatchResultSummary(
            captureID: UUID(),
            kind: .meeting,
            source: .watch,
            terminalState: .completed,
            resolvedTitle: "Design Review",
            durationSeconds: 3_600,
            wordCount: 8_000,
            transcriptPreview: "full meeting transcript that must not ship to the watch"
        )
        XCTAssertEqual(summary.transcriptPreview, "")
        XCTAssertEqual(summary.wordCount, 8_000)
    }

    func testSourceStringsMatchRecordingSessionContract() {
        XCTAssertEqual(WatchCaptureSource.watch.recordingSessionSource, "watch")
        XCTAssertEqual(
            WatchCaptureSource.watchRemoteIPhone.recordingSessionSource,
            "watch-remote-iphone"
        )
    }

    func testDateCodingIsStableAcrossDevices() throws {
        let date = Date(timeIntervalSince1970: 1_782_000_000.5)
        let manifest = WatchCaptureManifest(
            captureID: UUID(),
            kind: .quickDictation,
            startedAt: date,
            source: .watch
        )
        let envelope = try WatchTransportEnvelope.encode(manifest, type: .manifest)
        let decoded = try envelope.decode(WatchCaptureManifest.self)
        XCTAssertEqual(decoded.startedAt.timeIntervalSince1970, date.timeIntervalSince1970, accuracy: 0.001)
    }
}
