// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Network

extension AppleLANDiscovery {
    static let bonjourType = "_flashlink._udp"
    static let nearbyLimit = 12

    /// One foreground search. DNS-SD supplies candidate endpoints only.
    /// Only FlashLink discovery replies can contribute names, ports or host IDs.
    public static func nearby() async throws -> [AppleDiscoveredHost] {
        try await nearby(window: .seconds(2))
    }

    /// A smart connection can spend at most one short discovery round looking
    /// for a moved PC. Start only after the saved LAN address was unreachable.
    static func relocated(_ host: AppleDiscoveredHost) async -> AppleDiscoveredHost? {
        await withTaskGroup(of: AppleDiscoveredHost?.self) { group in
            group.addTask {
                let devices = try? await nearby(window: .milliseconds(500))
                return devices?.first { $0.id == host.id && $0.endpoint != host.endpoint }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 1_600_000_000)
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }

    private static func nearby(window: DispatchTimeInterval) async throws -> [AppleDiscoveredHost] {
        let parameters = NWParameters()
        parameters.prohibitedInterfaceTypes = [.cellular, .loopback, .other]
        let browser = NWBrowser(for: .bonjour(type: bonjourType, domain: "local."), using: parameters)
        let results = try await LANBonjourRound(browser: browser, window: window).run()
        return try await confirmNearby(results) { endpoint in
            guard case .service(_, _, _, let interface?) = endpoint,
                  interface.type == .wifi || interface.type == .wiredEthernet else {
                throw AppleLANDiscoveryError.unavailable
            }
            let udp = NWParameters.udp
            udp.requiredInterface = interface
            let ip = udp.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options
            ip?.version = .v4
            let connection = NWConnection(to: endpoint, using: udp)
            return try await LANLookup(
                socket: connection, startupTimeout: .milliseconds(1500), timeout: .milliseconds(1250)
            ) {
                guard let path = connection.currentPath, path.status == .satisfied,
                      path.usesInterfaceType(interface.type) else { return nil }
                return nearbyAddress(path.remoteEndpoint, interfaceIndex: interface.index)
            }.run()
        }
    }

    // Do not send application data to arbitrary SRV ports, host names, public
    // addresses, subnet broadcasts or private addresses reachable via a router.
    static func nearbyAddress(
        _ endpoint: NWEndpoint?, interfaceIndex: Int,
        accepts: (String, Int) -> Bool = AppleLANLocalLink.accepts
    ) -> String? {
        guard case .hostPort(.ipv4(let ip), let port)? = endpoint, port.rawValue == 47980 else { return nil }
        let address = ip.rawValue.map { String($0) }.joined(separator: ".")
        guard isPrivateIPv4(address), accepts(address, interfaceIndex) else { return nil }
        return address
    }

    static func permissionDenied(_ error: NWError) -> Bool {
        // kDNSServiceErr_PolicyDenied (TN3179), or a denied UDP socket.
        error == .dns(-65570) || error == .posix(.EACCES) || error == .posix(.EPERM)
    }

    static func candidates(_ endpoints: [NWEndpoint]) -> [NWEndpoint] {
        var seen = Set<NWEndpoint>()
        var result: [NWEndpoint] = []
        for endpoint in endpoints where seen.insert(endpoint).inserted {
            result.append(endpoint)
            if result.count == nearbyLimit { break }
        }
        return result
    }

    static func confirmNearby(
        _ endpoints: [NWEndpoint],
        probe: @escaping @Sendable (NWEndpoint) async throws -> AppleDiscoveredHost
    ) async throws -> [AppleDiscoveredHost] {
        try Task.checkCancellation()
        return try await withThrowingTaskGroup(of: AppleDiscoveredHost?.self) { group in
            var pending = candidates(endpoints).makeIterator()
            var found: [String: AppleDiscoveredHost] = [:]
            var active = 0
            while true {
                try Task.checkCancellation()
                while active < 4, let endpoint = pending.next() {
                    group.addTask {
                        try Task.checkCancellation()
                        do {
                            return try await probe(endpoint)
                        } catch AppleLANDiscoveryError.denied {
                            throw AppleLANDiscoveryError.denied
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            // A stale advertisement must not hide other responding computers.
                            return nil
                        }
                    }
                    active += 1
                }
                guard let reply = try await group.next() else { break }
                active -= 1
                if let host = reply, LANKeychain.validHint(host) {
                    // One computer can answer on both Ethernet and Wi-Fi.
                    if let old = found[host.id], old.address <= host.address { continue }
                    found[host.id] = host
                }
            }
            try Task.checkCancellation()
            return found.values.sorted {
                let order = $0.name.localizedStandardCompare($1.name)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
        }
    }
}

protocol LANBonjourBrowsing: AnyObject {
    func browse(on queue: DispatchQueue, state: @escaping @Sendable (NWBrowser.State) -> Void,
                snapshot: @escaping @Sendable ([NWEndpoint]) -> Void)
    func close()
}

extension NWBrowser: LANBonjourBrowsing {
    func browse(on queue: DispatchQueue, state: @escaping @Sendable (NWBrowser.State) -> Void,
                snapshot: @escaping @Sendable ([NWEndpoint]) -> Void) {
        stateUpdateHandler = state
        browseResultsChangedHandler = { results, _ in
            var services: [NWEndpoint] = []
            for result in results {
                guard case .service(let name, let type, let domain, let scope) = result.endpoint else { continue }
                // Preserve the interface through resolution and the UDP exchange.
                let interfaces = scope.map { [$0] } ?? result.interfaces
                for link in interfaces where link.type == .wifi || link.type == .wiredEthernet {
                    services.append(.service(name: name, type: type, domain: domain, interface: link))
                    if services.count >= AppleLANDiscovery.nearbyLimit { break }
                }
                if services.count >= AppleLANDiscovery.nearbyLimit { break }
            }
            snapshot(services)
        }
        start(queue: queue)
    }

    func close() {
        stateUpdateHandler = nil
        browseResultsChangedHandler = nil
        cancel()
    }
}

/// The serial queue owns browser callbacks, both deadlines and cancellation.
/// Each result callback is a replacement snapshot, so departed services disappear.
final class LANBonjourRound: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.flashlink.bonjour")
    private let browser: LANBonjourBrowsing
    private let startupTimeout: DispatchTimeInterval
    private let window: DispatchTimeInterval
    private var continuation: CheckedContinuation<[NWEndpoint], Error>?
    private var cancelled = false
    private var ready = false
    private var startupExpired = false
    private var generation = 0
    private var denied = false
    private var latest: [NWEndpoint] = []

    init(browser: LANBonjourBrowsing, startupTimeout: DispatchTimeInterval = .seconds(10),
         window: DispatchTimeInterval = .seconds(2)) {
        self.browser = browser
        self.startupTimeout = startupTimeout
        self.window = window
    }

    func run() async throws -> [NWEndpoint] {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    self.continuation = continuation
                    if self.cancelled {
                        self.finish(.failure(CancellationError()))
                        return
                    }
                    self.browser.browse(on: self.queue, state: { [weak self] in self?.changed($0) }) { [weak self] in
                        guard let self, self.continuation != nil else { return }
                        self.latest = AppleLANDiscovery.candidates($0)
                    }
                    self.queue.asyncAfter(deadline: .now() + self.startupTimeout) { [weak self] in
                        guard let self else { return }
                        self.startupExpired = true
                        if !self.ready { self.finish(.failure(self.failure)) }
                    }
                }
            }
        } onCancel: {
            self.queue.async {
                self.cancelled = true
                self.finish(.failure(CancellationError()))
            }
        }
    }

    private var failure: AppleLANDiscoveryError { denied ? .denied : .unavailable }

    private func changed(_ state: NWBrowser.State) {
        guard continuation != nil else { return }
        switch state {
        case .ready where !ready:
            ready = true
            denied = false
            generation += 1
            let current = generation
            queue.asyncAfter(deadline: .now() + window) { [weak self] in
                guard let self, self.ready, self.generation == current else { return }
                self.finish(.success(self.latest))
            }
        case .waiting(let error):
            // A first-use prompt can transiently deny browsing even after
            // an initial ready event. Discard the previous network's snapshot.
            ready = false
            latest = []
            denied = AppleLANDiscovery.permissionDenied(error)
            if startupExpired { finish(.failure(failure)) }
        case .failed(let error):
            denied = AppleLANDiscovery.permissionDenied(error)
            finish(.failure(failure))
        case .cancelled:
            finish(.failure(CancellationError()))
        default:
            break
        }
    }

    private func finish(_ result: Result<[NWEndpoint], Error>) {
        guard let continuation else { return }
        self.continuation = nil
        browser.close()
        continuation.resume(with: result)
    }
}
