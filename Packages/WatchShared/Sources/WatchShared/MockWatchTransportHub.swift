import Foundation

/// In-memory transport used by tests (and by nothing in production). It
/// models Watch Connectivity semantics closely enough to test the protocol:
///
/// - Reliable envelopes and files queue durably while "disconnected" and
///   deliver in order when connectivity returns.
/// - Context publishes are replaceable: only the latest context survives.
/// - Delivery can be duplicated or reordered for fault-injection tests.
public final class MockWatchTransportHub {
    public struct RoutedFile: Sendable, Equatable {
        public let file: WatchFilePayload
        public let envelope: WatchTransportEnvelope
    }

    public private(set) var pendingWatchToPhone: [Item] = []
    public private(set) var pendingPhoneToWatch: [Item] = []
    public private(set) var latestPhoneContext: WatchTransportEnvelope?
    public private(set) var fastFileTransfersAttempted = 0
    public private(set) var reliableFileTransfersEnqueued = 0

    public var isConnected = true
    /// Controls whether reachable `sendFileImmediate` succeeds over the
    /// `WatchFastFileFrame` fast path or returns `.notReachable` to exercise
    /// fallback to `enqueueFile`.
    public var isFastFilePathEnabled = true
    /// Guards against reentrant delivery: items routed mid-delivery are
    /// drained by the active delivery loop instead.
    private var isDelivering = false

    public var watchReceiver: (any WatchTransportReceiver)?
    public var phoneReceiver: (any WatchTransportReceiver)?

    public enum Item: Sendable, Equatable {
        case envelope(WatchTransportEnvelope)
        case file(RoutedFile)
    }

    public init() {}

    // MARK: - Sinks

    public func makeWatchSink() -> WatchTransportSink {
        Sink(
            router: { [weak self] item in
                self?.route(item, direction: .watchToPhone)
            },
            publishContext: { _ in
                // The Watch never publishes context.
            },
            isConnected: { [weak self] in
                self?.isConnected ?? false
            },
            fastFileSender: { [weak self] file, envelope, replyHandler in
                self?.handleFastFile(
                    file,
                    envelope: envelope,
                    direction: .watchToPhone,
                    replyHandler: replyHandler
                )
            }
        )
    }

    public func makePhoneSink() -> WatchTransportSink {
        Sink(
            router: { [weak self] item in
                self?.route(item, direction: .phoneToWatch)
            },
            publishContext: { [weak self] envelope in
                // Replaceable: latest wins, delivered immediately.
                self?.latestPhoneContext = envelope
                if self?.isConnected == true {
                    self?.watchReceiver?.receive(envelope)
                }
            },
            isConnected: { [weak self] in
                self?.isConnected ?? false
            },
            fastFileSender: { [weak self] file, envelope, replyHandler in
                self?.handleFastFile(
                    file,
                    envelope: envelope,
                    direction: .phoneToWatch,
                    replyHandler: replyHandler
                )
            }
        )
    }

    private enum Direction {
        case watchToPhone
        case phoneToWatch
    }

    private func route(_ item: Item, direction: Direction) {
        if case .file = item, direction == .watchToPhone {
            reliableFileTransfersEnqueued += 1
        }
        switch direction {
        case .watchToPhone:
            pendingWatchToPhone.append(item)
        case .phoneToWatch:
            pendingPhoneToWatch.append(item)
        }
        if isConnected, !isDelivering {
            deliverPending()
        }
    }

    private func handleFastFile(
        _ file: WatchFilePayload,
        envelope: WatchTransportEnvelope,
        direction: Direction,
        replyHandler: (@Sendable (Result<WatchTransportEnvelope, Error>) -> Void)?
    ) {
        guard isConnected, isFastFilePathEnabled, direction == .watchToPhone else {
            replyHandler?(.failure(WatchTransportError.notReachable))
            return
        }
        fastFileTransfersAttempted += 1
        guard let frameData = try? WatchFastFileFrame.encode(envelope: envelope, fileData: file.data) else {
            replyHandler?(.failure(WatchTransportError.payloadTooLarge))
            return
        }
        if let importSession = phoneReceiver as? WatchImportSession,
           let replyEnvelope = importSession.handleIncomingFastFileData(frameData)
        {
            replyHandler?(.success(replyEnvelope))
        } else {
            replyHandler?(.failure(WatchTransportError.invalidReply))
        }
    }

    // MARK: - Delivery

    /// Delivers everything queued, oldest first, until both queues are
    /// quiescent (items routed mid-delivery are drained by the same loop).
    public func deliverPending() {
        guard !isDelivering else { return }
        isDelivering = true
        defer { isDelivering = false }
        while !pendingWatchToPhone.isEmpty || !pendingPhoneToWatch.isEmpty {
            if !pendingWatchToPhone.isEmpty {
                let items = pendingWatchToPhone
                pendingWatchToPhone.removeAll()
                deliver(items, to: phoneReceiver)
            }
            if !pendingPhoneToWatch.isEmpty {
                let items = pendingPhoneToWatch
                pendingPhoneToWatch.removeAll()
                deliver(items, to: watchReceiver)
            }
        }
    }

    /// Delivers only the Watch → phone queue. Receipts emitted during
    /// delivery stay queued for the Watch, allowing lost-receipt tests.
    public func deliverPendingWatchToPhone() {
        guard !isDelivering else { return }
        isDelivering = true
        defer { isDelivering = false }
        let items = pendingWatchToPhone
        pendingWatchToPhone.removeAll()
        deliver(items, to: phoneReceiver)
    }

    /// Delivers only the phone → Watch queue.
    public func deliverPendingPhoneToWatch() {
        guard !isDelivering else { return }
        isDelivering = true
        defer { isDelivering = false }
        let items = pendingPhoneToWatch
        pendingPhoneToWatch.removeAll()
        deliver(items, to: watchReceiver)
    }

    /// Fault injection: deliver the oldest item twice, then the rest.
    public func deliverPendingDuplicatingFirst() {
        duplicateFirst(&pendingWatchToPhone)
        duplicateFirst(&pendingPhoneToWatch)
        deliverPending()
    }

    /// Fault injection: deliver queued items newest first.
    public func deliverPendingReordered() {
        pendingWatchToPhone.reverse()
        pendingPhoneToWatch.reverse()
        deliverPending()
    }

    public func reset() {
        pendingWatchToPhone.removeAll()
        pendingPhoneToWatch.removeAll()
        latestPhoneContext = nil
        fastFileTransfersAttempted = 0
        reliableFileTransfersEnqueued = 0
    }

    /// Fault injection: drops everything queued for the Watch (e.g. lost
    /// receipts) without delivering it.
    public func dropPendingPhoneToWatch() {
        pendingPhoneToWatch.removeAll()
    }

    /// Fault injection: drops everything queued for the phone.
    public func dropPendingWatchToPhone() {
        pendingWatchToPhone.removeAll()
    }

    private func duplicateFirst(_ queue: inout [Item]) {
        guard let first = queue.first else { return }
        queue.insert(first, at: 1)
    }

    private func deliver(_ items: [Item], to receiver: (any WatchTransportReceiver)?) {
        guard let receiver else { return }
        for item in items {
            switch item {
            case .envelope(let envelope):
                receiver.receive(envelope)
            case .file(let routed):
                receiver.receiveFile(routed.file, envelope: routed.envelope)
            }
        }
    }

    private final class Sink: WatchTransportSink, @unchecked Sendable {
        let router: (Item) -> Void
        let contextPublisher: (WatchTransportEnvelope) -> Void
        let isConnected: () -> Bool
        let fastFileSender: (
            WatchFilePayload,
            WatchTransportEnvelope,
            (@Sendable (Result<WatchTransportEnvelope, Error>) -> Void)?
        ) -> Void

        init(
            router: @escaping (Item) -> Void,
            publishContext: @escaping (WatchTransportEnvelope) -> Void,
            isConnected: @escaping () -> Bool,
            fastFileSender: @escaping (
                WatchFilePayload,
                WatchTransportEnvelope,
                (@Sendable (Result<WatchTransportEnvelope, Error>) -> Void)?
            ) -> Void
        ) {
            self.router = router
            self.contextPublisher = publishContext
            self.isConnected = isConnected
            self.fastFileSender = fastFileSender
        }

        func enqueueReliable(_ envelope: WatchTransportEnvelope) {
            router(.envelope(envelope))
        }

        func enqueueFile(_ file: WatchFilePayload, envelope: WatchTransportEnvelope) {
            router(.file(RoutedFile(file: file, envelope: envelope)))
        }

        func publishContext(_ envelope: WatchTransportEnvelope) {
            contextPublisher(envelope)
        }

        func sendImmediate(_ envelope: WatchTransportEnvelope) {
            // Immediate delivery is a reachability optimization; the mock
            // treats it as reliable so tests stay deterministic.
            router(.envelope(envelope))
        }

        func sendImmediate(
            _ envelope: WatchTransportEnvelope,
            fallbackToReliable: Bool,
            replyHandler: (@Sendable (Result<WatchTransportEnvelope, Error>) -> Void)?
        ) {
            if isConnected() {
                router(.envelope(envelope))
            } else {
                if fallbackToReliable {
                    router(.envelope(envelope))
                }
                replyHandler?(.failure(WatchTransportError.notReachable))
            }
        }

        func sendFileImmediate(
            _ file: WatchFilePayload,
            envelope: WatchTransportEnvelope,
            replyHandler: (@Sendable (Result<WatchTransportEnvelope, Error>) -> Void)?
        ) {
            fastFileSender(file, envelope, replyHandler)
        }
    }
}
