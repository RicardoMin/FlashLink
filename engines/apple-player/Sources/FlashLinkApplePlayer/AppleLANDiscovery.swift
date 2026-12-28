// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Network

public enum AppleLANDiscoveryError: LocalizedError, Equatable, Sendable {
    case invalidAddress, denied, timedOut, unavailable

    public var errorDescription: String? {
        switch self {
        case .invalidAddress: return "请输入电脑的局域网 IPv4 地址，例如 192.168.1.8。"
        case .denied: return "无法访问本地网络。请在系统设置中允许 FlashLink 访问本地网络后重试。"
        case .timedOut: return "未收到电脑的回复。请核对局域网 IP、被控开关和 Windows 防火墙的 FlashLink 专用网络权限。访客 Wi-Fi 可能隔离设备。"
        case .unavailable: return "无法连接此地址。请检查本地网络后重试。"
        }
    }
}

public enum AppleLANDiscovery {
    /// Probe one explicit UDP endpoint. The response is only a hint for later TLS verification.
    public static func lookup(address: String) async throws -> AppleDiscoveredHost {
        try await lookup(address: address, startupTimeout: .seconds(10), timeout: .seconds(3))
    }

    static func lookup(
        address: String, startupTimeout: DispatchTimeInterval, timeout: DispatchTimeInterval
    ) async throws -> AppleDiscoveredHost {
        try Task.checkCancellation()
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isPrivateIPv4(address), let ip = IPv4Address(address) else {
            throw AppleLANDiscoveryError.invalidAddress
        }
        let parameters = NWParameters.udp
        parameters.prohibitedInterfaceTypes = [.cellular]
        // Connected UDP filters both sender address and source port before receiveMessage.
        let connection = NWConnection(host: .ipv4(ip), port: 47980, using: parameters)
        return try await LANLookup(
            address: address, socket: connection, startupTimeout: startupTimeout, timeout: timeout
        ).run()
    }

    static func isPrivateIPv4(_ address: String) -> Bool {
        guard (7...15).contains(address.utf8.count) else { return false }
        let fields = address.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 4, fields.allSatisfy({ field in
            guard let value = UInt8(field) else { return false }
            return String(value) == field
        }), let second = UInt8(fields[1]) else { return false }
        return fields[0] == "10" || (fields[0] == "172" && (16...31).contains(second))
            || (fields[0] == "192" && second == 168)
    }
}

/// All callbacks are delivered on the serial queue supplied to start.
protocol LANDiscoverySocket: AnyObject {
    var localNetworkDenied: Bool { get }
    func start(on queue: DispatchQueue, handler: @escaping @Sendable (NWConnection.State) -> Void)
    func sendQuery(_ query: Data, completion: @escaping @Sendable (NWError?) -> Void)
    func readReply(_ completion: @escaping @Sendable (Data?, NWError?) -> Void)
    func close()
}

extension NWConnection: LANDiscoverySocket {
    var localNetworkDenied: Bool { currentPath?.unsatisfiedReason == .localNetworkDenied }

    func start(on queue: DispatchQueue, handler: @escaping @Sendable (NWConnection.State) -> Void) {
        stateUpdateHandler = handler
        start(queue: queue)
    }

    func sendQuery(_ query: Data, completion: @escaping @Sendable (NWError?) -> Void) {
        send(content: query, completion: .contentProcessed(completion))
    }

    func readReply(_ completion: @escaping @Sendable (Data?, NWError?) -> Void) {
        receiveMessage { data, _, _, error in completion(data, error) }
    }

    func close() {
        stateUpdateHandler = nil
        cancel()
    }
}

/// One lookup owns one socket. The queue serializes cancellation, timers and all callbacks.
final class LANLookup: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.flashlink.lan-lookup")
    private let socket: LANDiscoverySocket
    private let resolveAddress: @Sendable () -> String?
    private var address: String?
    private let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    private let startupTimeout: DispatchTimeInterval
    private let retryInterval: DispatchTimeInterval
    private let timeout: DispatchTimeInterval
    private var continuation: CheckedContinuation<AppleDiscoveredHost, Error>?
    private var cancelled = false
    private var started = false

    convenience init(address: String, socket: LANDiscoverySocket,
                     startupTimeout: DispatchTimeInterval = .seconds(10),
                     retryInterval: DispatchTimeInterval = .milliseconds(400),
                     timeout: DispatchTimeInterval = .seconds(3)) {
        self.init(socket: socket, startupTimeout: startupTimeout, retryInterval: retryInterval,
                  timeout: timeout, resolveAddress: { address })
    }

    // A Bonjour UDP connection has no numeric peer until Network.framework
    // resolves it. Never send the query before the destination passes policy.
    init(socket: LANDiscoverySocket, startupTimeout: DispatchTimeInterval,
         retryInterval: DispatchTimeInterval = .milliseconds(400), timeout: DispatchTimeInterval,
         resolveAddress: @escaping @Sendable () -> String?) {
        self.resolveAddress = resolveAddress
        self.socket = socket
        self.startupTimeout = startupTimeout
        self.retryInterval = retryInterval
        self.timeout = timeout
    }

    func run() async throws -> AppleDiscoveredHost {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    self.continuation = continuation
                    guard !self.cancelled else {
                        self.finish(.failure(CancellationError()))
                        return
                    }
                    self.socket.start(on: self.queue) { [weak self] state in
                        self?.changed(state)
                    }
                    // Allow the first local-network prompt time to resolve. A waiting
                    // connection can still become ready if access is granted.
                    self.queue.asyncAfter(deadline: .now() + self.startupTimeout) { [weak self] in
                        guard let self, !self.started else { return }
                        self.expire()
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

    private func changed(_ state: NWConnection.State) {
        guard continuation != nil else { return }
        switch state {
        case .ready where !started:
            guard let peer = resolveAddress() else {
                finish(.failure(AppleLANDiscoveryError.unavailable))
                return
            }
            address = peer
            started = true
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.expire() }
            receive()
            send(remaining: 3)
        case .failed(let error):
            fail(error)
        case .cancelled:
            finish(.failure(CancellationError()))
        default:
            break
        }
    }

    private func send(remaining: Int) {
        guard continuation != nil else { return }
        guard let address, resolveAddress() == address else {
            finish(.failure(AppleLANDiscoveryError.unavailable))
            return
        }
        socket.sendQuery(Data("FLASHLINK_DISCOVER/1 \(nonce)\n".utf8)) { [weak self] error in
            if let error { self?.fail(error) }
        }
        if remaining > 1 {
            queue.asyncAfter(deadline: .now() + retryInterval) { [weak self] in
                self?.send(remaining: remaining - 1)
            }
        }
    }

    private func receive() {
        socket.readReply { [weak self] data, error in
            guard let self, self.continuation != nil else { return }
            if let error {
                self.fail(error)
            } else if let address = self.address, let data, data.count < 512,
                      let host = AppleRustClientCore.parseDiscovery(
                          packet: data, nonce: self.nonce, sourceIPv4Address: address
                      ) {
                if self.resolveAddress() == address {
                    self.finish(.success(host))
                } else {
                    self.finish(.failure(AppleLANDiscoveryError.unavailable))
                }
            } else {
                self.receive()
            }
        }
    }

    private func expire() {
        guard continuation != nil else { return }
        let error: AppleLANDiscoveryError = socket.localNetworkDenied ? .denied : .timedOut
        finish(.failure(error))
    }

    private func fail(_ error: NWError) {
        guard continuation != nil else { return }
        let denied = socket.localNetworkDenied || AppleLANDiscovery.permissionDenied(error)
        let reason: AppleLANDiscoveryError = denied ? .denied : .unavailable
        finish(.failure(reason))
    }

    private func finish(_ result: Result<AppleDiscoveredHost, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        socket.close()
        continuation.resume(with: result)
    }
}
