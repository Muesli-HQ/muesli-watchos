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
            action: .stopRecording
        )
        let envelope = try WatchTransportEnvelope.encode(command, type: .remoteCommand)
        let decoded = try envelope.decode(WatchRemoteCommand.self)
        XCTAssertEqual(decoded.commandID, commandID)
        XCTAssertEqual(decoded.action, .stopRecording)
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
