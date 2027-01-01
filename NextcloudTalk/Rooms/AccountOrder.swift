//
// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//

import UIKit

/// The order of the accounts in the account menu and for switching accounts by swiping.
enum AccountOrder {

    private static let defaultsKey = "accountOrder"

    /// Accounts in the saved order, followed by accounts that are not in it yet in the order they were added.
    static func ordered(_ accountIds: [String], savedOrder: [String]) -> [String] {
        let existing = Set(accountIds)
        var seen = Set<String>()
        let saved = savedOrder.filter { existing.contains($0) && seen.insert($0).inserted }

        return saved + accountIds.filter { !seen.contains($0) }
    }

    /// Puts the inactive accounts into their new order, the active account keeps its place.
    static func reordering(_ order: [String], activeAccountId: String, inactiveOrder: [String]) -> [String] {
        var inactive = inactiveOrder.makeIterator()

        return order.map { accountId in
            accountId == activeAccountId ? accountId : (inactive.next() ?? accountId)
        }
    }

    static func orderedAccounts(defaults: UserDefaults = .standard) -> [TalkAccount] {
        let accounts = NCDatabaseManager.sharedInstance().allAccounts()
        let order = ordered(accounts.map(\.accountId), savedOrder: defaults.stringArray(forKey: defaultsKey) ?? [])

        return order.compactMap { accountId in accounts.first { $0.accountId == accountId } }
    }

    static func orderedInactiveAccounts(defaults: UserDefaults = .standard) -> [TalkAccount] {
        return orderedAccounts(defaults: defaults).filter { !$0.active }
    }

    static func save(_ accountIds: [String], defaults: UserDefaults = .standard) {
        defaults.set(accountIds, forKey: defaultsKey)
    }
}

/// Lets the inactive accounts be put into the order of the account menu.
final class AccountOrderViewController: UITableViewController {

    private static let cellIdentifier = "AccountOrderCell"

    private var inactiveAccounts: [TalkAccount] = []

    init() {
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = NSLocalizedString("Reorder accounts", comment: "")
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(doneTapped))

        tableView.register(UITableViewCell.self, forCellReuseIdentifier: AccountOrderViewController.cellIdentifier)
        tableView.isEditing = true

        inactiveAccounts = AccountOrder.orderedInactiveAccounts()
    }

    @objc private func doneTapped() {
        dismiss(animated: true)
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return inactiveAccounts.count
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        return NSLocalizedString("The order is used in the account menu and when swiping on the profile picture.", comment: "")
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: AccountOrderViewController.cellIdentifier, for: indexPath)
        let account = inactiveAccounts[indexPath.row]

        var content = UIListContentConfiguration.subtitleCell()
        content.text = account.userDisplayName
        content.secondaryText = account.server.replacingOccurrences(of: "https://", with: "")

        if let image = NCAPIController.sharedInstance().userProfileImage(forAccount: account, withStyle: traitCollection.userInterfaceStyle) {
            content.image = NCUtils.roundedImage(fromImage: image, traitCollection: traitCollection)
            content.imageProperties.maximumSize = CGSize(width: 32, height: 32)
        }

        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, editingStyleForRowAt indexPath: IndexPath) -> UITableViewCell.EditingStyle {
        return .none
    }

    override func tableView(_ tableView: UITableView, shouldIndentWhileEditingRowAt indexPath: IndexPath) -> Bool {
        return false
    }

    override func tableView(_ tableView: UITableView, moveRowAt sourceIndexPath: IndexPath, to destinationIndexPath: IndexPath) {
        let account = inactiveAccounts.remove(at: sourceIndexPath.row)
        inactiveAccounts.insert(account, at: destinationIndexPath.row)

        let activeAccountId = NCDatabaseManager.sharedInstance().activeAccount().accountId
        let order = AccountOrder.orderedAccounts().map(\.accountId)

        AccountOrder.save(AccountOrder.reordering(order, activeAccountId: activeAccountId, inactiveOrder: inactiveAccounts.map(\.accountId)))
    }
}
