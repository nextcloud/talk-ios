//
// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//

import UIKit

extension UIViewController {

    // On macOS, UIKit crashes when presenting a search controller whose search bar is in the navigation bar
    func setSearchController(_ searchController: UISearchController, inHeaderOf tableView: UITableView) {
        guard NCUtils.isiOSAppOnMac() else {
            self.navigationItem.searchController = searchController
            return
        }

        searchController.searchBar.searchBarStyle = .minimal
        searchController.searchBar.sizeToFit()
        tableView.tableHeaderView = searchController.searchBar
        self.definesPresentationContext = true
    }
}
