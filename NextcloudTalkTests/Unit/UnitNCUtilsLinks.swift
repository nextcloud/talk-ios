//
// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//

import XCTest
@testable import NextcloudTalk

final class UnitNCUtilsLinks: XCTestCase {

    // Same cases as AttachmentServiceTest::dataContainsLink in spreed
    func testContainsLink() throws {
        let cases: [(message: String, expected: Bool)] = [
            ("No link", false),
            ("https://nextcloud.com", true),
            ("Visit http://example.tld/path?x=1 now", true),
            ("Line\nhttps://nextcloud.com\nnext", true),
            ("nohttps://nextcloud.com", false),
            ("ftp://nextcloud.com", false),
            ("[Nextcloud](https://nextcloud.com)", true),
            ("See [the docs](https://docs.nextcloud.com/server/latest/(admin)) here", true),
            ("[Nextcloud](ftp://nextcloud.com)", false),
            ("[Nextcloud]", false),
            ("Inline `https://nextcloud.com` code", false),
            ("Inline `[Nextcloud](https://nextcloud.com)` code", false),
            ("```\nhttps://nextcloud.com\n```", false),
            ("~~~\n[Nextcloud](https://nextcloud.com)\n~~~", false),
            ("`code`https://nextcloud.com", false),
            ("```\ncode\n```\nhttps://nextcloud.com", true),
            ("`code` https://nextcloud.com", true)
        ]

        for testCase in cases {
            XCTAssertEqual(!NCUtils.links(in: testCase.message).isEmpty, testCase.expected, testCase.message)
        }
    }

    func testLinks() throws {
        let cases: [(message: String, expected: [String])] = [
            ("https://a.tld https://b.tld", ["https://a.tld", "https://b.tld"]),
            ("https://a.tld and again https://a.tld", ["https://a.tld"]),
            ("See [Docs](https://docs.nextcloud.com) and https://nextcloud.com", ["https://docs.nextcloud.com", "https://nextcloud.com"]),
            ("See [the docs](https://docs.nextcloud.com/server/latest/(admin)) here", ["https://docs.nextcloud.com/server/latest/(admin)"]),
            ("HTTPS://NEXTCLOUD.COM/Path", ["HTTPS://NEXTCLOUD.COM/Path"])
        ]

        for testCase in cases {
            XCTAssertEqual(NCUtils.links(in: testCase.message), testCase.expected, testCase.message)
        }
    }
}
