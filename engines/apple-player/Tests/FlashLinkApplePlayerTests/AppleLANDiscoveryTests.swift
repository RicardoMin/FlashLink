// SPDX-License-Identifier: GPL-3.0-only

@testable import FlashLinkApplePlayer
import Foundation
import Network
import XCTest

final class AppleLANDiscoveryTests: XCTestCase {
    // All callbacks and peer resolution run on the lookup's serial queue.
    private final class Socket: LANDiscoverySocket, @unchecked Sendable {
        let fingerprint = String(repeating: "a", count: 64)
        var localNetworkDenied = false
        var replyOnSecondSend = false
        var sendError: NWError?
        var onFirstSend: XCTestExpectation?
        private var receive: (@Sendable (Data?, NWError?) -> Void)?
        private(set) var queries: [String] = []
        private(set) var closeCount = 0

        func start(on queue: DispatchQueue, handler: @escaping @Sendable (NWConnection.State) -> Void) {
            dispatchPrecondition(condition: .onQueue(queue))
            handler(.waiting(.posix(.ENETDOWN)))
            if !localNetworkDenied { handler(.ready) }
        }

        func sendQuery(_ query: Data, completion: @escaping @Sendable (NWError?) -> Void) {
            let request = String(decoding: query, as: UTF8.self)
            queries.append(request)
            if queries.count == 1 { onFirstSend?.fulfill() }
            completion(sendError)
            guard replyOnSecondSend, queries.count == 2 else { return }
            let nonce = request.dropFirst("FLASHLINK_DISCOVER/1 ".count).dropLast()
            // Require a fresh receive for each ignored packet, just like NWConnection.
            deliver("FLASHLINK_HOST/1 stale 47989 \(fingerprint) Wrong\n")
            deliver("FLASHLINK_HOST/1 \(nonce) 99999 \(fingerprint) Wrong\n")
            deliver("FLASHLINK_HOST/1 \(nonce) 47989 \(fingerprint) 工作电脑\n")
        }

        private func deliver(_ reply: String) {
            let callback = receive
            receive = nil
            callback?(Data(reply.utf8), nil)
        }

        func readReply(_ completion: @escaping @Sendable (Data?, NWError?) -> Void) {
            receive = completion
        }

        func close() {
            closeCount += 1
            let late = receive
            receive = nil
            late?(nil, .posix(.ECANCELED))
        }
    }

    func testOnlyAcceptsCanonicalPrivateIPv4() async {
        for address in ["10.0.0.1", "172.16.1.2", "172.31.1.2", "192.168.2.3"] {
            XCTAssertTrue(AppleLANDiscovery.isPrivateIPv4(address))
        }
        for address in ["localhost", "::1", "127.0.0.1", "192.168.2.3:47980", "172.15.0.1",
                        "172.32.0.1", "10.0.0.999", "10.00.1.2", "10.0..1", "255.255.255.255"] {
            do {
                _ = try await AppleLANDiscovery.lookup(address: address)
                XCTFail("Unexpected address accepted")
            } catch AppleLANDiscoveryError.invalidAddress {
            } catch {
                XCTFail("Unexpected error \(error)")
            }
        }
    }

    func testBonjourRequiresResolvedPrivateIPv4OnDiscoveryPortAndOriginalLink() throws {
        let ip = try XCTUnwrap(IPv4Address("192.168.1.8"))
        let outside = try XCTUnwrap(IPv4Address("203.0.113.8"))
        let endpoint = NWEndpoint.hostPort(host: .ipv4(ip), port: 47980)
        let neighbour: (String, Int) -> Bool = { $0 == "192.168.1.8" && $1 == 4 }
        XCTAssertEqual(AppleLANDiscovery.nearbyAddress(endpoint, interfaceIndex: 4, accepts: neighbour), "192.168.1.8")
        XCTAssertNil(AppleLANDiscovery.nearbyAddress(endpoint, interfaceIndex: 5, accepts: neighbour))
        let invalid: [NWEndpoint?] = [
            nil, .hostPort(host: .ipv4(ip), port: 47989), .hostPort(host: .ipv4(outside), port: 47980),
            .hostPort(host: .ipv6(.loopback), port: 47980), .hostPort(host: .name("pc.local", nil), port: 47980)
        ]
        for peer in invalid {
            XCTAssertNil(AppleLANDiscovery.nearbyAddress(peer, interfaceIndex: 4, accepts: { _, _ in true }))
        }
    }

    func testMissingOrChangedPeerStopsQueriesAndRejectsLateValidReply() async throws {
        for allowedSends in 0...2 {
            let socket = Socket()
            socket.replyOnSecondSend = true
            let lookup = LANLookup(socket: socket, startupTimeout: .seconds(1),
                                   retryInterval: .milliseconds(1), timeout: .seconds(1)) {
                if allowedSends == 0 { return nil }
                // Change before the retry or immediately before the matching reply.
                return socket.queries.count < allowedSends ? "10.1.0.2" : "10.1.0.3"
            }
            do {
                _ = try await lookup.run()
                XCTFail("Unresolved or changed peer returned a host")
            } catch AppleLANDiscoveryError.unavailable {}
            XCTAssertEqual(socket.queries.count, allowedSends)
            XCTAssertEqual(socket.closeCount, 1)
        }
    }

    func testRetriesLostDatagramAndIgnoresMismatchedReplies() async throws {
        let socket = Socket()
        socket.replyOnSecondSend = true
        let host = try await LANLookup(address: "10.1.0.2", socket: socket, retryInterval: .milliseconds(1)).run()
        XCTAssertEqual(host, AppleDiscoveredHost(id: socket.fingerprint, name: "工作电脑", address: "10.1.0.2", port: 47989))
        XCTAssertEqual(socket.queries.count, 2)
        XCTAssertEqual(socket.queries.first, socket.queries.last)
        XCTAssertNotNil(socket.queries.first?.range(of: "^FLASHLINK_DISCOVER/1 [0-9a-f]{32}\n$", options: .regularExpression))
        XCTAssertEqual(socket.closeCount, 1)
    }

    func testPermissionDenialWhileWaitingDoesNotSend() async {
        let socket = Socket()
        socket.localNetworkDenied = true
        do {
            _ = try await LANLookup(address: "192.168.1.10", socket: socket, startupTimeout: .milliseconds(1)).run()
            XCTFail("Denied lookup returned a host")
        } catch AppleLANDiscoveryError.denied {
        } catch {
            XCTFail("Unexpected error \(error)")
        }
        XCTAssertTrue(socket.queries.isEmpty)
        XCTAssertEqual(socket.closeCount, 1)
    }

    func testTimeoutAndSendFailureClosePendingRead() async {
        let cases: [(NWError?, AppleLANDiscoveryError)] = [
            (nil, .timedOut), (.posix(.EACCES), .denied), (.posix(.EHOSTUNREACH), .unavailable)
        ]
        for (error, expected) in cases {
            let socket = Socket()
            socket.sendError = error
            do {
                _ = try await LANLookup(address: "10.0.0.1", socket: socket, timeout: .milliseconds(1)).run()
                XCTFail("Lookup returned a host")
            } catch let failure as AppleLANDiscoveryError {
                XCTAssertEqual(failure, expected)
            } catch {
                XCTFail("Unexpected error \(error)")
            }
            XCTAssertEqual(socket.closeCount, 1)
        }
    }

    func testTaskCancellationClosesSocketAndIgnoresLateCallback() async {
        let socket = Socket()
        let sent = expectation(description: "First query sent")
        socket.onFirstSend = sent
        let probe = LANLookup(address: "192.168.2.1", socket: socket)
        let task = Task { try await probe.run() }
        await fulfillment(of: [sent], timeout: 1)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled lookup returned a host")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error \(error)")
        }
        XCTAssertEqual(socket.closeCount, 1)
    }
}
