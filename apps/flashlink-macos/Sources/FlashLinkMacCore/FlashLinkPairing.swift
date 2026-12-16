import CryptoKit
import Foundation
import Network
import Security

func isHostFingerprint(_ fingerprint: String) -> Bool {
    fingerprint.utf8.count == 64 && fingerprint.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

public struct FlashLinkPairingAttempt: Equatable, Sendable {
    public let token: String
    public let pin: String
    public let deviceName: String

    public static func make(deviceName: String) throws -> FlashLinkPairingAttempt {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw FlashLinkPairingError.randomUnavailable
        }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        let pin = String(format: "%04d", Int.random(in: 0...9999))
        let safeName = String(deviceName.unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) }
            .prefix(48))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return FlashLinkPairingAttempt(token: token, pin: pin, deviceName: safeName.isEmpty ? "Mac" : safeName)
    }

    public func confirmationCode(hostFingerprint: String) -> String? {
        guard isHostFingerprint(hostFingerprint) else {
            return nil
        }
        let prefix = hostFingerprint.prefix(12).uppercased()
        return "\(prefix.prefix(4)) \(prefix.dropFirst(4).prefix(4)) \(prefix.dropFirst(8).prefix(4)) \(pin)"
    }

    public var consentLine: String? {
        guard Self.isValidToken(token), Self.isValidPIN(pin), !deviceName.isEmpty,
              !deviceName.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        return "FLASHLINK_PAIR/1 \(token) \(pin) \(deviceName)\n"
    }

    private static func isValidToken(_ token: String) -> Bool {
        token.count == 32 && token.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    private static func isValidPIN(_ pin: String) -> Bool {
        pin.count == 4 && pin.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }
}

public enum FlashLinkPairingError: LocalizedError {
    case randomUnavailable
    case invalidHost
    case invalidAttempt
    case certificateMismatch
    case timedOut
    case rejected
    case transport(String)

    public var errorDescription: String? {
        switch self {
        case .randomUnavailable: return "无法生成安全配对随机数。"
        case .invalidHost: return "Windows 主机地址无效。请重新搜索设备。"
        case .invalidAttempt: return "配对请求字段无效。"
        case .certificateMismatch: return "Windows 主机证书与发现结果不一致，已停止配对。"
        case .timedOut: return "Windows 主机的授权服务响应超时。请检查局域网连接后重试。"
        case .rejected: return "Windows 主机未接受配对请求。"
        case .transport(let detail): return "无法连接 Windows 主机的局域网授权服务：\(detail)"
        }
    }
}

/// Authenticates the Windows host against the certificate fingerprint returned by
/// FlashLink UDP discovery, then submits the one-time approval request over TLS.
public enum FlashLinkConsentClient {
    public static func request(
        host: DiscoveredHost,
        attempt: FlashLinkPairingAttempt,
        timeout: TimeInterval = 12
    ) async throws {
        guard let line = attempt.consentLine else { throw FlashLinkPairingError.invalidAttempt }
        guard let address = try? HostAddress.parse(host.address).host else { throw FlashLinkPairingError.invalidHost }
        guard (1032...65514).contains(host.port), isHostFingerprint(host.id) else {
            throw FlashLinkPairingError.invalidHost
        }
        let port = host.port - 8

        let exchange = ConsentExchange(
            address: address,
            port: port,
            expectedFingerprint: host.id,
            line: Data(line.utf8),
            timeout: timeout
        )
        try await exchange.run()
    }
}

private final class ConsentExchange: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.flashlink.consent")
    private let connection: NWConnection
    private let line: Data
    private let timeout: TimeInterval
    private var continuation: CheckedContinuation<Void, Error>?
    private var timeoutWork: DispatchWorkItem?
    private let verifier: PinVerifier
    private var finished = false

    init(address: String, port: UInt16, expectedFingerprint: String, line: Data, timeout: TimeInterval) {
        self.line = line
        self.timeout = timeout
        let verifier = PinVerifier()
        self.verifier = verifier

        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate]
            guard let certificate = chain?.first else {
                verifier.recordMismatch()
                complete(false)
                return
            }
            let der = SecCertificateCopyData(certificate) as Data
            let fingerprint = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
            let matches = fingerprint == expectedFingerprint
            if !matches { verifier.recordMismatch() }
            complete(matches)
        }, queue)

        let parameters = NWParameters(tls: tls)
        self.connection = NWConnection(
            host: NWEndpoint.Host(address),
            port: NWEndpoint.Port(rawValue: port)!,
            using: parameters
        )
    }

    func run() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.continuation = continuation
            connection.stateUpdateHandler = { [self] state in
                switch state {
                case .ready:
                    self.sendRequest()
                case .waiting where self.verifier.didMismatch:
                    self.finish(throwing: FlashLinkPairingError.certificateMismatch)
                case .failed(let error):
                    self.finish(throwing: self.verifier.didMismatch ? .certificateMismatch : .transport(error.localizedDescription))
                case .cancelled:
                    self.finish(throwing: FlashLinkPairingError.transport("连接已关闭。"))
                default:
                    break
                }
            }
            timeoutWork = DispatchWorkItem { [weak self] in
                self?.finish(throwing: FlashLinkPairingError.timedOut)
            }
            if let timeoutWork {
                queue.asyncAfter(deadline: .now() + timeout, execute: timeoutWork)
            }
            connection.start(queue: queue)
        }
    }

    private func sendRequest() {
        connection.send(content: line, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if let error {
                self.finish(throwing: FlashLinkPairingError.transport(error.localizedDescription))
                return
            }
            self.receiveReply()
        })
    }

    private func receiveReply() {
        connection.receive(minimumIncompleteLength: 3, maximumLength: 128) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                self.finish(throwing: FlashLinkPairingError.transport(error.localizedDescription))
                return
            }
            if let data, !data.isEmpty {
                self.finish(throwing: data == Data("OK\n".utf8) ? nil : .rejected)
            } else if isComplete {
                self.finish(throwing: FlashLinkPairingError.rejected)
            } else {
                self.receiveReply()
            }
        }
    }

    private func finish(throwing error: FlashLinkPairingError? = nil) {
        guard !finished else { return }
        finished = true
        timeoutWork?.cancel()
        connection.stateUpdateHandler = nil
        connection.cancel()
        if let error { continuation?.resume(throwing: error) }
        else { continuation?.resume() }
        continuation = nil
    }
}

private final class PinVerifier: @unchecked Sendable {
    private let lock = NSLock()
    private var mismatch = false

    var didMismatch: Bool {
        lock.lock()
        defer { lock.unlock() }
        return mismatch
    }

    func recordMismatch() {
        lock.lock()
        mismatch = true
        lock.unlock()
    }
}
