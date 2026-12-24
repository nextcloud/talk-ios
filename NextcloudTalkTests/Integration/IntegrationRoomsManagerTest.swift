//
// SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//

import XCTest
import Foundation
@testable import NextcloudTalk

final class IntegrationRoomsManagerTest: TestBase {

    private final class StubRoomsManager: NCRoomsManager {
        var statuses = [Int]()
        var requests = [TimeInterval]()

        override func joinRoomHelper(_ token: String, withAccount account: TalkAccount, forCall call: Bool,
                                     completionBlock: @escaping (String?, NCRoom?, Error?, Int, String?) -> Void) {
            requests.append(ProcessInfo.processInfo.systemUptime)
            guard !statuses.isEmpty else {
                XCTFail("Unexpected join request")
                return
            }
            let status = statuses.removeFirst()
            if status == 200 {
                completionBlock("session", nil, nil, status, nil)
            } else {
                completionBlock(nil, nil, NSError(domain: NSURLErrorDomain, code: status), status, nil)
            }
        }
    }

    private func checkJoin(_ statuses: [Int], reopen: Bool = false) {
        let manager = StubRoomsManager()
        manager.statuses = statuses
        let account = NCDatabaseManager.sharedInstance().activeAccount()
        let token = "retry-test"
        let joined = expectation(description: "Terminal join notification")
        var notifications = 0
        let observer = NotificationCenter.default.addObserver(forName: .NCRoomsManagerDidJoinRoom, object: manager, queue: nil) { note in
            notifications += 1
            if statuses.last == 200 {
                XCTAssertNotNil(note.userInfo?["roomController"])
                XCTAssertNil(note.userInfo?["error"])
            } else {
                XCTAssertNotNil(note.userInfo?["error"])
                XCTAssertEqual(note.userInfo?["statusCode"] as? Int, statuses.last)
            }
            joined.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        manager.joinRoom(token, forAccountId: account.accountId, forCall: false)
        XCTAssertEqual(manager.requests.count, 1)
        if reopen {
            manager.leaveRoom(token, forAccount: account)
            manager.joinRoom(token, forAccountId: account.accountId, forCall: false)
            XCTAssertEqual(manager.requests.count, 2)
        }
        if reopen || statuses == [503] {
            XCTAssertEqual(notifications, 1)
        }
        wait(for: [joined], timeout: TestConstants.timeoutShort)
        if reopen {
            let deadline = expectation(description: "Abandoned retry deadline passed")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { deadline.fulfill() }
            wait(for: [deadline], timeout: TestConstants.timeoutShort)
        } else {
            for (previous, next) in zip(manager.requests, manager.requests.dropFirst()) {
                XCTAssertGreaterThanOrEqual(next - previous, 1)
            }
        }
        XCTAssertEqual(manager.requests.count, statuses.count)
        XCTAssertEqual(notifications, 1)
    }

    func testJoinSucceedsAfterTwoFailures() {
        checkJoin([500, 500, 200])
    }

    func testJoinExhaustsRetries() {
        checkJoin([500, 500, 500, 500])
    }

    func testMaintenanceSkipsRetries() {
        checkJoin([503])
    }

    func testReopeningRoomAbandonsPendingRetry() {
        checkJoin([500, 200], reopen: true)
    }

    func testJoinNonExistantRoom() throws {
        let roomToken = "nonexistantToken"

        expectation(forNotification: .NCRoomsManagerDidJoinRoom, object: nil) { notification -> Bool in
            XCTAssertEqual(NCRoomsManager.shared.joiningAttempts, 3)

            XCTAssertNotNil(notification.userInfo?["error"])
            XCTAssertNotNil(notification.userInfo?["statusCode"])
            XCTAssertNotNil(notification.userInfo?["errorReason"])

            XCTAssertEqual(notification.userInfo?["token"] as! String, roomToken)

            // There's no NCRoomController when joining fails
            XCTAssertNil(notification.userInfo?["roomController"])

            return true
        }

        let activeAccount = NCDatabaseManager.sharedInstance().activeAccount()
        NCRoomsManager.shared.joinRoom(roomToken, forAccountId: activeAccount.accountId, forCall: false)

        waitForExpectations(timeout: TestConstants.timeoutShort)
    }

    func testJoinLeaveExistantRoom() throws {
        let activeAccount = NCDatabaseManager.sharedInstance().activeAccount()
        var roomToken = ""

        let exp = expectation(description: "\(#function)\(#line)")

        // Create a room
        NCAPIController.sharedInstance().createRoom(forAccount: activeAccount, withInvite: nil, ofType: .public, andName: "Test Join Room") { room, error in
            XCTAssertNil(error)

            roomToken = room?.token ?? ""

            exp.fulfill()
        }

        waitForExpectations(timeout: TestConstants.timeoutShort, handler: nil)

        // Setup expectations for the DidJoinRoom notification
        expectation(forNotification: .NCRoomsManagerDidJoinRoom, object: nil) { notification -> Bool in
            XCTAssertEqual(NCRoomsManager.shared.joiningAttempts, 0)

            XCTAssertNil(notification.userInfo?["error"])
            XCTAssertNil(notification.userInfo?["statusCode"])
            XCTAssertNil(notification.userInfo?["errorReason"])

            XCTAssertEqual(notification.userInfo?["token"] as! String, roomToken)

            // Check if the NCRoomController was correctly added to the activeRooms dictionary
            XCTAssertNotNil(NCRoomsManager.shared.activeRooms[roomToken])

            // When successfully joined, the NCRoomController should be included in the notification
            XCTAssertNotNil(notification.userInfo?["roomController"])

            return true
        }

        // Try to join the room
        NCRoomsManager.shared.joinRoom(roomToken, forAccountId: activeAccount.accountId, forCall: false)

        waitForExpectations(timeout: TestConstants.timeoutShort)

        // Setup expectations for the DidLeaveRoom notification
        expectation(forNotification: .NCRoomsManagerDidLeaveRoom, object: nil) { notification -> Bool in
            XCTAssertNil(notification.userInfo?["error"])

            XCTAssertEqual(notification.userInfo?["token"] as! String, roomToken)

            // Check if the NCRoomController was correctly removed from the activeRooms dictionary
            XCTAssertNil(NCRoomsManager.shared.activeRooms[roomToken])

            return true
        }

        // Try to leave the room
        NCRoomsManager.shared.leaveChat(inRoom: roomToken, forAccount: activeAccount)

        waitForExpectations(timeout: TestConstants.timeoutShort)
    }

}
