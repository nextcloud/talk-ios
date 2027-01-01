//
// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//

import XCTest
@testable import NextcloudTalk

final class UnitAccountOrderTest: XCTestCase {

    func testWithoutSavedOrderAccountsStayInTheOrderTheyWereAdded() {
        XCTAssertEqual(AccountOrder.ordered(["a", "b", "c"], savedOrder: []), ["a", "b", "c"])
    }

    func testSavedOrderIsUsedAndNewAccountsGoToTheEnd() {
        XCTAssertEqual(AccountOrder.ordered(["a", "b", "c", "d"], savedOrder: ["c", "a", "b"]), ["c", "a", "b", "d"])
    }

    func testRemovedAndDuplicateAccountsInTheSavedOrderAreIgnored() {
        XCTAssertEqual(AccountOrder.ordered(["a", "b"], savedOrder: ["x", "b", "b", "a"]), ["b", "a"])
    }

    func testActiveAccountKeepsItsPlaceWhenReordering() {
        let reordered = AccountOrder.reordering(["a", "b", "c", "d"], activeAccountId: "b", inactiveOrder: ["d", "a", "c"])

        XCTAssertEqual(reordered, ["d", "b", "a", "c"])
    }

    func testReorderingWithoutChangesKeepsTheOrder() {
        XCTAssertEqual(AccountOrder.reordering(["a", "b", "c"], activeAccountId: "a", inactiveOrder: ["b", "c"]), ["a", "b", "c"])
    }
}
