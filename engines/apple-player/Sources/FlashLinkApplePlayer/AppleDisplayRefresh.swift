// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Capabilities of the screen attached to the streaming window. A zero
/// maximum means no screen is attached yet. Never rewrite the host profile.
public struct AppleDisplayCapabilities: Equatable, Sendable {
    public enum Limit: String, Sendable { case none, lowPower, thermal }

    public let maximumFPS: Int
    public let limit: Limit

    public init(maximumFPS: Int = 0, lowPower: Bool = false, hot: Bool = false) {
        self.maximumFPS = max(0, maximumFPS)
        limit = hot ? .thermal : (lowPower ? .lowPower : .none)
    }

    public var ceiling: Int { min(maximumFPS, limit == .none ? 120 : 60) }
    var clientRefreshRateX100: Int32 { Int32(ceiling * 100) }

    /// ProMotion doesn't offer every stream rate (e.g. 90). Allow
    /// Core Animation to select the next available cadence above 60.
    public func preferredFPS(for streamFPS: Int) -> Int? {
        guard streamFPS > 60, ceiling > 0 else { return nil }
        return ceiling
    }
}

/// The last scheduled high-rate stream. Even the callback rate is an
/// application-side observation, not a measurement of physical panel scans.
public struct AppleDisplayTiming: Equatable, Sendable {
    public let streamFPS: Int
    public let preferredFPS: Int
    public internal(set) var callbackFPS: Int?
}

/// Counts delivered display-link callbacks, not video submissions or
/// physical panel scans. Ignore stale intervals across pauses and mode changes.
struct AppleDisplayCadence {
    private var start: TimeInterval?
    private var ticks = 0

    mutating func record(at timestamp: TimeInterval) -> Int? {
        guard timestamp.isFinite else { return nil }
        guard let start, timestamp > start, timestamp - start <= 2 else {
            self.start = timestamp
            ticks = 0
            return nil
        }
        ticks += 1
        let elapsed = timestamp - start
        guard elapsed >= 1 else { return nil }
        let rate = Int((Double(ticks) / elapsed).rounded())
        self.start = timestamp
        ticks = 0
        return rate
    }
}
