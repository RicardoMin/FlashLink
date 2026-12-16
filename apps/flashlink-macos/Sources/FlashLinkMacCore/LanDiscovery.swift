import Darwin
import Foundation

public struct DiscoveredHost: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var address: String
    public var port: UInt16

    public init(id: String, name: String, address: String, port: UInt16) {
        self.id = id
        self.name = name
        self.address = address
        self.port = port
    }
}

public enum LanDiscoveryError: LocalizedError {
    case socket(Int32)
    case send(String)
    case receive(String)
    case noInterfaces

    public var errorDescription: String? {
        switch self {
        case .socket(let code): return "无法创建局域网发现套接字（errno \(code)）。"
        case .send(let message): return "无法发送局域网发现请求：\(message)"
        case .receive(let message): return "读取局域网发现响应失败：\(message)"
        case .noInterfaces: return "没有可用于局域网发现的 IPv4 网络接口。"
        }
    }
}

/// FlashLink UDP discovery v1. Each response is nonce-bound and must come from
/// the host's discovery port before it is surfaced to the UI.
public enum LanDiscovery {
    public static let discoveryPort: UInt16 = 47980
    private static let responseLimit = 64
    private static let packetLimit = 512

    public static func scan(timeout: TimeInterval = 1.5) throws -> [DiscoveredHost] {
        try scan(targets: broadcastTargets(), responseFrom: nil, timeout: timeout, discoveryPort: discoveryPort)
    }

    public static func probe(
        address: String,
        timeout: TimeInterval = 0.8,
        discoveryPort: UInt16 = LanDiscovery.discoveryPort
    ) throws -> DiscoveredHost? {
        let host = try HostAddress.parse(address).host
        return try scan(targets: [host], responseFrom: host, timeout: timeout, discoveryPort: discoveryPort).first
    }

    public static func parseResponse(
        _ data: Data,
        expectedNonce: String,
        sourceAddress: String,
        sourcePort: UInt16,
        discoveryPort: UInt16
    ) -> DiscoveredHost? {
        guard sourcePort == discoveryPort,
              let text = String(data: data, encoding: .utf8),
              text.hasSuffix("\n"), !text.hasSuffix("\r\n") else { return nil }
        let line = String(text.dropLast())
        let fields = line.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: false)
        guard fields.count == 5,
              fields[0] == "FLASHLINK_HOST/1",
              fields[1] == Substring(expectedNonce),
              fields[1].count == 32,
              fields[1].allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
              let portValue = UInt32(fields[2]), (1032...65514).contains(portValue),
              fields[3].count == 64,
              fields[3].allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return nil }
        let name = String(fields[4]).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name.count <= 100,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.value == 0xFFFD }),
              (try? HostAddress.parse(sourceAddress)) != nil else { return nil }
        return DiscoveredHost(
            id: String(fields[3]), name: name, address: sourceAddress, port: UInt16(portValue)
        )
    }

    private static func scan(
        targets: [String],
        responseFrom expectedAddress: String?,
        timeout: TimeInterval,
        discoveryPort: UInt16
    ) throws -> [DiscoveredHost] {
        guard !targets.isEmpty else { throw LanDiscoveryError.noInterfaces }
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw LanDiscoveryError.socket(errno) }
        defer { Darwin.close(fd) }

        var broadcast: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &broadcast, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw LanDiscoveryError.send(String(cString: strerror(errno)))
        }
        let nonce = try randomNonce()
        let query = Array("FLASHLINK_DISCOVER/1 \(nonce)\n".utf8)
        var lastSendError: Int32?
        var sent = false
        for target in targets {
            var endpoint = sockaddr_in()
            endpoint.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            endpoint.sin_family = sa_family_t(AF_INET)
            endpoint.sin_port = discoveryPort.bigEndian
            let parsed = target.withCString { inet_pton(AF_INET, $0, &endpoint.sin_addr) }
            guard parsed == 1 else { continue }
            let result = withUnsafePointer(to: &endpoint) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    query.withUnsafeBytes { bytes in
                        sendto(fd, bytes.baseAddress, bytes.count, 0, address, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            if result >= 0 { sent = true } else { lastSendError = errno }
        }
        guard sent else {
            throw LanDiscoveryError.send(lastSendError.map { String(cString: strerror($0)) } ?? "无可发送的网络接口")
        }

        let deadline = Date().addingTimeInterval(max(0, timeout))
        var found: [String: DiscoveredHost] = [:]
        var packet = [UInt8](repeating: 0, count: packetLimit)
        while found.count < responseLimit {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let waitMs = Int32(min(remaining * 1000, Double(Int32.max)).rounded(.up))
            let pollResult = poll(&pollFD, 1, waitMs)
            if pollResult == 0 { break }
            if pollResult < 0 {
                if errno == EINTR { continue }
                throw LanDiscoveryError.receive(String(cString: strerror(errno)))
            }
            guard pollFD.revents & Int16(POLLIN) != 0 else { continue }
            var source = sockaddr_in()
            var sourceLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &source) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    packet.withUnsafeMutableBytes { bytes in
                        recvfrom(fd, bytes.baseAddress, bytes.count, 0, address, &sourceLength)
                    }
                }
            }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw LanDiscoveryError.receive(String(cString: strerror(errno)))
            }
            let sourcePort = UInt16(bigEndian: source.sin_port)
            guard sourcePort == discoveryPort else { continue }
            var sourceAddress = source.sin_addr
            var addressBuffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &sourceAddress, &addressBuffer, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            let address = String(cString: addressBuffer)
            if let expectedAddress, expectedAddress != address { continue }
            let response = Self.parseResponse(
                Data(packet.prefix(count)), expectedNonce: nonce, sourceAddress: address,
                sourcePort: sourcePort, discoveryPort: discoveryPort
            )
            if let response { found[response.id] = found[response.id] ?? response }
        }
        return found.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func randomNonce() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let result = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard result == errSecSuccess else {
            throw LanDiscoveryError.send("无法生成安全随机数（\(result)）。")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func broadcastTargets() throws -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { throw LanDiscoveryError.noInterfaces }
        defer { if let head { freeifaddrs(head) } }
        var targets = Set<String>(["255.255.255.255"])
        var current = head
        while let item = current?.pointee {
            current = item.ifa_next
            guard let address = item.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
                  let netmask = item.ifa_netmask else { continue }
            let flags = Int32(item.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            let local = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let mask = netmask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let broadcast = in_addr(s_addr: local | ~mask)
            var value = broadcast
            var output = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &value, &output, socklen_t(INET_ADDRSTRLEN)) != nil {
                targets.insert(String(cString: output))
            }
        }
        return Array(targets).sorted()
    }
}
