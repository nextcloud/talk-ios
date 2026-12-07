//
// SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation
import Realm
import SwiftyAttributes

extension Array where Element == NCRoom {

    mutating func sortRooms(withGroupMode groupMode: NCRoomGroupMode, withSortOrder sortOrder: NCRoomSortOrder, lastActivityByToken: [String: Int] = [:]) {
        self.sort { (first: NCRoom, second: NCRoom) in
            // 1. Favorites
            if first.isFavorite != second.isFavorite {
                return first.isFavorite
            }

            // 2. Group mode
            if groupMode == .groupFirst || groupMode == .privateFirst {
                let firstIsOneToOne = first.isOneToOne
                let secondIsOneToOne = second.isOneToOne

                if firstIsOneToOne != secondIsOneToOne {
                    let oneToOneFirst = groupMode == .privateFirst
                    return firstIsOneToOne == oneToOneFirst
                }
            }

            // 3. Sort order
            if sortOrder == .alphabetical {
                return first.displayName.localizedCaseInsensitiveCompare(second.displayName) == .orderedAscending
            }

            // Default: Recent activity
            return first.lastActivity(including: lastActivityByToken) > second.lastActivity(including: lastActivityByToken)
        }
    }

}

extension NCRoom {

    /// - Parameter lastActivityByToken: Activity the server does not know about yet, used where it is newer.
    func lastActivity(including lastActivityByToken: [String: Int]) -> Int {
        guard let token = self.token, let otherActivity = lastActivityByToken[token] else { return self.lastActivity }

        return max(self.lastActivity, otherActivity)
    }
}

@objc extension NCRoom {

    public static func stringFor(notificationLevel level: NCRoomNotificationLevel) -> String {
        var levelString = ""

        switch level {
        case .always:
            levelString = NSLocalizedString("All messages", comment: "")
        case .mention:
            levelString = NSLocalizedString("@-mentions only", comment: "")
        case .never:
            levelString = NSLocalizedString("Off", comment: "'Off' as the value of a setting, e.g. the notification level or message expiration")
        default:
            levelString = NSLocalizedString("Default", comment: "'Default' as a notification level, following the conversation setting")
        }

        return levelString
    }

    public static func stringFor(messageExpiration expiration: NCMessageExpiration) -> String {
        var levelString = ""

        switch expiration {
        case .expiration4Weeks:
            levelString = NSLocalizedString("4 weeks", comment: "")
        case .expiration1Week:
            levelString = NSLocalizedString("1 week", comment: "")
        case .expiration1Day:
            levelString = NSLocalizedString("1 day", comment: "")
        case .expiration8Hours:
            levelString = NSLocalizedString("8 hours", comment: "")
        case .expiration1Hour:
            levelString = NSLocalizedString("1 hour", comment: "")
        case .expirationOff:
            levelString = NSLocalizedString("Off", comment: "")
        default:
            break
        }

        return levelString
    }

    public var isPublic: Bool {
        return self.type == .public
    }

    public var isOneToOne: Bool {
        return self.type == .oneToOne || self.type == .formerOneToOne
    }

    public var isFederated: Bool {
        if let remoteToken, let remoteServer {
            return !remoteToken.isEmpty && !remoteServer.isEmpty
        }

        return false
    }

    public var isEvent: Bool {
        return self.objectType == NCRoomObjectTypeEvent
    }

    @nonobjc
    public var eventTimestamps: (start: Int, end: Int)? {
        // For event rooms the objectId looks like "<startTimestamp>#<endTimestamp>"
        guard isEvent, self.objectId.contains("#") else { return nil }

        let splitTimestamps = self.objectId.components(separatedBy: "#")

        guard splitTimestamps.count == 2,
              let startTimestamp = Int(splitTimestamps[0]),
              let endTimestamp = Int(splitTimestamps[1]),
              endTimestamp >= startTimestamp
        else { return nil }

        return (startTimestamp, endTimestamp)
    }

    @nonobjc
    public var calendarEvent: CalendarEvent? {
        guard let eventTimestamps else { return nil }

        return CalendarEvent(calendarAppUrl: "", calendarUri: "", location: "", recurrenceId: "", start: eventTimestamps.start, end: eventTimestamps.end, summary: "", uri: "")
    }

    // TODO: Move to caller when migrated to swift
    public var eventStartString: String? {
        guard let start = self.eventTimestamps?.start else { return nil }

        return Date(timeIntervalSince1970: TimeInterval(start)).futureRelativeTime()
    }

    // TODO: Move to caller when migrated to swift
    public var isFutureEvent: Bool {
        return self.calendarEvent?.isFutureEvent ?? false
    }

    public var isPastEvent: Bool {
        return self.calendarEvent?.isPastEvent ?? false
    }

    public var isVisible: Bool {
        // In case we have objectType 'event', but the calendar entry was not saved, we don't have a valid timestamp,
        // in this case, we always show the room
        guard isEvent, let eventTimestamps else { return true }

        let sixteenHoursBeforeTimestamp = eventTimestamps.start - (16 * 3600)
        let nowTimestamp = Int(Date().timeIntervalSince1970)

        return nowTimestamp >= sixteenHoursBeforeTimestamp
    }

    public var supportsFederatedCalling: Bool {
        guard self.isFederated else { return false }

        let remoteCapabilitySupported = NCDatabaseManager.sharedInstance().roomHasTalkCapability(.federationV2, for: self)
        let localCapabilitySupported = NCDatabaseManager.sharedInstance().serverHasTalkCapability(.federationV2, forAccountId: self.accountId)

        let remoteCallingEnabled = NCDatabaseManager.sharedInstance().roomTalkCapabilities(for: self)?.callEnabled ?? false
        let localCallingEnabled = NCDatabaseManager.sharedInstance().serverCapabilities(forAccountId: self.accountId)?.callEnabled ?? false

        let capabilitySupported = remoteCapabilitySupported && localCapabilitySupported
        let callingEnabled = remoteCallingEnabled && localCallingEnabled

        return capabilitySupported && callingEnabled
    }

    public var supportsCalling: Bool {
        if self.isFederated, !self.supportsFederatedCalling {
            return false
        }

        // Calls are disabled for everyone in channels and announcements.
        if self.isChannel {
            return false
        }

        return NCDatabaseManager.sharedInstance().roomTalkCapabilities(for: self)?.callEnabled ?? false &&
            self.type != .changelog && self.type != .noteToSelf
    }

    public var supportsThreading: Bool {
        if self.isFederated {
            return false
        }

        return NCDatabaseManager.sharedInstance().serverHasTalkCapability(.threads, forAccountId: self.accountId) &&
        self.type != .changelog && self.type != .noteToSelf
    }

    public var supportsMessageContext: Bool {
        return NCDatabaseManager.sharedInstance().roomHasTalkCapability(.chatGetContext, for: self)
    }

    public var supportsConversationSubfolders: Bool {
        if self.isFederated {
            return false
        }

        guard let capabilities = NCDatabaseManager.sharedInstance().serverCapabilities(forAccountId: accountId) else { return false }

        return capabilities.conversationSubfoldersEnabled
    }

    public var supportsUpcomingEvents: Bool {
        if self.type == .formerOneToOne || self.type == .changelog || self.type == .noteToSelf {
            return false
        }

        return NCDatabaseManager.sharedInstance().serverHasTalkCapability(.scheduleMeeting, forAccountId: self.accountId)
    }

    public var supportsMessageExpirationModeration: Bool {
        if self.type == .formerOneToOne || self.type == .changelog {
            return false
        }

        return self.isUserOwnerOrModerator && NCDatabaseManager.sharedInstance().serverHasTalkCapability(.messageExpiration, forAccountId: self.accountId)
    }

    public var supportsBanningModeration: Bool {
        let supportedType = self.type == .group || self.type == .public

        return supportedType && self.canModerate && NCDatabaseManager.sharedInstance().serverHasTalkCapability(.banV1, forAccountId: self.accountId)
    }

    public var supportsBotsModeration: Bool {
        return self.isUserOwnerOrModerator && NCDatabaseManager.sharedInstance().serverHasTalkCapability(.botV1, forAccountId: self.accountId)
    }

    public var isBreakoutRoom: Bool {
        return self.objectType == NCRoomObjectTypeRoom
    }

    public var isUserOwnerOrModerator: Bool {
        return self.participantType == .owner || self.participantType == .moderator
    }

    public var canModerate: Bool {
        return self.isUserOwnerOrModerator && !self.isLockedOneToOne
    }

    public var canAddParticipants: Bool {
        if NCDatabaseManager.sharedInstance().serverHasTalkCapability(.conversationCreationAll, forAccountId: self.accountId) && self.type == .oneToOne {
            // Don't go through NCSettingsController, as that would bring too many dependencies to the extensions
            guard let capabilities = NCDatabaseManager.sharedInstance().serverCapabilities(forAccountId: accountId) else { return false }
            return capabilities.canCreate
        }

        return self.canModerate
    }

    public var isNameEditable: Bool {
        return self.canModerate && !self.isOneToOne
    }

    private var isLockedOneToOne: Bool {
        let lockedOneToOne = self.type == .oneToOne && NCDatabaseManager.sharedInstance().serverHasTalkCapability(.lockedOneToOneRooms, forAccountId: self.accountId)
        let lockedOther = self.type == .formerOneToOne || self.type == .noteToSelf

        return lockedOneToOne || lockedOther
    }

    public var userCanStartCall: Bool {
        if NCDatabaseManager.sharedInstance().serverHasTalkCapability(.startCallFlag, forAccountId: self.accountId) && !self.canStartCall {
            return false
        }

        return true
    }

    public var hasUnreadMention: Bool {
        if self.isOneToOne {
            return self.unreadMessages > 0
        }

        return self.unreadMention || self.unreadMentionDirect
    }

    public var shouldBeHighlightedAsDirectMention: Bool {
        if NCDatabaseManager.sharedInstance().serverHasTalkCapability(.directMentionFlag, forAccountId: self.accountId) {
            return self.unreadMentionDirect || self.type == .oneToOne || self.type == .formerOneToOne
        }

        return self.unreadMention || self.type == .oneToOne || self.type == .formerOneToOne
    }

    public var shouldBeHighlightedAsGroupMention: Bool {
        guard NCDatabaseManager.sharedInstance().serverHasTalkCapability(.directMentionFlag, forAccountId: self.accountId) else {
            return false
        }

        return self.unreadMention && !self.unreadMentionDirect
    }

    public var callRecordingIsInActiveState: Bool {
        if NCDatabaseManager.sharedInstance().serverHasTalkCapability(.recordingV1, forAccountId: self.accountId) {
            // Starting states and running states are considered active
            if self.callRecording != .stopped && self.callRecording != .failed {
                return true
            }
        }

        return false
    }

    public var deletionMessage: String {
        var message = NSLocalizedString("Do you really want to delete this conversation for everyone?", comment: "")

        if self.type == .oneToOne {
            message = String(format: NSLocalizedString("If you delete the conversation, it will also be deleted for %@", comment: ""), self.displayName)
        }

        return message
    }

    public var notificationLevelString: String {
        return NCRoom.stringFor(notificationLevel: self.notificationLevel)
    }

    @nonobjc public static let muteDurations: [(title: String, seconds: Int)] = [
        (NSLocalizedString("1 hour", comment: "Mute for 1 hour"), 3600),
        (NSLocalizedString("1 day", comment: "Mute for 1 day"), 86400)
    ]

    public var isTemporarilyMuted: Bool {
        return self.muteUntil > Int(Date().timeIntervalSince1970)
    }

    public var isMuted: Bool {
        return self.notificationLevel == .never || self.isTemporarilyMuted
    }

    private var muteEndTimeString: String {
        let date = Date(timeIntervalSince1970: TimeInterval(self.muteUntil))
        return Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened) : date.formatted(date: .abbreviated, time: .shortened)
    }

    public var mutedUntilString: String {
        return String.localizedStringWithFormat(NSLocalizedString("Muted until %@", comment: "Muted until 15:30"), muteEndTimeString)
    }

    public var messageExpirationString: String {
        // TODO: Check
        if let tempMessageExpiration = NCMessageExpiration(rawValue: self.messageExpiration.rawValue) {
            return NCRoom.stringFor(messageExpiration: tempMessageExpiration)
        }

        return "\(self.messageExpiration)s"
    }

    public var lastMessageString: NSMutableAttributedString? {
        var lastMessage = self.lastMessage

        if self.isFederated && lastMessage == nil {
            let lastMessageDictionary = self.lastMessageProxiedDictionary
            lastMessage = NCChatMessage(dictionary: lastMessageDictionary)
        }

        return lastMessage?.lastMessagePreview(forOneToOneRoom: self.type == .oneToOne)
    }

    private var lastMessageProxiedDictionary: [AnyHashable: Any] {
        guard let data = self.lastMessageProxiedJSONString.data(using: .utf8),
              let jsonData = try? JSONSerialization.jsonObject(with: data) as? [AnyHashable: Any]
        else { return [:] }

        return jsonData
    }

    public var lastMessage: NCChatMessage? {
        guard let lastMessageId else { return nil }

        var unmanagedChatMessage: NCChatMessage?

        if let managedChatMessage = NCChatMessage.objects(where: "internalId = %@", lastMessageId).firstObject() {
            unmanagedChatMessage = NCChatMessage(value: managedChatMessage)
        }

        return unmanagedChatMessage
    }

    public var linkURL: String? {
        guard let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: self.accountId),
              let serverCapabilities = NCDatabaseManager.sharedInstance().serverCapabilities(forAccountId: self.accountId),
              let token = self.token
        else { return nil }

        var indexString = "/index.php"

        if serverCapabilities.modRewriteWorking {
            indexString = ""
        }

        return "\(account.server)\(indexString)/call/\(token)"
    }

    public var account: TalkAccount? {
        return NCDatabaseManager.sharedInstance().talkAccount(forAccountId: self.accountId)
    }

    @nonobjc
    public var parsedRoomDescription: NSAttributedString? {
        guard
            NCDatabaseManager.sharedInstance().serverHasTalkCapability(.roomDescription, forAccountId: accountId),
            let description = self.roomDescription,
            !description.isEmpty
        else { return nil }

        let attributedDescription = description.withFont(.preferredFont(forTextStyle: .body)).withTextColor(.label)

        return SwiftMarkdownObjCBridge.parseMarkdown(markdownString: attributedDescription)
    }

    // TODO: Move to lazy
    public var callReactions: [String] {
        let serverCapabilities = NCDatabaseManager.sharedInstance().serverCapabilities(forAccountId: accountId)

        // Disable swiftlint -> not supported on Realm object
        // swiftlint:disable:next empty_count
        if let serverCapabilities, serverCapabilities.callReactions.count > 0, let callReactions = serverCapabilities.callReactions.value(forKey: "self") as? [String] {
            return callReactions
        }

        return []
    }

    public var supportsConversationPermissions: Bool {
        // 'conversation-permissions' capability was not added in Talk 13 release, so we check for 'direct-mention-flag' capability
        // as a workaround.
        return NCDatabaseManager.sharedInstance().serverHasTalkCapability(.conversationPermissions, forAccountId: self.accountId) ||
                NCDatabaseManager.sharedInstance().serverHasTalkCapability(.directMentionFlag, forAccountId: self.accountId)
    }

    public var canPublishAudio: Bool {
        return self.permissions.contains(.canPublishAudio) || !supportsConversationPermissions
    }

    public var canPublishVideo: Bool {
        return self.permissions.contains(.canPublishVideo) || !supportsConversationPermissions
    }

    public var canPublishScreen: Bool {
        return self.permissions.contains(.canPublishScreen) || !supportsConversationPermissions
    }

    public var canChat: Bool {
        // For very old servers without chat-permission capability, allow chat
        return !NCDatabaseManager.sharedInstance().roomHasTalkCapability(.chatPermission, for: self) || self.permissions.contains(.chat)
    }

    public var canReact: Bool {
        // Check if server supports separate react permission (Talk 24+)
        if NCDatabaseManager.sharedInstance().roomHasTalkCapability(.reactPermission, for: self) {
            return self.permissions.contains(.react)
        }

        // Fallback for older servers: reactions were tied to chat permission
        return self.canChat
    }

    public var canPinMessage: Bool {
        // Pinning is also allowed in 1-1-conversations, therefore check isUserOwnerOrModerator, instead of canModerate
        return self.isUserOwnerOrModerator && NCDatabaseManager.sharedInstance().roomHasTalkCapability(.pinnedMessages, for: self)
    }

    // MARK: - Room Attributes

    public var isVoiceRoom: Bool {
        return self.attributes.contains(.voiceRoom)
    }

    private var supportsAnnouncementPreset: Bool {
        return NCDatabaseManager.sharedInstance().serverHasTalkCapability(.announcementPreset, forAccountId: self.accountId)
    }

    // A channel is a broadcast conversation where only moderators can post.
    // Announcements set both the channel and announcement bits, so this is true for them too.
    public var isChannel: Bool {
        return self.supportsAnnouncementPreset && self.attributes.contains(.channel)
    }

    // An announcement is a channel with additional restrictions (not listable, non-moderators cannot leave).
    public var isAnnouncement: Bool {
        return self.supportsAnnouncementPreset && self.attributes.contains(.announcement)
    }

    // A classified conversation locks down anything that could leak sensitive content
    // (forwarding, previews, server-side AI, SIP/guest exposure, ...). The backend enforces
    // the restrictions; the client only reacts by hiding the corresponding UI.
    public var isClassified: Bool {
        return NCDatabaseManager.sharedInstance().serverHasTalkCapability(.classifiedConversations, forAccountId: self.accountId)
            && self.attributes.contains(.classified)
    }

    // A classified conversation is bound to a "classified" object while it is pending
    // auto-deletion after a call. Keeping it unbinds the object, flipping it to
    // "classified_persist", which stops the auto-deletion.
    public var isPendingClassifiedDeletion: Bool {
        return self.objectType == NCRoomObjectTypeClassified
    }

    // The user-facing retention message for an event conversation, or nil when auto-deletion
    // is disabled on the server ("retention-event" == 0). The server exposes the retention
    // period in days.
    public var eventRetentionMessage: String? {
        guard let retentionEvent = NCDatabaseManager.sharedInstance().serverCapabilities(forAccountId: self.accountId)?.retentionEvent,
              retentionEvent > 0
        else {
            return nil
        }

        return String.localizedStringWithFormat(
            NSLocalizedString("This conversation will be automatically deleted for everyone in %ld days of no activity.", comment: ""),
            retentionEvent)
    }

    // The user-facing retention message for a classified conversation, or nil when auto-deletion
    // is disabled on the server ("retention-classified" == 0). The server exposes the retention
    // period in seconds (e.g. 3600 = 1 hour).
    public var classifiedRetentionMessage: String? {
        guard let retentionClassified = NCDatabaseManager.sharedInstance().serverCapabilities(forAccountId: self.accountId)?.retentionClassified,
              retentionClassified > 0
        else {
            return nil
        }

        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.unitsStyle = .full
        formatter.maximumUnitCount = 1
        let duration = formatter.string(from: TimeInterval(retentionClassified)) ?? ""

        return String.localizedStringWithFormat(
            NSLocalizedString("This classified conversation will be automatically deleted for everyone %@ after a call.", comment: "e.g. '... deleted for everyone 1 hour after a call.'"),
            duration)
    }

    // MARK: - Conversation tags

    public var tagIdList: [String] {
        return self.tagIds.value(forKey: "self") as? [String] ?? []
    }

    // MARK: - Updating

    public static func update(_ managedRoom: NCRoom, with room: NCRoom) {
        managedRoom.name = room.name
        managedRoom.displayName = room.displayName
        managedRoom.type = room.type
        managedRoom.roomDescription = room.roomDescription
        managedRoom.hasPassword = room.hasPassword
        managedRoom.participantType = room.participantType
        managedRoom.attendeeId = room.attendeeId
        managedRoom.attendeePin = room.attendeePin
        managedRoom.unreadMessages = room.unreadMessages
        managedRoom.unreadMention = room.unreadMention
        managedRoom.unreadMentionDirect = room.unreadMentionDirect
        managedRoom.lastActivity = room.lastActivity
        managedRoom.lastMessageId = room.lastMessageId
        managedRoom.lastMessageProxiedJSONString = room.lastMessageProxiedJSONString
        managedRoom.isFavorite = room.isFavorite
        managedRoom.notificationLevel = room.notificationLevel
        managedRoom.notificationCalls = room.notificationCalls
        managedRoom.objectType = room.objectType
        managedRoom.objectId = room.objectId
        managedRoom.readOnlyState = room.readOnlyState
        managedRoom.listable = room.listable
        managedRoom.messageExpiration = room.messageExpiration
        managedRoom.lobbyState = room.lobbyState
        managedRoom.lobbyTimer = room.lobbyTimer
        managedRoom.sipState = room.sipState
        managedRoom.canEnableSIP = room.canEnableSIP
        managedRoom.lastReadMessage = room.lastReadMessage
        managedRoom.lastCommonReadMessage = room.lastCommonReadMessage
        managedRoom.canStartCall = room.canStartCall
        managedRoom.hasCall = room.hasCall
        managedRoom.lastUpdate = room.lastUpdate
        managedRoom.canLeaveConversation = room.canLeaveConversation
        managedRoom.canDeleteConversation = room.canDeleteConversation
        managedRoom.status = room.status
        managedRoom.statusIcon = room.statusIcon
        managedRoom.statusMessage = room.statusMessage
        managedRoom.participantFlags = room.participantFlags
        managedRoom.permissions = room.permissions
        managedRoom.attendeePermissions = room.attendeePermissions
        managedRoom.defaultPermissions = room.defaultPermissions
        managedRoom.callRecording = room.callRecording
        managedRoom.callStartTime = room.callStartTime
        managedRoom.avatarVersion = room.avatarVersion
        managedRoom.isCustomAvatar = room.isCustomAvatar
        managedRoom.recordingConsent = room.recordingConsent
        managedRoom.remoteToken = room.remoteToken
        managedRoom.remoteServer = room.remoteServer
        managedRoom.mentionPermissions = room.mentionPermissions
        managedRoom.isArchived = room.isArchived
        managedRoom.isImportant = room.isImportant
        managedRoom.isSensitive = room.isSensitive
        managedRoom.lastPinnedId = room.lastPinnedId
        managedRoom.hiddenPinnedId = room.hiddenPinnedId
        managedRoom.hasScheduledMessages = room.hasScheduledMessages
        managedRoom.attributes = room.attributes
        managedRoom.muteUntil = room.muteUntil

        managedRoom.tagIds.removeAllObjects()
        managedRoom.tagIds.addObjects(room.tagIds)
    }

}
