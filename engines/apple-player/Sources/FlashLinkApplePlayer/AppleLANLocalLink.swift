// SPDX-License-Identifier: GPL-3.0-only

import Darwin

/// Bonjour records are untrusted. Only probe a unicast neighbour on the
/// interface where the service was resolved. Manual lookups remain separate.
enum AppleLANLocalLink {
    struct Link {
        let index: Int
        let flags: UInt32
        // Both values are in host byte order.
        let address: UInt32
        let mask: UInt32
    }

    static func accepts(address: String, interfaceIndex: Int) -> Bool {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return false }
        defer { freeifaddrs(first) }

        var links: [Link] = []
        var cursor = head
        while let current = cursor {
            let entry = current.pointee
            cursor = entry.ifa_next
            guard let local = ipv4(entry.ifa_addr) else { continue }
            // Even an interface with no usable mask can own the target IP.
            let name: UnsafeMutablePointer<CChar>? = entry.ifa_name
            let index = name.map { Int(if_nametoindex($0)) } ?? 0
            links.append(Link(index: index, flags: entry.ifa_flags, address: local,
                              mask: ipv4(entry.ifa_netmask, isMask: true) ?? 0))
        }
        return accepts(address: address, interfaceIndex: interfaceIndex, links: links)
    }

    static func accepts(address: String, interfaceIndex: Int, links: [Link]) -> Bool {
        var ip = in_addr()
        guard interfaceIndex > 0, AppleLANDiscovery.isPrivateIPv4(address),
              address.withCString({ inet_pton(AF_INET, $0, &ip) }) == 1 else { return false }
        let target = UInt32(bigEndian: ip.s_addr)
        let required = UInt32(IFF_UP | IFF_RUNNING | IFF_BROADCAST)
        let excluded = UInt32(IFF_LOOPBACK | IFF_POINTOPOINT)
        var neighbour = false
        for link in links {
            if target == link.address { return false }
            guard link.index == interfaceIndex, link.flags & required == required,
                  link.flags & excluded == 0 else { continue }
            let hostBits = ~link.mask
            // Contiguous masks only. /0 is not a local prefix and /31 and
            // /32 have no usable host pair on a broadcast interface.
            guard link.mask != 0, hostBits >= 3, hostBits & (hostBits + 1) == 0 else { continue }
            let network = link.address & link.mask
            guard target & link.mask == network else { continue }
            // Check all aliases, even if a broader prefix matched first.
            if target == network || target == (network | hostBits) { return false }
            neighbour = true
        }
        return neighbour
    }

    private static func ipv4(_ pointer: UnsafeMutablePointer<sockaddr>?, isMask: Bool = false) -> UInt32? {
        guard let pointer else { return nil }
        let family = Int32(pointer.pointee.sa_family)
        let length = Int(pointer.pointee.sa_len)
        // BSD masks may omit the family and trailing zero bytes. Copy only
        // the available prefix into a zero-filled, correctly aligned value.
        guard family == AF_INET || (isMask && family == AF_UNSPEC),
              length >= (isMask ? 5 : 8), length <= MemoryLayout<sockaddr_in>.size else { return nil }
        var value = sockaddr_in()
        memcpy(&value, pointer, length)
        return UInt32(bigEndian: value.sin_addr.s_addr)
    }
}
