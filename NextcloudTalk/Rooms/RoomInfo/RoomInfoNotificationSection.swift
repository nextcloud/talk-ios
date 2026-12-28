//
// SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI
import NextcloudKit

struct RoomInfoNotificationSection: View {
    @Binding var room: NCRoom

    @State private var datePickerTextField = DatePickerTextField()

    var body: (some View)? {
        guard room.type != .changelog, room.type != .noteToSelf else {
            return Body.none
        }

        return Section(header: Text("Notifications")) {
            if NCDatabaseManager.sharedInstance().serverHasTalkCapability(.notificationLevels, forAccountId: room.accountId) {
                let notificationLevel = Binding<NCRoomNotificationLevel>(get: {
                    self.room.notificationLevel
                }, set: { newLevel in
                    self.room.notificationLevel = newLevel
                    Task { await setNotificationLevel(toLevel: newLevel) }
                })

                Menu {
                    if room.isTemporarilyMuted {
                        Button {
                            Task { await setMuteUntil(nil) }
                        } label: {
                            Text("Unmute", comment: "Unmute the notifications of a conversation")
                            Text(verbatim: room.mutedUntilString)
                            Image(systemName: "bell")
                        }
                    } else if canMute, room.notificationLevel != .never {
                        // Muting has no effect when notifications are off
                        Menu {
                            ForEach(NCRoom.muteDurations, id: \.seconds) { option in
                                Button(option.title) {
                                    Task { await setMuteUntil(Int(Date().timeIntervalSince1970) + option.seconds) }
                                }
                            }

                            Button {
                                pickCustomMuteDate()
                            } label: {
                                Text("Mute until…", comment: "Mute the notifications of a conversation until a picked date and time")
                            }
                        } label: {
                            Label {
                                Text("Mute", comment: "Mute the notifications of a conversation")
                            } icon: {
                                Image(systemName: "bell.slash")
                            }
                        }
                    }

                    // While muted, the levels show what applies after unmuting
                    Section {
                        Picker(selection: notificationLevel) {
                            ForEach([NCRoomNotificationLevel.always, .mention, .never], id: \.self) { level in
                                Text(verbatim: NCRoom.stringFor(notificationLevel: level)).tag(level)
                            }
                        } label: {
                            EmptyView()
                        }
                        .pickerStyle(.inline)
                        .disabled(room.isTemporarilyMuted)
                    } header: {
                        if room.isTemporarilyMuted {
                            Text(verbatim: room.mutedUntilString)
                        }
                    }
                } label: {
                    ImageSublabelView(image: Image(systemName: room.isMuted ? "bell.slash" : "bell")) {
                        Text("Chat messages")
                    } sublabel: {
                        Text(verbatim: chatMessagesDescription)
                    }
                    // Make the whole row open the menu
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .foregroundStyle(.primary)
                .background(HostedUIView(view: datePickerTextField))
            }

            if NCDatabaseManager.sharedInstance().roomHasTalkCapability(.notificationCalls, for: room), room.supportsCalling {
                ActionToggle(isOn: $room.notificationCalls, action: { newValue in
                    await setCallNotifications(toEnabled: newValue)
                }, label: {
                    ImageSublabelView(image: Image(systemName: "phone")) {
                        Text("Calls")
                    }
                })
            }

            if NCDatabaseManager.sharedInstance().serverHasTalkCapability(.importantConversations, forAccountId: room.accountId) {
                ActionToggle(isOn: $room.isImportant, action: { newValue in
                    await setImportantConversation(toEnabled: newValue)
                }, label: {
                    ImageSublabelView(image: Image(systemName: "exclamationmark.bubble")) {
                        Text("Important conversation")
                    } sublabel: {
                        Text("'Do not disturb' user status is ignored for important conversations")
                    }
                })
            }

            if NCDatabaseManager.sharedInstance().serverHasTalkCapability(.sensitiveConversations, forAccountId: room.accountId) {
                ActionToggle(isOn: $room.isSensitive, action: { newValue in
                    await setSensitiveConversation(toEnabled: newValue)
                }, label: {
                    ImageSublabelView(image: Image(systemName: "lock.shield")) {
                        Text("Sensitive conversation")
                    } sublabel: {
                        Text("Message preview will be disabled in conversation list and notifications")
                    }
                })
                // Classified conversations are always sensitive; the backend enforces this, so the toggle is locked on.
                .disabled(room.isClassified)
            }
        }
    }

    func setNotificationLevel(toLevel newLevel: NCRoomNotificationLevel) async {
        let success = await NCAPIController.sharedInstance().setNotificationLevel(level: newLevel, forRoom: room.token, forAccount: room.account!)
        if !success {
            NCUserInterfaceController.sharedInstance().presentAlert(withTitle: NSLocalizedString("Could not change notifications setting", comment: ""), withMessage: nil)
        }

        NCRoomsManager.shared.updateRoom(room.token, forAccount: room.account!)
    }

    private var canMute: Bool {
        return NCDatabaseManager.sharedInstance().serverHasTalkCapability(.muteConversations, forAccountId: room.accountId)
    }

    private var chatMessagesDescription: String {
        if room.isTemporarilyMuted, room.notificationLevel != .never {
            return room.mutedUntilString
        }

        return NCRoom.stringFor(notificationLevel: room.notificationLevel)
    }

    func pickCustomMuteDate() {
        DispatchQueue.main.async {
            let startingDate = Calendar.current.date(byAdding: .hour, value: 1, to: Date())
            let minimumDate = Calendar.current.date(byAdding: .minute, value: 15, to: Date())

            datePickerTextField.setupDatePicker(startingDate: startingDate, minimumDate: minimumDate)
            datePickerTextField.getDate { buttonTapped, selectedDate in
                guard buttonTapped == .done, let selectedDate else { return }
                Task { await setMuteUntil(Int(selectedDate.timeIntervalSince1970)) }
            }
        }
    }

    func setMuteUntil(_ muteUntil: Int?) async {
        if let updatedRoom = try? await NCAPIController.sharedInstance().setMuteUntil(muteUntil, forRoom: room.token, forAccount: room.account!) {
            self.room = updatedRoom
        } else {
            NCUserInterfaceController.sharedInstance().presentAlert(withTitle: NSLocalizedString("Could not change notifications setting", comment: ""), withMessage: nil)
        }

        // Also refreshes the muted icon in the rooms list
        NCRoomsManager.shared.updateRoom(room.token, forAccount: room.account!)
    }

    func setCallNotifications(toEnabled newValue: Bool) async {
        let success = await NCAPIController.sharedInstance().setCallNotificationLevel(enabled: newValue, forRoom: room.token, forAccount: room.account!)
        if !success {
            NCUserInterfaceController.sharedInstance().presentAlert(withTitle: NSLocalizedString("Could not change call notifications setting", comment: ""), withMessage: nil)
        }

        NCRoomsManager.shared.updateRoom(room.token, forAccount: room.account!)
    }

    func setImportantConversation(toEnabled newValue: Bool) async {
        do {
            let updatedRoom = try await NCAPIController.sharedInstance().setImportantState(enabled: newValue, forRoom: room.token, forAccount: room.account!)
            self.room = updatedRoom!
        } catch {
            NCUserInterfaceController.sharedInstance().presentAlert(withTitle: NSLocalizedString("Could not change important conversation setting", comment: ""), withMessage: nil)
            NCRoomsManager.shared.updateRoom(room.token, forAccount: room.account!)
        }
    }

    func setSensitiveConversation(toEnabled newValue: Bool) async {
        if let updatedRoom = try? await NCAPIController.sharedInstance().setSensitiveState(enabled: newValue, forRoom: room.token, forAccount: room.account!) {
            self.room = updatedRoom
        } else {
            NCUserInterfaceController.sharedInstance().presentAlert(withTitle: NSLocalizedString("Could not change sensitive conversation setting", comment: ""), withMessage: nil)
            NCRoomsManager.shared.updateRoom(room.token, forAccount: room.account!)
        }
    }
}

// Hosts the date picker text field so it can become first responder from the menu
private struct HostedUIView: UIViewRepresentable {
    let view: UIView

    func makeUIView(context: Context) -> UIView {
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}
