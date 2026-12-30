import Dispatch
import Foundation
#if canImport(TinyASR)
import TinyASR
#endif

/// On-Watch live streaming transcriber powered by TinyASR INT4 + Silero VAD.
///
/// Memory & thermal discipline for watchOS:
/// - Scoped to Quick Notes (`.quickDictation`) by `WatchCaptureCoordinator`.
/// - Lazily loads `TinyASRRuntime(threads: 2)` on `beginSession()` (~113 ms).
/// - Coalesces 16 kHz Float32 PCM chunks with a bounded 8-second backlog cap
///   (`128_000` samples) so audio tap callers never block and RAM stays flat.
/// - Automatically unloads `TinyASRRuntime` after 45 seconds of inactivity or
///   upon system memory pressure so idle Watch RAM returns to ~8 MiB.
final class WatchTinyASRTranscriber: WatchOnDeviceTranscribing, @unchecked Sendable {
    static let supportedPackLanguages = ["en", "ru", "uk"]
    static let maxPendingSamples = 128_000 // ~8s at 16 kHz
    static let defaultIdleUnloadDelay: TimeInterval = 45.0

    let engineIdentifier = "tinyasr-watch"

    private let modelStore: WatchTinyASRModelStore
    private let preferredLocalesProvider: @Sendable () -> [String]
    private let idleUnloadDelay: TimeInterval

    private let workQueue = DispatchQueue(
        label: "com.phequals7.muesli.watch.tinyasr.worker",
        qos: .userInitiated
    )
    private let stateLock = NSLock()

    // Lock-protected handoff between audio writer thread and TinyASR worker.
    private var _onPartialTranscript: (@Sendable (String) -> Void)?
    private var pendingSamples: [Float] = []
    private var drainScheduled = false
    private var isSessionActive = false

    // Strictly confined to `workQueue`.
    #if canImport(TinyASR)
    private var runtime: TinyASRRuntime?
    private var activeSession: TinyASRStreamingSession?
    #endif
    private var lastEmittedText = ""
    private var idleUnloadWorkItem: DispatchWorkItem?
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    init(
        modelStore: WatchTinyASRModelStore,
        idleUnloadDelay: TimeInterval = defaultIdleUnloadDelay,
        preferredLocalesProvider: @escaping @Sendable () -> [String] = { Locale.preferredLanguages }
    ) {
        self.modelStore = modelStore
        self.idleUnloadDelay = idleUnloadDelay
        self.preferredLocalesProvider = preferredLocalesProvider

        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: workQueue
        )
        source.setEventHandler { [weak self] in
            self?.unloadIfIdleLocked()
        }
        source.resume()
        self.memoryPressureSource = source
    }

    deinit {
        memoryPressureSource?.cancel()
        idleUnloadWorkItem?.cancel()
    }

    var isAvailable: Bool {
        #if canImport(TinyASR)
        return modelStore.isReady
        #else
        return false
        #endif
    }

    var onPartialTranscript: (@Sendable (String) -> Void)? {
        get { stateLock.withLock { _onPartialTranscript } }
        set { stateLock.withLock { _onPartialTranscript = newValue } }
    }

    /// Selects the closest language supported by the installed Watch pack,
    /// falling back to `"en"` (or the pack's first language).
    static func resolveLanguage(
        preferredLocales: [String] = Locale.preferredLanguages,
        supported: [String] = supportedPackLanguages
    ) -> String {
        for rawLocale in preferredLocales {
            let base = rawLocale
                .replacingOccurrences(of: "_", with: "-")
                .lowercased()
                .split(separator: "-")
                .first
                .map(String.init) ?? ""
            if let match = supported.first(where: { $0.lowercased() == base }) {
                return match
            }
        }
        if let english = supported.first(where: { $0.lowercased() == "en" }) {
            return english
        }
        return supported.first ?? "en"
    }

    func beginSession() {
        #if canImport(TinyASR)
        guard let urls = modelStore.modelURLs else { return }

        stateLock.withLock {
            pendingSamples.removeAll(keepingCapacity: true)
            drainScheduled = false
            isSessionActive = true
        }

        workQueue.async { [weak self] in
            guard let self else { return }
            self.idleUnloadWorkItem?.cancel()
            self.idleUnloadWorkItem = nil
            self.lastEmittedText = ""

            do {
                let loadedRuntime: TinyASRRuntime
                if let existing = self.runtime {
                    loadedRuntime = existing
                } else {
                    loadedRuntime = try TinyASRRuntime(
                        asrURL: urls.asr,
                        vadURL: urls.vad,
                        threads: 2
                    )
                    self.runtime = loadedRuntime
                }
                let language = Self.resolveLanguage(
                    preferredLocales: self.preferredLocalesProvider(),
                    supported: loadedRuntime.languages
                )
                self.activeSession = try loadedRuntime.makeStreamingSession(
                    language: language,
                    beam: 0,
                    lowCPU: true
                )
            } catch {
                NSLog("[WatchTinyASRTranscriber] failed to start session: \(error)")
                self.activeSession = nil
                self.stateLock.withLock {
                    self.isSessionActive = false
                    self.pendingSamples.removeAll()
                }
            }
        }
        #endif
    }

    func feedAudio(samples: [Float]) {
        #if canImport(TinyASR)
        guard !samples.isEmpty else { return }

        let shouldScheduleDrain: Bool = stateLock.withLock {
            guard isSessionActive else { return false }
            pendingSamples.append(contentsOf: samples)
            if pendingSamples.count > Self.maxPendingSamples {
                let overflow = pendingSamples.count - Self.maxPendingSamples
                pendingSamples.removeFirst(overflow)
            }
            guard !drainScheduled else { return false }
            drainScheduled = true
            return true
        }

        if shouldScheduleDrain {
            workQueue.async { [weak self] in
                self?.drainPendingSamplesOnWorkQueue()
            }
        }
        #endif
    }

    func finishSession() async -> String? {
        #if canImport(TinyASR)
        return await withCheckedContinuation { continuation in
            workQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                self.drainPendingSamplesOnWorkQueue()

                let finalText: String?
                if let session = self.activeSession {
                    let result = session.finish()
                    let trimmed = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    finalText = trimmed.isEmpty ? nil : trimmed
                } else {
                    finalText = nil
                }

                self.activeSession = nil
                self.lastEmittedText = ""
                self.stateLock.withLock {
                    self.isSessionActive = false
                    self.pendingSamples.removeAll()
                    self.drainScheduled = false
                }
                self.scheduleIdleUnloadLocked()
                continuation.resume(returning: finalText)
            }
        }
        #else
        return nil
        #endif
    }

    func cancelSession() {
        stateLock.withLock {
            isSessionActive = false
            pendingSamples.removeAll()
            drainScheduled = false
        }
        workQueue.async { [weak self] in
            guard let self else { return }
            #if canImport(TinyASR)
            self.activeSession = nil
            #endif
            self.lastEmittedText = ""
            self.scheduleIdleUnloadLocked()
        }
    }

    /// Immediately frees the loaded `TinyASRRuntime` (for example when the user
    /// removes the on-Watch model pack).
    func unloadModelImmediately() {
        stateLock.withLock {
            isSessionActive = false
            pendingSamples.removeAll()
            drainScheduled = false
        }
        workQueue.async { [weak self] in
            guard let self else { return }
            self.idleUnloadWorkItem?.cancel()
            self.idleUnloadWorkItem = nil
            #if canImport(TinyASR)
            self.activeSession = nil
            self.runtime = nil
            #endif
            self.lastEmittedText = ""
        }
    }

    // MARK: - Internals (workQueue-confined)

    #if canImport(TinyASR)
    private func drainPendingSamplesOnWorkQueue() {
        while true {
            let batch: [Float] = stateLock.withLock {
                guard !pendingSamples.isEmpty else {
                    drainScheduled = false
                    return []
                }
                let drained = pendingSamples
                pendingSamples.removeAll(keepingCapacity: true)
                return drained
            }
            guard !batch.isEmpty else { break }
            guard let session = activeSession else { continue }

            let update = session.push(batch)
            let trimmed = update.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed != lastEmittedText {
                lastEmittedText = trimmed
                let callback = stateLock.withLock { _onPartialTranscript }
                callback?(trimmed)
            }
        }
    }
    #endif

    private func scheduleIdleUnloadLocked() {
        idleUnloadWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.unloadIfIdleLocked()
        }
        idleUnloadWorkItem = item
        workQueue.asyncAfter(deadline: .now() + idleUnloadDelay, execute: item)
    }

    private func unloadIfIdleLocked() {
        #if canImport(TinyASR)
        guard activeSession == nil else { return }
        runtime = nil
        #endif
        idleUnloadWorkItem = nil
    }
}
