//
// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//

import UIKit

// Only used on macOS: UIKit crashes there when presenting a search controller whose search bar is in the
// navigation bar, so the rooms list shows the search bar in its table header, above the tags filter.
class RoomsMacSearchHeaderView: UIView {

    public var tagsFilterView: RoomTagsFilterView? {
        didSet {
            guard tagsFilterView !== oldValue else { return }

            oldValue?.removeFromSuperview()

            if let tagsFilterView {
                self.addSubview(tagsFilterView)
            }

            self.setNeedsLayout()
        }
    }

    public var preferredHeight: CGFloat {
        let tagsFilterHeight = tagsFilterView == nil ? 0 : RoomTagsFilterView.viewHeight
        return searchBarHeight + tagsFilterHeight
    }

    private let searchBar: UISearchBar
    private let searchBarHeight: CGFloat

    init(searchBar: UISearchBar) {
        searchBar.searchBarStyle = .minimal
        searchBar.sizeToFit()

        self.searchBar = searchBar
        self.searchBarHeight = searchBar.frame.height

        super.init(frame: .zero)

        self.addSubview(searchBar)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()

        // While searching, UIKit moves the search bar into its own container and puts it back here afterwards
        if searchBar.superview == self {
            searchBar.frame = CGRect(x: 0, y: 0, width: self.bounds.width, height: searchBarHeight)
        }

        tagsFilterView?.frame = CGRect(x: 0, y: searchBarHeight, width: self.bounds.width, height: self.bounds.height - searchBarHeight)
    }
}
