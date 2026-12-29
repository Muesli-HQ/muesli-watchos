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

    func testRecordingLifecycleQueuesFinalManifestAndSegments() {
        var record = makeRecord()
        finalizeTwoSegments(&record)
        XCTAssertEqual(record.state, .recording)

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
            2
        )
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
    }
}
