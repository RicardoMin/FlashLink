// SPDX-License-Identifier: GPL-3.0-only

import CFlashLinkClientCore
import Foundation

/// Availability of the operation on this link. The switch position comes from the
/// separate privacy command acknowledgement.
public enum ApplePrivacyCapability: String, Sendable, Equatable {
    case available
    case unavailable
    case unsupported
    case unknown
}

public struct AppleDeviceCapabilities: Sendable, Equatable {
    public let platform: String
    public let roles: [String]
    public let privacy: ApplePrivacyCapability
    public let reason: String

    public static let unknown = AppleDeviceCapabilities(
        platform: "unknown", roles: [], privacy: .unknown, reason: "unknown"
    )
}

/// The caller owns the authenticated one-shot control channel for this playback attempt.
/// Complete with nil for a timeout or an older peer without capability support.
public typealias AppleCapabilityQuery = @Sendable (Data, @escaping @Sendable (Data?) -> Void) -> Void

extension AppleRustClientCore {
    /// Decode only a reply from the authenticated peer. Rust owns wire validation,
    /// version checks and the policy for missing or unrecognized fields.
    public static func parseCapabilities(_ reply: Data) -> AppleDeviceCapabilities? {
        guard (1...256).contains(reply.count) else { return nil }
        var output = [UInt8](repeating: 0, count: 256)
        let written = withDataBytes(reply) { input, length in
            output.withUnsafeMutableBufferPointer { buffer in
                fl_client_parse_capabilities(input, length, buffer.baseAddress, buffer.count)
            }
        }
        guard written > 0, Int(written) <= output.count,
              let line = String(bytes: output.prefix(Int(written)), encoding: .ascii),
              line.last == "\n" else { return nil }
        let fields = line.dropLast().split(separator: " ", omittingEmptySubsequences: false)
        guard fields.count == 5, fields[0] == "CAPABILITIES/1" else { return nil }
        return AppleDeviceCapabilities(
            platform: String(fields[1]),
            roles: fields[2].split(separator: ",").filter { $0 != "unknown" }.map(String.init),
            privacy: ApplePrivacyCapability(rawValue: String(fields[3])) ?? .unknown,
            reason: String(fields[4])
        )
    }
}
