import Foundation
import XCTest
@testable import WatchShared

final class WatchImportReducerTests: XCTestCase {
    private func makeJob() -> WatchImportJob {
        WatchImportJob(captureID: UUID())
    }

    private func stageAllSegments(
        _ job: inout WatchImportJob,
        count: Int
    ) -> [WatchImportEffect] {
        var effects: [WatchImportEffect] = []
        for index in 0..<count {
            let data = TestFixtures.segmentData(index: index)
            effects.append(contentsOf: WatchImportReducer.reduce(
                &job,
                .segmentStaged(
                    descriptor: TestFixtures.descriptor(
                        captureID: job.captureID,
                        index: index,
                        data: data
                    ),
                    verification: .verified
                )
            ))
        }
        return effects
    }

    func testCompletionRequiresFinalManifestAndAllSegments() {
        var job = makeJob()
        _ = WatchImportReducer.reduce(&job, .manifestReceived(TestFixtures.manifest(
            captureID: job.captureID,
            isFinal: true,
            expectedSegments: 2
        )))
        XCTAssertEqual(job.state, .receiving)

        let effects = stageAllSegments(&job, count: 2)

        XCTAssertEqual(job.state, .staged)

        let importReceipts = effects.compactMap { effect -> WatchTransferReceipt? in
            guard case .sendReceipt(let receipt) = effect else { return nil }
            if case .importComplete = receipt.subject { return receipt }
            return nil
        }
        XCTAssertEqual(importReceipts.count, 1)
        XCTAssertEqual(importReceipts.first?.verdict, .accepted)

        let statuses = effects.compactMap { effect -> WatchCaptureStatusUpdate? in
            guard case .sendStatus(let update) = effect else { return nil }
            return update
        }
        XCTAssertTrue(statuses.contains { $0.phase == .imported })
    }

    func testNeverTranscribesBeforeAllExpectedSegmentsPresent() {
        var job = makeJob()
        _ = WatchImportReducer.reduce(&job, .manifestReceived(TestFixtures.manifest(
            captureID: job.captureID,
            isFinal: true,
            expectedSegments: 3
        )))
        _ = stageAllSegments(&job, count: 2)

        XCTAssertEqual(job.state, .receiving)
        XCTAssertEqual(job.missingSegmentIndices, [2])
        XCTAssertFalse(job.allExpectedSegmentsVerified)
    }

    func testDuplicateDeliveryDedupesAndReacknowledges() {
        var job = makeJob()
        let data = TestFixtures.segmentData(index: 0)
        let descriptor = TestFixtures.descriptor(captureID: job.captureID, index: 0, data: data)

        _ = WatchImportReducer.reduce(&job, .segmentStaged(
            descriptor: descriptor,
            verification: .verified
        ))
        let effects = WatchImportReducer.reduce(&job, .segmentStaged(
            descriptor: descriptor,
            verification: .verified
        ))

        XCTAssertEqual(job.verifiedSegments.count, 1)
        let receipts = effects.compactMap { effect -> WatchTransferReceipt? in
            guard case .sendReceipt(let receipt) = effect else { return nil }
            return receipt
        }
        XCTAssertEqual(receipts.first?.reason, .duplicateAccepted)
        XCTAssertEqual(receipts.first?.verdict, .accepted)
    }

    func testIntegrityMismatchIsRejectedNotStaged() {
        var job = makeJob()
        let descriptor = TestFixtures.descriptor(
            captureID: job.captureID,
            index: 0,
            data: TestFixtures.segmentData(index: 0)
        )
        let effects = WatchImportReducer.reduce(&job, .segmentStaged(
            descriptor: descriptor,
            verification: .integrityMismatch
        ))

        XCTAssertTrue(job.verifiedSegments.isEmpty)
        let receipts = effects.compactMap { effect -> WatchTransferReceipt? in
            guard case .sendReceipt(let receipt) = effect else { return nil }
            return receipt
        }
        XCTAssertEqual(receipts.first?.verdict, .rejected)
        XCTAssertEqual(receipts.first?.reason, .integrityMismatch)
    }

    func testFinalManifestWithMissingSegmentsTriggersRepairOnce() {
        var job = makeJob()
        let effects = WatchImportReducer.reduce(&job, .manifestReceived(TestFixtures.manifest(
            captureID: job.captureID,
            isFinal: true,
            expectedSegments: 2
        )))
        _ = stageAllSegments(&job, count: 1)

        let reRequests = effects.compactMap { effect -> WatchSegmentReRequest? in
            guard case .sendSegmentReRequest(let request) = effect else { return nil }
            return request
        }
        XCTAssertEqual(reRequests.count, 1)
        XCTAssertEqual(reRequests.first?.indices, [0, 1])
    }

    func testInterimManifestDoesNotTriggerRepair() {
        var job = makeJob()
        let effects = WatchImportReducer.reduce(&job, .manifestReceived(TestFixtures.manifest(
            captureID: job.captureID,
            isFinal: false
        )))
        XCTAssertFalse(effects.contains { effect in
            if case .sendSegmentReRequest = effect { return true }
            return false
        })
    }

    func testUnsupportedSchemaManifestIsRejected() {
        var job = makeJob()
        let effects = WatchImportReducer.reduce(&job, .manifestReceived(TestFixtures.manifest(
            captureID: job.captureID,
            schemaVersion: WatchSchema.current + 1
        )))

        let receipts = effects.compactMap { effect -> WatchTransferReceipt? in
            guard case .sendReceipt(let receipt) = effect else { return nil }
            return receipt
        }
        XCTAssertEqual(receipts.first?.verdict, .rejected)
        XCTAssertEqual(receipts.first?.reason, .unsupportedSchema)
    }

    func testTerminalJobsIgnoreLateEvents() {
        var job = makeJob()
        _ = WatchImportReducer.reduce(&job, .manifestReceived(TestFixtures.manifest(
            captureID: job.captureID,
            isFinal: true,
            expectedSegments: 1
        )))
        _ = stageAllSegments(&job, count: 1)
        _ = WatchImportReducer.reduce(&job, .transcriptionQueued)
        _ = WatchImportReducer.reduce(&job, .transcriptionStarted)
        _ = WatchImportReducer.reduce(&job, .transcriptionFinished(TestFixtures.summary(
            captureID: job.captureID
        )))
        XCTAssertEqual(job.state, .completed)

        // A late duplicate segment from a lost-receipt retransfer must not
        // reopen the job.
        let late = WatchImportReducer.reduce(&job, .segmentStaged(
            descriptor: TestFixtures.descriptor(
                captureID: job.captureID,
                index: 0,
                data: TestFixtures.segmentData(index: 0)
            ),
            verification: .verified
        ))
        XCTAssertTrue(late.isEmpty)
        XCTAssertEqual(job.state, .completed)
    }

    func testTranscriptionLifecyclePublishesTerminalResult() {
        var job = makeJob()
        _ = WatchImportReducer.reduce(&job, .manifestReceived(TestFixtures.manifest(
            captureID: job.captureID,
            isFinal: true,
            expectedSegments: 1
        )))
        _ = stageAllSegments(&job, count: 1)
        _ = WatchImportReducer.reduce(&job, .transcriptionQueued)
        let started = WatchImportReducer.reduce(&job, .transcriptionStarted)
        XCTAssertEqual(job.state, .transcribing)
        XCTAssertTrue(started.contains { effect in
            guard case .sendStatus(let update) = effect else { return false }
            return update.phase == .transcribing
        })

        let summary = TestFixtures.summary(captureID: job.captureID)
        let finished = WatchImportReducer.reduce(&job, .transcriptionFinished(summary))
        XCTAssertEqual(job.state, .completed)
        XCTAssertTrue(finished.contains(.publishResult(summary)))
    }

    func testFailurePublishesFailedResultSummary() {
        var job = makeJob()
        let effects = WatchImportReducer.reduce(&job, .failed(reason: "engineFailure"))
        XCTAssertEqual(job.state, .failed)

        let results = effects.compactMap { effect -> WatchResultSummary? in
            guard case .publishResult(let summary) = effect else { return nil }
            return summary
        }
        XCTAssertEqual(results.first?.terminalState, .failed)
        XCTAssertEqual(results.first?.failureReason, "engineFailure")
    }
}
