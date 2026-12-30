import Foundation
#if canImport(TinyASR)
import TinyASR
#endif

/// Manages durable on-Watch storage and streaming download/decompression for
/// the default TinyASR Quick Notes pack (`en-ru-uk.tzf` + `silero_vad.onnx`).
///
/// Layout under `Application Support/MuesliWatch/Models/TinyASR/en-ru-uk/`:
/// - `en-ru-uk.tzf`
/// - `silero_vad.onnx`
///
/// All files use `.completeUntilFirstUserAuthentication` protection and are
/// excluded from iCloud/iTunes backup.
@MainActor
final class WatchTinyASRModelStore: ObservableObject {
    enum State: Equatable, Sendable {
        case notDownloaded
        case downloading(progress: Double, label: String)
        case ready(packID: String, sizeBytes: Int64)
        case failed(String)
    }

    nonisolated static let defaultPackID = "en-ru-uk"
    nonisolated static let repository = "TelegramMessenger/TinyASR"
    nonisolated static let revision = "72d3693c9cebc8e41cdcf687e4d3c7f7dab0c92e"
    nonisolated static let asrFileName = "en-ru-uk.tzf"
    nonisolated static let vadFileName = "silero_vad.onnx"

    nonisolated static var asrRemoteURL: URL {
        URL(
            string: "https://huggingface.co/\(repository)/resolve/\(revision)/models/\(asrFileName).gz"
        )!
    }

    nonisolated static var vadRemoteURL: URL {
        URL(
            string: "https://huggingface.co/\(repository)/resolve/\(revision)/models/\(vadFileName).gz"
        )!
    }

    @Published private(set) var state: State = .notDownloaded

    nonisolated let packDirectory: URL
    private let fileManager: FileManager
    private nonisolated let modelURLsBox = LockedModelURLs()
    private var downloadTask: Task<Void, Never>?
    private var activeDownloader: StreamingAssetDownloader?

    nonisolated var asrURL: URL {
        packDirectory.appendingPathComponent(Self.asrFileName)
    }

    nonisolated var vadURL: URL {
        packDirectory.appendingPathComponent(Self.vadFileName)
    }

    init(
        rootDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) {
        self.fileManager = fileManager
        if let rootDirectory {
            self.packDirectory = rootDirectory
                .appendingPathComponent(Self.defaultPackID, isDirectory: true)
        } else {
            let support = fileManager.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? fileManager.temporaryDirectory
            self.packDirectory = support
                .appendingPathComponent("MuesliWatch", isDirectory: true)
                .appendingPathComponent("Models", isDirectory: true)
                .appendingPathComponent("TinyASR", isDirectory: true)
                .appendingPathComponent(Self.defaultPackID, isDirectory: true)
        }
        refreshStateFromDisk()
    }

    nonisolated var isReady: Bool {
        modelURLsBox.get() != nil
    }

    nonisolated var modelURLs: (asr: URL, vad: URL)? {
        modelURLsBox.get()
    }

    // MARK: - Download & Lifecycle

    func downloadDefaultPack() {
        guard case .downloading = state else {
            startDownload()
            return
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        activeDownloader?.cancel()
        activeDownloader = nil
        cleanupStagingFiles()
        refreshStateFromDisk()
    }

    func removeModel() {
        downloadTask?.cancel()
        downloadTask = nil
        activeDownloader?.cancel()
        activeDownloader = nil
        try? fileManager.removeItem(at: packDirectory)
        updateCachedModelURLs(nil)
        state = .notDownloaded
    }

    /// Installs already-present local `.tzf`/`.onnx` (or `.gz`) files atomically
    /// into the store. Used by tests and future companion model push.
    func installLocalFiles(asrSourceURL: URL, vadSourceURL: URL) throws {
        try ensurePackDirectory()
        let stagingVAD = packDirectory.appendingPathComponent(".\(Self.vadFileName).staging")
        let stagingASR = packDirectory.appendingPathComponent(".\(Self.asrFileName).staging")
        defer {
            try? fileManager.removeItem(at: stagingVAD)
            try? fileManager.removeItem(at: stagingASR)
        }

        try Self.materializeAsset(from: vadSourceURL, to: stagingVAD)
        try Self.materializeAsset(from: asrSourceURL, to: stagingASR)
        try Self.commitAtomically(stagingURL: stagingVAD, destinationURL: vadURL)
        try Self.commitAtomically(stagingURL: stagingASR, destinationURL: asrURL)
        refreshStateFromDisk()
    }

    // MARK: - Internals

    private func startDownload() {
        #if canImport(TinyASR)
        state = .downloading(progress: 0.01, label: "Downloading…")
        let packDir = packDirectory
        let targetVAD = vadURL
        let targetASR = asrURL

        downloadTask = Task { [weak self] in
            guard let self else { return }
            do {
                try self.ensurePackDirectory()

                // 1. Download & unpack Silero VAD (~1.9 MB, weight 6%).
                self.state = .downloading(progress: 0.02, label: "Downloading VAD…")
                let vadGZ = try await self.downloadFile(from: Self.vadRemoteURL) { [weak self] fraction in
                    Task { @MainActor in
                        guard let self, case .downloading = self.state else { return }
                        self.state = .downloading(
                            progress: 0.02 + fraction * 0.05,
                            label: "Downloading VAD…"
                        )
                    }
                }
                defer { try? FileManager.default.removeItem(at: vadGZ) }

                try Task.checkCancellation()
                let stagingVAD = packDir.appendingPathComponent(".\(Self.vadFileName).staging")
                try await Task.detached(priority: .userInitiated) {
                    _ = try TinyASRGzip.decompressFile(at: vadGZ, to: stagingVAD)
                }.value

                // 2. Download & unpack en-ru-uk.tzf.gz (~33.4 MB, weight 89%).
                self.state = .downloading(progress: 0.08, label: "Downloading model…")
                let asrGZ = try await self.downloadFile(from: Self.asrRemoteURL) { [weak self] fraction in
                    Task { @MainActor in
                        guard let self, case .downloading = self.state else { return }
                        self.state = .downloading(
                            progress: 0.08 + fraction * 0.86,
                            label: "Downloading model…"
                        )
                    }
                }
                defer { try? FileManager.default.removeItem(at: asrGZ) }

                try Task.checkCancellation()
                self.state = .downloading(progress: 0.96, label: "Unpacking…")
                let stagingASR = packDir.appendingPathComponent(".\(Self.asrFileName).staging")
                try await Task.detached(priority: .userInitiated) {
                    _ = try TinyASRGzip.decompressFile(at: asrGZ, to: stagingASR)
                    try Self.commitAtomically(stagingURL: stagingVAD, destinationURL: targetVAD)
                    try Self.commitAtomically(stagingURL: stagingASR, destinationURL: targetASR)
                }.value

                self.downloadTask = nil
                self.activeDownloader = nil
                self.refreshStateFromDisk()
            } catch is CancellationError {
                self.cleanupStagingFiles()
                self.downloadTask = nil
                self.activeDownloader = nil
                self.refreshStateFromDisk()
            } catch {
                self.cleanupStagingFiles()
                self.downloadTask = nil
                self.activeDownloader = nil
                self.updateCachedModelURLs(nil)
                self.state = .failed(Self.friendlyErrorMessage(for: error))
            }
        }
        #else
        state = .failed("TinyASR engine unavailable in this build.")
        #endif
    }

    private func downloadFile(
        from remoteURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let downloader = StreamingAssetDownloader(onProgress: onProgress)
        activeDownloader = downloader
        defer {
            if activeDownloader === downloader {
                activeDownloader = nil
            }
        }
        return try await downloader.download(from: remoteURL)
    }

    private func refreshStateFromDisk() {
        let asrSize = fileSize(at: asrURL)
        let vadSize = fileSize(at: vadURL)
        if let asrSize, asrSize > 0, let vadSize, vadSize > 0 {
            updateCachedModelURLs((asr: asrURL, vad: vadURL))
            state = .ready(packID: Self.defaultPackID, sizeBytes: asrSize + vadSize)
        } else {
            updateCachedModelURLs(nil)
            state = .notDownloaded
        }
    }

    private func updateCachedModelURLs(_ urls: (asr: URL, vad: URL)?) {
        modelURLsBox.set(urls)
    }

    private func ensurePackDirectory() throws {
        try fileManager.createDirectory(
            at: packDirectory,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableDir = packDirectory
        try? mutableDir.setResourceValues(resourceValues)
    }

    private func cleanupStagingFiles() {
        let stagingVAD = packDirectory.appendingPathComponent(".\(Self.vadFileName).staging")
        let stagingASR = packDirectory.appendingPathComponent(".\(Self.asrFileName).staging")
        try? fileManager.removeItem(at: stagingVAD)
        try? fileManager.removeItem(at: stagingASR)
    }

    private func fileSize(at url: URL) -> Int64? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let number = attributes[.size] as? NSNumber
        else { return nil }
        return number.int64Value
    }

    private nonisolated static func materializeAsset(from sourceURL: URL, to destinationURL: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        if sourceURL.pathExtension.lowercased() == "gz" {
            #if canImport(TinyASR)
            _ = try TinyASRGzip.decompressFile(at: sourceURL, to: destinationURL)
            #else
            throw NSError(
                domain: "com.phequals7.muesli.watch.tinyasr",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "TinyASR gzip support unavailable"]
            )
            #endif
        } else {
            try fm.copyItem(at: sourceURL, to: destinationURL)
        }
    }

    private nonisolated static func commitAtomically(stagingURL: URL, destinationURL: URL) throws {
        let fm = FileManager.default
        try? fm.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: stagingURL.path
        )
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableStaging = stagingURL
        try? mutableStaging.setResourceValues(values)

        if fm.fileExists(atPath: destinationURL.path) {
            _ = try fm.replaceItemAt(destinationURL, withItemAt: stagingURL)
        } else {
            try fm.moveItem(at: stagingURL, to: destinationURL)
        }
        try? fm.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: destinationURL.path
        )
        var mutableDestination = destinationURL
        try? mutableDestination.setResourceValues(values)
    }

    private static func friendlyErrorMessage(for error: Error) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost:
                return "No connection — try on Wi-Fi"
            case .timedOut:
                return "Download timed out"
            default:
                return "Download failed"
            }
        }
        return "Download failed"
    }

    #if DEBUG
    func setDebugPreviewState(_ previewState: State) {
        if case .ready = previewState {
            updateCachedModelURLs((asr: asrURL, vad: vadURL))
        } else {
            updateCachedModelURLs(nil)
        }
        state = previewState
    }
    #endif
}

// MARK: - Lock-Protected Model URLs Box

private final class LockedModelURLs: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: (asr: URL, vad: URL)?

    func get() -> (asr: URL, vad: URL)? {
        lock.withLock { urls }
    }

    func set(_ newValue: (asr: URL, vad: URL)?) {
        lock.withLock { urls = newValue }
    }
}

// MARK: - Streaming URLSession Download Helper

private final class StreamingAssetDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let onProgress: @Sendable (Double) -> Void
    private var continuation: CheckedContinuation<URL, Error>?
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var isCancelled = false

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
        super.init()
    }

    func download(from remoteURL: URL) async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    if isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.continuation = continuation
                    let config = URLSessionConfiguration.ephemeral
                    config.waitsForConnectivity = true
                    config.timeoutIntervalForRequest = 60
                    config.timeoutIntervalForResource = 600
                    let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
                    let task = session.downloadTask(with: remoteURL)
                    self.session = session
                    self.task = task
                    task.resume()
                }
            }
        } onCancel: { [weak self] in
            self?.cancel()
        }
    }

    func cancel() {
        let (activeTask, activeSession, pending) = lock.withLock {
            () -> (URLSessionDownloadTask?, URLSession?, CheckedContinuation<URL, Error>?) in
            isCancelled = true
            let currentTask = task
            let currentSession = session
            let currentContinuation = continuation
            task = nil
            session = nil
            continuation = nil
            return (currentTask, currentSession, currentContinuation)
        }
        activeTask?.cancel()
        activeSession?.invalidateAndCancel()
        pending?.resume(throwing: CancellationError())
    }

    // MARK: - URLSessionDownloadDelegate

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        onProgress(fraction)
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let httpResponse = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(httpResponse.statusCode)
        {
            finish(with: .failure(URLError(.badServerResponse)))
            return
        }

        // Move the downloaded file out of URLSession's ephemeral location
        // before returning from the delegate callback.
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinyasr-\(UUID().uuidString).gz")
        do {
            try FileManager.default.moveItem(at: location, to: destination)
            finish(with: .success(destination))
        } catch {
            finish(with: .failure(error))
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if let error {
            finish(with: .failure(error))
        }
    }

    private func finish(with result: Result<URL, Error>) {
        let (pending, activeSession) = lock.withLock {
            () -> (CheckedContinuation<URL, Error>?, URLSession?) in
            let currentContinuation = continuation
            let currentSession = session
            continuation = nil
            task = nil
            session = nil
            return (currentContinuation, currentSession)
        }
        activeSession?.finishTasksAndInvalidate()
        if let pending {
            pending.resume(with: result)
        } else if case .success(let orphanedURL) = result {
            try? FileManager.default.removeItem(at: orphanedURL)
        }
    }
}
