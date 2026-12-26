// SPDX-License-Identifier: GPL-3.0-only

@testable import FlashLinkApplePlayer
import Foundation
import Network
import XCTest

final class AppleLANNearbyTests: XCTestCase {
    private func service(_ index: Int) -> NWEndpoint {
        .service(name: "FlashLink-\(index)", type: "_flashlink._udp", domain: "local.", interface: nil)
    }

    private func host(_ digit: String, _ address: String) -> AppleDiscoveredHost {
        AppleDiscoveredHost(id: String(repeating: digit, count: 64), name: "工作电脑", address: address, port: 47989)
    }

    private final class Browser: LANBonjourBrowsing {
        var states: [NWBrowser.State] = [.ready]
        var updates: [[NWEndpoint]] = []
        var started: XCTestExpectation?
        private var lateState: (@Sendable (NWBrowser.State) -> Void)?
        private(set) var closeCount = 0

        func browse(on queue: DispatchQueue, state: @escaping @Sendable (NWBrowser.State) -> Void,
                    snapshot: @escaping @Sendable ([NWEndpoint]) -> Void) {
            dispatchPrecondition(condition: .onQueue(queue))
            lateState = state
            for event in states { state(event) }
            for entries in updates { snapshot(entries) }
            started?.fulfill()
        }

        func close() {
            closeCount += 1
            let callback = lateState
            lateState = nil
            callback?(.cancelled)
        }
    }

    func testGrantDuringStartupUsesOnlyLatestBoundedSnapshot() async throws {
        let browser = Browser()
        browser.states = [.ready, .waiting(.dns(-65570)), .ready]
        let current = (1...14).map(service)
        browser.updates = [[service(0)], [service(1), service(1)] + current]
        let result = try await LANBonjourRound(browser: browser, window: .milliseconds(1)).run()
        XCTAssertEqual(result, Array(current.prefix(12)))
        XCTAssertEqual(browser.closeCount, 1)
    }

    func testPermissionStillDeniedAtDeadlineOrFailedImmediately() async {
        let events: [NWBrowser.State] = [.waiting(.dns(-65570)), .failed(.dns(-65570))]
        for event in events {
            let browser = Browser()
            browser.states = [event]
            do {
                _ = try await LANBonjourRound(browser: browser, startupTimeout: .milliseconds(1)).run()
                XCTFail("Permission denial must not look like an empty LAN")
            } catch AppleLANDiscoveryError.denied {
            } catch {
                XCTFail("Unexpected error \(error)")
            }
            XCTAssertEqual(browser.closeCount, 1)
        }
    }

    func testCancelledBrowserDiscardsSnapshotAndClosesOnce() async throws {
        let browser = Browser()
        browser.updates = [[service(1)]]
        let started = expectation(description: "Snapshot delivered")
        browser.started = started
        let round = LANBonjourRound(browser: browser, window: .seconds(5))
        let task = Task { try await round.run() }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled browser returned stale services")
        } catch is CancellationError {}
        XCTAssertEqual(browser.closeCount, 1)
    }

    func testConfirmUsesValidHostIdentitiesAndSkipsUnresponsiveServices() async throws {
        let endpoints = (1...7).map(service)
        let a = host("a", "10.1.0.1")
        let b = host("b", "10.1.0.2")
        let hints = [a, host("a", "192.168.1.1"), b, host("c", "127.0.0.1"), host("z", "10.1.0.3")]
        let replies = Dictionary(uniqueKeysWithValues: zip(endpoints, hints))
        let result = try await AppleLANDiscovery.confirmNearby(endpoints) { endpoint in
            if let reply = replies[endpoint] { return reply }
            if endpoint == endpoints.last { throw AppleLANDiscoveryError.timedOut }
            throw AppleLANDiscoveryError.unavailable
        }
        // Both hosts share a name. Their order and the selected address for
        // the dual-homed host must be stable regardless of probe completion order.
        XCTAssertEqual(result, [a, b])
        do {
            _ = try await AppleLANDiscovery.confirmNearby(endpoints) { endpoint in
                if endpoint == endpoints.last { throw AppleLANDiscoveryError.denied }
                return a
            }
            XCTFail("Permission denial must discard partial results")
        } catch AppleLANDiscoveryError.denied {}
    }

    // Hold the first batch until cancellation or release, without sleeping or opening a socket.
    private actor Probes {
        private(set) var calls: [NWEndpoint] = []
        private var pending: [CheckedContinuation<Void, Never>] = []
        private var released = false

        func record(_ endpoint: NWEndpoint, signal: XCTestExpectation) async {
            calls.append(endpoint)
            guard !released else { return }
            await withCheckedContinuation { continuation in
                pending.append(continuation)
                if pending.count == 4 { signal.fulfill() }
            }
        }

        func release() {
            released = true
            for continuation in pending { continuation.resume() }
            pending.removeAll()
        }
    }

    func testProbeLimitsAndCancellationDiscardLateReplies() async throws {
        let services = (1...14).map(service)
        let endpoints = [service(1), service(1)] + services
        let reply = host("a", "10.1.0.1")
        for cancel in [false, true] {
            let probes = Probes()
            let started = expectation(description: "Four probes are pending")
            let task = Task {
                try await AppleLANDiscovery.confirmNearby(endpoints) { endpoint in
                    await probes.record(endpoint, signal: started)
                    return reply
                }
            }
            await fulfillment(of: [started], timeout: 2)
            let firstBatch = await probes.calls
            XCTAssertEqual(firstBatch.count, 4)
            if cancel { task.cancel() }
            await probes.release()
            do {
                let result = try await task.value
                XCTAssertFalse(cancel)
                XCTAssertEqual(result, [reply])
            } catch is CancellationError {
                XCTAssertTrue(cancel)
            }
            let calls = await probes.calls
            let limit = cancel ? 4 : 12
            XCTAssertEqual(calls.count, limit)
            XCTAssertEqual(Set(calls), Set(services.prefix(limit)))
        }
    }
}
