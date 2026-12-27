// SPDX-License-Identifier: GPL-3.0-only

@testable import FlashLinkApplePlayer
import XCTest

final class AppleCursorControlsTests: XCTestCase {
    @MainActor
    func testModeSwitchDuringPendingHideAlwaysRestoresTrackpadCursor() async {
        let cursor = AppleCursorControls()
        var sent: [(UInt32, UInt32)] = []
        cursor.update(directVisible: false, trackpad: false)
        cursor.activate { kind, id, value in
            XCTAssertEqual(kind, .cursor)
            sent.append((id, value))
            return true
        }
        cursor.receive(id: sent[0].0, status: 0, value: 1)
        XCTAssertEqual(sent.map(\.1), [0, 2])
        cursor.update(directVisible: false, trackpad: true)
        cursor.receive(id: sent[1].0, status: 0, value: 2)
        XCTAssertEqual(sent.map(\.1), [0, 2, 1])
        cursor.receive(id: sent[2].0, status: 0, value: 1)
        XCTAssertTrue(cursor.visible == true)
        XCTAssertFalse(cursor.failed)
    }

    @MainActor
    func testMissingAckVerifiesOnceAndNeverReplaysWriteOrAcceptsStaleResponse() async {
        let cursor = AppleCursorControls()
        var sent: [(UInt32, UInt32)] = []
        let send: AppleLANVideoControls.Send = { _, id, value in sent.append((id, value)); return true }
        cursor.activate(send)
        cursor.update(directVisible: false, trackpad: false)
        cursor.receive(id: sent[0].0, status: 0, value: 1)
        cursor.timeout(id: sent[1].0)
        cursor.receive(id: sent[1].0, status: 0, value: 2)
        cursor.receive(id: sent[2].0, status: 0, value: 3)
        XCTAssertTrue(cursor.checking)
        cursor.receive(id: sent[2].0, status: 0, value: 1)
        XCTAssertTrue(cursor.failed)
        XCTAssertEqual(sent.map(\.1), [0, 2, 0])
        cursor.suspend()
        cursor.activate(send)
        cursor.receive(id: sent[2].0, status: 0, value: 2)
        XCTAssertNil(cursor.visible)
        cursor.receive(id: sent[3].0, status: 1, value: 0)
        XCTAssertTrue(cursor.unsupported)
        XCTAssertEqual(sent.map(\.1), [0, 2, 0, 0])
    }
}
