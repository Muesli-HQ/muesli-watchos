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
        let remoteAcks = Box<[WatchRemoteCommandAck]>([])
        let watch: WatchTransferSession
        let phone: WatchImportSession

        init(
            onRemoteCommand: (@Sendable (WatchRemoteCommand) -> WatchRemoteCommandAck)? = nil,
            onRemoteCommandAsync: (@Sendable (WatchRemoteCommand) async -> WatchRemoteCommandAck)? = nil
        ) {
            let segments = segments
            let deletedAudio = deletedAudio
            let watchRecords = watchRecords
            let jobs = jobs
            let stagedFiles = stagedFiles
            let results = results
            let stagedCaptureIDs = stagedCaptureIDs
            let availability = availability
            let remoteAcks = remoteAcks

            watch = WatchTransferSession(
                sink: hub.makeWatchSink(),
                segmentDataProvider: { captureID, index in
                    segments.value[captureID]?[index]
                },
                persist: { newRecords in watchRecords.mutate { $0 = newRecords } },
                audioDeletion: { captureID in deletedAudio.mutate { $0.append(captureID) } },
                availability: { value in availability.mutate { $0.append(value) } },
                remoteCommandAck: { ack in remoteAcks.mutate { $0.append(ack) } }
            )
            phone = WatchImportSession(
                sink: hub.makePhoneSink(),
                stageFile: { captureID, index, data in
                    stagedFiles.mutate { $0["\(captureID.uuidString)-\(index)"] = data }
                    return true
                },
                persist: { newJobs in jobs.mutate { $0 = newJobs } },
                onResult: { summary in results.mutate { $0.append(summary) } },
                onStaged: { captureID in stagedCaptureIDs.mutate { $0.append(captureID) } },
                onRemoteCommand: onRemoteCommand,
                onRemoteCommandAsync: onRemoteCommandAsync
            )
            hub.watchReceiver = watch
            hub.phoneReceiver = phone
        }

        func recordTwoSegmentQuickNote() -> WatchCaptureRecord {
            let record = watch.startCapture(kind: .quickDictation)
            for index in 0..<2 {
                let bytes = TestFixtures.segmentData(index: index)
                segments.mutate { $0[record.id, default: [:]][index] = bytes }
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

    func testRecordingStopEnqueuesEachSegmentExactlyOnce() {
        let rig = Rig()
        rig.hub.isConnected = false

        _ = rig.recordTwoSegmentQuickNote()

        let fileTransfers = rig.hub.pendingWatchToPhone.filter { item in
            if case .file = item { return true }
            return false
        }
        let manifestEnvelopes = rig.hub.pendingWatchToPhone.filter { item in
            if case .envelope(let env) = item, env.type == .manifest { return true }
            return false
        }
        XCTAssertEqual(fileTransfers.count, 2, "must not double-send segments on stop")
        XCTAssertEqual(manifestEnvelopes.count, 1)
    }

    func testLostReceiptAfterCompletionConvergesOnRelaunch() {
        let rig = Rig()
        rig.hub.isConnected = false
        let record = rig.recordTwoSegmentQuickNote()

        // Phone receives files + manifest, stages, transcribes, and completes —
        // while every phone → watch message is dropped!
        rig.hub.deliverPendingWatchToPhone()
        rig.hub.dropPendingPhoneToWatch()
        rig.phone.markTranscriptionQueued(captureID: record.id)
        rig.phone.markTranscriptionStarted(captureID: record.id)
        rig.phone.finishTranscription(TestFixtures.summary(captureID: record.id))
        rig.hub.dropPendingPhoneToWatch()

        XCTAssertEqual(rig.jobs.value[record.id]?.state, .completed)
        XCTAssertEqual(rig.results.value.count, 1)
        XCTAssertTrue(rig.deletedAudio.value.isEmpty)
        XCTAssertEqual(rig.watchRecords.value[record.id]?.state, .queued)

        // Watch relaunches and re-announces its final manifest.
        rig.watch.reconcileAfterRelaunch()
        rig.hub.isConnected = true
        rig.hub.deliverPending()

        // Watch deletes local audio once and converges to .completed; phone
        // remains .completed and does not double-fire local onResult.
        XCTAssertEqual(rig.deletedAudio.value, [record.id])
        XCTAssertEqual(rig.watchRecords.value[record.id]?.state, .completed)
        XCTAssertEqual(rig.watchRecords.value[record.id]?.result?.transcriptPreview, "hello world")
        XCTAssertEqual(rig.jobs.value[record.id]?.state, .completed)
        XCTAssertEqual(rig.results.value.count, 1)
    }

    func testRetryFailedTranscriptionUpdatesWatchToCompleted() {
        let rig = Rig()
        let record = rig.recordTwoSegmentQuickNote()
        rig.hub.deliverPending()
        XCTAssertEqual(rig.jobs.value[record.id]?.state, .staged)

        rig.phone.markTranscriptionQueued(captureID: record.id)
        rig.phone.markTranscriptionStarted(captureID: record.id)
        rig.phone.fail(captureID: record.id, reason: "modelUnavailable")
        rig.hub.deliverPending()
        XCTAssertEqual(rig.jobs.value[record.id]?.state, .failed)
        XCTAssertEqual(rig.watchRecords.value[record.id]?.state, .failed)

        // Retry on iPhone re-queues and finishes cleanly.
        rig.phone.retryTranscription(captureID: record.id)
        XCTAssertEqual(rig.jobs.value[record.id]?.state, .queued)
        rig.phone.markTranscriptionStarted(captureID: record.id)
        let summary = WatchResultSummary(
            captureID: record.id,
            kind: .quickDictation,
            source: .watch,
            terminalState: .completed,
            resolvedTitle: "Quick Dictation",
            durationSeconds: 61,
            wordCount: 4,
            transcriptPreview: "retry succeeded cleanly",
            updatedAt: Date().addingTimeInterval(60)
        )
        rig.phone.finishTranscription(summary)
        rig.hub.deliverPending()

        XCTAssertEqual(rig.jobs.value[record.id]?.state, .completed)
        XCTAssertEqual(rig.watchRecords.value[record.id]?.state, .completed)
        XCTAssertEqual(
            rig.watchRecords.value[record.id]?.result?.transcriptPreview,
            "retry succeeded cleanly"
        )
    }

    func testRelaunchWithInFlightTransferKeysAvoidsDuplicateEnqueue() {
        let rig = Rig()
        rig.hub.isConnected = false
        let record = rig.recordTwoSegmentQuickNote()
        rig.hub.dropPendingWatchToPhone()

        // Segment 0 is already queued in WCSession.outstandingFileTransfers;
        // only segment 1 (plus final manifest) should be re-enqueued.
        rig.watch.reconcileAfterRelaunch(inFlightTransferKeys: [
            WatchSegmentTransferKey(captureID: record.id, index: 0)
        ])

        let resentIndices = rig.hub.pendingWatchToPhone.compactMap { item -> Int? in
            guard case .file(let routed) = item else { return nil }
            return WatchSegmentTransferKey(envelope: routed.envelope)?.index
        }
        XCTAssertEqual(resentIndices, [1])
    }

    func testRemoteCaptureStartStopDedupeAndResultFlow() {
        let handledCount = Box<Int>(0)
        let rig = Rig(onRemoteCommand: { command in
            handledCount.mutate { $0 += 1 }
            switch command.action {
            case .startRecording:
                return WatchRemoteCommandAck(
                    commandID: command.commandID,
                    captureID: command.captureID,
                    action: command.action,
                    accepted: true,
                    reason: .started,
                    availability: WatchPhoneAvailability(
                        isReachable: true,
                        microphoneReadiness: .recorderBusy,
                        activeCaptureID: command.captureID
                    )
                )
            case .stopRecording:
                return WatchRemoteCommandAck(
                    commandID: command.commandID,
                    captureID: command.captureID,
                    action: command.action,
                    accepted: true,
                    reason: .stopped,
                    availability: WatchPhoneAvailability(
                        isReachable: true,
                        microphoneReadiness: .ready,
                        activeCaptureID: nil
                    )
                )
            case .cancelRecording:
                return WatchRemoteCommandAck(
                    commandID: command.commandID,
                    captureID: command.captureID,
                    action: command.action,
                    accepted: true,
                    reason: .cancelled
                )
            }
        })

        let record = rig.watch.startRemoteCapture(kind: .quickDictation, title: "Phone Mic Note")
        XCTAssertEqual(record.manifest.captureDevice, .pairedIPhoneMicrophone)
        XCTAssertEqual(record.manifest.source, .watchRemoteIPhone)
        XCTAssertEqual(record.state, .recording)
        XCTAssertEqual(handledCount.value, 1)
        XCTAssertEqual(rig.availability.value.last?.activeCaptureID, record.id)

        // Duplicate delivery of the exact same commandID dedupes without re-running handler.
        let duplicateCommand = WatchRemoteCommand(
            commandID: rig.remoteAcks.value.first!.commandID,
            captureID: record.id,
            kind: .quickDictation,
            action: .startRecording
        )
        let duplicateAck = rig.phone.handleRemoteCommand(duplicateCommand)
        XCTAssertTrue(duplicateAck.accepted)
        XCTAssertEqual(duplicateAck.reason, .duplicateAccepted)
        XCTAssertEqual(handledCount.value, 1)

        // Stop remote capture and receive terminal result.
        _ = rig.watch.stopRemoteCapture(captureID: record.id)
        XCTAssertEqual(rig.watchRecords.value[record.id]?.state, .imported)
        XCTAssertEqual(handledCount.value, 2)
        XCTAssertNil(rig.availability.value.last?.activeCaptureID)

        let summary = WatchResultSummary(
            captureID: record.id,
            kind: .quickDictation,
            source: .watchRemoteIPhone,
            terminalState: .completed,
            resolvedTitle: "Phone Mic Note",
            durationSeconds: 14,
            wordCount: 3,
            transcriptPreview: "remote capture works"
        )
        rig.phone.publishHistorySync([summary])
        XCTAssertEqual(rig.watchRecords.value[record.id]?.state, .completed)
        XCTAssertEqual(
            rig.watchRecords.value[record.id]?.result?.transcriptPreview,
            "remote capture works"
        )
    }

    func testRemoteCaptureAsyncHandlerDeduplicatesConcurrentDeliveries() async {
        let handledCount = Box<Int>(0)
        let rig = Rig(onRemoteCommandAsync: { command in
            try? await Task.sleep(nanoseconds: 20_000_000)
            handledCount.mutate { $0 += 1 }
            return WatchRemoteCommandAck(
                commandID: command.commandID,
                captureID: command.captureID,
                action: command.action,
                accepted: true,
                reason: .started
            )
        })

        let phone = rig.phone
        let command = WatchRemoteCommand(
            commandID: UUID(),
            captureID: UUID(),
            kind: .meeting,
            action: .startRecording
        )
        async let first = phone.handleRemoteCommand(command)
        async let second = phone.handleRemoteCommand(command)
        let (ack1, ack2) = await (first, second)

        XCTAssertEqual(handledCount.value, 1)
        XCTAssertTrue(ack1.accepted)
        XCTAssertTrue(ack2.accepted)
        XCTAssertTrue(
            [ack1.reason, ack2.reason].contains(.started)
                && [ack1.reason, ack2.reason].contains(.duplicateAccepted)
        )
    }

    func testRemoteCaptureUnreachableStartDoesNotQueueReliableCommand() {
        let handledCount = Box<Int>(0)
        let rig = Rig(onRemoteCommand: { command in
            handledCount.mutate { $0 += 1 }
            return WatchRemoteCommandAck(
                commandID: command.commandID,
                captureID: command.captureID,
                action: command.action,
                accepted: true,
                reason: .started
            )
        })
        rig.hub.isConnected = false

        let record = rig.watch.startRemoteCapture(kind: .quickDictation)
        XCTAssertEqual(record.state, .failed)
        XCTAssertEqual(
            record.failureReason,
            WatchRemoteCommandAck.Reason.backgroundUnavailable.rawValue
        )
        XCTAssertTrue(
            rig.hub.pendingWatchToPhone.isEmpty,
            "startRecording must never queue reliably when unreachable"
        )
        XCTAssertEqual(rig.remoteAcks.value.last?.accepted, false)

        // Reconnecting later must not spontaneously start recording on iPhone.
        rig.hub.isConnected = true
        rig.hub.deliverPending()
        XCTAssertEqual(handledCount.value, 0)
    }

    func testRemoteCaptureUnreachableStopFallsBackToReliableAndConverges() {
        let rig = Rig(onRemoteCommand: { command in
            WatchRemoteCommandAck(
                commandID: command.commandID,
                captureID: command.captureID,
                action: command.action,
                accepted: true,
                reason: command.action == .startRecording ? .started : .stopped
            )
        })
        let record = rig.watch.startRemoteCapture(kind: .meeting)
        XCTAssertEqual(record.state, .recording)

        // Reachability drops before stop.
        rig.hub.isConnected = false
        _ = rig.watch.stopRemoteCapture(captureID: record.id)

        // Stop fell back to reliable queue; watch stays .recording (not failed)
        // while notifying ack handler of backgroundUnavailable so UI can warn.
        XCTAssertEqual(rig.hub.pendingWatchToPhone.count, 1)
        XCTAssertEqual(rig.watchRecords.value[record.id]?.state, .recording)
        XCTAssertEqual(rig.remoteAcks.value.last?.accepted, false)
        XCTAssertEqual(rig.remoteAcks.value.last?.reason, .backgroundUnavailable)

        // When reachability returns, the reliable stop delivers and converges.
        rig.hub.isConnected = true
        rig.hub.deliverPending()
        XCTAssertEqual(rig.watchRecords.value[record.id]?.state, .imported)
        XCTAssertEqual(rig.remoteAcks.value.last?.accepted, true)
        XCTAssertEqual(rig.remoteAcks.value.last?.reason, .stopped)
    }

    func testHistorySyncUpsertsUnknownSummariesAndCapsAtTwentyPreservingInFlight() {
        let rig = Rig()
        rig.hub.isConnected = false
        let inFlight = rig.recordTwoSegmentQuickNote()
        rig.hub.dropPendingWatchToPhone()
        rig.hub.isConnected = true

        // Push 20 remote/synced terminal summaries plus one extra individual summary.
        let batch = (0..<20).map { idx in
            WatchResultSummary(
                captureID: UUID(),
                kind: .quickDictation,
                source: .watchRemoteIPhone,
                terminalState: .completed,
                resolvedTitle: "Synced \(idx)",
                durationSeconds: 10,
                wordCount: 2,
                transcriptPreview: "note \(idx)",
                updatedAt: Date(timeIntervalSince1970: Double(1_000 + idx))
            )
        }
        rig.phone.publishHistorySync(batch)

        let newer = WatchResultSummary(
            captureID: UUID(),
            kind: .meeting,
            source: .watch,
            terminalState: .completed,
            resolvedTitle: "Newest Meeting",
            durationSeconds: 120,
            wordCount: 300,
            updatedAt: Date(timeIntervalSince1970: 5_000)
        )
        let envelope = try! WatchTransportEnvelope.encode(newer, type: .resultSummary)
        rig.watch.receive(envelope)

        let records = rig.watch.snapshot
        // In-flight local capture is NEVER pruned.
        XCTAssertNotNil(records[inFlight.id])
        XCTAssertEqual(records[inFlight.id]?.state, .queued)
        // Terminal records are capped at 20, keeping the newest and evicting the oldest.
        let terminalRecords = records.values.filter { $0.state == .completed || $0.state == .failed }
        XCTAssertEqual(terminalRecords.count, WatchResultSummary.watchHistoryLimit)
        XCTAssertNotNil(records[newer.captureID])
        XCTAssertNil(records[batch[0].captureID])
    }

    func testDirectReplyHandlerDeliversRemoteCommandAck() throws {
        final class DirectReplySink: WatchTransportSink, @unchecked Sendable {
            func enqueueReliable(_ envelope: WatchTransportEnvelope) {}
            func enqueueFile(_ file: WatchFilePayload, envelope: WatchTransportEnvelope) {}
            func publishContext(_ envelope: WatchTransportEnvelope) {}
            func sendImmediate(_ envelope: WatchTransportEnvelope) {}
            func sendImmediate(
                _ envelope: WatchTransportEnvelope,
                fallbackToReliable: Bool,
                replyHandler: (@Sendable (Result<WatchTransportEnvelope, Error>) -> Void)?
            ) {
                guard let command = try? envelope.decode(WatchRemoteCommand.self) else { return }
                let ack = WatchRemoteCommandAck(
                    commandID: command.commandID,
                    captureID: command.captureID,
                    action: command.action,
                    accepted: true,
                    reason: .started
                )
                if let reply = try? WatchTransportEnvelope.encode(ack, type: .remoteCommandAck) {
                    replyHandler?(.success(reply))
                }
            }
        }

        let acks = Box<[WatchRemoteCommandAck]>([])
        let watch = WatchTransferSession(
            sink: DirectReplySink(),
            segmentDataProvider: { _, _ in nil },
            persist: { _ in },
            audioDeletion: { _ in },
            remoteCommandAck: { ack in acks.mutate { $0.append(ack) } }
        )

        let record = watch.startRemoteCapture(kind: .quickDictation)
        XCTAssertEqual(record.state, .recording)
        XCTAssertEqual(acks.value.count, 1)
        XCTAssertEqual(acks.value.first?.reason, .started)
    }

    func testFastPathReachableQuickNoteTransfersWithoutReliableFileQueue() {
        let rig = Rig()
        rig.hub.isConnected = true
        rig.hub.isFastFilePathEnabled = true

        let record = rig.recordTwoSegmentQuickNote()

        // Both small segments took the fast path; zero fell back to transferFile.
        XCTAssertEqual(rig.hub.fastFileTransfersAttempted, 2)
        XCTAssertEqual(rig.hub.reliableFileTransfersEnqueued, 0)
        XCTAssertEqual(rig.stagedFiles.value.count, 2)
        XCTAssertEqual(rig.jobs.value[record.id]?.state, .staged)
        XCTAssertEqual(rig.deletedAudio.value, [record.id])
        XCTAssertEqual(rig.watchRecords.value[record.id]?.state, .imported)
    }

    func testFastPathFailureFallsBackToReliableFileTransfer() {
        let rig = Rig()
        rig.hub.isConnected = true
        rig.hub.isFastFilePathEnabled = false

        let record = rig.recordTwoSegmentQuickNote()

        // Fast-path unavailable fell back cleanly to enqueueFile and completed.
        XCTAssertEqual(rig.hub.fastFileTransfersAttempted, 0)
        XCTAssertEqual(rig.hub.reliableFileTransfersEnqueued, 2)
        XCTAssertEqual(rig.stagedFiles.value.count, 2)
        XCTAssertEqual(rig.jobs.value[record.id]?.state, .staged)
        XCTAssertEqual(rig.deletedAudio.value, [record.id])
        XCTAssertEqual(rig.watchRecords.value[record.id]?.state, .imported)
    }

    func testOversizedSegmentBypassesFastPathDirectlyToReliableTransfer() {
        let rig = Rig()
        rig.hub.isConnected = true
        rig.hub.isFastFilePathEnabled = true

        let record = rig.watch.startCapture(kind: .meeting)
        let largeBytes = Data(repeating: 0x2A, count: WatchFastFileFrame.maxFastPathSegmentBytes + 1)
        rig.segments.mutate { $0[record.id] = [0: largeBytes] }
        rig.watch.apply(
            .segmentFinalized(TestFixtures.descriptor(
                captureID: record.id,
                index: 0,
                data: largeBytes,
                isFinal: true
            )),
            captureID: record.id
        )
        rig.watch.apply(
            .recordingFinished(expectedSegmentCount: 1, endedAt: Date(), durationSeconds: 300),
            captureID: record.id
        )

        XCTAssertEqual(rig.hub.fastFileTransfersAttempted, 0)
        XCTAssertEqual(rig.hub.reliableFileTransfersEnqueued, 1)
        XCTAssertEqual(rig.jobs.value[record.id]?.state, .staged)
        XCTAssertEqual(rig.deletedAudio.value, [record.id])
    }

    func testFastPathIntegrityMismatchRejectsAndRetriesReliably() throws {
        let rig = Rig()
        rig.hub.isConnected = true
        rig.hub.isFastFilePathEnabled = true

        let captureID = UUID()
        let realBytes = TestFixtures.segmentData(index: 0, bytes: 128)
        let corruptedBytes = Data(repeating: 0xEE, count: 128)
        let descriptor = TestFixtures.descriptor(captureID: captureID, index: 0, data: realBytes, isFinal: true)
        let envelope = try WatchTransportEnvelope.encode(descriptor, type: .segmentDescriptor)
        let corruptFrame = try WatchFastFileFrame.encode(envelope: envelope, fileData: corruptedBytes)

        let replyEnvelope = try XCTUnwrap(rig.phone.handleIncomingFastFileData(corruptFrame))
        let receipt = try replyEnvelope.decode(WatchTransferReceipt.self)
        XCTAssertEqual(receipt.verdict, .rejected)
        XCTAssertEqual(receipt.reason, .integrityMismatch)
        XCTAssertTrue(rig.jobs.value[captureID]?.verifiedSegments.isEmpty ?? true)

        // Malformed fast-file data returns nil.
        XCTAssertNil(rig.phone.handleIncomingFastFileData(Data("garbage".utf8)))
    }

    func testTextOnlyOnWatchTranscriptQuickNoteRoundTripsEndToEnd() {
        let rig = Rig()
        rig.hub.isConnected = true

        let record = rig.watch.startCapture(kind: .quickDictation)
        rig.watch.apply(
            .recordingFinished(
                expectedSegmentCount: 0,
                endedAt: Date(),
                durationSeconds: 5,
                onWatchTranscript: "Remind me to call Alex at 4pm",
                onWatchEngineIdentifier: "tinyasr-watch"
            ),
            captureID: record.id
        )

        // Phone staged instantaneously without any audio segment transfer.
        XCTAssertEqual(rig.hub.fastFileTransfersAttempted, 0)
        XCTAssertEqual(rig.hub.reliableFileTransfersEnqueued, 0)
        XCTAssertEqual(rig.jobs.value[record.id]?.state, .staged)
        XCTAssertEqual(rig.jobs.value[record.id]?.manifest?.onWatchTranscript, "Remind me to call Alex at 4pm")
        XCTAssertEqual(rig.stagedCaptureIDs.value, [record.id])
        XCTAssertEqual(rig.watchRecords.value[record.id]?.state, .imported)
        XCTAssertEqual(
            rig.watchRecords.value[record.id]?.displayTranscriptPreview,
            "Remind me to call Alex at 4pm"
        )

        // Phone finishes immediately with cleaned transcript.
        let summary = WatchResultSummary(
            captureID: record.id,
            kind: .quickDictation,
            source: .watch,
            terminalState: .completed,
            resolvedTitle: "Quick Dictation",
            durationSeconds: 5,
            wordCount: 7,
            transcriptPreview: "Remind me to call Alex at 4 PM."
        )
        rig.phone.finishTranscription(summary)

        XCTAssertEqual(rig.jobs.value[record.id]?.state, .completed)
        XCTAssertEqual(rig.watchRecords.value[record.id]?.state, .completed)
        XCTAssertEqual(
            rig.watchRecords.value[record.id]?.displayTranscriptPreview,
            "Remind me to call Alex at 4 PM."
        )
    }

    func testHybridAudioAndOnWatchTranscriptRoundTripsWithFastPathAndAudioVerification() {
        let rig = Rig()
        rig.hub.isConnected = false

        let record = rig.watch.startCapture(kind: .quickDictation)
        let bytes = TestFixtures.segmentData(index: 0, bytes: 512)
        rig.segments.mutate { $0[record.id] = [0: bytes] }
        rig.watch.apply(
            .segmentFinalized(TestFixtures.descriptor(
                captureID: record.id,
                index: 0,
                data: bytes,
                isFinal: true
            )),
            captureID: record.id
        )
        rig.watch.apply(
            .recordingFinished(
                expectedSegmentCount: 1,
                endedAt: Date(),
                durationSeconds: 6,
                onWatchTranscript: "Draft local transcript",
                onWatchEngineIdentifier: "tinyasr-watch"
            ),
            captureID: record.id
        )

        // Watch immediately exposes local preview even while offline.
        XCTAssertEqual(rig.watchRecords.value[record.id]?.displayTranscriptPreview, "Draft local transcript")
        XCTAssertTrue(rig.deletedAudio.value.isEmpty)

        // Reconnect delivers segment + manifest; iPhone stages only after segment verification.
        rig.hub.isConnected = true
        rig.hub.deliverPending()
        XCTAssertEqual(rig.stagedFiles.value.count, 1)
        XCTAssertEqual(rig.jobs.value[record.id]?.state, .staged)
        XCTAssertEqual(rig.jobs.value[record.id]?.manifest?.onWatchTranscript, "Draft local transcript")
        XCTAssertEqual(rig.deletedAudio.value, [record.id])
    }

    func testZeroExpectedSegmentsWithoutOnWatchTranscriptNeverStagesEndToEnd() {
        let rig = Rig()
        rig.hub.isConnected = true

        let record = rig.watch.startCapture(kind: .quickDictation)
        rig.watch.apply(
            .recordingFinished(
                expectedSegmentCount: 0,
                endedAt: Date(),
                durationSeconds: 3
            ),
            captureID: record.id
        )

        XCTAssertEqual(rig.jobs.value[record.id]?.state, .receiving)
        XCTAssertTrue(rig.stagedCaptureIDs.value.isEmpty)
        XCTAssertTrue(rig.deletedAudio.value.isEmpty)
    }

    func testCorruptDuplicateSegmentDoesNotCallStageFileOrOverwriteVerifiedBytes() throws {
        let hub = MockWatchTransportHub()
        hub.isConnected = false
        let stageCalls = Box<[(UUID, Int, Data)]>([])
        let stagedFiles = Box<[String: Data]>([:])

        let phone = WatchImportSession(
            sink: hub.makePhoneSink(),
            stageFile: { captureID, index, data in
                stageCalls.mutate { $0.append((captureID, index, data)) }
                stagedFiles.mutate { $0["\(captureID.uuidString)-\(index)"] = data }
                return true
            },
            persist: { _ in },
            onResult: { _ in },
            onStaged: { _ in }
        )

        let captureID = UUID()
        let validBytes = TestFixtures.segmentData(index: 0, bytes: 256)
        let corruptBytes = Data(repeating: 0xAA, count: 256)
        let descriptor = TestFixtures.descriptor(captureID: captureID, index: 0, data: validBytes, isFinal: true)
        let envelope = try WatchTransportEnvelope.encode(descriptor, type: .segmentDescriptor)

        // 1. Initial valid delivery stages once and verifies.
        phone.receiveFile(WatchFilePayload(suggestedName: "seg0.m4a", data: validBytes), envelope: envelope)
        XCTAssertEqual(stageCalls.value.count, 1)
        XCTAssertEqual(stagedFiles.value["\(captureID.uuidString)-0"], validBytes)
        XCTAssertEqual(phone.snapshot[captureID]?.verifiedSegments[0], descriptor)
        hub.dropPendingPhoneToWatch()

        // 2. Corrupt duplicate over receiveFile must NOT call stageFile or overwrite disk bytes.
        phone.receiveFile(WatchFilePayload(suggestedName: "seg0.m4a", data: corruptBytes), envelope: envelope)
        XCTAssertEqual(stageCalls.value.count, 1)
        XCTAssertEqual(stagedFiles.value["\(captureID.uuidString)-0"], validBytes)
        let reliableReceipt = try XCTUnwrap(hub.pendingPhoneToWatch.compactMap { item -> WatchTransferReceipt? in
            guard case .envelope(let env) = item, env.type == .receipt else { return nil }
            return try? env.decode(WatchTransferReceipt.self)
        }.first)
        XCTAssertEqual(reliableReceipt.verdict, .rejected)
        XCTAssertEqual(reliableReceipt.reason, .integrityMismatch)
        hub.dropPendingPhoneToWatch()

        // 3. Corrupt duplicate over handleIncomingFastFileData must NOT call stageFile either.
        let corruptFrame = try WatchFastFileFrame.encode(envelope: envelope, fileData: corruptBytes)
        let fastCorruptReply = try XCTUnwrap(phone.handleIncomingFastFileData(corruptFrame))
        let fastCorruptReceipt = try fastCorruptReply.decode(WatchTransferReceipt.self)
        XCTAssertEqual(stageCalls.value.count, 1)
        XCTAssertEqual(stagedFiles.value["\(captureID.uuidString)-0"], validBytes)
        XCTAssertEqual(fastCorruptReceipt.verdict, .rejected)
        XCTAssertEqual(fastCorruptReceipt.reason, .integrityMismatch)

        // 4. Valid duplicate over BOTH receiveFile and handleIncomingFastFileData must NOT re-stage.
        phone.receiveFile(WatchFilePayload(suggestedName: "seg0.m4a", data: validBytes), envelope: envelope)
        XCTAssertEqual(stageCalls.value.count, 1)
        let dupReliableReceipt = try XCTUnwrap(hub.pendingPhoneToWatch.compactMap { item -> WatchTransferReceipt? in
            guard case .envelope(let env) = item, env.type == .receipt else { return nil }
            return try? env.decode(WatchTransferReceipt.self)
        }.first)
        XCTAssertEqual(dupReliableReceipt.verdict, .accepted)
        XCTAssertEqual(dupReliableReceipt.reason, .duplicateAccepted)

        let validFrame = try WatchFastFileFrame.encode(envelope: envelope, fileData: validBytes)
        let fastDupReply = try XCTUnwrap(phone.handleIncomingFastFileData(validFrame))
        let fastDupReceipt = try fastDupReply.decode(WatchTransferReceipt.self)
        XCTAssertEqual(stageCalls.value.count, 1)
        XCTAssertEqual(fastDupReceipt.verdict, .accepted)
        XCTAssertEqual(fastDupReceipt.reason, .duplicateAccepted)
    }

    func testLateDeliveryToTerminalJobDoesNotStageOrRecreateDirectory() throws {
        let hub = MockWatchTransportHub()
        hub.isConnected = false
        let stageCallCount = Box<Int>(0)

        let phone = WatchImportSession(
            sink: hub.makePhoneSink(),
            stageFile: { _, _, _ in
                stageCallCount.mutate { $0 += 1 }
                return true
            },
            persist: { _ in },
            onResult: { _ in },
            onStaged: { _ in }
        )

        let captureID = UUID()
        let bytes = TestFixtures.segmentData(index: 0, bytes: 128)
        let descriptor = TestFixtures.descriptor(captureID: captureID, index: 0, data: bytes, isFinal: true)
        let segEnvelope = try WatchTransportEnvelope.encode(descriptor, type: .segmentDescriptor)
        let manifestEnvelope = try WatchTransportEnvelope.encode(
            TestFixtures.manifest(captureID: captureID, isFinal: true, expectedSegments: 1),
            type: .manifest
        )

        // Complete the job end-to-end.
        phone.receiveFile(WatchFilePayload(suggestedName: "seg0.m4a", data: bytes), envelope: segEnvelope)
        phone.receive(manifestEnvelope)
        phone.markTranscriptionQueued(captureID: captureID)
        phone.markTranscriptionStarted(captureID: captureID)
        phone.finishTranscription(TestFixtures.summary(captureID: captureID))
        XCTAssertEqual(phone.snapshot[captureID]?.state, .completed)
        XCTAssertEqual(stageCallCount.value, 1)
        hub.dropPendingPhoneToWatch()

        // Late receiveFile on a .completed job: zero staging calls, zero receipts.
        phone.receiveFile(WatchFilePayload(suggestedName: "seg0.m4a", data: bytes), envelope: segEnvelope)
        XCTAssertEqual(stageCallCount.value, 1)
        XCTAssertTrue(hub.pendingPhoneToWatch.isEmpty)

        // Late handleIncomingFastFileData on a .completed job: zero staging calls,
        // returns accepted .importComplete (.duplicateAccepted) receipt.
        let frame = try WatchFastFileFrame.encode(envelope: segEnvelope, fileData: bytes)
        let fastReply = try XCTUnwrap(phone.handleIncomingFastFileData(frame))
        let fastReceipt = try fastReply.decode(WatchTransferReceipt.self)
        XCTAssertEqual(stageCallCount.value, 1)
        XCTAssertEqual(fastReceipt.subject, .importComplete(captureID: captureID))
        XCTAssertEqual(fastReceipt.verdict, .accepted)
        XCTAssertEqual(fastReceipt.reason, .duplicateAccepted)

        // Late delivery to a pre-staging .failed job: zero staging calls, returns nil on fast path.
        let failedID = UUID()
        phone.fail(captureID: failedID, reason: "corrupted")
        let failedDesc = TestFixtures.descriptor(captureID: failedID, index: 0, data: bytes, isFinal: true)
        let failedEnv = try WatchTransportEnvelope.encode(failedDesc, type: .segmentDescriptor)
        let failedFrame = try WatchFastFileFrame.encode(envelope: failedEnv, fileData: bytes)
        XCTAssertNil(phone.handleIncomingFastFileData(failedFrame))
        phone.receiveFile(WatchFilePayload(suggestedName: "seg0.m4a", data: bytes), envelope: failedEnv)
        XCTAssertEqual(stageCallCount.value, 1)
    }

    func testPersistJobReceivesOnlySingleChangedJobNotUnrelatedJobs() throws {
        let hub = MockWatchTransportHub()
        hub.isConnected = false
        let legacyPersistCount = Box<Int>(0)
        let persistedJobs = Box<[WatchImportJob]>([])

        let phone = WatchImportSession(
            sink: hub.makePhoneSink(),
            stageFile: { _, _, _ in true },
            persist: { _ in legacyPersistCount.mutate { $0 += 1 } },
            persistJob: { job in
                persistedJobs.mutate { $0.append(job) }
                return true
            },
            onResult: { _ in },
            onStaged: { _ in }
        )

        let idA = UUID()
        let idB = UUID()
        let bytes = TestFixtures.segmentData(index: 0, bytes: 64)

        let descA = TestFixtures.descriptor(captureID: idA, index: 0, data: bytes, isFinal: true)
        phone.receiveFile(
            WatchFilePayload(suggestedName: "a0.m4a", data: bytes),
            envelope: try WatchTransportEnvelope.encode(descA, type: .segmentDescriptor)
        )
        let descB = TestFixtures.descriptor(captureID: idB, index: 0, data: bytes, isFinal: true)
        phone.receiveFile(
            WatchFilePayload(suggestedName: "b0.m4a", data: bytes),
            envelope: try WatchTransportEnvelope.encode(descB, type: .segmentDescriptor)
        )
        phone.receive(try WatchTransportEnvelope.encode(
            TestFixtures.manifest(captureID: idA, isFinal: true, expectedSegments: 1),
            type: .manifest
        ))

        XCTAssertEqual(legacyPersistCount.value, 0, "persistJob must bypass full-snapshot persist")
        XCTAssertEqual(persistedJobs.value.map(\.captureID), [idA, idB, idA])
        XCTAssertEqual(persistedJobs.value.last?.state, .staged)
    }

    func testPersistJobFailureRollsBackStateWithholdsImportCompleteAndEmitsRetryLater() throws {
        let hub = MockWatchTransportHub()
        hub.isConnected = false
        let shouldPersist = Box<Bool>(false)
        let stagedCaptureIDs = Box<[UUID]>([])
        let publishedResults = Box<[WatchResultSummary]>([])

        let phone = WatchImportSession(
            sink: hub.makePhoneSink(),
            stageFile: { _, _, _ in true },
            persistJob: { _ in shouldPersist.value },
            onResult: { summary in publishedResults.mutate { $0.append(summary) } },
            onStaged: { id in stagedCaptureIDs.mutate { $0.append(id) } }
        )

        let captureID = UUID()
        let bytes = TestFixtures.segmentData(index: 0, bytes: 128)
        let descriptor = TestFixtures.descriptor(captureID: captureID, index: 0, data: bytes, isFinal: true)
        let segEnvelope = try WatchTransportEnvelope.encode(descriptor, type: .segmentDescriptor)
        let manifestEnvelope = try WatchTransportEnvelope.encode(
            TestFixtures.manifest(captureID: captureID, isFinal: true, expectedSegments: 1),
            type: .manifest
        )

        // 1. Persistence failure on fast-path segment: job rolls back, reply is .rejected(.retryLater).
        let frame = try WatchFastFileFrame.encode(envelope: segEnvelope, fileData: bytes)
        let fastFailReply = try XCTUnwrap(phone.handleIncomingFastFileData(frame))
        let fastFailReceipt = try fastFailReply.decode(WatchTransferReceipt.self)
        XCTAssertEqual(fastFailReceipt.subject, .segment(captureID: captureID, index: 0))
        XCTAssertEqual(fastFailReceipt.verdict, .rejected)
        XCTAssertEqual(fastFailReceipt.reason, .retryLater)
        XCTAssertNil(phone.snapshot[captureID])
        XCTAssertTrue(hub.pendingPhoneToWatch.isEmpty)

        // 2. Persistence failure on receiveFile: job rolls back, reliable receipt is .rejected(.retryLater).
        phone.receiveFile(WatchFilePayload(suggestedName: "seg0.m4a", data: bytes), envelope: segEnvelope)
        XCTAssertNil(phone.snapshot[captureID])
        let segRetryReceipt = try XCTUnwrap(hub.pendingPhoneToWatch.compactMap { item -> WatchTransferReceipt? in
            guard case .envelope(let env) = item, env.type == .receipt else { return nil }
            return try? env.decode(WatchTransferReceipt.self)
        }.first)
        XCTAssertEqual(segRetryReceipt.subject, .segment(captureID: captureID, index: 0))
        XCTAssertEqual(segRetryReceipt.verdict, .rejected)
        XCTAssertEqual(segRetryReceipt.reason, .retryLater)
        hub.dropPendingPhoneToWatch()

        // 3. Allow segment persist to succeed, then fail persistence on final manifest.
        shouldPersist.mutate { $0 = true }
        phone.receiveFile(WatchFilePayload(suggestedName: "seg0.m4a", data: bytes), envelope: segEnvelope)
        XCTAssertEqual(phone.snapshot[captureID]?.verifiedSegments.count, 1)
        hub.dropPendingPhoneToWatch()

        shouldPersist.mutate { $0 = false }
        phone.receive(manifestEnvelope)

        // Job stays .receiving (NOT .staged), onStaged NOT fired, NO status/accepted importComplete.
        XCTAssertEqual(phone.snapshot[captureID]?.state, .receiving)
        XCTAssertNil(phone.snapshot[captureID]?.manifest)
        XCTAssertTrue(stagedCaptureIDs.value.isEmpty)
        let emittedReceipts = hub.pendingPhoneToWatch.compactMap { item -> WatchTransferReceipt? in
            guard case .envelope(let env) = item, env.type == .receipt else { return nil }
            return try? env.decode(WatchTransferReceipt.self)
        }
        let emittedStatuses = hub.pendingPhoneToWatch.compactMap { item -> WatchCaptureStatusUpdate? in
            guard case .envelope(let env) = item, env.type == .statusUpdate else { return nil }
            return try? env.decode(WatchCaptureStatusUpdate.self)
        }
        XCTAssertTrue(emittedStatuses.isEmpty)
        XCTAssertEqual(emittedReceipts.count, 1)
        XCTAssertEqual(emittedReceipts.first?.subject, .importComplete(captureID: captureID))
        XCTAssertEqual(emittedReceipts.first?.verdict, .rejected)
        XCTAssertEqual(emittedReceipts.first?.reason, .retryLater)
        hub.dropPendingPhoneToWatch()

        // 4. Once persistence recovers, retrying manifest stages cleanly and emits accepted .importComplete.
        shouldPersist.mutate { $0 = true }
        phone.receive(manifestEnvelope)
        XCTAssertEqual(phone.snapshot[captureID]?.state, .staged)
        XCTAssertEqual(stagedCaptureIDs.value, [captureID])
        let acceptedImport = hub.pendingPhoneToWatch.compactMap { item -> WatchTransferReceipt? in
            guard case .envelope(let env) = item, env.type == .receipt else { return nil }
            return try? env.decode(WatchTransferReceipt.self)
        }.first
        XCTAssertEqual(acceptedImport?.subject, .importComplete(captureID: captureID))
        XCTAssertEqual(acceptedImport?.verdict, .accepted)
        hub.dropPendingPhoneToWatch()

        // 5. Persistence failure on finishTranscription / fail / lifecycle returns false,
        //    rolls back state, and withholds result publication; succeeds once persistence recovers.
        XCTAssertTrue(phone.markTranscriptionQueued(captureID: captureID))
        XCTAssertTrue(phone.markTranscriptionStarted(captureID: captureID))
        hub.dropPendingPhoneToWatch()

        shouldPersist.mutate { $0 = false }
        let failedFail = phone.fail(captureID: captureID, reason: "transientError")
        XCTAssertFalse(failedFail)
        XCTAssertEqual(phone.snapshot[captureID]?.state, .transcribing)
        XCTAssertTrue(publishedResults.value.isEmpty)
        XCTAssertTrue(hub.pendingPhoneToWatch.isEmpty)

        let summary = TestFixtures.summary(captureID: captureID)
        let finishFailed = phone.finishTranscription(summary)
        XCTAssertFalse(finishFailed)
        XCTAssertEqual(phone.snapshot[captureID]?.state, .transcribing)
        XCTAssertTrue(publishedResults.value.isEmpty)
        XCTAssertTrue(hub.pendingPhoneToWatch.isEmpty)

        shouldPersist.mutate { $0 = true }
        let finishSucceeded = phone.finishTranscription(summary)
        XCTAssertTrue(finishSucceeded)
        XCTAssertEqual(phone.snapshot[captureID]?.state, .completed)
        XCTAssertEqual(publishedResults.value, [summary])
        XCTAssertEqual(hub.pendingPhoneToWatch.count, 1)
    }

    func testTransientManifestPersistenceFailureAutoRecoversViaBoundedWatchRetry() {
        let hub = MockWatchTransportHub()
        hub.isConnected = true
        let segments = Box<[UUID: [Int: Data]]>([:])
        let deletedAudio = Box<[UUID]>([])
        let stagedCaptureIDs = Box<[UUID]>([])
        let manifestPersistAttempts = Box<Int>(0)

        let watch = WatchTransferSession(
            sink: hub.makeWatchSink(),
            segmentDataProvider: { captureID, index in segments.value[captureID]?[index] },
            persist: { _ in },
            audioDeletion: { id in deletedAudio.mutate { $0.append(id) } }
        )
        let phone = WatchImportSession(
            sink: hub.makePhoneSink(),
            stageFile: { _, _, _ in true },
            persistJob: { job in
                // Fail ONLY the first final-manifest persistence attempt, then recover.
                if job.manifest?.isFinal == true {
                    var attempt = 0
                    manifestPersistAttempts.mutate {
                        $0 += 1
                        attempt = $0
                    }
                    return attempt > 1
                }
                return true
            },
            onResult: { _ in },
            onStaged: { id in stagedCaptureIDs.mutate { $0.append(id) } }
        )
        hub.watchReceiver = watch
        hub.phoneReceiver = phone

        let record = watch.startCapture(kind: .quickDictation)
        let bytes = TestFixtures.segmentData(index: 0, bytes: 128)
        segments.mutate { $0[record.id] = [0: bytes] }
        watch.apply(
            .segmentFinalized(TestFixtures.descriptor(
                captureID: record.id,
                index: 0,
                data: bytes,
                isFinal: true
            )),
            captureID: record.id
        )
        watch.apply(
            .recordingFinished(expectedSegmentCount: 1, endedAt: Date(), durationSeconds: 10),
            captureID: record.id
        )

        // First manifest write failed → rejected .importComplete(.retryLater) →
        // Watch auto-retried manifest → second write succeeded without relaunch!
        XCTAssertEqual(manifestPersistAttempts.value, 2)
        XCTAssertEqual(phone.snapshot[record.id]?.state, .staged)
        XCTAssertEqual(stagedCaptureIDs.value, [record.id])
        XCTAssertEqual(deletedAudio.value, [record.id])
        XCTAssertEqual(watch.snapshot[record.id]?.state, .imported)
        XCTAssertEqual(watch.snapshot[record.id]?.manifestRetryCount, 1)
    }
}
