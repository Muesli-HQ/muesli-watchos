import Foundation
import XCTest
@testable import WatchShared

/// Integration tests across both sessions over the in-memory hub. These
/// model the acceptance-critical flows: phone-absent capture, ordered
/// delivery after reconnect, lost-receipt retransfer dedupe, and
/// missing-segment repair.
final class WatchTransferFlowTests: XCTestCase {
    private struct Rig {
        let hub = MockWatchTransportHub()
        let segments = Box<[UUID: [Int: Data]]>([:])
        let deletedAudio = Box<[UUID]>([])
        let watchRecords = Box<[UUID: WatchCaptureRecord]>([:])
        let jobs = Box<[UUID: WatchImportJob]>([:])
        let stagedFiles = Box<[String: Data]>([:])
        let results = Box<[WatchResultSummary]>([])
        let stagedCaptureIDs = Box<[UUID]>([])
        let availability = Box<[WatchPhoneAvailability]>([])
        let watch: WatchTransferSession
        let phone: WatchImportSession

        init() {
            let segments = segments
            let deletedAudio = deletedAudio
            let watchRecords = watchRecords
            let jobs = jobs
            let stagedFiles = stagedFiles
            let results = results
            let stagedCaptureIDs = stagedCaptureIDs
            let availability = availability

            watch = WatchTransferSession(
                sink: hub.makeWatchSink(),
                segmentDataProvider: { captureID, index in
                    segments.value[captureID]?[index]
                },
                persist: { newRecords in watchRecords.mutate { $0 = newRecords } },
                audioDeletion: { captureID in deletedAudio.mutate { $0.append(captureID) } },
                availability: { value in availability.mutate { $0.append(value) } }
            )
            phone = WatchImportSession(
                sink: hub.makePhoneSink(),
                stageFile: { captureID, index, data in
                    stagedFiles.mutate { $0["\(captureID.uuidString)-\(index)"] = data }
                    return true
                },
                persist: { newJobs in jobs.mutate { $0 = newJobs } },
                onResult: { summary in results.mutate { $0.append(summary) } },
                onStaged: { captureID in stagedCaptureIDs.mutate { $0.append(captureID) } }
            )
            hub.watchReceiver = watch
            hub.phoneReceiver = phone
        }

        func recordTwoSegmentQuickNote() -> WatchCaptureRecord {
            let record = watch.startCapture(kind: .quickDictation)
            var data: [Int: Data] = [:]
            for index in 0..<2 {
                let bytes = TestFixtures.segmentData(index: index)
                data[index] = bytes
                watch.apply(
                    .segmentFinalized(TestFixtures.descriptor(
                        captureID: record.id,
                        index: index,
                        data: bytes,
                        isFinal: index == 1
                    )),
                    captureID: record.id
                )
            }
            segments.mutate { $0[record.id] = data }
            watch.apply(
                .recordingFinished(
                    expectedSegmentCount: 2,
                    endedAt: Date(),
                    durationSeconds: 61
                ),
                captureID: record.id
            )
            return record
        }
    }

    func testPhoneAbsentCaptureTransfersAfterReconnect() {
        let rig = Rig()
        rig.hub.isConnected = false

        let record = rig.recordTwoSegmentQuickNote()

        // While the phone is absent everything queues durably; nothing is lost.
        XCTAssertFalse(rig.hub.pendingWatchToPhone.isEmpty)
        XCTAssertEqual(rig.jobs.value.count, 0)
        XCTAssertTrue(rig.deletedAudio.value.isEmpty)

        rig.hub.isConnected = true
        rig.hub.deliverPending()

        // Phone staged every byte it was sent.
        XCTAssertEqual(rig.stagedFiles.value.count, 2)
        XCTAssertEqual(rig.jobs.value[record.id]?.state, .staged)

        // The durable import receipt round-tripped: audio deletion happened
        // exactly once, only after staging + verification.
        XCTAssertEqual(rig.deletedAudio.value, [record.id])
        XCTAssertEqual(rig.watchRecords.value[record.id]?.state, .imported)
    }

    func testTerminalResultRoundTripsToWatchHistory() {
        let rig = Rig()
        let record = rig.recordTwoSegmentQuickNote()
        rig.hub.deliverPending()
        XCTAssertEqual(rig.jobs.value[record.id]?.state, .staged)

        rig.phone.markTranscriptionQueued(captureID: record.id)
        rig.phone.markTranscriptionStarted(captureID: record.id)
        rig.hub.deliverPending()
        XCTAssertEqual(rig.watchRecords.value[record.id]?.state, .transcribing)

        rig.phone.finishTranscription(TestFixtures.summary(captureID: record.id))
        rig.hub.deliverPending()

        XCTAssertEqual(rig.watchRecords.value[record.id]?.state, .completed)
        XCTAssertEqual(
            rig.watchRecords.value[record.id]?.result?.transcriptPreview,
            "hello world"
        )
        XCTAssertEqual(rig.results.value.first?.captureID, record.id)
    }

    func testLostReceiptRetransferDedupesOnPhone() {
        let rig = Rig()
        rig.hub.isConnected = false
        let record = rig.recordTwoSegmentQuickNote()

        // Deliver files and manifest to the phone only; receipts stay
        // queued and are then dropped — the receipts are lost.
        rig.hub.deliverPendingWatchToPhone()
        rig.hub.dropPendingPhoneToWatch()
        XCTAssertEqual(rig.jobs.value[record.id]?.state, .staged)
        XCTAssertTrue(rig.deletedAudio.value.isEmpty, "no receipt → no deletion")

        // Watch relaunch resends everything unacknowledged (all of it).
        rig.watch.reconcileAfterRelaunch()
        rig.hub.isConnected = true
        rig.hub.deliverPending()

        // The phone deduped: still one staged copy per index, job intact,
        // receipts eventually accepted the duplicates.
        XCTAssertEqual(rig.jobs.value[record.id]?.verifiedSegments.count, 2)
        XCTAssertEqual(rig.stagedFiles.value.count, 2)
        XCTAssertEqual(rig.jobs.value[record.id]?.state, .staged)
        XCTAssertEqual(rig.deletedAudio.value, [record.id])
    }

    func testMissingSegmentRepairFlow() {
        let rig = Rig()
        rig.hub.isConnected = false

        // Record a two-segment note but "lose" segment 1 from the watch
        // store before delivery: the provider returns nil for it, so only
        // segment 0 goes out.
        let record = rig.watch.startCapture(kind: .meeting)
        let bytes0 = TestFixtures.segmentData(index: 0)
        rig.segments.mutate { $0[record.id] = [0: bytes0] }
        rig.watch.apply(
            .segmentFinalized(TestFixtures.descriptor(
                captureID: record.id,
                index: 0,
                data: bytes0
            )),
            captureID: record.id
        )
        // Segment 1 finalized on the watch record but its bytes are gone —
        // the provider has nothing for it.
        let bytes1 = TestFixtures.segmentData(index: 1)
        rig.watch.apply(
            .segmentFinalized(TestFixtures.descriptor(
                captureID: record.id,
                index: 1,
                data: bytes1,
                isFinal: true
            )),
            captureID: record.id
        )
        rig.watch.apply(
            .recordingFinished(expectedSegmentCount: 2, endedAt: Date(), durationSeconds: 601),
            captureID: record.id
        )

        rig.hub.isConnected = true
        rig.hub.deliverPending()

        // Phone sees the final manifest, has 1 of 2, and asks for repair.
        XCTAssertEqual(rig.jobs.value[record.id]?.state, .receiving)
        XCTAssertEqual(rig.jobs.value[record.id]?.missingSegmentIndices, [1])

        // Segment 1's bytes reappear on the watch (e.g. rewritten from the
        // durable store) and the re-request resend is processed.
        rig.segments.mutate { $0[record.id]?[1] = bytes1 }
        rig.hub.dropPendingWatchToPhone()
        rig.hub.dropPendingPhoneToWatch()
        rig.watch.apply(
            .segmentReRequest(WatchSegmentReRequest(captureID: record.id, indices: [1])),
            captureID: record.id
        )
        rig.hub.deliverPending()

        XCTAssertEqual(rig.jobs.value[record.id]?.state, .staged)
        XCTAssertEqual(rig.jobs.value[record.id]?.verifiedSegments.count, 2)
        XCTAssertEqual(rig.deletedAudio.value, [record.id])
    }

    func testDuplicateDeliveryAcrossTheWireIsAbsorbed() {
        let rig = Rig()
        rig.hub.isConnected = false
        let record = rig.recordTwoSegmentQuickNote()

        rig.hub.isConnected = true
        rig.hub.deliverPendingDuplicatingFirst()

        XCTAssertEqual(rig.jobs.value[record.id]?.verifiedSegments.count, 2)
        XCTAssertEqual(rig.jobs.value[record.id]?.state, .staged)
        XCTAssertEqual(rig.deletedAudio.value, [record.id])
        XCTAssertEqual(rig.watchRecords.value[record.id]?.state, .imported)
    }

    func testReorderedDeliveryConverges() {
        let rig = Rig()
        rig.hub.isConnected = false
        let record = rig.recordTwoSegmentQuickNote()

        rig.hub.isConnected = true
        rig.hub.deliverPendingReordered()

        XCTAssertEqual(rig.jobs.value[record.id]?.state, .staged)
        XCTAssertEqual(rig.deletedAudio.value, [record.id])
    }

    func testAvailabilityContextReachesWatch() {
        let rig = Rig()
        let availability = WatchPhoneAvailability(
            isReachable: true,
            microphoneReadiness: .ready
        )
        rig.phone.publishAvailability(availability)

        XCTAssertEqual(rig.hub.latestPhoneContext?.type, .phoneAvailability)
        XCTAssertEqual(rig.availability.value.last, availability)
    }
}
