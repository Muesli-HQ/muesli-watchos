import Foundation

/// Watch-side orchestration: owns capture records, applies reducer events,
/// and performs the resulting effects over a `WatchTransportSink`. All
/// storage and audio-file I/O stays in the app target behind the injected
/// handlers, keeping this type — and the whole protocol — platform-neutral
/// and fully testable.
public final class WatchTransferSession: WatchTransportReceiver, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [UUID: WatchCaptureRecord]
    private var _remoteCommandAckHandler: @Sendable (_ ack: WatchRemoteCommandAck) -> Void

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
        remoteCommandAck: @escaping @Sendable (WatchRemoteCommandAck) -> Void = { _ in },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.records = records
        self._remoteCommandAckHandler = remoteCommandAck
        self.sink = sink
        self.segmentDataProvider = segmentDataProvider
        self.persistHandler = persist
        self.audioDeletionHandler = audioDeletion
        self.availabilityHandler = availability
        self.now = now
    }

    /// Invoked whenever a `WatchRemoteCommandAck` arrives (from `sendMessage`
    /// reply, reliable fallback, or immediate-send reachability failure).
    public var remoteCommandAckHandler: @Sendable (WatchRemoteCommandAck) -> Void {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _remoteCommandAckHandler
        }
        set {
            lock.lock()
            _remoteCommandAckHandler = newValue
            lock.unlock()
        }
    }

    /// Immutable snapshot of all capture records (for UI and persistence).
    public var snapshot: [UUID: WatchCaptureRecord] {
        lock.lock()
        defer { lock.unlock() }
        return records
    }

    // MARK: - Outbound lifecycle

    /// Begins a new local Watch-mic capture: creates the manifest and record.
    /// Recording itself is owned by the app target.
    @discardableResult
    public func startCapture(kind: WatchCaptureKind, title: String? = nil) -> WatchCaptureRecord {
        let timestamp = now()
        let manifest = WatchCaptureManifest(
            captureID: UUID(),
            kind: kind,
            captureDevice: .watchMicrophone,
            title: title,
            startedAt: timestamp,
            source: .watch
        )
        let record = WatchCaptureRecord(manifest: manifest, now: timestamp)
        lock.lock()
        records[record.id] = record
        lock.unlock()
        persistHandler(snapshot)
        return record
    }

    /// Begins a remote paired-iPhone microphone capture from the Watch.
    /// Creates a local record in `.queued` (awaiting positive acknowledgement
    /// from the iPhone) and sends an immediate `.startRecording` command
    /// without reliable fallback so a recording never starts unexpectedly
    /// after reachability returns.
    @discardableResult
    public func startRemoteCapture(
        kind: WatchCaptureKind,
        title: String? = nil
    ) -> WatchCaptureRecord {
        let timestamp = now()
        let captureID = UUID()
        let manifest = WatchCaptureManifest(
            captureID: captureID,
            kind: kind,
            captureDevice: .pairedIPhoneMicrophone,
            title: title,
            startedAt: timestamp,
            source: .watchRemoteIPhone
        )
        var record = WatchCaptureRecord(manifest: manifest, now: timestamp)
        record.state = .queued
        lock.lock()
        records[record.id] = record
        lock.unlock()
        persistHandler(snapshot)

        let command = WatchRemoteCommand(
            captureID: captureID,
            kind: kind,
            action: .startRecording,
            issuedAt: timestamp,
            title: title
        )
        sendRemoteCommand(command, immediate: true)
        return snapshot[captureID] ?? record
    }

    /// Stops a remote paired-iPhone capture. Uses immediate messaging when
    /// reachable and falls back to `transferUserInfo` if reachability drops.
    @discardableResult
    public func stopRemoteCapture(
        captureID: UUID,
        immediate: Bool = true
    ) -> WatchRemoteCommand? {
        guard let record = snapshot[captureID], record.isRemoteIPhoneCapture else {
            return nil
        }
        let command = WatchRemoteCommand(
            captureID: captureID,
            kind: record.manifest.kind,
            action: .stopRecording,
            issuedAt: now(),
            title: record.manifest.title
        )
        sendRemoteCommand(command, immediate: immediate)
        return command
    }

    /// Cancels a remote paired-iPhone capture. Uses immediate messaging when
    /// reachable and falls back to `transferUserInfo` if reachability drops.
    @discardableResult
    public func cancelRemoteCapture(
        captureID: UUID,
        immediate: Bool = true
    ) -> WatchRemoteCommand? {
        guard let record = snapshot[captureID], record.isRemoteIPhoneCapture else {
            return nil
        }
        let command = WatchRemoteCommand(
            captureID: captureID,
            kind: record.manifest.kind,
            action: .cancelRecording,
            issuedAt: now(),
            title: record.manifest.title
        )
        sendRemoteCommand(command, immediate: immediate)
        return command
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
    /// Pass `inFlightTransferKeys` populated from
    /// `WCSession.outstandingFileTransfers` to avoid re-enqueueing segments
    /// that Watch Connectivity is already transferring.
    public func reconcileAfterRelaunch(
        inFlightTransferKeys: Set<WatchSegmentTransferKey> = []
    ) {
        var activeByCapture: [UUID: Set<Int>] = [:]
        for key in inFlightTransferKeys {
            activeByCapture[key.captureID, default: []].insert(key.index)
        }
        lock.lock()
        let ids = records.keys.sorted { $0.uuidString < $1.uuidString }
        lock.unlock()
        for id in ids {
            let activeIndices = activeByCapture[id] ?? []
            apply(.relaunch(now: now(), activeTransferIndices: activeIndices), captureID: id)
        }
    }

    /// Sends an idempotent iPhone-Mic remote control command.
    /// `.startRecording` never falls back to reliable delivery if unreachable;
    /// `.stopRecording` and `.cancelRecording` do fall back so a running
    /// recording can still be terminated reliably.
    public func sendRemoteCommand(_ command: WatchRemoteCommand, immediate: Bool) {
        guard let envelope = try? WatchTransportEnvelope.encode(command, type: .remoteCommand) else {
            return
        }
        if immediate {
            let fallbackToReliable = command.action != .startRecording
            sink.sendImmediate(envelope, fallbackToReliable: fallbackToReliable) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let replyEnvelope):
                    self.receive(replyEnvelope)
                case .failure:
                    let ack = WatchRemoteCommandAck(
                        commandID: command.commandID,
                        captureID: command.captureID,
                        action: command.action,
                        accepted: false,
                        reason: .backgroundUnavailable,
                        issuedAt: self.now()
                    )
                    self.handleRemoteCommandAck(ack)
                }
            }
        } else {
            guard command.action != .startRecording else {
                let ack = WatchRemoteCommandAck(
                    commandID: command.commandID,
                    captureID: command.captureID,
                    action: command.action,
                    accepted: false,
                    reason: .backgroundUnavailable,
                    issuedAt: now()
                )
                handleRemoteCommandAck(ack)
                return
            }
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

        case .remoteCommandAck:
            guard let ack = try? envelope.decode(WatchRemoteCommandAck.self) else { return }
            guard ack.schemaVersion <= WatchSchema.current else { return }
            handleRemoteCommandAck(ack)

        case .statusUpdate:
            guard let update = try? envelope.decode(WatchCaptureStatusUpdate.self) else { return }
            apply(.statusUpdate(update), captureID: update.captureID)

        case .resultSummary:
            guard let summary = try? envelope.decode(WatchResultSummary.self) else { return }
            guard summary.schemaVersion <= WatchSchema.current else { return }
            upsertResultSummaries([summary])

        case .historySync:
            guard let sync = try? envelope.decode(WatchHistorySync.self) else { return }
            guard sync.schemaVersion <= WatchSchema.current else { return }
            upsertResultSummaries(sync.summaries)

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

    // MARK: - Internals

    private func handleRemoteCommandAck(_ ack: WatchRemoteCommandAck) {
        apply(.remoteCommandAck(ack), captureID: ack.captureID)
        if let availability = ack.availability {
            availabilityHandler(availability)
        }
        remoteCommandAckHandler(ack)
    }

    private func upsertResultSummaries(_ summaries: [WatchResultSummary]) {
        guard !summaries.isEmpty else { return }
        let timestamp = now()
        var didChange = false

        lock.lock()
        for summary in summaries where summary.schemaVersion <= WatchSchema.current {
            if var existing = records[summary.captureID] {
                let effects = WatchCaptureReducer.reduce(
                    &existing,
                    .resultReceived(summary),
                    now: timestamp
                )
                if !effects.isEmpty {
                    records[summary.captureID] = existing
                    didChange = true
                }
            } else {
                records[summary.captureID] = WatchCaptureRecord(summary: summary)
                didChange = true
            }
        }
        if didChange {
            pruneTerminalRecordsLocked()
        }
        let updatedSnapshot = didChange ? records : nil
        lock.unlock()

        if let updatedSnapshot {
            persistHandler(updatedSnapshot)
        }
    }

    /// Keeps at most `WatchResultSummary.watchHistoryLimit` (20) terminal
    /// records while never evicting active, queued, transferring, imported,
    /// or transcribing captures.
    private func pruneTerminalRecordsLocked() {
        let terminal = records.values
            .filter { $0.state == .completed || $0.state == .failed }
            .sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt {
                    return lhs.updatedAt > rhs.updatedAt
                }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        guard terminal.count > WatchResultSummary.watchHistoryLimit else { return }
        for excess in terminal.dropFirst(WatchResultSummary.watchHistoryLimit) {
            records.removeValue(forKey: excess.id)
        }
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
                sink.sendImmediate(envelope, fallbackToReliable: true, replyHandler: nil)

            case .sendSegment(let captureID, let index):
                guard
                    let record = snapshot[captureID],
                    let descriptor = record.segments.first(where: { $0.index == index }),
                    let data = segmentDataProvider(captureID, index),
                    let envelope = try? WatchTransportEnvelope.encode(descriptor, type: .segmentDescriptor)
                else { continue }
                let name = "\(captureID.uuidString)-\(String(format: "%06d", index)).m4a"
                let payload = WatchFilePayload(suggestedName: name, data: data)
                if data.count <= WatchFastFileFrame.maxFastPathSegmentBytes,
                   !record.rejectedSegmentIndices.contains(index)
                {
                    sink.sendFileImmediate(payload, envelope: envelope) { [weak self] result in
                        guard let self else { return }
                        switch result {
                        case .success(let replyEnvelope):
                            self.receive(replyEnvelope)
                        case .failure:
                            self.sink.enqueueFile(payload, envelope: envelope)
                        }
                    }
                } else {
                    sink.enqueueFile(payload, envelope: envelope)
                }
                apply(.segmentTransferScheduled(index: index), captureID: captureID)

            case .deleteLocalAudio(let captureID):
                audioDeletionHandler(captureID)
            }
        }
    }
}
