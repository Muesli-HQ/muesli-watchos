import CryptoKit
import Foundation

/// SHA-256 integrity helpers shared by both devices.
public enum WatchIntegrity {
    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// The acknowledgement precondition: byte count and SHA-256 must both
    /// match the descriptor before a segment may be accepted.
    public static func verify(
        _ data: Data,
        descriptor: WatchAudioSegmentDescriptor
    ) -> WatchTransferReceipt.Reason {
        guard descriptor.schemaVersion <= WatchSchema.current else {
            return .unsupportedSchema
        }
        guard data.count == descriptor.byteCount else {
            return .integrityMismatch
        }
        guard sha256Hex(data) == descriptor.sha256Hex else {
            return .integrityMismatch
        }
        return .verified
    }
}
