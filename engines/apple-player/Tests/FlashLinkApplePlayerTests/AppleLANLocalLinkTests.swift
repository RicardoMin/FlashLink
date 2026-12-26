// SPDX-License-Identifier: GPL-3.0-only

@testable import FlashLinkApplePlayer
import Darwin
import XCTest

final class AppleLANLocalLinkTests: XCTestCase {
    private typealias Link = AppleLANLocalLink.Link
    private let active = UInt32(IFF_UP | IFF_RUNNING | IFF_BROADCAST)

    private func link(_ address: UInt32 = 0xC0A8_0123, mask: UInt32 = 0xFFFF_FF00,
                      index: Int = 4, flags: UInt32? = nil) -> Link {
        Link(index: index, flags: flags ?? active, address: address, mask: mask)
    }

    private func accepts(_ address: String, on index: Int = 4, links: [Link]) -> Bool {
        AppleLANLocalLink.accepts(address: address, interfaceIndex: index, links: links)
    }

    func testOnlyNeighboursOfTheResolvingInterface() {
        let links = [link(), link(0x0A02_0304, index: 7)]
        XCTAssertTrue(accepts("192.168.1.8", links: links))
        XCTAssertTrue(accepts("10.2.3.8", on: 7, links: links))
        XCTAssertFalse(accepts("10.2.3.8", links: links))
        XCTAssertFalse(accepts("192.168.2.8", links: links))
        XCTAssertFalse(accepts("192.168.1.8", links: []))
        XCTAssertFalse(accepts("192.168.1.8", on: 0, links: [link(index: 0)]))
    }

    func testRejectsEveryLocalAddressRegardlessOfInterfaceOrderAndState() {
        let other = link(0xC0A8_0108, mask: 0, index: 7, flags: 0)
        XCTAssertFalse(accepts("192.168.1.35", links: [link()]))
        XCTAssertFalse(accepts("192.168.1.8", links: [link(), other]))
        XCTAssertFalse(accepts("192.168.1.8", links: [other, link()]))
    }

    func testNetworkAndBroadcastUseActualPrefixIncludingOverlappingAliases() {
        let wide = link(0xAC10_0203, mask: 0xFFFF_FE00) // 172.16.2.3/23
        XCTAssertFalse(accepts("172.16.2.0", links: [wide]))
        XCTAssertTrue(accepts("172.16.2.255", links: [wide]))
        XCTAssertTrue(accepts("172.16.3.0", links: [wide]))
        XCTAssertFalse(accepts("172.16.3.255", links: [wide]))
        let alias = link(0xAC10_0382, mask: 0xFFFF_FFC0) // 172.16.3.130/26
        XCTAssertTrue(accepts("172.16.3.129", links: [alias]))
        XCTAssertFalse(accepts("172.16.3.128", links: [wide, alias]))
        XCTAssertFalse(accepts("172.16.3.191", links: [alias, wide]))
    }

    func testRejectsInvalidMasksAndInactiveOrNonBroadcastInterfaces() {
        for mask: UInt32 in [0, 0xFF00_FF00, 0xFFFF_FF04, 0xFFFF_FFFE, 0xFFFF_FFFF] {
            XCTAssertFalse(accepts("192.168.1.8", links: [link(mask: mask)]))
        }
        for flags in [active & ~UInt32(IFF_UP), active & ~UInt32(IFF_RUNNING),
                      active & ~UInt32(IFF_BROADCAST), active | UInt32(IFF_LOOPBACK),
                      active | UInt32(IFF_POINTOPOINT)] {
            XCTAssertFalse(accepts("192.168.1.8", links: [link(flags: flags)]))
        }
    }

    func testRejectsNonCanonicalAndNonPrivateTargetsEvenWithMatchingPrefix() {
        for address in ["192.168.1.08", "192.168.1.8 ", "192.168.1.8%en0", "192.168.1.8:47980",
                        "192.168.1.256", "::ffff:192.168.1.8", "pc.local"] {
            XCTAssertFalse(accepts(address, links: [link()]), address)
        }
        XCTAssertFalse(accepts("203.0.113.8", links: [link(0xCB00_7101)]))
        XCTAssertFalse(accepts("169.254.1.8", links: [link(0xA9FE_0101)]))
        XCTAssertFalse(accepts("172.32.1.8", links: [link(0xAC20_0101)]))
    }
}
