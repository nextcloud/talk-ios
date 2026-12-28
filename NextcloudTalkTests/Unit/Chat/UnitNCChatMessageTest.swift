//
// SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//

import XCTest
@testable import NextcloudTalk

final class UnitNCChatMessageTest: TestBaseRealm {

    // MARK: - Reactions

    /// Applies reactions the way the app does: a first store, then updates on top of it
    private func reactionOrder(_ reactions: [[String: Int]]) -> [String] {
        var storedMessage: NCChatMessage?

        for counts in reactions {
            let dict: [String: Any] = ["id": 1, "token": "orderToken", "message": "Hi", "reactions": counts]
            guard let parsed = NCChatMessage(dictionary: dict, andAccountId: TestBaseRealm.fakeAccountId) else { continue }

            if let storedMessage {
                NCChatMessage.update(storedMessage, with: parsed, isRoomLastMessage: false)
            } else {
                storedMessage = parsed
            }
        }

        return storedMessage?.reactionsArray().map { $0.reaction } ?? []
    }

    // Like the web client, where only a reaction whose own count changed ever moves
    func testNewReactionIsAppendedInsteadOfPushingTheOthersAside() throws {
        let order = reactionOrder([["👍": 1, "😀": 1], ["👍": 1, "😀": 1, "❤️": 1]])

        XCTAssertEqual(order, ["👍", "😀", "❤️"],
                       "A new reaction must be appended, not sorted in front of the existing ones")
    }

    func testOnlyTheReactionWhoseCountChangedMoves() throws {
        let before = reactionOrder([["👍": 1, "😀": 1, "❤️": 1]])
        let after = reactionOrder([["👍": 1, "😀": 1, "❤️": 1], ["👍": 1, "😀": 3, "❤️": 1]])

        XCTAssertEqual(after.first, "😀", "The reaction that gained counts moves to the front")
        XCTAssertEqual(after.filter { $0 != "😀" }, before.filter { $0 != "😀" },
                       "The reactions that did not change keep their order")
    }

    func testReactionUsedAgainAfterBeingRemovedIsAppended() throws {
        let order = reactionOrder([["👍": 1, "😀": 1, "❤️": 1], ["👍": 1, "❤️": 1], ["👍": 1, "❤️": 1, "😀": 1]])

        XCTAssertEqual(order.last, "😀", "A reaction that is used again is appended, like any other new one")
    }

    // A Swift Dictionary iterates depending on a per-process hash seed, so without a stored order the
    // row came out differently on every app launch
    func testReactionOrderIsTheSameAcrossCalls() throws {
        let reactions = [["👍": 2, "😀": 2, "❤️": 2, "🎉": 2, "🙏": 2]]

        let order = reactionOrder(reactions)
        XCTAssertEqual(order.count, 5)
        XCTAssertEqual(reactionOrder(reactions), order)
        XCTAssertEqual(reactionOrder(reactions), order)
    }

    // Nothing to keep the order of on the first store, so they get a fixed one instead
    func testFirstStoredReactionsGetAFixedOrder() throws {
        XCTAssertEqual(reactionOrder([["😀": 1, "👍": 1, "❤️": 1]]), ["❤️", "👍", "😀"])
    }

    /// A message as it comes back from the database
    private func storedMessage(reactions: [String: Int], ownReactions: [String]) -> NCChatMessage {
        let message = NCChatMessage()
        let pairs = reactions.map { [$0.key, $0.value] as [Any] }
        message.reactionsJSONString = String(data: try! JSONSerialization.data(withJSONObject: pairs), encoding: .utf8)
        message.reactionsSelfJSONString = String(data: try! JSONSerialization.data(withJSONObject: ownReactions), encoding: .utf8)

        return message
    }

    // An update in between replaces the message with the stored one, which doesn't know the reaction yet
    func testReactionAddedButNotEchoedBackYetIsKept() throws {
        let shownMessage = NCChatMessage()
        shownMessage.setOrUpdateTemporaryReaction("👍", state: .adding)

        let updatedMessage = storedMessage(reactions: [:], ownReactions: [])
        updatedMessage.copyPendingReactions(from: shownMessage)

        XCTAssertEqual(updatedMessage.reactionsArray().map { $0.reaction }, ["👍"],
                       "A reaction the server has not echoed back yet must stay on the message")
        XCTAssertTrue(updatedMessage.reactionsArray().first?.userReacted == true)
    }

    func testReactionRemovedButNotEchoedBackYetStaysRemoved() throws {
        let shownMessage = NCChatMessage()
        shownMessage.setOrUpdateTemporaryReaction("👍", state: .removing)

        // The server still has our reaction
        let updatedMessage = storedMessage(reactions: ["👍": 1], ownReactions: ["👍"])
        updatedMessage.copyPendingReactions(from: shownMessage)

        XCTAssertTrue(updatedMessage.reactionsArray().isEmpty,
                      "A reaction we removed must not come back until the server says it is still there")
    }

    // Once confirmed the message carries the reaction itself, keeping it too would count it twice
    func testEchoedBackReactionIsNoLongerKept() throws {
        let shownMessage = NCChatMessage()
        shownMessage.setOrUpdateTemporaryReaction("👍", state: .added)

        let updatedMessage = storedMessage(reactions: ["👍": 2], ownReactions: ["👍"])
        updatedMessage.copyPendingReactions(from: shownMessage)

        XCTAssertEqual(updatedMessage.temporaryReactions().count, 0)
        XCTAssertEqual(updatedMessage.reactionsArray().first?.count, 2, "The reaction must not be counted twice")
    }

    // Taking only the counts would leave our reaction unmarked, and counted again as a temporary one
    func testRoomLastMessageUpdateDoesNotDesyncReactionsFromOurOwn() throws {
        // We reacted, and are waiting for the server to confirm it
        let shownMessage = NCChatMessage()
        shownMessage.setOrUpdateTemporaryReaction("👍", state: .added)

        // A room update arrives first: it counts our reaction, but carries no reactionsSelf
        let message = storedMessage(reactions: [:], ownReactions: [])
        let roomLastMessage = storedMessage(reactions: ["👍": 1], ownReactions: [])
        NCChatMessage.update(message, with: roomLastMessage, isRoomLastMessage: true)

        message.copyPendingReactions(from: shownMessage)

        XCTAssertEqual(message.reactionsArray().first?.count, 1,
                       "Our reaction must not be counted both by the room update and as a temporary one")
    }

    // Messages stored before reactions were kept in order hold a JSON object instead of pairs
    func testReactionsStoredInTheOldFormatAreStillRead() throws {
        let message = NCChatMessage()
        message.reactionsJSONString = "{\"👍\":3,\"😀\":1}"

        XCTAssertEqual(message.reactionsArray().map { $0.reaction }, ["👍", "😀"])
        XCTAssertEqual(message.reactionsArray().map { $0.count }, [3, 1])
    }

    // The chat view sets the preview size on copies taken when the messages were loaded
    func testPreviewSizeFromOutdatedCopyKeepsStoredReactions() throws {
        let fileParameters: [String: Any] = ["type": "file", "id": "9", "name": "photo.jpeg", "mimetype": "image/jpeg"]
        let messageDict: [String: Any] = ["id": 1, "token": "previewToken", "message": "{file}", "messageParameters": ["file": fileParameters]]
        let message = try XCTUnwrap(NCChatMessage(dictionary: messageDict, andAccountId: TestBaseRealm.fakeAccountId))

        try realm.transaction {
            realm.add(message)
        }

        // Loaded by the chat view before the reaction arrives
        let shownMessage = NCChatMessage(value: message)

        var reactedDict = messageDict
        reactedDict["reactions"] = ["😅": 1]
        let reactedMessage = try XCTUnwrap(NCChatMessage(dictionary: reactedDict, andAccountId: TestBaseRealm.fakeAccountId))

        try realm.transaction {
            NCChatMessage.update(message, with: reactedMessage, isRoomLastMessage: false)
        }

        shownMessage.setPreviewImageSize(CGSize(width: 120, height: 84))

        // Fetched again, file() is cached per object
        let storedMessage = try XCTUnwrap(NCChatMessage.objects(where: "internalId = %@", message.internalId!).firstObject() as? NCChatMessage)
        XCTAssertEqual(storedMessage.reactionsArray().map { $0.reaction }, ["😅"], "The reaction must survive the preview size update")
        XCTAssertEqual(storedMessage.file().previewImageHeight, 84)
        XCTAssertEqual(storedMessage.file().previewImageWidth, 120)
    }

    func testUnreadMessageSeparatorUrlCheck() throws {
        let message = NCChatMessage()
        message.messageId = MessageSeparatorTableViewCell.unreadMessagesSeparatorId

        updateCapabilities { cap in
            cap.referenceApiSupported = true
        }

        XCTAssertFalse(message.containsURL())
    }

    func testMentionRendering() throws {
        let mentionParameters = """
        {
            "mention-user1": {
                "type": "user",
                "id": "username@nextcloud.invalid",
                "name": "Username with space",
                "server": "https://nextcloud.invalid"
            }
        }
        """

        let mentionMessage = NCChatMessage()
        mentionMessage.messageParametersJSONString = mentionParameters

        mentionMessage.message = "{mention-user1}"
        XCTAssertEqual(mentionMessage.parsedMarkdownForChat().string, "@Username with space")

        mentionMessage.message = "{\n{mention-user1}"
        XCTAssertEqual(mentionMessage.parsedMarkdownForChat().string, "{\n@Username with space")

        mentionMessage.message = "@{mention-user1}"
        XCTAssertEqual(mentionMessage.parsedMarkdownForChat().string, "@@Username with space")

        mentionMessage.message = " abc{mention-user1}abc "
        XCTAssertEqual(mentionMessage.parsedMarkdownForChat().string, " abc@Username with spaceabc ")

        mentionMessage.message = "{mention-user1}{mention-user2}"
        XCTAssertEqual(mentionMessage.parsedMarkdownForChat().string, "@Username with space{mention-user2}")
    }

    func testMentionParameters() throws {
        let messageParameters = """
        {
            "actor": {
                "type": "user",
                "id": "admin",
                "name": "admin ABC",
                "mention-id": "admin"
            },
            "mention-federated-user1": {
                "type": "user",
                "id": "user1",
                "name": "User1 Displayname",
                "server": "https://nextcloud.local",
                "mention-id": "federated_user/user1@nextcloud.local"
            },
            "mention-user1": {
                "type": "user",
                "id": "alice",
                "name": "alice",
                "mention-id": "alice"
            },
            "mention-call1": {
                "type": "call",
                "id": "12345",
                "name": "Group Conversation",
                "call-type": "public",
                "icon-url": "https://nextcloud.local/ocs/v2.php/apps/spreed/api/v1/room/12345/avatar?v=1b893bde",
                "mention-id": "all"
            }
        }
        """

        let message = NCChatMessage()
        message.messageParametersJSONString = messageParameters

        message.message = "Hello {mention-user1} --- hello {mention-federated-user1} --- hello {mention-call1} 123"
        XCTAssertEqual(message.parsedMarkdownForChat().string, "Hello @alice --- hello @User1 Displayname --- hello @Group Conversation 123")

        let mentionsDict = message.mentionMessageParameters
        XCTAssertEqual(mentionsDict.count, 3)

        let userMention = mentionsDict.first(where: { $0.value.type == "user" && !$0.key.contains("federated") })!.value
        XCTAssertEqual(userMention.mention?.mentionId, "alice")

        let federatedMention = mentionsDict.first(where: { $0.value.type == "user" && $0.key.contains("federated") })!.value
        XCTAssertEqual(federatedMention.mention?.mentionId, "federated_user/user1@nextcloud.local")

        let callMention = mentionsDict.first(where: { $0.value.type == "call" })!.value
        XCTAssertEqual(callMention.mention?.mentionId, "all")

        XCTAssertEqual(message.sendingMessage, "Hello @\"alice\" --- hello @\"federated_user/user1@nextcloud.local\" --- hello @\"all\" 123")
        XCTAssertEqual(message.sendingMessageWithDisplayNames, "Hello @alice --- hello @User1 Displayname --- hello @Group Conversation 123")
    }

    func testLastMessageFileUpdate() throws {
        let fileMessageParameters = """
        {
            "actor": {
                "type": "user",
                "id": "admin",
                "name": "admin"
            },
            "file": {
                "type": "file",
                "id": "9",
                "name": "photo-1517603250781-c4eac1449a80.jpeg",
                "size": 444676,
                "path": "Media/photo-1517603250781-c4eac1449a80.jpeg",
                "link": "https://nextcloud-mm.local/index.php/f/9",
                "etag": "60fb4ececc370787b1cdc5623ff4a189",
                "permissions": 27,
                "mimetype": "image/jpeg",
                "preview-available": "yes",
                "width": 1491,
                "height": 837
            }
        }
        """

        let newFileMessageParameters = """
        {
            "actor": {
                "type": "user",
                "id": "bob",
                "name": "bob"
            },
            "file": {
                "type": "file",
                "id": "9",
                "name": "abc.jpeg",
                "size": 444676,
                "path": "abc.jpeg",
                "link": "https://nextcloud-mm.local/index.php/f/9",
                "etag": "60fb4ececc370787b1cdc5623ff4a189",
                "permissions": 27,
                "mimetype": "image/jpeg",
                "preview-available": "yes",
                "width": 1491,
                "height": 837
            }
        }
        """

        let existingMessage = NCChatMessage()
        existingMessage.messageId = 1
        existingMessage.internalId = "internal-1"
        existingMessage.message = "existing"
        existingMessage.messageParametersJSONString = fileMessageParameters

        let updateMessage = NCChatMessage()
        updateMessage.messageId = 1
        updateMessage.internalId = "internal-1"
        updateMessage.message = "new"
        updateMessage.messageParametersJSONString = newFileMessageParameters

        NCChatMessage.update(existingMessage, with: updateMessage, isRoomLastMessage: true)
        XCTAssertEqual(existingMessage.message, "new")
        XCTAssertEqual(existingMessage.file().path, "Media/photo-1517603250781-c4eac1449a80.jpeg")

        let parameters = (existingMessage.messageParameters as? [String: Any])?["actor"] as? [String: String]
        XCTAssertEqual(try XCTUnwrap(parameters)["name"], "bob")
    }

    // MARK: - Editing

    private func editableMessage(fromActorId actorId: String, inRoom room: NCRoom, moderatorsEditMessages: Bool?, federatedChatConfig: [String: Any]? = nil) -> Bool {
        var chatConfig: [String: Any] = [:]
        chatConfig["moderators-edit-messages"] = moderatorsEditMessages
        let spreed: [String: Any] = ["features": ["edit-messages"], "config": ["chat": chatConfig]]
        NCDatabaseManager.sharedInstance().setServerCapabilities(["capabilities": ["spreed": spreed]], forAccountId: TestBaseRealm.fakeAccountId)

        if let federatedChatConfig {
            let federatedSpreed: [String: Any] = ["features": ["edit-messages"], "config": ["chat": federatedChatConfig]]
            NCDatabaseManager.sharedInstance().setFederatedCapabilities(federatedSpreed, forAccountId: TestBaseRealm.fakeAccountId, remoteServer: room.remoteServer, roomToken: room.token, withProxyHash: "proxyHash")
        }

        let dict: [String: Any] = ["id": 1, "token": room.token ?? "", "message": "Hi", "messageType": kMessageTypeComment,
                                   "actorType": "users", "actorId": actorId, "timestamp": Int(Date().timeIntervalSince1970)]
        let message = NCChatMessage(dictionary: dict, andAccountId: TestBaseRealm.fakeAccountId)!
        let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: TestBaseRealm.fakeAccountId)!

        return message.isEditable(for: account, in: room)
    }

    private func addModeratedRoom(federated: Bool = false) -> NCRoom {
        return addRoom(withToken: "editToken") { room in
            room.type = .group
            room.participantType = .moderator
            if federated {
                room.remoteServer = "https://remote.example.com"
                room.remoteToken = "editToken"
            }
        }
    }

    func testModeratorCanEditOthersMessagesWhenAllowedOrMissing() {
        let room = addModeratedRoom()

        XCTAssertTrue(editableMessage(fromActorId: "otherUser", inRoom: room, moderatorsEditMessages: true))
        XCTAssertTrue(editableMessage(fromActorId: "otherUser", inRoom: room, moderatorsEditMessages: nil))
    }

    func testModeratorCannotEditOthersMessagesWhenDisabled() {
        let room = addModeratedRoom()

        XCTAssertFalse(editableMessage(fromActorId: "otherUser", inRoom: room, moderatorsEditMessages: false))
        XCTAssertTrue(editableMessage(fromActorId: TestConstants.username, inRoom: room, moderatorsEditMessages: false))
    }

    func testFederatedRoomUsesRemoteModeratorsEditMessages() {
        let room = addModeratedRoom(federated: true)

        XCTAssertFalse(editableMessage(fromActorId: "otherUser", inRoom: room, moderatorsEditMessages: true, federatedChatConfig: ["moderators-edit-messages": false]))
        XCTAssertTrue(editableMessage(fromActorId: "otherUser", inRoom: room, moderatorsEditMessages: false, federatedChatConfig: [:]))
    }
}
