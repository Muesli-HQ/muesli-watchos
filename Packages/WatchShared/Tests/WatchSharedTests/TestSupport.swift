import Foundation
@testable import WatchShared

/// Lock-protected mutable box so test closures can satisfy `@Sendable`
/// under Swift 6 strict concurrency. Tests are single-threaded; this only
/// exists to make captures well-formed.
final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T

    init(_ value: T) {
        storage = value
    }

    var value: T {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func mutate(_ body: (inout T) -> Void) {
        lock.lock()
        body(&storage)
        lock.unlock()
    }
}

enum TestFixtures {
    static func segmentData(index: Int, bytes: Int = 256) -> Data {
        Data((0..<bytes).map { UInt8(($0 + index * 13) % 251) })
    }

    static func descriptor(
        captureID: UUID,
        index: Int,
        data: Data,
        isFinal: Bool = false
    ) -> WatchAudioSegmentDescriptor {
        WatchAudioSegmentDescriptor(
            captureID: captureID,
            index: index,
            byteCount: data.count,
            sha256Hex: WatchIntegrity.sha256Hex(data),
            format: WatchAudioFormat(
                sampleRateHz: 16_000,
                channelCount: 1,
                bitRatebps: 32_000
            ),
            isFinal: isFinal
        )
    }

    static func manifest(
        captureID: UUID,
        kind: WatchCaptureKind = .quickDictation,
        isFinal: Bool = true,
        expectedSegments: Int? = nil,
        schemaVersion: Int = WatchSchema.current
    ) -> WatchCaptureManifest {
        WatchCaptureManifest(
            schemaVersion: schemaVersion,
            captureID: captureID,
            kind: kind,
            startedAt: Date(timeIntervalSince1970: 1_000),
            endedAt: isFinal ? Date(timeIntervalSince1970: 1_100) : nil,
            durationSeconds: isFinal ? 100 : 0,
            source: .watch,
            expectedFinalSegmentCount: expectedSegments,
            isFinal: isFinal
        )
    }

    static func summary(
        captureID: UUID,
        kind: WatchCaptureKind = .quickDictation,
        state: WatchResultSummary.TerminalState = .completed,
        preview: String = "hello world"
    ) -> WatchResultSummary {
        WatchResultSummary(
            captureID: captureID,
            kind: kind,
            source: .watch,
            terminalState: state,
            resolvedTitle: kind.defaultTitle,
            durationSeconds: 100,
            wordCount: 2,
            transcriptPreview: preview,
            updatedAt: Date(timeIntervalSince1970: 2_000)
        )
    }
}
