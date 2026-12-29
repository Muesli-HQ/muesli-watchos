import Foundation
import WatchShared

/// Durable on-Watch storage for captures.
///
/// Layout under `Application Support/MuesliWatch/Captures/<captureID>/`:
/// - `record.json` — the `WatchCaptureRecord` (atomic write per event)
/// - `segments/NNNNNN.m4a` — rotated AAC segments
///
/// All content uses `.completeUntilFirstUserAuthentication` protection:
/// encrypted at rest, but transferable once the user has unlocked since
/// boot. Writes are atomic (write-then-rename) so a crash mid-write never
/// leaves a torn record.
final class WatchCaptureStore: @unchecked Sendable {
    private let lock = NSLock()
    private let rootDirectory: URL
    private let fileManager: FileManager

    init(
        rootDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) {
        self.fileManager = fileManager
        if let rootDirectory {
            self.rootDirectory = rootDirectory
        } else {
            let support = fileManager.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? fileManager.temporaryDirectory
            self.rootDirectory = support
                .appendingPathComponent("MuesliWatch", isDirectory: true)
                .appendingPathComponent("Captures", isDirectory: true)
        }
        try? fileManager.createDirectory(
            at: self.rootDirectory,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
    }

    // MARK: - Paths

    private func captureDirectory(_ captureID: UUID) -> URL {
        rootDirectory.appendingPathComponent(captureID.uuidString, isDirectory: true)
    }

    private func segmentsDirectory(_ captureID: UUID) -> URL {
        captureDirectory(captureID).appendingPathComponent("segments", isDirectory: true)
    }

    private func recordURL(_ captureID: UUID) -> URL {
        captureDirectory(captureID).appendingPathComponent("record.json")
    }

    private func segmentURL(_ captureID: UUID, index: Int) -> URL {
        segmentsDirectory(captureID)
            .appendingPathComponent(String(format: "%06d.m4a", index))
    }

    // MARK: - Capture lifecycle

    /// The on-disk URL a recorder may write segment `index` into. The
    /// recorder writes bytes directly at this path so finalized segments
    /// never need a second copy.
    func segmentFileURL(_ captureID: UUID, index: Int) -> URL {
        segmentURL(captureID, index: index)
    }

    func createCaptureDirectory(_ captureID: UUID) throws {
        try fileManager.createDirectory(
            at: segmentsDirectory(captureID),
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
    }

    @discardableResult
    func writeSegment(_ captureID: UUID, index: Int, data: Data) throws -> URL {
        try createCaptureDirectory(captureID)
        let url = segmentURL(captureID, index: index)
        try data.write(to: url, options: .atomic)
        try fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        return url
    }

    func segmentData(_ captureID: UUID, index: Int) -> Data? {
        try? Data(contentsOf: segmentURL(captureID, index: index))
    }

    /// Explicitly applies the complete-until-first-authentication class to
    /// a file written outside the store (e.g. directly by AVAudioRecorder).
    func applyProtection(to url: URL) {
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
    }

    // MARK: - Records

    func save(records: [UUID: WatchCaptureRecord]) {
        lock.lock()
        defer { lock.unlock() }
        for record in records.values {
            saveLocked(record)
        }
    }

    func save(record: WatchCaptureRecord) {
        lock.lock()
        defer { lock.unlock() }
        saveLocked(record)
    }

    private func saveLocked(_ record: WatchCaptureRecord) {
        do {
            try createCaptureDirectory(record.id)
            let data = try WatchCoders.encoder.encode(record)
            try data.write(to: recordURL(record.id), options: .atomic)
            try fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: recordURL(record.id).path
            )
        } catch {
            // Persistence failures must never crash a recording session;
            // the next event re-attempts the write.
            NSLog("[WatchCaptureStore] failed to save record \(record.id): \(error)")
        }
    }

    func loadAll() -> [UUID: WatchCaptureRecord] {
        lock.lock()
        defer { lock.unlock() }
        guard let directories = try? fileManager.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles
        ) else {
            return [:]
        }

        var records: [UUID: WatchCaptureRecord] = [:]
        for directory in directories {
            guard let captureID = UUID(uuidString: directory.lastPathComponent) else {
                continue
            }
            let url = directory.appendingPathComponent("record.json")
            guard
                let data = try? Data(contentsOf: url),
                let record = try? WatchCoders.decoder.decode(
                    WatchCaptureRecord.self,
                    from: data
                )
            else {
                continue
            }
            records[captureID] = record
        }
        return records
    }

    // MARK: - Deletion

    /// Removes local audio for a capture. Called ONLY after the iPhone's
    /// durable import receipt. The record itself is retained for history.
    func deleteAudio(_ captureID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        try? fileManager.removeItem(at: segmentsDirectory(captureID))
    }

    func deleteCapture(_ captureID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        try? fileManager.removeItem(at: captureDirectory(captureID))
    }

    /// Keeps the 20 most recent Watch-originated captures. Only records
    /// whose audio is already released (imported or terminal) are pruned —
    /// in-flight captures are never touched.
    func pruneToHistoryLimit(_ limit: Int = WatchResultSummary.watchHistoryLimit) {
        lock.lock()
        defer { lock.unlock() }
        let records = loadAllUnlocked()
        let prunable = records.values
            .filter { !$0.state.retainsLocalAudio }
            .sorted { $0.updatedAt > $1.updatedAt }
        guard prunable.count > limit else { return }
        for record in prunable.dropFirst(limit) {
            try? fileManager.removeItem(at: captureDirectory(record.id))
        }
    }

    private func loadAllUnlocked() -> [UUID: WatchCaptureRecord] {
        guard let directories = try? fileManager.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles
        ) else {
            return [:]
        }
        var records: [UUID: WatchCaptureRecord] = [:]
        for directory in directories {
            guard let captureID = UUID(uuidString: directory.lastPathComponent) else {
                continue
            }
            let url = directory.appendingPathComponent("record.json")
            guard
                let data = try? Data(contentsOf: url),
                let record = try? WatchCoders.decoder.decode(
                    WatchCaptureRecord.self,
                    from: data
                )
            else {
                continue
            }
            records[captureID] = record
        }
        return records
    }

    // MARK: - Capacity

    var availableBytes: Int64 {
        let url = rootDirectory
        guard
            let values = try? url.resourceValues(forKeys: [
                .volumeAvailableCapacityKey
            ]),
            let capacity = values.volumeAvailableCapacity
        else {
            return .max
        }
        return Int64(capacity)
    }
}
