import Darwin
import Foundation

public struct HostAddress: Equatable, Sendable {
    public let host: String

    public init(host: String) { self.host = host }

    /// Manual discovery takes an IPv4 address only. The host response supplies
    /// its configured GameStream base port, avoiding a misleading port field.
    public static func parse(_ rawValue: String) throws -> HostAddress {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.contains(":"), !value.contains("/") else {
            throw HostAddressError.invalidAddress
        }
        var ipv4 = in_addr()
        guard value.withCString({ inet_pton(AF_INET, $0, &ipv4) == 1 }) else {
            throw HostAddressError.invalidAddress
        }
        return HostAddress(host: value)
    }
}

public enum HostAddressError: LocalizedError, Equatable {
    case invalidAddress

    public var errorDescription: String? { "请输入有效的局域网 IPv4 地址。" }
}
