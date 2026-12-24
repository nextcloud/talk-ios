//
// SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI
import NextcloudKit

struct RoomInfoGuestPassword: View {
    @Binding var room: NCRoom

    @State private var toggleValue: Bool = false
    @State private var isActionRunning = false

    var body: (some View)? {
        ActionToggle(isOn: $toggleValue, action: { isOn in
            if !isOn, room.hasPassword {
                setPassword(to: "")
            }
        }, label: {
            ImageSublabelView(image: Image(systemName: "lock")) {
                Text("Password protection")
            }
        })
        .onAppear {
            toggleValue = room.hasPassword
        }
        .onChange(of: room.hasPassword) { _, newValue in
            toggleValue = newValue
        }
        .disabled(isActionRunning)

        if toggleValue {
            RoomInfoGuestPasswordSave(
                account: room.account,
                minLength: NCSettingsController.sharedInstance().passwordPolicyMinLength(),
                isPasswordValidationRequired: !(NCSettingsController.sharedInstance().passwordPolicyValidateAPIEndpoint() ?? "").isEmpty,
                isPasswordAlreadySet: room.hasPassword
            ) { password in
                setPassword(to: password)
            }
            .disabled(isActionRunning)
        }
    }

    func setPassword(to value: String) {
        guard let account = room.account else { return }

        isActionRunning = true

        NCAPIController.sharedInstance().setPassword(value, forRoom: room.token, forAccount: account) { error, errorDescription in
            if error != nil {
                NCUserInterfaceController.sharedInstance().presentAlert(withTitle: NSLocalizedString("Could not change password protection settings", comment: ""), withMessage: errorDescription)
            }

            let message = value.isEmpty ?
            NSLocalizedString("Conversation password has been removed", comment: "") :
            NSLocalizedString("Conversation password has been saved", comment: "")
            NotificationPresenter.shared().present(text: message, dismissAfterDelay: 5.0, includedStyle: .success)
            NCRoomsManager.shared.updateRoom(room.token, forAccount: account)
            isActionRunning = false
        }
    }
}
