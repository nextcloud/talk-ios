//
// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//

import UIKit

enum AccountSwitchDirection {
    case next
    case previous
}

enum AccountSwitchOrder {

    /// The account after or before `current`, wrapping around at the ends.
    /// - Parameter accountIds: the accounts in the order they were added.
    static func neighbour(of current: String, in accountIds: [String], direction: AccountSwitchDirection) -> String? {
        guard accountIds.count > 1, let index = accountIds.firstIndex(of: current) else { return nil }

        let step = direction == .next ? 1 : -1
        return accountIds[(index + step + accountIds.count) % accountIds.count]
    }

    /// Swiping up switches to the next account, swiping down to the previous one.
    static func direction(forVerticalTranslation translation: CGFloat, threshold: CGFloat) -> AccountSwitchDirection? {
        if translation <= -threshold {
            return .next
        }

        if translation >= threshold {
            return .previous
        }

        return nil
    }

    /// The new picture comes in from where the finger came from: from below after swiping up, from above after swiping down.
    static func slideSubtype(for direction: AccountSwitchDirection) -> CATransitionSubtype {
        return direction == .next ? .fromBottom : .fromTop
    }
}

/// Switches the active account with a vertical swipe on the profile button, a tap still opens the account menu.
final class AccountSwipeSwitcher: NSObject, UIGestureRecognizerDelegate {

    private static let triggerDistance: CGFloat = 24
    private static let maximumOffset: CGFloat = 12
    private static let slideDuration: CFTimeInterval = 0.25
    private static let slideLatestStart: TimeInterval = 0.5

    private weak var button: UIButton?
    private var isSwitching = false
    private var pendingSlide: AccountSwitchDirection?

    /// Called with the direction once a swipe switched the account.
    var onSwitch: ((AccountSwitchDirection) -> Void)?

    override init() {
        super.init()

        NotificationCenter.default.addObserver(self, selector: #selector(activeAccountDidChange), name: .NCSettingsControllerDidChangeActiveAccount, object: nil)
    }

    func attach(to button: UIButton) {
        self.button = button

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.delegate = self
        button.addGestureRecognizer(pan)

        updateAccessibilityAction()
    }

    func updateAccessibilityAction() {
        guard let button else { return }

        if accountIds().count > 1 {
            let action = UIAccessibilityCustomAction(name: NSLocalizedString("Switch account", comment: "")) { [weak self] _ in
                return self?.switchAccount(.next) ?? false
            }
            button.accessibilityCustomActions = [action]
        } else {
            button.accessibilityCustomActions = nil
        }
    }

    // MARK: - Gesture

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer, accountIds().count > 1 else { return false }

        let velocity = pan.velocity(in: pan.view)
        return abs(velocity.y) > abs(velocity.x)
    }

    @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
        guard let view = pan.view else { return }

        let translation = pan.translation(in: view).y

        switch pan.state {
        case .changed:
            let offset = min(max(translation, -AccountSwipeSwitcher.maximumOffset), AccountSwipeSwitcher.maximumOffset)
            view.transform = CGAffineTransform(translationX: 0, y: offset)
        case .ended:
            resetPosition(of: view)

            if let direction = AccountSwitchOrder.direction(forVerticalTranslation: translation, threshold: AccountSwipeSwitcher.triggerDistance) {
                switchAccount(direction)
            }
        case .cancelled, .failed:
            resetPosition(of: view)
        default:
            break
        }
    }

    private func resetPosition(of view: UIView) {
        UIView.animate(withDuration: 0.2, delay: 0, usingSpringWithDamping: 0.7, initialSpringVelocity: 0) {
            view.transform = .identity
        }
    }

    // MARK: - Switching

    private func accountIds() -> [String] {
        return NCDatabaseManager.sharedInstance().allAccounts().map(\.accountId)
    }

    @discardableResult
    private func switchAccount(_ direction: AccountSwitchDirection) -> Bool {
        guard !isSwitching else { return false }

        let activeAccountId = NCDatabaseManager.sharedInstance().activeAccount().accountId

        guard let accountId = AccountSwitchOrder.neighbour(of: activeAccountId, in: accountIds(), direction: direction) else { return false }

        isSwitching = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        pendingSlide = direction
        NCSettingsController.sharedInstance().setActiveAccountWithAccountId(accountId)
        onSwitch?(direction)

        // Without a new picture, e.g. when it is not cached, the slide still runs once
        DispatchQueue.main.asyncAfter(deadline: .now() + AccountSwipeSwitcher.slideLatestStart) { [weak self] in
            guard let self, let button = self.button else { return }
            self.profileImageDidChange(on: button)
        }

        return true
    }

    // MARK: - Slide

    /// Slides the picture of the new account in after a swipe, once per switch.
    func profileImageDidChange(on button: UIButton) {
        guard let direction = pendingSlide, let imageView = button.imageView else { return }

        pendingSlide = nil

        let transition = CATransition()
        transition.duration = AccountSwipeSwitcher.slideDuration
        transition.timingFunction = CAMediaTimingFunction(name: .easeOut)

        if UIAccessibility.isReduceMotionEnabled {
            transition.type = .fade
        } else {
            transition.type = .push
            transition.subtype = AccountSwitchOrder.slideSubtype(for: direction)
        }

        // The picture moves within its round frame
        imageView.clipsToBounds = true
        imageView.layer.cornerRadius = imageView.bounds.width / 2
        imageView.layer.add(transition, forKey: "accountSwitchSlide")
    }

    @objc private func activeAccountDidChange() {
        // A short pause keeps a quick second swipe from skipping an account
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            self.isSwitching = false
        }
    }
}
