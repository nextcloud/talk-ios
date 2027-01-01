//
// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//

import XCTest
@testable import NextcloudTalk

final class UnitAccountSwitchOrderTest: XCTestCase {

    private let accounts = ["alice", "bob", "carol"]

    func testNextAndPreviousAccount() {
        XCTAssertEqual(AccountSwitchOrder.neighbour(of: "bob", in: accounts, direction: .next), "carol")
        XCTAssertEqual(AccountSwitchOrder.neighbour(of: "bob", in: accounts, direction: .previous), "alice")
    }

    func testWrapsAroundAtTheEnds() {
        XCTAssertEqual(AccountSwitchOrder.neighbour(of: "carol", in: accounts, direction: .next), "alice")
        XCTAssertEqual(AccountSwitchOrder.neighbour(of: "alice", in: accounts, direction: .previous), "carol")
    }

    func testTwoAccountsSwitchToEachOther() {
        XCTAssertEqual(AccountSwitchOrder.neighbour(of: "alice", in: ["alice", "bob"], direction: .next), "bob")
        XCTAssertEqual(AccountSwitchOrder.neighbour(of: "alice", in: ["alice", "bob"], direction: .previous), "bob")
    }

    func testNoSwitchWithOneAccountOrUnknownAccount() {
        XCTAssertNil(AccountSwitchOrder.neighbour(of: "alice", in: ["alice"], direction: .next))
        XCTAssertNil(AccountSwitchOrder.neighbour(of: "dave", in: accounts, direction: .next))
        XCTAssertNil(AccountSwitchOrder.neighbour(of: "alice", in: [], direction: .previous))
    }

    func testSwipeDirectionNeedsTheThreshold() {
        XCTAssertEqual(AccountSwitchOrder.direction(forVerticalTranslation: -24, threshold: 24), .next)
        XCTAssertEqual(AccountSwitchOrder.direction(forVerticalTranslation: 30, threshold: 24), .previous)
        XCTAssertNil(AccountSwitchOrder.direction(forVerticalTranslation: -23, threshold: 24))
        XCTAssertNil(AccountSwitchOrder.direction(forVerticalTranslation: 10, threshold: 24))
        XCTAssertNil(AccountSwitchOrder.direction(forVerticalTranslation: 0, threshold: 24))
    }

    func testNewPictureComesFromWhereTheFingerCameFrom() {
        XCTAssertEqual(AccountSwitchOrder.slideSubtype(for: .next), .fromBottom)
        XCTAssertEqual(AccountSwitchOrder.slideSubtype(for: .previous), .fromTop)
    }
}
