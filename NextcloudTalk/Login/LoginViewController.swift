//
// SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//

import NextcloudKit
import NextcloudKitUI
import SwiftUI

@objc protocol LoginViewControllerDelegate: AnyObject {
    func loginViewControllerDidFinish()
}

/// Hosts the login of NextcloudKitUI, which runs login flow v2 and QR code logins
@objcMembers
class LoginViewController: UIViewController, NCCertificateDelegate {

    weak var delegate: LoginViewControllerDelegate?

    private var hostingController: UIHostingController<AnyView>?
    private var certificateContinuation: CheckedContinuation<Bool?, Never>?
    private let initialServerURL: String?

    private struct ServerValidationError: LocalizedError {
        let errorDescription: String?
    }

    init(serverURL: String? = nil) {
        initialServerURL = serverURL
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        view.backgroundColor = NCAppBranding.brandColor()
        showLogin(serverURL: initialServerURL)
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        return NCAppBranding.statusBarStyleForBrandColor()
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        return .portrait
    }

    /// Replaces the login with one for this server, e.g. when opened from a login link
    func showLogin(serverURL: String?) {
        if let hostingController {
            hostingController.willMove(toParent: nil)
            hostingController.view.removeFromSuperview()
            hostingController.removeFromParent()
        }

        let serverAddressView = ServerAddressView(
            backgroundColor: .constant(Color(uiColor: NCAppBranding.brandColor())),
            brandImage: Image("loginLogo"),
            sharedAccounts: filesAppAccounts(),
            userAgent: NCAppBranding.userAgentForLogin(),
            configuration: configuration(serverURL: serverURL)) { [weak self] host, name, password in
                NCSettingsController.sharedInstance().addNewAccount(forUser: name, withToken: password, inServer: Self.talkServer(from: host))
                self?.delegate?.loginViewControllerDidFinish()
            }

        // A new identity, otherwise SwiftUI keeps the state of the previous login
        let hostingController = UIHostingController(rootView: AnyView(serverAddressView.id(serverURL)))
        addChild(hostingController)
        hostingController.view.frame = view.bounds
        hostingController.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(hostingController.view)
        hostingController.didMove(toParent: self)
        self.hostingController = hostingController
    }

    private func configuration(serverURL: String?) -> LoginFlowConfiguration {
        var configuration = LoginFlowConfiguration()
        configuration.foregroundColor = Color(uiColor: NCAppBranding.brandTextColor())
        configuration.serverAddressPrompt = NSLocalizedString("Server address https://…", comment: "")
        configuration.serverAddressDescription = NSLocalizedString("This is the web address you use to access your server in your web browser.", comment: "")
        configuration.initialServerAddress = serverURL

        if forceDomain.boolValue, let domainURL = URL(string: domain) {
            configuration.enforcedServers = [.init(name: domain, url: domainURL)]
        }

        if multiAccountEnabled.boolValue, NCDatabaseManager.sharedInstance().numberOfAccounts() > 0 {
            configuration.onCancel = { [weak self] in
                self?.dismiss(animated: true)
            }
        }

        configuration.onServerError = { [weak self] error, serverURL in
            guard let self, error.kind == .secureConnection else { return .presentError }

            switch await self.askToTrustCertificate(for: error) {
            case true?: return .retry(serverURL)
            case false?: return .cancel
            case nil: return .presentError
            }
        }

        configuration.validateServer = { serverURL in
            try await Self.validateTalk(onServer: Self.talkServer(from: serverURL))
        }

        return configuration
    }

    // MARK: - Server validation

    private static func validateTalk(onServer server: String) async throws {
        let (serverCapabilities, error) = await withCheckedContinuation { continuation in
            NCAPIController.sharedInstance().getServerCapabilities(forServer: server) { serverCapabilities, error in
                continuation.resume(returning: (serverCapabilities, error))
            }
        }

        if let error {
            throw ServerValidationError(errorDescription: error.underlyingError.localizedDescription)
        }

        guard let capabilities = serverCapabilities?["capabilities"] as? [String: Any],
              let talk = capabilities["spreed"] as? [String: Any],
              let features = talk["features"] as? [String], !features.isEmpty
        else {
            throw ServerValidationError(errorDescription: String(format: NSLocalizedString("It seems that %@ is not installed in your server.", comment: "It seems that {app name} is not installed in your server."), talkAppName))
        }

        guard features.contains(TalkCapability.minimumRequired.rawValue) else {
            throw ServerValidationError(errorDescription: String(format: NSLocalizedString("Please update your server with the latest %@ version available.", comment: "Please update your server with the latest {app name} version available."), talkAppName))
        }
    }

    /// Talk stores servers without a trailing slash and with a lowercased host
    private static func talkServer(from url: URL) -> String {
        var server = url.absoluteString

        if var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.scheme = components.scheme?.lowercased()
            components.host = components.host?.lowercased()
            server = components.string ?? server
        }

        while server.hasSuffix("/") {
            server.removeLast()
        }

        return server
    }

    // MARK: - Certificate

    /// Returns nil when there is no certificate to ask about
    private func askToTrustCertificate(for error: NKError) async -> Bool? {
        guard certificateContinuation == nil else { return nil }

        return await withCheckedContinuation { continuation in
            certificateContinuation = continuation

            if !NCCertificate.shared.presentViewControllerCertificate(withError: error.error, viewController: self, delegate: self) {
                certificateContinuation = nil
                continuation.resume(returning: nil)
            }
        }
    }

    func trustedCertificateAccepted() {
        certificateContinuation?.resume(returning: true)
        certificateContinuation = nil
    }

    func trustedCertificateDenied() {
        certificateContinuation?.resume(returning: false)
        certificateContinuation = nil
    }

    // MARK: - Files app accounts

    private func filesAppAccounts() -> [SharedAccount] {
        guard useAppsGroup.boolValue, NCUtils.isNextcloudAppInstalled(),
              let appsGroupFolderURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appsGroupIdentifier),
              let filesAccounts = NKShareAccounts().getShareAccount(at: appsGroupFolderURL, application: UIApplication.shared)
        else { return [] }

        let talkAccounts = NCDatabaseManager.sharedInstance().allAccounts()

        return filesAccounts.compactMap { filesAccount in
            let alreadyAdded = talkAccounts.contains {
                $0.server.caseInsensitiveCompare(filesAccount.url) == .orderedSame && $0.user.caseInsensitiveCompare(filesAccount.user) == .orderedSame
            }

            guard !alreadyAdded, let host = URL(string: filesAccount.url) else { return nil }

            let name = filesAccount.name.flatMap { $0.isEmpty ? nil : $0 } ?? filesAccount.user
            let image = filesAccount.image.map { Image(uiImage: $0) } ?? Image(systemName: "person.crop.circle")

            return SharedAccount(name, user: filesAccount.user, on: host, with: image)
        }
    }
}
