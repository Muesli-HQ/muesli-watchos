import Foundation

/// Watch-side orchestration: owns capture records, applies reducer events,
/// and performs the resulting effects over a `WatchTransportSink`. All
/// storage and audio-file I/O stays in the app target behind the injected
/// handlers, keeping this type — and the whole protocol — platform-neutral
/// and fully testable.
public final class WatchTransferSession: WatchTransportReceiver, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [UUID: WatchCaptureRecord]

    private let sink: WatchTransportSink
    private let segmentDataProvider: @Sendable (_ captureID: UUID, _ index: Int) -> Data?
    private let persistHandler: @Sendable (_ records: [UUID: WatchCaptureRecord]) -> Void
    private let audioDeletionHandler: @Sendable (_ captureID: UUID) -> Void
    private let availabilityHandler: @Sendable (_ availability: WatchPhoneAvailability) -> Void
    private let now: @Sendable () -> Date

    public init(
        records: [UUID: WatchCaptureRecord] = [:],
        sink: WatchTransportSink,
        segmentDataProvider: @escaping @Sendable (UUID, Int) -> Data?,
        persist: @escaping @Sendable ([UUID: WatchCaptureRecord]) -> Void,
        audioDeletion: @escaping @Sendable (UUID) -> Void,
        availability: @escaping @Sendable (WatchPhoneAvailability) -> Void = { _ in },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.records = records
        self.sink = sink
        self.segmentDataProvider = segmentDataProvider
        self.persistHandler = persist
        self.audioDeletionHandler = audioDeletion
        self.availabilityHandler = availability
        self.now = now
    }

    /// Immutable snapshot of all capture records (for UI and persistence).
    public var snapshot: [UUID: WatchCaptureRecord] {
        lock.lock()
        defer { lock.unlock() }
        return records
    }

    // MARK: - Outbound lifecycle

    /// Begins a new capture: creates the manifest and record. Recording
    /// itself is owned by the app target.
    @discardableResult
    public func startCapture(kind: WatchCaptureKind, title: String? = nil) -> WatchCaptureRecord {
        let manifest = WatchCaptureManifest(
            captureID: UUID(),
            kind: kind,
            captureDevice: .watchMicrophone,
            title: title,
            startedAt: now(),
            source: .watch
        )
        let record = WatchCaptureRecord(manifest: manifest, now: now())
        lock.lock()
        records[record.id] = record
        lock.unlock()
        persistHandler(snapshot)
        return record
    }

    /// Applies a capture event to the record and performs its effects.
    public func apply(_ event: WatchCaptureEvent, captureID: UUID) {
        lock.lock()
        guard var record = records[captureID] else {
            lock.unlock()
            return
        }
        let effects = WatchCaptureReducer.reduce(&record, event, now: now())
        records[captureID] = record
        lock.unlock()
        perform(effects)
    }

    /// Relaunch reconciliation across every persisted record.
    public func reconcileAfterRelaunch() {
        lock.lock()
        let ids = records.keys.sorted { $0.uuidString < $1.uuidString }
        lock.unlock()
        for id in ids {
            apply(.relaunch(now: now()), captureID: id)
        }
    }

    /// Contracts-only in this draft: send an idempotent iPhone-Mic command.
    public func sendRemoteCommand(_ command: WatchRemoteCommand, immediate: Bool) {
        guard let envelope = try? WatchTransportEnvelope.encode(command, type: .remoteCommand) else {
            return
        }
        if immediate {
            sink.sendImmediate(envelope)
        } else {
            sink.enqueueReliable(envelope)
        }
    }

    // MARK: - WatchTransportReceiver

    public func receive(_ envelope: WatchTransportEnvelope) {
        switch envelope.type {
        case .receipt:
            guard let receipt = try? envelope.decode(WatchTransferReceipt.self) else { return }
            let captureID: UUID
            switch receipt.subject {
            case .segment(let id, _):
                captureID = id
            case .importComplete(let id):
                captureID = id
            }
            apply(.receipt(receipt), captureID: captureID)

        case .statusUpdate:
            guard let update = try? envelope.decode(WatchCaptureStatusUpdate.self) else { return }
            apply(.statusUpdate(update), captureID: update.captureID)

        case .resultSummary:
            guard let summary = try? envelope.decode(WatchResultSummary.self) else { return }
            apply(.resultReceived(summary), captureID: summary.captureID)

        case .segmentReRequest:
            guard let request = try? envelope.decode(WatchSegmentReRequest.self) else { return }
            apply(.segmentReRequest(request), captureID: request.captureID)

        case .phoneAvailability:
            guard let availability = try? envelope.decode(WatchPhoneAvailability.self) else { return }
            availabilityHandler(availability)

        case .manifest, .segmentDescriptor, .remoteCommand:
            // Phone-owned payloads; ignored on the Watch.
            break
        }
    }

    public func receiveFile(_ file: WatchFilePayload, envelope: WatchTransportEnvelope) {
        // The Watch never receives audio files.
    }

    // MARK: - Effects

    private func perform(_ effects: [WatchCaptureEffect]) {
        var didPersist = false
        for effect in effects {
            switch effect {
            case .persist:
                guard !didPersist else { continue }
                didPersist = true
                persistHandler(snapshot)

            case .sendManifest(let captureID):
                guard
                    let manifest = snapshot[captureID]?.manifest,
                    let envelope = try? WatchTransportEnvelope.encode(manifest, type: .manifest)
                else { continue }
                sink.enqueueReliable(envelope)

            case .sendSegment(let captureID, let index):
                guard
                    let record = snapshot[captureID],
                    let descriptor = record.segments.first(where: { $0.index == index }),
                    let data = segmentDataProvider(captureID, index),
                    let envelope = try? WatchTransportEnvelope.encode(descriptor, type: .segmentDescriptor)
                else { continue }
                let name = "\(captureID.uuidString)-\(String(format: "%06d", index)).m4a"
                sink.enqueueFile(
                    WatchFilePayload(suggestedName: name, data: data),
                    envelope: envelope
                )
                apply(.segmentTransferScheduled(index: index), captureID: captureID)

            case .deleteLocalAudio(let captureID):
                audioDeletionHandler(captureID)
            }
        }
    }
}
