import Foundation
import WatchShared

/// Durable iPhone-side staging for Watch imports.
///
/// Layout under `Application Support/MuesliWatchHarness/Imports/<captureID>/`:
/// - `job.json` — the `WatchImportJob` (atomic write per event)
/// - `segments/NNNNNN.m4a` — integrity-verified segment copies
///
/// Incoming `WCSession` temporary files are copied here BEFORE the
/// delegate returns, so acknowledgement always reflects durable state.
final class WatchImportStore: @unchecked Sendable {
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
                .appendingPathComponent("MuesliWatchHarness", isDirectory: true)
                .appendingPathComponent("Imports", isDirectory: true)
        }
        try? fileManager.createDirectory(
            at: self.rootDirectory,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
    }

    private func captureDirectory(_ captureID: UUID) -> URL {
        rootDirectory.appendingPathComponent(captureID.uuidString, isDirectory: true)
    }

    private func segmentsDirectory(_ captureID: UUID) -> URL {
        captureDirectory(captureID).appendingPathComponent("segments", isDirectory: true)
    }

    private func jobURL(_ captureID: UUID) -> URL {
        captureDirectory(captureID).appendingPathComponent("job.json")
    }

    // MARK: - Staging

    /// Durably stages one segment. Idempotent per index: redelivery after
    /// a lost receipt overwrites the same path with identical bytes.
    @discardableResult
    func stageSegment(_ captureID: UUID, index: Int, data: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        do {
            try fileManager.createDirectory(
                at: segmentsDirectory(captureID),
                withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
            )
            let url = segmentsDirectory(captureID)
                .appendingPathComponent(String(format: "%06d.m4a", index))
            try data.write(to: url, options: .atomic)
            try fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path
            )
            return true
        } catch {
            NSLog("[WatchImportStore] staging failed for \(captureID) segment \(index): \(error)")
            return false
        }
    }

    /// Deletes staged segment files once transcription completes cleanly.
    /// Failed jobs keep their staged segments on disk so they can be inspected
    /// or retried without data loss.
    func deleteStagedSegments(_ captureID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        try? fileManager.removeItem(at: segmentsDirectory(captureID))
    }

    // MARK: - Jobs

    func save(jobs: [UUID: WatchImportJob]) {
        lock.lock()
        defer { lock.unlock() }
        for job in jobs.values {
            saveLocked(job)
        }
    }

    private func saveLocked(_ job: WatchImportJob) {
        do {
            try fileManager.createDirectory(
                at: captureDirectory(job.captureID),
                withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
            )
            let data = try WatchCoders.encoder.encode(job)
            let url = jobURL(job.captureID)
            try data.write(to: url, options: .atomic)
            try fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path
            )
        } catch {
            NSLog("[WatchImportStore] failed to save job \(job.captureID): \(error)")
        }
    }

    func loadAll() -> [UUID: WatchImportJob] {
        lock.lock()
        defer { lock.unlock() }
        guard let directories = try? fileManager.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles
        ) else {
            return [:]
        }
        var jobs: [UUID: WatchImportJob] = [:]
        for directory in directories {
            guard let captureID = UUID(uuidString: directory.lastPathComponent) else {
                continue
            }
            let url = directory.appendingPathComponent("job.json")
            guard
                let data = try? Data(contentsOf: url),
                let job = try? WatchCoders.decoder.decode(WatchImportJob.self, from: data)
            else {
                continue
            }
            jobs[captureID] = job
        }
        return jobs
    }

    /// Staged audio for a job, in segment order, for the (future) real
    /// transcription pipeline and audio-retention concatenation.
    func stagedSegmentURLs(_ captureID: UUID) -> [URL] {
        let directory = segmentsDirectory(captureID)
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles
        ) else {
            return []
        }
        return files.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}
