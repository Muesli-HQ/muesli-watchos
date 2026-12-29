import Foundation
import XCTest
import WatchShared
@testable import Muesli

final class WatchCaptureStoreTests: XCTestCase {
    private var temporaryRoot: URL!
    private var store: WatchCaptureStore!

    override func setUpWithError() throws {
        temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchCaptureStoreTests-\(UUID().uuidString)", isDirectory: true)
        store = WatchCaptureStore(rootDirectory: temporaryRoot)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temporaryRoot)
    }

    private func makeRecord(finalized: Bool = false) -> WatchCaptureRecord {
        let manifest = WatchCaptureManifest(
            captureID: UUID(),
            kind: .quickDictation,
            startedAt: Date(timeIntervalSince1970: 1_000),
            endedAt: finalized ? Date(timeIntervalSince1970: 1_100) : nil,
            durationSeconds: finalized ? 100 : 0,
            expectedFinalSegmentCount: finalized ? 2 : nil,
            isFinal: finalized
        )
        var record = WatchCaptureRecord(manifest: manifest)
        if finalized {
            record.state = .imported
            record.importReceiptReceived = true
        }
        return record
    }

    func testSegmentWriteAndReadRoundTripsBytes() throws {
        let record = makeRecord()
        let bytes = Data((0..<512).map { UInt8($0 % 251) })

        try store.writeSegment(record.id, index: 0, data: bytes)

        XCTAssertEqual(store.segmentData(record.id, index: 0), bytes)
    }

    func testRecordPersistsAndReloadsAcrossStoreInstances() throws {
        var record = makeRecord()
        let bytes = Data([0x01, 0x02, 0x03])
        try store.writeSegment(record.id, index: 0, data: bytes)
        let descriptor = WatchAudioSegmentDescriptor(
            captureID: record.id,
            index: 0,
            byteCount: bytes.count,
            sha256Hex: WatchIntegrity.sha256Hex(bytes),
            format: WatchAudioFormat(sampleRateHz: 16_000, channelCount: 1, bitRatebps: 32_000),
            isFinal: false
        )
        record.segments.append(descriptor)
        store.save(record: record)

        let reloadedStore = WatchCaptureStore(rootDirectory: temporaryRoot)
        let records = reloadedStore.loadAll()

        XCTAssertEqual(records[record.id], record)
        XCTAssertEqual(reloadedStore.segmentData(record.id, index: 0), bytes)
    }

    func testDeleteAudioRemovesSegmentsButKeepsRecord() throws {
        let record = makeRecord()
        try store.writeSegment(record.id, index: 0, data: Data([0xAA]))
        store.save(record: record)

        store.deleteAudio(record.id)

        XCTAssertNil(store.segmentData(record.id, index: 0))
        XCTAssertNotNil(store.loadAll()[record.id])
    }

    func testProtectionClassIsCompleteUntilFirstAuthentication() throws {
        let record = makeRecord()
        let url = try store.writeSegment(record.id, index: 0, data: Data([0x01]))

        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        // watchOS simulators do not emulate data-protection classes: the
        // readback is nil there. Assert when readable; paired physical
        // devices (the handoff's release gate) qualify the real behavior.
        if let protection = attributes[.protectionKey] as? FileProtectionType {
            XCTAssertEqual(protection, .completeUntilFirstUserAuthentication)
        }
    }

    func testPruneKeepsOnlyTwentyMostRecentReleasableRecords() throws {
        var oldestKeptID: UUID?
        for offset in 0..<25 {
            var record = makeRecord(finalized: true)
            record.updatedAt = Date(timeIntervalSince1970: TimeInterval(offset * 60))
            if offset == 5 {
                oldestKeptID = record.id
            }
            store.save(record: record)
        }

        store.pruneToHistoryLimit(20)

        let records = store.loadAll()
        XCTAssertEqual(records.count, 20)
        XCTAssertNotNil(records[oldestKeptID!])
    }

    func testPruneNeverTouchesInFlightCaptures() throws {
        // 25 releasable records + 1 old in-flight (recording) record.
        var inFlight = makeRecord()
        inFlight.updatedAt = Date(timeIntervalSince1970: 1)
        store.save(record: inFlight)
        for offset in 0..<25 {
            var record = makeRecord(finalized: true)
            record.updatedAt = Date(timeIntervalSince1970: TimeInterval(100 + offset))
            store.save(record: record)
        }

        store.pruneToHistoryLimit(20)

        let records = store.loadAll()
        XCTAssertNotNil(records[inFlight.id], "in-flight captures are never pruned")
        XCTAssertEqual(records.count, 21)
    }
}
