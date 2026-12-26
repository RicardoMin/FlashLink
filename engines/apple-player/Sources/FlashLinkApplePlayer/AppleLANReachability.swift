// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// An unauthenticated UDP discovery hint. A reply does not prove ownership of the
/// certificate or a valid grant. Absence of a reply does not establish that a PC is offline.
public enum AppleLANReachability: Equatable, Sendable {
    case responded, noResponse, differentHost, denied

    /// Check only the supplied saved addresses, with up to four lookups at once.
    /// No pairing, address updates, or credential reads occur here. Cancellation
    /// throws instead of publishing partial results for an obsolete refresh.
    public static func check(_ hosts: [AppleDiscoveredHost]) async throws -> [String: AppleLANReachability] {
        try await check(hosts) { address in
            try await AppleLANDiscovery.lookup(
                address: address, startupTimeout: .seconds(2), timeout: .milliseconds(1250)
            )
        }
    }

    typealias Lookup = @Sendable (String) async throws -> AppleDiscoveredHost

    static func check(
        _ hosts: [AppleDiscoveredHost], lookup: @escaping Lookup
    ) async throws -> [String: AppleLANReachability] {
        try Task.checkCancellation()
        var seen = Set<String>()
        var byAddress: [String: [String]] = [:]
        for host in hosts {
            try Task.checkCancellation()
            // The caller supplies saved cards. Ignore invalid entries, keep the first
            // valid address per ID, and share one UDP lookup if DHCP reused an IP.
            guard LANKeychain.validHint(host), seen.insert(host.id).inserted else { continue }
            byAddress[host.address, default: []].append(host.id)
        }

        return try await withThrowingTaskGroup(of: [(String, AppleLANReachability)].self) { group in
            var pending = byAddress.makeIterator()
            var inFlight = 0
            var result: [String: AppleLANReachability] = [:]
            while true {
                try Task.checkCancellation()
                while inFlight < 4, let (address, ids) = pending.next() {
                    group.addTask {
                        try Task.checkCancellation()
                        do {
                            let reply = try await lookup(address)
                            return ids.map { id in
                                let matches = reply.address == address && reply.id == id
                                return (id, matches ? AppleLANReachability.responded : .differentHost)
                            }
                        } catch let error as AppleLANDiscoveryError {
                            let status: AppleLANReachability = error == .denied ? .denied : .noResponse
                            return ids.map { ($0, status) }
                        }
                    }
                    inFlight += 1
                }
                guard let batch = try await group.next() else { break }
                try Task.checkCancellation()
                inFlight -= 1
                for (id, status) in batch { result[id] = status }
            }
            try Task.checkCancellation()
            return result
        }
    }
}
