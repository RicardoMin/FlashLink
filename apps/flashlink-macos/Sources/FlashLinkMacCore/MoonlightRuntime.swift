import Foundation

public enum MoonlightRuntimeError: LocalizedError {
    case unavailable
    case failedToStart(String)
    case pairingFailed(Int32)
    case streamingFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            return "找不到内置的 Moonlight 播放器。请使用打包后的 FlashLink.app。"
        case .failedToStart(let message): return "无法启动播放器。\(message)"
        case .pairingFailed(let status): return "配对未完成（退出码 \(status)）。请确认 Windows 主机已批准后重试。"
        case .streamingFailed(let status): return "播放器已退出（退出码 \(status)）。请查看播放器提示后重试。"
        }
    }
}

/// Pairing and playback share Moonlight's client certificate and host records
/// in a private FlashLink directory, separate from a standalone Moonlight install.
public struct MoonlightRuntime: Sendable {
    private static let pairComplete: Int32 = 20
    public static let needsPairing: Int32 = 21

    private let executable: URL
    private let configurationDirectory: URL

    public init(executableURL: URL? = nil, configurationDirectory: URL? = nil) throws {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/Moonlight.app/Contents/MacOS/Moonlight")
        let executable = executableURL ?? bundled
        let files = FileManager.default
        guard files.isExecutableFile(atPath: executable.path) else { throw MoonlightRuntimeError.unavailable }
        let support = try configurationDirectory ?? files.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent("FlashLink/Moonlight", isDirectory: true)
        try files.createDirectory(at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let marker = support.appendingPathComponent("portable.dat")
        if !files.fileExists(atPath: marker.path) { try Data().write(to: marker, options: .atomic) }
        self.executable = executable
        self.configurationDirectory = support
    }

    public func pair(host: DiscoveredHost, attempt: FlashLinkPairingAttempt) async throws {
        let status = try await launch(host: host, pairing: attempt)
        guard status == Self.pairComplete else { throw MoonlightRuntimeError.pairingFailed(status) }
    }

    public func stream(host: DiscoveredHost) async throws -> Int32 {
        try await launch(host: host, pairing: nil)
    }

    private func launch(host: DiscoveredHost, pairing: FlashLinkPairingAttempt?) async throws -> Int32 {
        let address = try HostAddress.parse(host.address).host
        guard (1032...65514).contains(host.port), isHostFingerprint(host.id) else {
            throw FlashLinkPairingError.invalidHost
        }
        let endpoint = "\(address):\(host.port)"
        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = configurationDirectory
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        var environment = ProcessInfo.processInfo.environment
        environment["FLASHLINK_HOST_ADDRESS"] = endpoint
        environment["FLASHLINK_HOST_FINGERPRINT"] = host.id
        environment["FLASHLINK_PAIRING_NAME"] = pairing.map { "FlashLink-\($0.token)" }
        process.environment = environment
        if let pairing {
            process.arguments = ["pair", endpoint, "--pin", pairing.pin]
        } else {
            process.arguments = ["stream", endpoint, "Desktop", "--display-mode", "windowed", "--absolute-mouse"]
        }
        let exit = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
            process.terminationHandler = { child in
                continuation.resume(returning: child.terminationReason == .exit ? child.terminationStatus : 128 + child.terminationStatus)
            }
            do { try process.run() }
            catch { continuation.resume(throwing: MoonlightRuntimeError.failedToStart(error.localizedDescription)) }
        }
        return exit
    }
}
