import Darwin
import Foundation
import FlashLinkMacCore

@main
enum CoreTests {
    static func main() async throws {
        try addressTests()
        try discoveryParserTests()
        try liveUDPTests()
        try pairingRequestTests()
        try await moonlightRuntimeTests()
        print("FlashLinkMacCore checks passed")
    }

    private static func addressTests() throws {
        let address = try HostAddress.parse(" 192.168.1.50 ")
        expect(address == HostAddress(host: "192.168.1.50"), "IPv4 parse")
        for input in ["", "https://192.168.1.50", "-flag", "192.168.1.50:", "192.168.1.50:47989", "999.1.1.1", "[::1]", "192.168.1.50/remote"] {
            do { _ = try HostAddress.parse(input); throw TestFailure("invalid address accepted: \(input)") }
            catch is HostAddressError { }
        }
    }

    private static func discoveryParserTests() throws {
        let nonce = String(repeating: "a", count: 32)
        let fingerprint = String(repeating: "b", count: 64)
        let good = "FLASHLINK_HOST/1 \(nonce) 47989 \(fingerprint) Studio PC\n"
        let parsed = LanDiscovery.parseResponse(Data(good.utf8), expectedNonce: nonce, sourceAddress: "192.168.1.30", sourcePort: 47980, discoveryPort: 47980)
        expect(parsed == DiscoveredHost(id: fingerprint, name: "Studio PC", address: "192.168.1.30", port: 47989), "valid discovery response")
        let invalid = [
            "OTHER_HOST/1 \(nonce) 47989 \(fingerprint) PC\n",
            "FLASHLINK_HOST/1 \(String(repeating: "c", count: 32)) 47989 \(fingerprint) PC\n",
            "FLASHLINK_HOST/1 \(nonce) 1024 \(fingerprint) PC\n",
            "FLASHLINK_HOST/1 \(nonce) 47989 bad PC\n",
            "FLASHLINK_HOST/1 \(nonce) 47989 \(fingerprint) \n",
            "FLASHLINK_HOST/1 \(nonce) 47989 \(fingerprint) PC",
            "FLASHLINK_HOST/1 \(nonce) 47989 \(fingerprint) bad\u{0000}name\n",
        ]
        for packet in invalid {
            expect(LanDiscovery.parseResponse(Data(packet.utf8), expectedNonce: nonce, sourceAddress: "192.168.1.30", sourcePort: 47980, discoveryPort: 47980) == nil, "malformed response rejected")
        }
        expect(LanDiscovery.parseResponse(Data(good.utf8), expectedNonce: nonce, sourceAddress: "192.168.1.30", sourcePort: 47979, discoveryPort: 47980) == nil, "wrong source port rejected")
    }

    private static func liveUDPTests() throws {
        let server = try UDPFixture()
        defer { server.close() }
        let fingerprint = String(repeating: "e", count: 64)
        server.respond { nonce in "FLASHLINK_HOST/1 \(nonce) 47989 \(fingerprint) Test Mac\n" }
        let discovered = try LanDiscovery.probe(address: "127.0.0.1", timeout: 0.8, discoveryPort: server.port)
        expect(discovered == DiscoveredHost(id: fingerprint, name: "Test Mac", address: "127.0.0.1", port: 47989), "live UDP probe round trip")

        let silent = try UDPFixture()
        defer { silent.close() }
        let absent = try LanDiscovery.probe(address: "127.0.0.1", timeout: 0.1, discoveryPort: silent.port)
        expect(absent == nil, "silent host returns no result")
    }

    private static func pairingRequestTests() throws {
        let attempt = try FlashLinkPairingAttempt.make(deviceName: "Mac\nBook")
        expect(attempt.token.count == 32 && attempt.token.allSatisfy(\.isHexDigit) && attempt.token == attempt.token.lowercased(), "pair token format")
        expect(attempt.pin.count == 4 && attempt.pin.allSatisfy(\.isNumber), "pair PIN format")
        expect(attempt.deviceName == "MacBook", "pair device name is safe")
        let line = try unwrap(attempt.consentLine, "consent request line")
        expect(line == "FLASHLINK_PAIR/1 \(attempt.token) \(attempt.pin) MacBook\n", "consent request matches Windows protocol")
        let code = try unwrap(attempt.confirmationCode(hostFingerprint: "abcdef012345" + String(repeating: "0", count: 52)), "host confirmation code")
        expect(code == "ABCD EF01 2345 \(attempt.pin)", "host confirmation code layout")
        expect(attempt.confirmationCode(hostFingerprint: String(repeating: "g", count: 64)) == nil, "invalid host fingerprint rejected")
    }

    private static func moonlightRuntimeTests() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("flashlink-player-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("arguments.txt")
        let executable = directory.appendingPathComponent("fake-moonlight")
        let script = #"""
        #!/bin/sh
        printf '%s\n' "$FLASHLINK_HOST_FINGERPRINT" "$FLASHLINK_HOST_ADDRESS" "${FLASHLINK_PAIRING_NAME:-none}" "$@" > arguments.txt
        case "$1:$2" in
            pair:192.168.1.31:47989) exit 0 ;;
            pair:*) exit 20 ;;
            stream:192.168.1.31:47989) exit 21 ;;
            stream:*) exit 0 ;;
        esac
        """# + "\n"
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let runtime = try MoonlightRuntime(executableURL: executable, configurationDirectory: directory)
        let host = DiscoveredHost(id: String(repeating: "a", count: 64), name: "Windows PC", address: "192.168.1.30", port: 47989)
        let attempt = try FlashLinkPairingAttempt.make(deviceName: "Test Mac")
        try await runtime.pair(host: host, attempt: attempt)
        let pairingLines = try String(contentsOf: marker, encoding: .utf8).split(separator: "\n").map(String.init)
        expect(pairingLines == [host.id, "192.168.1.30:47989", "FlashLink-\(attempt.token)", "pair", "192.168.1.30:47989", "--pin", attempt.pin], "pair uses the discovered endpoint and FlashLink authorization identity")

        let status = try await runtime.stream(host: host)
        expect(status == 0, "stream exits successfully")
        let streamLines = try String(contentsOf: marker, encoding: .utf8).split(separator: "\n").map(String.init)
        expect(streamLines == [host.id, "192.168.1.30:47989", "none", "stream", "192.168.1.30:47989", "Desktop", "--display-mode", "windowed", "--absolute-mouse"], "stream uses the same local identity directory and starts Desktop")
        expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("portable.dat").path), "pairing and streaming use isolated portable settings")

        var unpaired = host
        unpaired.address = "192.168.1.31"
        let unpairedStatus = try await runtime.stream(host: unpaired)
        expect(unpairedStatus == MoonlightRuntime.needsPairing, "host can request pairing again after revocation")
        do {
            try await runtime.pair(host: unpaired, attempt: attempt)
            throw TestFailure("closing the player without pairing was reported as success")
        } catch MoonlightRuntimeError.pairingFailed(0) { }
    }

    private static func unwrap<T>(_ value: T?, _ label: String) throws -> T {
        guard let value else { throw TestFailure("missing: \(label)") }
        return value
    }

    private static func expect(_ condition: Bool, _ label: String) {
        guard condition else { fatalError("FAILED: \(label)") }
    }
}

private struct TestFailure: Error { let message: String; init(_ message: String) { self.message = message } }

private final class UDPFixture {
    private let fd: Int32
    let port: UInt16
    private let queue = DispatchQueue(label: "flashlink.test.udp-fixture")
    init() throws {
        let socketFD = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard socketFD >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = 0
        _ = "127.0.0.1".withCString { inet_pton(AF_INET, $0, &local.sin_addr) }
        let bindResult = withUnsafePointer(to: &local) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bindResult == 0 else { let code = errno; Darwin.close(socketFD); throw POSIXError(.init(rawValue: code) ?? .EIO) }
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socketFD, $0, &length) } }
        guard nameResult == 0 else { let code = errno; Darwin.close(socketFD); throw POSIXError(.init(rawValue: code) ?? .EIO) }
        fd = socketFD
        port = UInt16(bigEndian: bound.sin_port)
    }
    func respond(_ makeResponse: @escaping (String) -> String) {
        queue.async { [fd] in
            var buffer = [UInt8](repeating: 0, count: 512)
            var peer = sockaddr_in()
            var peerLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &peer) { p in p.withMemoryRebound(to: sockaddr.self, capacity: 1) { addr in buffer.withUnsafeMutableBytes { recvfrom(fd, $0.baseAddress, $0.count, 0, addr, &peerLength) } } }
            guard count > 0, let query = String(bytes: buffer.prefix(count), encoding: .utf8), query.hasPrefix("FLASHLINK_DISCOVER/1 "), query.hasSuffix("\n") else { return }
            let nonce = String(query.dropFirst("FLASHLINK_DISCOVER/1 ".count).dropLast())
            let response = Array(makeResponse(nonce).utf8)
            _ = withUnsafePointer(to: &peer) { p in p.withMemoryRebound(to: sockaddr.self, capacity: 1) { addr in response.withUnsafeBytes { sendto(fd, $0.baseAddress, $0.count, 0, addr, peerLength) } } }
        }
    }
    func close() { Darwin.close(fd) }
}
