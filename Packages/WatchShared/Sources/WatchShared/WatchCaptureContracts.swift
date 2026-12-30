import Foundation

/// Versioned cross-device contracts for Muesli Apple Watch capture.
///
/// Every payload exchanged between the Watch and the paired iPhone is a
/// `Codable`, `Sendable`, `Equatable` value carrying an explicit schema
/// version. Receivers must reject payloads whose schema version they do
/// not understand rather than silently dropping fields.
public enum WatchSchema {
    /// The schema version locked for the first release of the protocol.
    public static let current = 1
}

// MARK: - Capture classification

/// Content kinds mirror `RecordingSessionKind` in muesli-ios. Watch capture
/// deliberately reuses `.quickDictation` and `.meeting`; no parallel content
/// types are introduced.
public enum WatchCaptureKind: String, Codable, Sendable, Equatable, CaseIterable {
    case quickDictation
    case meeting

    public var defaultTitle: String {
        switch self {
        case .quickDictation:
            "Quick Dictation"
        case .meeting:
            "Meeting"
        }
    }
}

/// The physical microphone that produced the audio.
public enum WatchCaptureDevice: String, Codable, Sendable, Equatable {
    /// The Apple Watch microphone recorded locally on the Watch.
    case watchMicrophone
    /// The paired iPhone microphone, started remotely from the Watch.
    case pairedIPhoneMicrophone
}

/// Persisted `RecordingSession.source` strings. These values are written
/// verbatim into the iPhone store and feed `SyncOrigin` classification.
public enum WatchCaptureSource: String, Codable, Sendable, Equatable {
    /// Watch-mic capture → `source = "watch"`.
    case watch
    /// Watch-initiated iPhone-mic capture → `source = "watch-remote-iphone"`.
    case watchRemoteIPhone = "watch-remote-iphone"

    public var recordingSessionSource: String { rawValue }
}

// MARK: - Audio format

/// The negotiated on-disk audio format. The Watch requests mono AAC-LC
/// `.m4a` at 16 kHz / 32 kbps, but the persisted descriptor records what
/// was actually negotiated so the iPhone imports the real thing.
public struct WatchAudioFormat: Codable, Sendable, Equatable {
    public var container: String
    public var codec: String
    public var sampleRateHz: Double
    public var channelCount: Int
    public var bitRatebps: Int?

    public init(
        container: String = "m4a",
        codec: String = "aac-lc",
        sampleRateHz: Double,
        channelCount: Int,
        bitRatebps: Int? = nil
    ) {
        self.container = container
        self.codec = codec
        self.sampleRateHz = sampleRateHz
        self.channelCount = channelCount
        self.bitRatebps = bitRatebps
    }
}

// MARK: - WatchCaptureManifest

/// Declares a capture to the paired iPhone. While recording is in progress
/// the manifest is interim (`isFinal == false`); the final manifest pins
/// `expectedFinalSegmentCount`, which the iPhone uses to detect and repair
/// missing segments before any transcription begins.
///
/// When an on-Watch engine transcribes a Quick Note locally, it may attach
/// `onWatchTranscript` and `onWatchEngineIdentifier`. A final manifest with
/// `expectedFinalSegmentCount == 0` and a non-empty `onWatchTranscript` is a
/// valid text-only Watch capture; a zero-segment manifest with no transcript
/// is still rejected from staging to guard against premature audio deletion.
public struct WatchCaptureManifest: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var captureID: UUID
    public var kind: WatchCaptureKind
    public var captureDevice: WatchCaptureDevice
    public var title: String?
    public var startedAt: Date
    public var endedAt: Date?
    public var durationSeconds: Double
    public var source: WatchCaptureSource
    public var expectedFinalSegmentCount: Int?
    public var isFinal: Bool
    public var onWatchTranscript: String?
    public var onWatchEngineIdentifier: String?

    public init(
        schemaVersion: Int = WatchSchema.current,
        captureID: UUID,
        kind: WatchCaptureKind,
        captureDevice: WatchCaptureDevice = .watchMicrophone,
        title: String? = nil,
        startedAt: Date,
        endedAt: Date? = nil,
        durationSeconds: Double = 0,
        source: WatchCaptureSource = .watch,
        expectedFinalSegmentCount: Int? = nil,
        isFinal: Bool = false,
        onWatchTranscript: String? = nil,
        onWatchEngineIdentifier: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.captureID = captureID
        self.kind = kind
        self.captureDevice = captureDevice
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.durationSeconds = durationSeconds
        self.source = source
        self.expectedFinalSegmentCount = expectedFinalSegmentCount
        self.isFinal = isFinal
        self.onWatchTranscript = onWatchTranscript
        self.onWatchEngineIdentifier = onWatchEngineIdentifier
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        captureID = try container.decode(UUID.self, forKey: .captureID)
        kind = try container.decode(WatchCaptureKind.self, forKey: .kind)
        captureDevice = try container.decode(WatchCaptureDevice.self, forKey: .captureDevice)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        startedAt = try container.decode(Date.self, forKey: .startedAt)
        endedAt = try container.decodeIfPresent(Date.self, forKey: .endedAt)
        durationSeconds = try container.decode(Double.self, forKey: .durationSeconds)
        source = try container.decode(WatchCaptureSource.self, forKey: .source)
        expectedFinalSegmentCount = try container.decodeIfPresent(Int.self, forKey: .expectedFinalSegmentCount)
        isFinal = try container.decode(Bool.self, forKey: .isFinal)
        onWatchTranscript = try container.decodeIfPresent(String.self, forKey: .onWatchTranscript)
        onWatchEngineIdentifier = try container.decodeIfPresent(String.self, forKey: .onWatchEngineIdentifier)
    }

    public var resolvedTitle: String {
        title ?? kind.defaultTitle
    }

    /// Whether `onWatchTranscript` contains non-whitespace text.
    public var hasNonEmptyOnWatchTranscript: Bool {
        guard let text = onWatchTranscript?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return !text.isEmpty
    }

    /// Whether this manifest declares a valid text-only Watch capture
    /// (final, zero audio segments expected, and a non-empty local transcript).
    public var isTextOnlyOnWatchCapture: Bool {
        isFinal && (expectedFinalSegmentCount ?? 0) == 0 && hasNonEmptyOnWatchTranscript
    }

    /// Whether this capture expects audio segments to be transferred and
    /// verified. Returns `false` only for valid text-only Watch captures;
    /// zero-segment manifests without a transcript still report `true` so
    /// staging cannot complete prematurely.
    public var hasAudioSegments: Bool {
        !isTextOnlyOnWatchCapture
    }
}

// MARK: - WatchAudioSegmentDescriptor

/// Describes one ordered AAC segment. `sha256Hex` and `byteCount` are the
/// integrity contract: the iPhone must verify both before acknowledging.
public struct WatchAudioSegmentDescriptor: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var captureID: UUID
    public var index: Int
    public var byteCount: Int
    public var sha256Hex: String
    public var format: WatchAudioFormat
    public var isFinal: Bool

    public init(
        schemaVersion: Int = WatchSchema.current,
        captureID: UUID,
        index: Int,
        byteCount: Int,
        sha256Hex: String,
        format: WatchAudioFormat,
        isFinal: Bool
    ) {
        self.schemaVersion = schemaVersion
        self.captureID = captureID
        self.index = index
        self.byteCount = byteCount
        self.sha256Hex = sha256Hex
        self.format = format
        self.isFinal = isFinal
    }
}

// MARK: - WatchTransferReceipt

/// The iPhone's acknowledgement. A segment receipt means the segment was
/// durably staged and integrity-checked. An `importComplete` receipt is the
/// durable import receipt: only after it arrives may the Watch delete its
/// local audio.
public struct WatchTransferReceipt: Codable, Sendable, Equatable {
    public enum Subject: Codable, Sendable, Equatable {
        case segment(captureID: UUID, index: Int)
        case importComplete(captureID: UUID)
    }

    public enum Verdict: String, Codable, Sendable, Equatable {
        case accepted
        case rejected
    }

    public enum Reason: String, Codable, Sendable, Equatable {
        /// Fresh segment verified and staged.
        case verified
        /// Segment was already staged; re-acknowledged without reimporting.
        case duplicateAccepted
        /// Byte count or SHA-256 did not match the descriptor.
        case integrityMismatch
        /// Payload schema version is newer than the receiver understands.
        case unsupportedSchema
        /// Receiver is temporarily unable to import; sender should retry.
        case retryLater
        /// Receipt references a capture the receiver does not know.
        case captureUnknown
    }

    public var schemaVersion: Int
    public var subject: Subject
    public var verdict: Verdict
    public var reason: Reason
    public var issuedAt: Date

    public init(
        schemaVersion: Int = WatchSchema.current,
        subject: Subject,
        verdict: Verdict,
        reason: Reason,
        issuedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.subject = subject
        self.verdict = verdict
        self.reason = reason
        self.issuedAt = issuedAt
    }
}

// MARK: - WatchRemoteCommand

/// Idempotent command for iPhone-owned capture. `commandID` is the
/// idempotency key: redelivery of the same command must not start, stop,
/// or cancel twice.
public struct WatchRemoteCommand: Codable, Sendable, Equatable {
    public enum Action: String, Codable, Sendable, Equatable {
        case startRecording
        case stopRecording
        case cancelRecording
    }

    public var schemaVersion: Int
    public var commandID: UUID
    public var captureID: UUID
    public var kind: WatchCaptureKind
    public var action: Action
    public var issuedAt: Date
    public var title: String?

    public init(
        schemaVersion: Int = WatchSchema.current,
        commandID: UUID = UUID(),
        captureID: UUID,
        kind: WatchCaptureKind,
        action: Action,
        issuedAt: Date = Date(),
        title: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.commandID = commandID
        self.captureID = captureID
        self.kind = kind
        self.action = action
        self.issuedAt = issuedAt
        self.title = title
    }
}

// MARK: - WatchRemoteCommandAck

/// iPhone → Watch acknowledgement for a `WatchRemoteCommand`. Delivered via
/// `WCSession.sendMessage` reply handler when reachable and/or reliably over
/// `transferUserInfo` for fallback commands.
public struct WatchRemoteCommandAck: Codable, Sendable, Equatable {
    public enum Reason: String, Codable, Sendable, Equatable, CaseIterable {
        case started
        case stopped
        case cancelled
        case duplicateAccepted
        case phoneBusy
        case microphoneUnauthorized
        case engineUnavailable
        case backgroundUnavailable
        case captureNotFound
        case unsupportedSchema
    }

    public var schemaVersion: Int
    public var commandID: UUID
    public var captureID: UUID
    public var action: WatchRemoteCommand.Action
    public var accepted: Bool
    public var reason: Reason
    public var availability: WatchPhoneAvailability?
    public var issuedAt: Date

    public init(
        schemaVersion: Int = WatchSchema.current,
        commandID: UUID,
        captureID: UUID,
        action: WatchRemoteCommand.Action,
        accepted: Bool,
        reason: Reason,
        availability: WatchPhoneAvailability? = nil,
        issuedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.commandID = commandID
        self.captureID = captureID
        self.action = action
        self.accepted = accepted
        self.reason = reason
        self.availability = availability
        self.issuedAt = issuedAt
    }
}

// MARK: - WatchPhoneAvailability

/// Replaceable readiness state published via `updateApplicationContext`.
/// The Watch only offers iPhone Mic capture when the phone reports itself
/// reachable, microphone-authorized, idle, and able to start immediately.
public struct WatchPhoneAvailability: Codable, Sendable, Equatable {
    public enum MicrophoneReadiness: String, Codable, Sendable, Equatable {
        /// Reachable, authorized, idle, able to start immediately.
        case ready
        case microphoneUnauthorized
        case recorderBusy
        case engineBusy
        case unavailable
    }

    public var schemaVersion: Int
    public var isReachable: Bool
    public var microphoneReadiness: MicrophoneReadiness
    public var activeCaptureID: UUID?
    public var updatedAt: Date

    public init(
        schemaVersion: Int = WatchSchema.current,
        isReachable: Bool,
        microphoneReadiness: MicrophoneReadiness,
        activeCaptureID: UUID? = nil,
        updatedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.isReachable = isReachable
        self.microphoneReadiness = microphoneReadiness
        self.activeCaptureID = activeCaptureID
        self.updatedAt = updatedAt
    }

    /// Whether the Watch UI may offer the iPhone Mic option at all.
    public var canOfferRemoteMicrophone: Bool {
        isReachable && microphoneReadiness == .ready && activeCaptureID == nil
    }
}

// MARK: - WatchCaptureStatusUpdate

/// Phone → Watch progress signal advancing the Watch-side state machine
/// through `imported` and `transcribing` before the terminal result lands.
public struct WatchCaptureStatusUpdate: Codable, Sendable, Equatable {
    public enum RemotePhase: String, Codable, Sendable, Equatable {
        case imported
        case transcribing
    }

    public var schemaVersion: Int
    public var captureID: UUID
    public var phase: RemotePhase
    public var updatedAt: Date

    public init(
        schemaVersion: Int = WatchSchema.current,
        captureID: UUID,
        phase: RemotePhase,
        updatedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.captureID = captureID
        self.phase = phase
        self.updatedAt = updatedAt
    }
}

// MARK: - WatchSegmentReRequest

/// Phone → Watch durable repair request for segments that never arrived or
/// failed integrity. Sent over `transferUserInfo` so it survives suspension.
public struct WatchSegmentReRequest: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var captureID: UUID
    public var indices: [Int]
    public var issuedAt: Date

    public init(
        schemaVersion: Int = WatchSchema.current,
        captureID: UUID,
        indices: [Int],
        issuedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.captureID = captureID
        self.indices = indices.sorted()
        self.issuedAt = issuedAt
    }
}

// MARK: - WatchResultSummary

/// Terminal result pushed to the Watch. Previews are intentionally bounded:
/// voice notes show up to 600 transcript characters; meetings surface
/// title, duration, word count, and status only.
public struct WatchResultSummary: Codable, Sendable, Equatable, Identifiable {
    public enum TerminalState: String, Codable, Sendable, Equatable {
        case completed
        case failed
    }

    public static let transcriptPreviewLimit = 600
    public static let watchHistoryLimit = 20

    public var schemaVersion: Int
    public var captureID: UUID
    public var kind: WatchCaptureKind
    public var source: WatchCaptureSource
    public var terminalState: TerminalState
    public var resolvedTitle: String
    public var durationSeconds: Double
    public var wordCount: Int
    public var transcriptPreview: String
    public var failureReason: String?
    public var updatedAt: Date

    public var id: UUID { captureID }

    public init(
        schemaVersion: Int = WatchSchema.current,
        captureID: UUID,
        kind: WatchCaptureKind,
        source: WatchCaptureSource,
        terminalState: TerminalState,
        resolvedTitle: String,
        durationSeconds: Double,
        wordCount: Int,
        transcriptPreview: String = "",
        failureReason: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.captureID = captureID
        self.kind = kind
        self.source = source
        self.terminalState = terminalState
        self.resolvedTitle = resolvedTitle
        self.durationSeconds = durationSeconds
        self.wordCount = wordCount
        self.transcriptPreview = Self.bounded(transcriptPreview, kind: kind)
        self.failureReason = failureReason
        self.updatedAt = updatedAt
    }

    /// Voice notes keep up to 600 transcript characters; meetings carry no
    /// transcript body on the Watch.
    public static func bounded(_ transcript: String, kind: WatchCaptureKind) -> String {
        guard kind == .quickDictation else { return "" }
        guard transcript.count > transcriptPreviewLimit else { return transcript }
        return String(transcript.prefix(transcriptPreviewLimit))
    }
}

// MARK: - WatchHistorySync

/// Phone → Watch batch sync of up to 20 most recent Watch-originated
/// result summaries so Watch history converges after reinstalls, remote
/// iPhone captures, or iPhone-side retries.
public struct WatchHistorySync: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var summaries: [WatchResultSummary]
    public var updatedAt: Date

    public init(
        schemaVersion: Int = WatchSchema.current,
        summaries: [WatchResultSummary],
        updatedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.summaries = Array(
            summaries
                .sorted { lhs, rhs in
                    if lhs.updatedAt != rhs.updatedAt {
                        return lhs.updatedAt > rhs.updatedAt
                    }
                    return lhs.captureID.uuidString < rhs.captureID.uuidString
                }
                .prefix(WatchResultSummary.watchHistoryLimit)
        )
        self.updatedAt = updatedAt
    }
}

// MARK: - WatchSegmentTransferKey

/// Identifies a single audio segment transfer in flight (for example from
/// `WCSession.outstandingFileTransfers`) so relaunch reconciliation does
/// not enqueue duplicate file transfers.
public struct WatchSegmentTransferKey: Hashable, Sendable {
    public var captureID: UUID
    public var index: Int

    public init(captureID: UUID, index: Int) {
        self.captureID = captureID
        self.index = index
    }

    public init?(envelope: WatchTransportEnvelope) {
        guard
            envelope.type == .segmentDescriptor,
            let descriptor = try? envelope.decode(WatchAudioSegmentDescriptor.self)
        else {
            return nil
        }
        self.captureID = descriptor.captureID
        self.index = descriptor.index
    }

    public init?(metadata: [String: Any]) {
        guard let envelope = WatchTransportEnvelope(dictionary: metadata) else {
            return nil
        }
        self.init(envelope: envelope)
    }
}
