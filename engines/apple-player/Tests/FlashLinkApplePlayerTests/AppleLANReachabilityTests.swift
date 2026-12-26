// SPDX-License-Identifier: GPL-3.0-only

@testable import FlashLinkApplePlayer
import XCTest

final class AppleLANReachabilityTests: XCTestCase {
    private func host(_ index: Int, at address: String? = nil) -> AppleDiscoveredHost {
        let suffix = String(index, radix: 16)
        return AppleDiscoveredHost(
            id: String(repeating: "0", count: 64 - suffix.count) + suffix,
            name: "PC \(index)", address: address ?? "192.168.1.\(index)", port: 47989
        )
    }

    /// Hold the first wave until the test releases it. No real sockets or timing races.
    private actor Probes {
        private(set) var addresses: [String] = []
        private(set) var peak = 0
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var released = false

        func record(_ address: String, signal: XCTestExpectation? = nil) async {
            addresses.append(address)
            guard let signal, !released else { return }
            await withCheckedContinuation { continuation in
                waiting.append(continuation)
                peak = max(peak, waiting.count)
                if waiting.count == 4 { signal.fulfill() }
            }
        }

        func release() {
            released = true
            for continuation in waiting { continuation.resume() }
            waiting.removeAll()
        }
    }

    func testChecksOnlyValidSavedTargetsOnceAndSeparatesReusedAddresses() async throws {
        let probes = Probes()
        let original = host(1)
        let current = host(2, at: original.address)
        let malformed = AppleDiscoveredHost(id: "invalid", name: "PC", address: "10.1.2.3", port: 47989)
        let invalidPort = AppleDiscoveredHost(id: host(3).id, name: "PC", address: "10.1.2.4", port: 80)
        let hosts = [
            host(1, at: "127.0.0.1"), original, original, host(1, at: "10.1.2.1"), current,
            malformed, invalidPort, host(4, at: "255.255.255.255"), host(5, at: "8.8.8.8"),
            host(6, at: "localhost"), host(7, at: "192.168.001.1")
        ]
        let result = try await AppleLANReachability.check(hosts) { address in
            await probes.record(address)
            return current
        }
        let calls = await probes.addresses
        XCTAssertEqual(calls, [original.address])
        XCTAssertEqual(result, [original.id: .differentHost, current.id: .responded])
    }

    func testSeparatesPermissionTimeoutAndUnexpectedSource() async throws {
        let denied = host(1)
        let timeout = host(2)
        let unreachable = host(3)
        let wrongSource = host(4)
        let reply = host(4, at: "192.168.1.5")
        let result = try await AppleLANReachability.check([denied, timeout, unreachable, wrongSource]) { address in
            switch address {
            case denied.address: throw AppleLANDiscoveryError.denied
            case timeout.address: throw AppleLANDiscoveryError.timedOut
            case unreachable.address: throw AppleLANDiscoveryError.unavailable
            default: return reply
            }
        }
        XCTAssertEqual(result, [denied.id: .denied, timeout.id: .noResponse,
                                unreachable.id: .noResponse, wrongSource.id: .differentHost])
    }

    func testAtMostFourInFlightAndEverySavedAddressChecked() async throws {
        let hosts = (1...11).map { host($0) }
        let replies = Dictionary(uniqueKeysWithValues: hosts.map { ($0.address, $0) })
        let probes = Probes()
        let firstWave = expectation(description: "Four concurrent probes")
        let check = Task {
            try await AppleLANReachability.check(hosts) { address in
                await probes.record(address, signal: firstWave)
                return try XCTUnwrap(replies[address])
            }
        }
        await fulfillment(of: [firstWave], timeout: 2)
        await probes.release()
        let result = try await check.value
        let peak = await probes.peak
        let calls = await probes.addresses
        XCTAssertEqual(peak, 4)
        XCTAssertEqual(calls.sorted(), replies.keys.sorted())
        XCTAssertEqual(result.count, hosts.count)
        XCTAssertTrue(result.values.allSatisfy { $0 == .responded })
    }

    func testCancellationDoesNotPublishLateTimeoutsOrStartMoreLookups() async {
        let hosts = (1...8).map { host($0) }
        let probes = Probes()
        let firstWave = expectation(description: "First wave pending")
        let check = Task {
            try await AppleLANReachability.check(hosts) { address in
                await probes.record(address, signal: firstWave)
                // A socket may report a timeout while cancellation is in flight.
                throw AppleLANDiscoveryError.timedOut
            }
        }
        await fulfillment(of: [firstWave], timeout: 2)
        check.cancel()
        await probes.release()
        do {
            _ = try await check.value
            XCTFail("Cancelled checks must not publish results")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error \(error)")
        }
        let calls = await probes.addresses
        XCTAssertEqual(calls.count, 4)
    }

    func testEmptyListDoesNotProbeAndChildCancellationPropagates() async throws {
        let empty = try await AppleLANReachability.check([]) { _ in
            XCTFail("Unexpected lookup")
            throw CancellationError()
        }
        XCTAssertTrue(empty.isEmpty)
        do {
            _ = try await AppleLANReachability.check([host(1)]) { _ in throw CancellationError() }
            XCTFail("Socket cancellation must not count as no response")
        } catch is CancellationError {}
    }
}
