import Foundation
import XCTest
@testable import Muesli

final class WatchTinyASRTests: XCTestCase {
    private var temporaryRoot: URL!

    override func setUpWithError() throws {
        temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchTinyASRTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temporaryRoot)
    }

    @MainActor
    func testModelStoreStartsNotDownloadedAndTracksInstallAndRemove() throws {
        let store = WatchTinyASRModelStore(rootDirectory: temporaryRoot)
        XCTAssertEqual(store.state, .notDownloaded)
        XCTAssertFalse(store.isReady)
        XCTAssertNil(store.modelURLs)

        let sourceDir = temporaryRoot.appendingPathComponent("sources", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let fakeASR = sourceDir.appendingPathComponent("en-ru-uk.tzf")
        let fakeVAD = sourceDir.appendingPathComponent("silero_vad.onnx")
        try Data(repeating: 0x41, count: 1024).write(to: fakeASR)
        try Data(repeating: 0x42, count: 256).write(to: fakeVAD)

        try store.installLocalFiles(asrSourceURL: fakeASR, vadSourceURL: fakeVAD)

        XCTAssertTrue(store.isReady)
        XCTAssertEqual(store.state, .ready(packID: WatchTinyASRModelStore.defaultPackID, sizeBytes: 1280))
        let urls = try XCTUnwrap(store.modelURLs)
        XCTAssertTrue(FileManager.default.fileExists(atPath: urls.asr.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: urls.vad.path))

        let backupValues = try urls.asr.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(backupValues.isExcludedFromBackup, true)

        // Reload from disk with a fresh store instance.
        let reloaded = WatchTinyASRModelStore(rootDirectory: temporaryRoot)
        XCTAssertTrue(reloaded.isReady)
        XCTAssertEqual(reloaded.state, .ready(packID: WatchTinyASRModelStore.defaultPackID, sizeBytes: 1280))

        reloaded.removeModel()
        XCTAssertFalse(reloaded.isReady)
        XCTAssertEqual(reloaded.state, .notDownloaded)
        XCTAssertNil(reloaded.modelURLs)
    }

    func testLanguageResolutionMatchesSupportedPackLanguages() {
        XCTAssertEqual(
            WatchTinyASRTranscriber.resolveLanguage(preferredLocales: ["en-US"]),
            "en"
        )
        XCTAssertEqual(
            WatchTinyASRTranscriber.resolveLanguage(preferredLocales: ["ru-RU", "en-US"]),
            "ru"
        )
        XCTAssertEqual(
            WatchTinyASRTranscriber.resolveLanguage(preferredLocales: ["uk_UA"]),
            "uk"
        )
        XCTAssertEqual(
            WatchTinyASRTranscriber.resolveLanguage(preferredLocales: ["ja-JP", "fr-FR"]),
            "en"
        )
    }

    @MainActor
    func testTranscriberUnavailableWithoutModelReturnsNilGracefully() async {
        let store = WatchTinyASRModelStore(rootDirectory: temporaryRoot)
        let transcriber = WatchTinyASRTranscriber(modelStore: store, idleUnloadDelay: 1.0)

        XCTAssertFalse(transcriber.isAvailable)
        XCTAssertEqual(transcriber.engineIdentifier, "tinyasr-watch")

        transcriber.beginSession()
        transcriber.feedAudio(samples: [Float](repeating: 0, count: 1600))
        let result = await transcriber.finishSession()
        XCTAssertNil(result)
    }

    @MainActor
    func testLiveTinyASRStreamingSmokeTestWhenLocalModelsPresent() async throws {
        let modelDir = URL(fileURLWithPath: "/tmp/tinyasr-watch-build/models", isDirectory: true)
        let sourceASR = modelDir.appendingPathComponent("en-ru-uk.tzf")
        let sourceVAD = modelDir.appendingPathComponent("silero_vad.onnx")
        guard FileManager.default.fileExists(atPath: sourceASR.path),
              FileManager.default.fileExists(atPath: sourceVAD.path)
        else {
            throw XCTSkip("Local TinyASR benchmark models not present in /tmp/tinyasr-watch-build/models")
        }

        let store = WatchTinyASRModelStore(rootDirectory: temporaryRoot)
        try store.installLocalFiles(asrSourceURL: sourceASR, vadSourceURL: sourceVAD)
        XCTAssertTrue(store.isReady)

        let transcriber = WatchTinyASRTranscriber(
            modelStore: store,
            idleUnloadDelay: 2.0,
            preferredLocalesProvider: { ["en-US"] }
        )
        XCTAssertTrue(transcriber.isAvailable)

        transcriber.beginSession()
        // Feed 1.2s of 16 kHz mono silence + gentle tone in 160 ms chunks.
        let chunk = [Float](repeating: 0.0, count: 2560)
        for _ in 0..<8 {
            transcriber.feedAudio(samples: chunk)
        }
        let result = await transcriber.finishSession()
        // Pure silence produces nil (or empty trimmed text) without crashing.
        XCTAssertTrue(result == nil || result!.isEmpty)

        transcriber.unloadModelImmediately()
    }
}
