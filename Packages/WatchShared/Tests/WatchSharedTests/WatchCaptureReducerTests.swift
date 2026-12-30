import Foundation
import XCTest
@testable import WatchShared

final class WatchCaptureReducerTests: XCTestCase {
    private func makeRecord() -> WatchCaptureRecord {
        let captureID = UUID()
        return WatchCaptureRecord(manifest: TestFixtures.manifest(
            captureID: captureID,
            isFinal: false
        ))
    }

    private func finalizeTwoSegments(_ record: inout WatchCaptureRecord) {
        for index in 0..<2 {
            let data = TestFixtures.segmentData(index: index)
            let effects = WatchCaptureReducer.reduce(
                &record,
                .segmentFinalized(TestFixtures.descriptor(
                    captureID: record.id,
                    index: index,
                    data: data,
                    isFinal: index == 1
                ))
            )
            XCTAssertTrue(effects.contains(.sendSegment(captureID: record.id, index: index)))
        }
    }

    func testRecordingLifecycleQueuesFinalManifestWithoutDuplicateSegmentSends() {
        var record = makeRecord()
        finalizeTwoSegments(&record)
        XCTAssertEqual(record.state, .recording)
        XCTAssertEqual(record.dispatchedSegmentIndices, [0, 1])

        // Segments 0 and 1 were already dispatched when finalized; finishing
        // recording must send the final manifest without re-sending them.
        let effects = WatchCaptureReducer.reduce(
            &record,
            .recordingFinished(expectedSegmentCount: 2, endedAt: Date(), durationSeconds: 61)
        )

        XCTAssertEqual(record.state, .queued)
        XCTAssertTrue(record.manifest.isFinal)
        XCTAssertEqual(record.manifest.expectedFinalSegmentCount, 2)
        XCTAssertTrue(effects.contains(.sendManifest(captureID: record.id)))
        XCTAssertEqual(
            effects.filter { effect in
                if case .sendSegment = effect { return true }
                return false
            }.count,
            0
        )
    }

    func testRecordingFinishedDispatchesOnlyUndispatchedSegments() {
        var record = makeRecord()
        finalizeTwoSegments(&record)
        // Simulate a segment that has not yet been dispatched (e.g. legacy persisted record).
        record.dispatchedSegmentIndices.remove(1)

        let effects = WatchCaptureReducer.reduce(
            &record,
            .recordingFinished(expectedSegmentCount: 2, endedAt: Date(), durationSeconds: 61)
        )

        XCTAssertTrue(effects.contains(.sendManifest(captureID: record.id)))
        XCTAssertFalse(effects.contains(.sendSegment(captureID: record.id, index: 0)))
        XCTAssertTrue(effects.contains(.sendSegment(captureID: record.id, index: 1)))
        XCTAssertEqual(record.dispatchedSegmentIndices, [0, 1])
    }

    func testLegacyRecordJSONDecodesWithoutDispatchedSegmentIndices() throws {
        var record = makeRecord()
        finalizeTwoSegments(&record)
        let encoded = try WatchCoders.encoder.encode(record)
        var jsonObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        jsonObject.removeValue(forKey: "dispatchedSegmentIndices")
        let legacyData = try JSONSerialization.data(withJSONObject: jsonObject)

        let decoded = try WatchCoders.decoder.decode(WatchCaptureRecord.self, from: legacyData)
        XCTAssertEqual(decoded.id, record.id)
        XCTAssertEqual(decoded.segments.count, 2)
        XCTAssertTrue(decoded.dispatchedSegmentIndices.isEmpty)
        XCTAssertEqual(decoded.undispatchedTransferIndices, [0, 1])
    }

    func testDuplicateSegmentFinalizeIsIdempotent() {
        var record = makeRecord()
        let data = TestFixtures.segmentData(index: 0)
        let descriptor = TestFixtures.descriptor(captureID: record.id, index: 0, data: data)

        _ = WatchCaptureReducer.reduce(&record, .segmentFinalized(descriptor))
        let duplicate = WatchCaptureReducer.reduce(&record, .segmentFinalized(descriptor))

        XCTAssertEqual(record.segments.count, 1)
        XCTAssertTrue(duplicate.isEmpty)
    }

    func testReceiptAcceptancesAreIdempotentAndAdvanceState() {
        var record = makeRecord()
        finalizeTwoSegments(&record)
        _ = WatchCaptureReducer.reduce(
            &record,
            .recordingFinished(expectedSegmentCount: 2, endedAt: Date(), durationSeconds: 61)
        )

        let receipt0 = WatchTransferReceipt(
            subject: .segment(captureID: record.id, index: 0),
            verdict: .accepted,
            reason: .verified
        )
        _ = WatchCaptureReducer.reduce(&record, .receipt(receipt0))
        XCTAssertEqual(record.state, .transferring)

        let duplicate = WatchCaptureReducer.reduce(&record, .receipt(receipt0))
        XCTAssertTrue(duplicate.isEmpty)
        XCTAssertEqual(record.acceptedSegmentIndices, [0])
        XCTAssertTrue(record.allSegmentsAccepted == false)
    }

    func testDurableImportReceiptAuthorizesAudioDeletionExactlyOnce() {
        var record = makeRecord()
        finalizeTwoSegments(&record)
        _ = WatchCaptureReducer.reduce(
            &record,
            .recordingFinished(expectedSegmentCount: 2, endedAt: Date(), durationSeconds: 61)
        )
        for index in 0..<2 {
            _ = WatchCaptureReducer.reduce(&record, .receipt(WatchTransferReceipt(
                subject: .segment(captureID: record.id, index: index),
                verdict: .accepted,
                reason: .verified
            )))
        }
        XCTAssertTrue(record.allSegmentsAccepted)

        let receipt = WatchTransferReceipt(
            subject: .importComplete(captureID: record.id),
            verdict: .accepted,
            reason: .verified
        )
        let effects = WatchCaptureReducer.reduce(&record, .receipt(receipt))
        XCTAssertEqual(record.state, .imported)
        XCTAssertTrue(effects.contains(.deleteLocalAudio(captureID: record.id)))

        // Lost-receipt retransfer: duplicate import receipt must not delete twice.
        let duplicate = WatchCaptureReducer.reduce(&record, .receipt(receipt))
        XCTAssertFalse(duplicate.contains(.deleteLocalAudio(captureID: record.id)))
    }

    func testRejectionTriggersResendWhileAudioIsRetained() {
        var record = makeRecord()
        finalizeTwoSegments(&record)
        _ = WatchCaptureReducer.reduce(
            &record,
            .recordingFinished(expectedSegmentCount: 2, endedAt: Date(), durationSeconds: 61)
        )

        let effects = WatchCaptureReducer.reduce(&record, .receipt(WatchTransferReceipt(
            subject: .segment(captureID: record.id, index: 1),
            verdict: .rejected,
            reason: .integrityMismatch
        )))

        XCTAssertTrue(effects.contains(.sendSegment(captureID: record.id, index: 1)))
        XCTAssertEqual(record.rejectedSegmentIndices, [1])
    }

    func testStatusUpdatesAreMonotonicAndNeverOverrideTerminal() {
        var record = makeRecord()
        finalizeTwoSegments(&record)
        _ = WatchCaptureReducer.reduce(
            &record,
            .recordingFinished(expectedSegmentCount: 2, endedAt: Date(), durationSeconds: 61)
        )

        _ = WatchCaptureReducer.reduce(&record, .statusUpdate(WatchCaptureStatusUpdate(
            captureID: record.id,
            phase: .transcribing
        )))
        XCTAssertEqual(record.state, .transcribing)

        // Out-of-order stale update must not move the record backwards.
        _ = WatchCaptureReducer.reduce(&record, .statusUpdate(WatchCaptureStatusUpdate(
            captureID: record.id,
            phase: .imported
        )))
        XCTAssertEqual(record.state, .transcribing)

        _ = WatchCaptureReducer.reduce(&record, .resultReceived(TestFixtures.summary(
            captureID: record.id
        )))
        XCTAssertEqual(record.state, .completed)

        // Duplicate/late results and statuses are absorbed.
        _ = WatchCaptureReducer.reduce(&record, .resultReceived(TestFixtures.summary(
            captureID: record.id,
            state: .failed
        )))
        XCTAssertEqual(record.state, .completed)
        _ = WatchCaptureReducer.reduce(&record, .statusUpdate(WatchCaptureStatusUpdate(
            captureID: record.id,
            phase: .transcribing
        )))
        XCTAssertEqual(record.state, .completed)
    }

    func testSegmentReRequestClearsAcceptanceAndResends() {
        var record = makeRecord()
        finalizeTwoSegments(&record)
        _ = WatchCaptureReducer.reduce(
            &record,
            .recordingFinished(expectedSegmentCount: 2, endedAt: Date(), durationSeconds: 61)
        )
        _ = WatchCaptureReducer.reduce(&record, .receipt(WatchTransferReceipt(
            subject: .segment(captureID: record.id, index: 0),
            verdict: .accepted,
            reason: .verified
        )))

        let effects = WatchCaptureReducer.reduce(&record, .segmentReRequest(
            WatchSegmentReRequest(captureID: record.id, indices: [0, 1, 99])
        ))

        // Unknown index 99 is ignored; 0 and 1 resend.
        XCTAssertEqual(
            effects.filter { $0 == .sendSegment(captureID: record.id, index: 0) || $0 == .sendSegment(captureID: record.id, index: 1) }.count,
            2
        )
        XCTAssertFalse(record.acceptedSegmentIndices.contains(0))
    }

    func testRelaunchPreservesRecordedAudioAndQueuesIt() {
        var record = makeRecord()
        finalizeTwoSegments(&record)

        let effects = WatchCaptureReducer.reduce(&record, .relaunch(now: Date()))

        XCTAssertEqual(record.state, .queued)
        XCTAssertTrue(record.manifest.isFinal)
        XCTAssertEqual(record.manifest.expectedFinalSegmentCount, 2)
        XCTAssertTrue(effects.contains(.sendManifest(captureID: record.id)))
    }

    func testRelaunchWithNoAudioFailsTruthfully() {
        var record = makeRecord()
        _ = WatchCaptureReducer.reduce(&record, .relaunch(now: Date()))
        XCTAssertEqual(record.state, .failed)
        XCTAssertEqual(record.failureReason, "interrupted")
    }

    func testRelaunchResumesUnacknowledgedTransfers() {
        var record = makeRecord()
        finalizeTwoSegments(&record)
        _ = WatchCaptureReducer.reduce(
            &record,
            .recordingFinished(expectedSegmentCount: 2, endedAt: Date(), durationSeconds: 61)
        )
        _ = WatchCaptureReducer.reduce(&record, .receipt(WatchTransferReceipt(
            subject: .segment(captureID: record.id, index: 0),
            verdict: .accepted,
            reason: .verified
        )))

        let effects = WatchCaptureReducer.reduce(&record, .relaunch(now: Date()))

        XCTAssertEqual(record.state, .transferring)
        XCTAssertTrue(effects.contains(.sendManifest(captureID: record.id)))
        XCTAssertTrue(effects.contains(.sendSegment(captureID: record.id, index: 1)))
        XCTAssertFalse(effects.contains(.sendSegment(captureID: record.id, index: 0)))
    }

    func testInterruptedRecordingWithAudioIsFinalizedNotFailed() {
        var record = makeRecord()
        finalizeTwoSegments(&record)

        let effects = WatchCaptureReducer.reduce(&record, .failed(reason: "interrupted"))

        XCTAssertEqual(record.state, .queued)
        XCTAssertTrue(record.manifest.isFinal)
        XCTAssertTrue(effects.contains(.sendManifest(captureID: record.id)))
        // Segments were already dispatched on finalize; no duplicate send.
        XCTAssertFalse(effects.contains { effect in
            if case .sendSegment = effect { return true }
            return false
        })
    }

    func testRelaunchSkipsActiveInFlightTransferIndices() {
        var record = makeRecord()
        finalizeTwoSegments(&record)
        _ = WatchCaptureReducer.reduce(
            &record,
            .recordingFinished(expectedSegmentCount: 2, endedAt: Date(), durationSeconds: 61)
        )

        let effects = WatchCaptureReducer.reduce(
            &record,
            .relaunch(now: Date(), activeTransferIndices: [0])
        )

        XCTAssertTrue(effects.contains(.sendManifest(captureID: record.id)))
        XCTAssertFalse(effects.contains(.sendSegment(captureID: record.id, index: 0)))
        XCTAssertTrue(effects.contains(.sendSegment(captureID: record.id, index: 1)))
    }

    func testRemoteCaptureLifecycleTransitionsCleanlyOnAckAndResult() {
        let captureID = UUID()
        let manifest = WatchCaptureManifest(
            captureID: captureID,
            kind: .quickDictation,
            captureDevice: .pairedIPhoneMicrophone,
            startedAt: Date(timeIntervalSince1970: 1_000),
            source: .watchRemoteIPhone
        )
        var record = WatchCaptureRecord(manifest: manifest)
        record.state = .queued
        XCTAssertTrue(record.isRemoteIPhoneCapture)
        XCTAssertFalse(record.retainsLocalAudio)

        let startAck = WatchRemoteCommandAck(
            commandID: UUID(),
            captureID: captureID,
            action: .startRecording,
            accepted: true,
            reason: .started
        )
        let started = WatchCaptureReducer.reduce(&record, .remoteCommandAck(startAck))
        XCTAssertEqual(started, [.persist])
        XCTAssertEqual(record.state, .recording)

        // Duplicate start ack is absorbed.
        XCTAssertTrue(WatchCaptureReducer.reduce(&record, .remoteCommandAck(startAck)).isEmpty)

        // Transient unreachable stop rejection keeps capture active.
        let transientStopFail = WatchRemoteCommandAck(
            commandID: UUID(),
            captureID: captureID,
            action: .stopRecording,
            accepted: false,
            reason: .backgroundUnavailable
        )
        XCTAssertTrue(WatchCaptureReducer.reduce(&record, .remoteCommandAck(transientStopFail)).isEmpty)
        XCTAssertEqual(record.state, .recording)

        // Confirmed stop advances to imported.
        let stopAck = WatchRemoteCommandAck(
            commandID: UUID(),
            captureID: captureID,
            action: .stopRecording,
            accepted: true,
            reason: .stopped
        )
        _ = WatchCaptureReducer.reduce(&record, .remoteCommandAck(stopAck))
        XCTAssertEqual(record.state, .imported)
        XCTAssertTrue(record.manifest.isFinal)

        // Terminal summary completes record and fills authoritative metadata.
        let summary = WatchResultSummary(
            captureID: captureID,
            kind: .quickDictation,
            source: .watchRemoteIPhone,
            terminalState: .completed,
            resolvedTitle: "Remote Note",
            durationSeconds: 18,
            wordCount: 5,
            transcriptPreview: "captured on iphone",
            updatedAt: Date(timeIntervalSince1970: 1_050)
        )
        _ = WatchCaptureReducer.reduce(&record, .resultReceived(summary))
        XCTAssertEqual(record.state, .completed)
        XCTAssertEqual(record.manifest.durationSeconds, 18)
        XCTAssertEqual(record.manifest.title, "Remote Note")
    }

    func testRemoteCaptureRejectionAndCancelAndRelaunch() {
        let captureID = UUID()
        let manifest = WatchCaptureManifest(
            captureID: captureID,
            kind: .meeting,
            captureDevice: .pairedIPhoneMicrophone,
            startedAt: Date(timeIntervalSince1970: 1_000),
            source: .watchRemoteIPhone
        )

        // Start rejected → failed with reason.
        var rejected = WatchCaptureRecord(manifest: manifest)
        rejected.state = .queued
        _ = WatchCaptureReducer.reduce(&rejected, .remoteCommandAck(WatchRemoteCommandAck(
            commandID: UUID(),
            captureID: captureID,
            action: .startRecording,
            accepted: false,
            reason: .phoneBusy
        )))
        XCTAssertEqual(rejected.state, .failed)
        XCTAssertEqual(rejected.failureReason, WatchRemoteCommandAck.Reason.phoneBusy.rawValue)

        // Unacked remote start fails on relaunch; active remote recording stays alive on relaunch.
        var unacked = WatchCaptureRecord(manifest: manifest)
        unacked.state = .queued
        _ = WatchCaptureReducer.reduce(&unacked, .relaunch(now: Date()))
        XCTAssertEqual(unacked.state, .failed)
        XCTAssertEqual(unacked.failureReason, "interrupted")

        var active = WatchCaptureRecord(manifest: manifest)
        active.state = .recording
        let activeRelaunch = WatchCaptureReducer.reduce(&active, .relaunch(now: Date()))
        XCTAssertTrue(activeRelaunch.isEmpty)
        XCTAssertEqual(active.state, .recording)

        // Accepted cancel transitions to failed with "cancelled".
        _ = WatchCaptureReducer.reduce(&active, .remoteCommandAck(WatchRemoteCommandAck(
            commandID: UUID(),
            captureID: captureID,
            action: .cancelRecording,
            accepted: true,
            reason: .cancelled
        )))
        XCTAssertEqual(active.state, .failed)
        XCTAssertEqual(active.failureReason, "cancelled")
    }

    func testFailedRecordUpgradesToCompletedOnRetrySummary() {
        var record = makeRecord()
        finalizeTwoSegments(&record)
        _ = WatchCaptureReducer.reduce(
            &record,
            .recordingFinished(expectedSegmentCount: 2, endedAt: Date(), durationSeconds: 61)
        )
        _ = WatchCaptureReducer.reduce(&record, .receipt(WatchTransferReceipt(
            subject: .importComplete(captureID: record.id),
            verdict: .accepted,
            reason: .verified
        )))
        let failedSummary = WatchResultSummary(
            captureID: record.id,
            kind: .quickDictation,
            source: .watch,
            terminalState: .failed,
            resolvedTitle: "Quick Dictation",
            durationSeconds: 61,
            wordCount: 0,
            failureReason: "engineBusy",
            updatedAt: Date(timeIntervalSince1970: 1_500)
        )
        _ = WatchCaptureReducer.reduce(&record, .resultReceived(failedSummary))
        XCTAssertEqual(record.state, .failed)
        XCTAssertEqual(record.failureReason, "engineBusy")

        let retriedSummary = WatchResultSummary(
            captureID: record.id,
            kind: .quickDictation,
            source: .watch,
            terminalState: .completed,
            resolvedTitle: "Quick Dictation",
            durationSeconds: 61,
            wordCount: 12,
            transcriptPreview: "retried transcript",
            updatedAt: Date(timeIntervalSince1970: 2_000)
        )
        let effects = WatchCaptureReducer.reduce(&record, .resultReceived(retriedSummary))
        XCTAssertEqual(effects, [.persist])
        XCTAssertEqual(record.state, .completed)
        XCTAssertNil(record.failureReason)
        XCTAssertEqual(record.result, retriedSummary)
    }

    func testRecordingFinishedAttachesOnWatchTranscriptAndProvidesInstantPreview() {
        var record = makeRecord()
        let effects = WatchCaptureReducer.reduce(
            &record,
            .recordingFinished(
                expectedSegmentCount: 0,
                endedAt: Date(),
                durationSeconds: 7,
                onWatchTranscript: "  Buy oat milk on the way home  ",
                onWatchEngineIdentifier: "tinyasr-watch"
            )
        )

        XCTAssertEqual(record.state, .queued)
        XCTAssertTrue(record.manifest.isFinal)
        XCTAssertTrue(record.manifest.isTextOnlyOnWatchCapture)
        XCTAssertEqual(record.manifest.onWatchTranscript, "Buy oat milk on the way home")
        XCTAssertEqual(record.manifest.onWatchEngineIdentifier, "tinyasr-watch")
        XCTAssertEqual(record.displayTranscriptPreview, "Buy oat milk on the way home")
        XCTAssertTrue(record.allSegmentsAccepted)
        XCTAssertEqual(effects, [.persist, .sendManifest(captureID: record.id)])

        // Authoritative iPhone summary takes precedence over local preview once completed.
        let cleaned = WatchResultSummary(
            captureID: record.id,
            kind: .quickDictation,
            source: .watch,
            terminalState: .completed,
            resolvedTitle: "Quick Dictation",
            durationSeconds: 7,
            wordCount: 7,
            transcriptPreview: "Buy oat milk on the way home."
        )
        _ = WatchCaptureReducer.reduce(&record, .resultReceived(cleaned))
        XCTAssertEqual(record.displayTranscriptPreview, "Buy oat milk on the way home.")
    }

    func testRecordingFinishedNormalizesWhitespaceOnlyOnWatchTranscriptToNil() {
        var record = makeRecord()
        _ = WatchCaptureReducer.reduce(
            &record,
            .recordingFinished(
                expectedSegmentCount: 0,
                endedAt: Date(),
                durationSeconds: 1,
                onWatchTranscript: "  \n\t ",
                onWatchEngineIdentifier: "tinyasr-watch"
            )
        )

        XCTAssertNil(record.manifest.onWatchTranscript)
        XCTAssertFalse(record.manifest.isTextOnlyOnWatchCapture)
        XCTAssertFalse(record.allSegmentsAccepted)
        XCTAssertEqual(record.displayTranscriptPreview, "")
    }

    func testRejectedImportCompleteRetryLaterResendsManifestUpToBoundAndResetsOnRelaunch() {
        var record = makeRecord()
        finalizeTwoSegments(&record)
        _ = WatchCaptureReducer.reduce(
            &record,
            .recordingFinished(expectedSegmentCount: 2, endedAt: Date(), durationSeconds: 30)
        )

        let retryReceipt = WatchTransferReceipt(
            subject: .importComplete(captureID: record.id),
            verdict: .rejected,
            reason: .retryLater
        )
        for attempt in 1...WatchCaptureReducer.maxManifestRetries {
            let effects = WatchCaptureReducer.reduce(&record, .receipt(retryReceipt))
            XCTAssertEqual(record.manifestRetryCount, attempt)
            XCTAssertEqual(effects, [.persist, .sendManifest(captureID: record.id)])
            XCTAssertFalse(record.importReceiptReceived)
        }

        // Beyond maxManifestRetries, stops retrying to avoid infinite loops.
        let exhausted = WatchCaptureReducer.reduce(&record, .receipt(retryReceipt))
        XCTAssertTrue(exhausted.isEmpty)
        XCTAssertEqual(record.manifestRetryCount, WatchCaptureReducer.maxManifestRetries)

        // Non-retryable rejection (e.g. unsupportedSchema) never triggers resend.
        _ = WatchCaptureReducer.reduce(&record, .relaunch(now: Date()))
        XCTAssertEqual(record.manifestRetryCount, 0)
        let unsupported = WatchCaptureReducer.reduce(&record, .receipt(WatchTransferReceipt(
            subject: .importComplete(captureID: record.id),
            verdict: .rejected,
            reason: .unsupportedSchema
        )))
        XCTAssertTrue(unsupported.isEmpty)
    }
}
