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

    func testZeroExpectedSegmentManifestNeverCompletesStagingOrDeletesAudio() {
        var job = makeJob()
        let effects = WatchImportReducer.reduce(&job, .manifestReceived(TestFixtures.manifest(
            captureID: job.captureID,
            isFinal: true,
            expectedSegments: 0
        )))

        XCTAssertEqual(job.state, .receiving)
        XCTAssertFalse(job.allExpectedSegmentsVerified)
        XCTAssertTrue(job.missingSegmentIndices.isEmpty)
        XCTAssertFalse(effects.contains { effect in
            if case .sendReceipt(let receipt) = effect, case .importComplete = receipt.subject {
                return true
            }
            return false
        })
    }

    func testNonContiguousSegmentsAreNotConsideredAllVerified() {
        var job = makeJob()
        _ = WatchImportReducer.reduce(&job, .manifestReceived(TestFixtures.manifest(
            captureID: job.captureID,
            isFinal: true,
            expectedSegments: 2
        )))
        let seg0 = TestFixtures.segmentData(index: 0)
        let seg2 = TestFixtures.segmentData(index: 2)
        _ = WatchImportReducer.reduce(&job, .segmentStaged(
            descriptor: TestFixtures.descriptor(captureID: job.captureID, index: 0, data: seg0),
            verification: .verified
        ))
        _ = WatchImportReducer.reduce(&job, .segmentStaged(
            descriptor: TestFixtures.descriptor(captureID: job.captureID, index: 2, data: seg2),
            verification: .verified
        ))

        XCTAssertEqual(job.missingSegmentIndices, [1])
        XCTAssertFalse(job.allExpectedSegmentsVerified)
        XCTAssertEqual(job.state, .receiving)
    }

    func testRetryTranscriptionRequeuesFailedJobWithStagedSegments() {
        var job = makeJob()
        _ = WatchImportReducer.reduce(&job, .manifestReceived(TestFixtures.manifest(
            captureID: job.captureID,
            isFinal: true,
            expectedSegments: 1
        )))
        _ = stageAllSegments(&job, count: 1)
        _ = WatchImportReducer.reduce(&job, .transcriptionQueued)
        _ = WatchImportReducer.reduce(&job, .transcriptionStarted)
        _ = WatchImportReducer.reduce(&job, .failed(reason: "modelUnavailable"))
        XCTAssertEqual(job.state, .failed)
        XCTAssertNotNil(job.failureReason)
        XCTAssertNotNil(job.result)

        let retryEffects = WatchImportReducer.reduce(&job, .retryTranscription)
        XCTAssertEqual(retryEffects, [.persist])
        XCTAssertEqual(job.state, .queued)
        XCTAssertNil(job.failureReason)
        XCTAssertNil(job.result)

        // Retrying a non-failed job is a no-op.
        XCTAssertTrue(WatchImportReducer.reduce(&job, .retryTranscription).isEmpty)
    }

    func testRetryTranscriptionIgnoredWhenSegmentsNotStaged() {
        var job = makeJob()
        _ = WatchImportReducer.reduce(&job, .failed(reason: "corrupted"))
        XCTAssertEqual(job.state, .failed)

        let retryEffects = WatchImportReducer.reduce(&job, .retryTranscription)
        XCTAssertTrue(retryEffects.isEmpty)
        XCTAssertEqual(job.state, .failed)
    }

    func testDuplicateFinalManifestOnCompletedJobReemitsImportReceiptAndResult() {
        var job = makeJob()
        let finalManifest = TestFixtures.manifest(
            captureID: job.captureID,
            isFinal: true,
            expectedSegments: 1
        )
        _ = WatchImportReducer.reduce(&job, .manifestReceived(finalManifest))
        _ = stageAllSegments(&job, count: 1)
        _ = WatchImportReducer.reduce(&job, .transcriptionQueued)
        _ = WatchImportReducer.reduce(&job, .transcriptionStarted)
        let summary = TestFixtures.summary(captureID: job.captureID)
        _ = WatchImportReducer.reduce(&job, .transcriptionFinished(summary))
        let snapshotBefore = job

        // Lost-receipt convergence: final manifest re-emits importComplete + summary without mutating job.
        let effects = WatchImportReducer.reduce(&job, .manifestReceived(finalManifest))
        XCTAssertEqual(job, snapshotBefore)
        XCTAssertFalse(effects.contains(.persist))
        XCTAssertTrue(effects.contains { effect in
            guard case .sendReceipt(let receipt) = effect else { return false }
            if case .importComplete(let id) = receipt.subject {
                return id == job.captureID && receipt.verdict == .accepted && receipt.reason == .duplicateAccepted
            }
            return false
        })
        XCTAssertTrue(effects.contains(.publishResult(summary)))

        // Interim late manifest on a completed job is ignored.
        let interim = WatchImportReducer.reduce(&job, .manifestReceived(TestFixtures.manifest(
            captureID: job.captureID,
            isFinal: false
        )))
        XCTAssertTrue(interim.isEmpty)
    }

    func testDuplicateFinalManifestWhileTranscribingReemitsImportReceiptAndStatus() {
        var job = makeJob()
        let finalManifest = TestFixtures.manifest(
            captureID: job.captureID,
            isFinal: true,
            expectedSegments: 1
        )
        _ = WatchImportReducer.reduce(&job, .manifestReceived(finalManifest))
        _ = stageAllSegments(&job, count: 1)
        _ = WatchImportReducer.reduce(&job, .transcriptionQueued)
        _ = WatchImportReducer.reduce(&job, .transcriptionStarted)
        let snapshotBefore = job

        let effects = WatchImportReducer.reduce(&job, .manifestReceived(finalManifest))
        XCTAssertEqual(job, snapshotBefore)
        XCTAssertFalse(effects.contains(.persist))
        XCTAssertTrue(effects.contains { effect in
            guard case .sendReceipt(let receipt) = effect else { return false }
            if case .importComplete(let id) = receipt.subject {
                return id == job.captureID && receipt.verdict == .accepted
            }
            return false
        })
        XCTAssertTrue(effects.contains { effect in
            guard case .sendStatus(let status) = effect else { return false }
            return status.phase == .transcribing
        })
    }

    func testTextOnlyOnWatchTranscriptStagesImmediatelyWithoutSegments() {
        var job = makeJob()
        let manifest = WatchCaptureManifest(
            captureID: job.captureID,
            kind: .quickDictation,
            startedAt: Date(timeIntervalSince1970: 1_000),
            endedAt: Date(timeIntervalSince1970: 1_006),
            durationSeconds: 6,
            source: .watch,
            expectedFinalSegmentCount: 0,
            isFinal: true,
            onWatchTranscript: "Schedule dentist appointment",
            onWatchEngineIdentifier: "tinyasr-watch"
        )

        let effects = WatchImportReducer.reduce(&job, .manifestReceived(manifest))
        XCTAssertEqual(job.state, .staged)
        XCTAssertTrue(job.isTextOnlyOnWatchCapture)
        XCTAssertTrue(job.allExpectedSegmentsVerified)
        XCTAssertTrue(effects.contains { effect in
            guard case .sendReceipt(let receipt) = effect else { return false }
            if case .importComplete(let id) = receipt.subject {
                return id == job.captureID && receipt.verdict == .accepted && receipt.reason == .verified
            }
            return false
        })
    }

    func testZeroExpectedSegmentManifestWithWhitespaceTranscriptStillNeverStages() {
        var job = makeJob()
        let manifest = WatchCaptureManifest(
            captureID: job.captureID,
            kind: .quickDictation,
            startedAt: Date(timeIntervalSince1970: 1_000),
            endedAt: Date(timeIntervalSince1970: 1_002),
            durationSeconds: 2,
            source: .watch,
            expectedFinalSegmentCount: 0,
            isFinal: true,
            onWatchTranscript: "   \n  "
        )

        let effects = WatchImportReducer.reduce(&job, .manifestReceived(manifest))
        XCTAssertEqual(job.state, .receiving)
        XCTAssertFalse(job.isTextOnlyOnWatchCapture)
        XCTAssertFalse(job.allExpectedSegmentsVerified)
        XCTAssertFalse(effects.contains { effect in
            if case .sendReceipt(let receipt) = effect, case .importComplete = receipt.subject {
                return true
            }
            return false
        })
    }

    func testHybridAudioAndOnWatchTranscriptStillWaitsForAllSegmentsBeforeStaging() {
        var job = makeJob()
        let manifest = WatchCaptureManifest(
            captureID: job.captureID,
            kind: .quickDictation,
            startedAt: Date(timeIntervalSince1970: 1_000),
            endedAt: Date(timeIntervalSince1970: 1_012),
            durationSeconds: 12,
            source: .watch,
            expectedFinalSegmentCount: 1,
            isFinal: true,
            onWatchTranscript: "Preliminary on-watch text",
            onWatchEngineIdentifier: "tinyasr-watch"
        )

        _ = WatchImportReducer.reduce(&job, .manifestReceived(manifest))
        XCTAssertEqual(job.state, .receiving)
        XCTAssertFalse(job.allExpectedSegmentsVerified)
        XCTAssertEqual(job.missingSegmentIndices, [0])

        let stageEffects = stageAllSegments(&job, count: 1)
        XCTAssertEqual(job.state, .staged)
        XCTAssertTrue(job.allExpectedSegmentsVerified)
        XCTAssertTrue(stageEffects.contains { effect in
            guard case .sendReceipt(let receipt) = effect else { return false }
            if case .importComplete(let id) = receipt.subject {
                return id == job.captureID && receipt.verdict == .accepted
            }
            return false
        })
    }
}
