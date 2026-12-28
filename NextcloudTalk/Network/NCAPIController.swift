//
// SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation
import NextcloudKit
import SDWebImage
import SDWebImageSVGKitPlugin

@objcMembers
class NCAPIController: NSObject, NKCommonDelegate {

    static let shared = NCAPIController()

    // TODO: Workaround for now to not rewrite every call
    @available(*, renamed: "shared")
    static func sharedInstance() -> NCAPIController {
        return NCAPIController.shared
    }

    // MARK: - Public var
    public let kReceivedChatMessagesLimit = 100

    // MARK: - Private var
    private let kDavEndpoint = "/remote.php/dav"
    private let kNCOCSAPIVersion = "/ocs/v2.php"
    private let kNCSpreedAPIVersionBase = "/apps/spreed/api/v"

    private var authTokenCache = ThreadSafeDictionary<String, String>()
    private var requestModifierCache = ThreadSafeDictionary<String, SDWebImageDownloaderRequestModifier>()

    private lazy var defaultAPISessionManager: NCAPISessionManager = {
        let configuration = URLSessionConfiguration.default
        configuration.httpCookieStorage = nil
        return NCAPISessionManager(configuration: configuration)
    }()

    private var cookieStorages = ThreadSafeDictionary<String, HTTPCookieStorage>()
    private var apiSessionManagers = ThreadSafeDictionary<String, NCAPISessionManager>()
    private var longPollingApiSessionManagers = ThreadSafeDictionary<String, NCAPISessionManager>()
    private var calDAVSessionManagers = ThreadSafeDictionary<String, NCCalDAVSessionManager>()

    enum ApiControllerError: Error {
        case preconditionError
        case unexpectedOcsResponse
    }

    // MARK: - Init

    override init() {
        super.init()

        self.initImageDownloaders()
    }

    // Ensure we use the same HTTPCookieStorage object for all session managers
    internal func getHTTPCookieStorage(forAccountId accountId: String) -> HTTPCookieStorage {
        if let cachedCookieStorage = self.cookieStorages[accountId] {
            return cachedCookieStorage
        }

        let newCookieStorage = HTTPCookieStorage.sharedCookieStorage(forGroupContainerIdentifier: accountId)

        return self.cookieStorages.setIfAbsent(newCookieStorage, forKey: accountId)
    }

    public func getAPISessionManager(forAccountId accountId: String) -> NCAPISessionManager? {
        if let cachedSessionManager = self.apiSessionManagers[accountId] {
            return cachedSessionManager
        }

        guard let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId),
              let authHeader = self.authHeader(forAccount: account)
        else { return nil }

        let configuration = URLSessionConfiguration.default
        configuration.httpCookieStorage = self.getHTTPCookieStorage(forAccountId: accountId)
        let apiSessionManager = NCAPISessionManager(configuration: configuration)
        apiSessionManager.setValue(authHeader, forHTTPHeaderField: "Authorization")

        // As we can run max. 30s in the background, the default timeout should be lower than 30 to avoid being killed by the OS
        apiSessionManager.timeoutInterval = TimeInterval(25)
        apiSessionManagers[accountId] = apiSessionManager

        return apiSessionManager
    }

    internal func getLongPollingAPISessionManager(forAccountId accountId: String) -> NCAPISessionManager? {
        if let cachedSessionManager = self.longPollingApiSessionManagers[accountId] {
            return cachedSessionManager
        }

        guard let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId),
              let authHeader = self.authHeader(forAccount: account)
        else { return nil }

        let longConfiguration = URLSessionConfiguration.default
        longConfiguration.httpCookieStorage = self.getHTTPCookieStorage(forAccountId: accountId)
        let longApiSessionManager = NCAPISessionManager(configuration: longConfiguration)
        longApiSessionManager.setValue(authHeader, forHTTPHeaderField: "Authorization")
        longPollingApiSessionManagers[accountId] = longApiSessionManager

        return longApiSessionManager
    }

    internal func getCalDAVSessionManager(forAccountId accountId: String) -> NCCalDAVSessionManager? {
        if let cachedSessionManager = self.calDAVSessionManagers[accountId] {
            return cachedSessionManager
        }

        guard let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId),
              let authHeader = self.authHeader(forAccount: account)
        else { return nil }

        let calDAVConfiguration = URLSessionConfiguration.default
        calDAVConfiguration.httpCookieStorage = self.getHTTPCookieStorage(forAccountId: accountId)
        let calDAVSessionManager = NCCalDAVSessionManager(configuration: calDAVConfiguration)
        calDAVSessionManager.setValue(authHeader, forHTTPHeaderField: "Authorization")
        calDAVSessionManagers[accountId] = calDAVSessionManager

        return calDAVSessionManager
    }

    public func removeAPISessionManager(forAccount account: TalkAccount) {
        self.authTokenCache.removeValue(forKey: account.accountId)
        self.requestModifierCache.removeValue(forKey: account.accountId)
        self.apiSessionManagers.removeValue(forKey: account.accountId)
        self.longPollingApiSessionManagers.removeValue(forKey: account.accountId)
        self.calDAVSessionManagers.removeValue(forKey: account.accountId)

        let cookieStorage = self.getHTTPCookieStorage(forAccountId: account.accountId)
        if let cookies = cookieStorage.cookies {
            for cookie in cookies {
                cookieStorage.deleteCookie(cookie)
            }
        }
        // Keep the storage, releasing it while a request is still in flight (e.g. unregisterDevice) crashes in CFNetwork
        // self.cookieStorages.removeValue(forKey: account.accountId)
    }

    internal func authHeader(forAccount account: TalkAccount) -> String? {
        if let cachedHeader = self.authTokenCache[account.accountId] {
            return cachedHeader
        }

        guard let token = NCKeyChainController.sharedInstance().token(forAccountId: account.accountId)
        else { return nil }

        let userTokenString = "\(account.user):\(token)"
        let data = userTokenString.data(using: .utf8)!
        let base64Encoded = data.base64EncodedString()

        let authHeader = "Basic \(base64Encoded)"
        self.authTokenCache[account.accountId] = authHeader

        return authHeader
    }

    public func setupNCCommunication(forAccount account: TalkAccount) {
        guard let serverCapabilities = NCDatabaseManager.sharedInstance().serverCapabilities(forAccountId: account.accountId),
              let token = NCKeyChainController.sharedInstance().token(forAccountId: account.accountId)
        else { return }

        NextcloudKit.shared.setup(account: account.accountId, user: account.user, userId: account.userId, password: token, urlBase: account.server, userAgent: NCAppBranding.userAgent(), nextcloudVersion: serverCapabilities.versionMajor, delegate: self)
    }

    /// Avatars get their own image cache, so large file previews and GIFs in the shared one can't evict them.
    static let avatarImageCache: SDImageCache = {
        let cache = SDImageCache(namespace: "avatars")
        cache.config.shouldDisableiCloud = true
        cache.config.maxDiskSize = 50 * 1024 * 1024
        cache.config.maxDiskAge = 60 * 60 * 24 * 7 * 4 // 4 weeks

        // We expire the cache once on app launch, see AppDelegate
        cache.config.shouldRemoveExpiredDataWhenTerminate = false
        cache.config.shouldRemoveExpiredDataWhenEnterBackground = false

        return cache
    }()

    private func initImageDownloaders() {
        // The defaults for the shared url cache are very low, use some sane values for caching. Apple only caches assets <= 5% of the available space.
        // Otherwise some (user) avatars will never be cached and always requested
        let sharedURLCache = URLCache(memoryCapacity: 20 * 1024 * 1024, diskCapacity: 100 * 1024 * 1024)
        URLCache.shared = sharedURLCache

        // By default SDWebImageDownloader defaults to 6 concurrent downloads (see SDWebImageDownloaderConfig)

        // Make sure we support download SVGs with SDImageDownloader
        SDImageCodersManager.shared.addCoder(SDImageSVGKCoder.shared)

        // Make sure we support self-signed certificates we trusted before
        SDWebImageDownloader.shared.config.operationClass = NCWebImageDownloaderOperation.self

        // Limit the cache size to 100 MB and prevent uploading to iCloud
        // Don't set the path to an app group in order to prevent crashes
        SDImageCache.shared.config.shouldDisableiCloud = true
        SDImageCache.shared.config.maxDiskSize = 100 * 1024 * 1024
        SDImageCache.shared.config.maxDiskAge = 60 * 60 * 24 * 7 * 4 // 4 weeks

        // We expire the cache once on app launch, see AppDelegate
        SDImageCache.shared.config.shouldRemoveExpiredDataWhenTerminate = false
        SDImageCache.shared.config.shouldRemoveExpiredDataWhenEnterBackground = false
        SDWebImageDownloader.shared.setValue(NCAppBranding.userAgent(), forHTTPHeaderField: "User-Agent")
    }

    internal func getRequestModifier(forAccount account: TalkAccount) -> SDWebImageDownloaderRequestModifier? {
        if let cachedModifier = self.requestModifierCache[account.accountId] {
            return cachedModifier
        }

        guard let authHeader = self.authHeader(forAccount: account)
        else { return nil }

        let headers = [
            "Authorization": authHeader
        ]

        let requestModifier = SDWebImageDownloaderRequestModifier(headers: headers)
        self.requestModifierCache[account.accountId] = requestModifier

        return requestModifier
    }

    // MARK: - Utils

    public func authenticationBackendUrl(forAccount account: TalkAccount) -> String {
        return self.getRequestURL(forEndpoint: "signaling/backend", withAPIType: .signaling, forAccount: account)
    }

    internal func filesPath(forAccount account: TalkAccount) -> String {
        return "\(kDavEndpoint)/files/\(account.userId)"
    }

    internal func getRequestURL(forConversationEndpoint endpoint: String, forAccount account: TalkAccount) -> String {
        return self.getRequestURL(forEndpoint: endpoint, withAPIType: .conversation, forAccount: account)
    }

    @nonobjc
    internal func getRequestURL(forEndpoint endpoint: String, withAPIType apiType: NCAPIType, forAccount account: TalkAccount) -> String {
        let apiVersion = NCAPIVersion(forType: apiType, withAccount: account).rawValue
        return "\(account.server)\(kNCOCSAPIVersion)\(kNCSpreedAPIVersionBase)\(apiVersion)/\(endpoint)"
    }

    // MARK: - Rooms Controller

    private func checkProxyHeaders(for task: URLSessionDataTask, forRoom token: String, forAccount account: TalkAccount) {
        guard let response = task.response as? HTTPURLResponse,
              let proxyHash = response.value(forHTTPHeaderField: "X-Nextcloud-Talk-Proxy-Hash"),
              !proxyHash.isEmpty
        else { return }

        let query = NSPredicate(format: "token = %@ AND accountId = %@", token, account.accountId)

        // Ensure the room is known to us locally, otherwise don't try to fetch room capabilities
        guard let managedRoom = NCRoom.objects(with: query).firstObject() else { return }

        let federatedCapabilities = NCDatabaseManager.sharedInstance().federatedCapabilities(forAccountId: managedRoom.accountId, remoteServer: managedRoom.remoteServer, roomToken: managedRoom.token)

        if proxyHash == managedRoom.lastReceivedProxyHash, federatedCapabilities != nil {
            // The proxy hash is equal to our last known proxy hash and we are also able to retrieve capabilities locally -> skip fetching capabilities
            return
        }

        self.getRoomCapabilities(for: account.accountId, token: token) { roomCapabilities, proxyHash in
            if let roomCapabilities, let proxyHash {
                NCDatabaseManager.sharedInstance().setFederatedCapabilities(roomCapabilities, forAccountId: account.accountId, remoteServer: managedRoom.remoteServer, roomToken: token, withProxyHash: proxyHash)
            }
        }
    }

    @nonobjc
    @discardableResult
    public func joinRoom(_ token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ sessionId: String?, _ room: NCRoom?, _ error: OcsError?, _ statusCode: Int, _ statusReason: String?) -> Void) -> URLSessionTask? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return nil }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/participants/active", forAccount: account)

        return apiSessionManager.postOcs(urlString, account: account) { ocsResponse, ocsError in
            if let ocsError {
                completionBlock(nil, nil, ocsError, ocsError.responseStatusCode, ocsError.errorKey)
                return
            }

            if let task = ocsResponse?.task {
                self.checkProxyHeaders(for: task, forRoom: token, forAccount: account)
            }

            var room: NCRoom?

            // Room object is returned only since Talk 11
            if NCDatabaseManager.sharedInstance().serverHasTalkCapability(.listableRooms, forAccountId: account.accountId) {
                room = NCRoom(dictionary: ocsResponse?.dataDict, andAccountId: account.accountId)

                // In case there's no token, or a non-matching token, don't return
                if room?.token != token {
                    room = nil
                }
            }

            completionBlock(ocsResponse?.dataDict?["sessionId"] as? String, room, nil, 0, nil)
        }
    }

    @nonobjc
    @discardableResult
    public func exitRoom(_ token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?) -> Void) -> URLSessionTask? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return nil }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/participants/active", forAccount: account)

        return apiSessionManager.deleteOcs(urlString, account: account) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    public func getRooms(forAccount account: TalkAccount, updateStatus: Bool, modifiedSince: Int, completionBlock: @escaping (_ rooms: [[String: AnyObject]]?, _ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return }

        var urlString = self.getRequestURL(forConversationEndpoint: "room", forAccount: account)
        let serverCapabilities = NCDatabaseManager.sharedInstance().serverCapabilities(forAccountId: account.accountId)

        let parameters: [String: Any] = [
            "noStatusUpdate": !updateStatus,
            "modifiedSince": modifiedSince
        ]

        // Since we are using "modifiedSince" only in background fetches
        // we will request including user status only when getting the complete room list
        if serverCapabilities?.userStatus == true, modifiedSince == 0 {
            urlString = urlString.appending("?includeStatus=true")
        }

        apiSessionManager.getOcs(urlString, account: account, parameters: parameters) { ocsResponse, ocsError in
            if let response = ocsResponse?.task?.response as? HTTPURLResponse {
                var numberOfPendingInvitations = 0

                // If the header is not present, there are no pending invites
                if let federationInvitesString = response.value(forHTTPHeaderField: "x-nextcloud-talk-federation-invites") {
                    numberOfPendingInvitations = Int(federationInvitesString) ?? 0
                }

                if account.pendingFederationInvitations != numberOfPendingInvitations {
                    NCDatabaseManager.sharedInstance().setPendingFederationInvitationForAccountId(account.accountId, with: numberOfPendingInvitations)
                }
            }

            // TODO: Move away from generic dictionary return type
            // let rooms = ocs?.dataArrayDict.compactMap { NCRoom(dictionary: $0, andAccountId: account.accountId) }
            completionBlock(ocsResponse?.dataArrayDict, ocsError)
        }
    }

    public func getRoom(forAccount account: TalkAccount, withToken token: String, completionBlock: @escaping (_ room: [String: AnyObject]?, _ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)", forAccount: account)

        apiSessionManager.getOcs(urlString, account: account) { ocsResponse, ocsError in
            completionBlock(ocsResponse?.dataDict, ocsError)
        }
    }

    @MainActor
    @discardableResult
    public func getRoom(forAccount account: TalkAccount, withToken token: String) async throws -> NCRoom? {
        return try await withCheckedThrowingContinuation { continuation in
            self.getRoom(forAccount: account, withToken: token) { room, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: NCRoom(dictionary: room, andAccountId: account.accountId))
                }
            }
        }
    }

    @nonobjc
    public func getNoteToSelfRoom(forAccount account: TalkAccount, completionBlock: @escaping (_ room: [String: AnyObject]?, _ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/note-to-self", forAccount: account)

        apiSessionManager.getOcs(urlString, account: account) { ocsResponse, ocsError in
            completionBlock(ocsResponse?.dataDict, ocsError)
        }
    }

    public func getListableRooms(forAccount account: TalkAccount, withSerachTerm searchTerm: String?, completionBlock: @escaping (_ rooms: [NCRoom]?, _ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return }

        let urlString = self.getRequestURL(forConversationEndpoint: "listed-room", forAccount: account)
        var parameters: [String: Any] = [:]

        if let searchTerm, !searchTerm.isEmpty {
            parameters["searchTerm"] = searchTerm
        }

        apiSessionManager.getOcs(urlString, account: account, parameters: parameters) { ocsResponse, ocsError in
            let rooms = ocsResponse?.dataArrayDict?.compactMap { NCRoom(dictionary: $0, andAccountId: account.accountId) }
            completionBlock(rooms, ocsError)
        }
    }

    public func createRoom(forAccount account: TalkAccount, withParameters parameters: [String: Any], completionBlock: @escaping (_ room: NCRoom?, _ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return }

        let urlString = self.getRequestURL(forConversationEndpoint: "room", forAccount: account)

        apiSessionManager.postOcs(urlString, account: account, parameters: parameters) { ocsResponse, ocsError in
            let room = NCRoom(dictionary: ocsResponse?.dataDict, andAccountId: account.accountId)
            completionBlock(room, ocsError)
        }
    }

    public func createRoom(forAccount account: TalkAccount, withInvite invite: String?, ofType roomType: NCRoomType, andName roomName: String?, completionBlock: @escaping (_ room: NCRoom?, _ error: OcsError?) -> Void) {
        var parameters: [String: Any] = ["roomType": roomType.rawValue]

        if let invite, !invite.isEmpty {
            parameters["invite"] = invite
        }

        if let roomName, !roomName.isEmpty {
            parameters["roomName"] = roomName
        }

        self.createRoom(forAccount: account, withParameters: parameters, completionBlock: completionBlock)
    }

    @nonobjc
    public func renameRoom(_ token: String, forAccount account: TalkAccount, withName roomName: String, completionBlock: @escaping (_ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)", forAccount: account)
        let parameters: [String: String] = ["roomName": roomName]

        apiSessionManager.putOcs(urlString, account: account, parameters: parameters) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    @nonobjc
    public func setRoomDescription(_ description: String?, forRoom token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/description", forAccount: account)
        let parameters: [String: String] = ["description": description ?? ""]

        apiSessionManager.putOcs(urlString, account: account, parameters: parameters) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    @nonobjc
    public func setMentionPermissions(_ permissions: NCRoomMentionPermissions, forRoom token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/mention-permissions", forAccount: account)
        let parameters: [String: Int] = ["mentionPermissions": permissions.rawValue]

        apiSessionManager.putOcs(urlString, account: account, parameters: parameters) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    @nonobjc
    public func makeRoomPublic(_ token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/public", forAccount: account)

        apiSessionManager.postOcs(urlString, account: account) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    @nonobjc
    public func makeRoomPrivate(_ token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/public", forAccount: account)

        apiSessionManager.deleteOcs(urlString, account: account) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    @nonobjc
    public func deleteRoom(_ token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)", forAccount: account)

        apiSessionManager.deleteOcs(urlString, account: account) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    @nonobjc
    public func unbindRoomFromObject(_ token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/object", forAccount: account)

        apiSessionManager.deleteOcs(urlString, account: account) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    @nonobjc
    public func setPassword(_ password: String, forRoom token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?, _ errorDescription: String?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/password", forAccount: account)
        let parameters: [String: String] = ["password": password]

        apiSessionManager.putOcs(urlString, account: account, parameters: parameters) { _, ocsError in
            // When password does not match the password-policy, we receive a 400
            if ocsError?.responseStatusCode == 400 {
                // message is already translated server-side
                completionBlock(ocsError, ocsError?.errorMessage)
            } else {
                completionBlock(ocsError, nil)
            }
        }
    }

    public func addRoomToFavorites(_ token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/favorite", forAccount: account)

        apiSessionManager.postOcs(urlString, account: account) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    public func removeRoomFromFavorites(_ token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/favorite", forAccount: account)

        apiSessionManager.deleteOcs(urlString, account: account) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    @MainActor
    public func setImportantState(enabled: Bool, forRoom token: String, forAccount account: TalkAccount) async throws -> NCRoom? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return nil }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/important", forAccount: account)
        var ocsResponse: OcsResponse

        if enabled {
            ocsResponse = try await apiSessionManager.postOcs(urlString, account: account)
        } else {
            ocsResponse = try await apiSessionManager.deleteOcs(urlString, account: account)
        }

        return NCRoom(dictionary: ocsResponse.dataDict, andAccountId: account.accountId)
    }

    @MainActor
    public func setSensitiveState(enabled: Bool, forRoom token: String, forAccount account: TalkAccount) async throws -> NCRoom? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return nil }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/sensitive", forAccount: account)
        var ocsResponse: OcsResponse

        if enabled {
            ocsResponse = try await apiSessionManager.postOcs(urlString, account: account)
        } else {
            ocsResponse = try await apiSessionManager.deleteOcs(urlString, account: account)
        }

        return NCRoom(dictionary: ocsResponse.dataDict, andAccountId: account.accountId)
    }

    @MainActor
    public func setMuteUntil(_ muteUntil: Int?, forRoom token: String, forAccount account: TalkAccount) async throws -> NCRoom? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return nil }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/mute", forAccount: account)
        var ocsResponse: OcsResponse

        if let muteUntil {
            ocsResponse = try await apiSessionManager.postOcs(urlString, account: account, parameters: ["muteUntil": muteUntil])
        } else {
            ocsResponse = try await apiSessionManager.deleteOcs(urlString, account: account)
        }

        return NCRoom(dictionary: ocsResponse.dataDict, andAccountId: account.accountId)
    }

    @MainActor
    public func setNotificationLevel(level: NCRoomNotificationLevel, forRoom token: String, forAccount account: TalkAccount) async -> Bool {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return false }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/notify", forAccount: account)
        let parameters: [String: Int] = ["level": level.rawValue]

        let ocsResponse = try? await apiSessionManager.postOcs(urlString, account: account, parameters: parameters)

        // Older endpoints don't return the room object
        // return NCRoom(dictionary: ocsResponse.dataDict, andAccountId: account.accountId)
        return (ocsResponse != nil)
    }

    @MainActor
    public func setCallNotificationLevel(enabled: Bool, forRoom token: String, forAccount account: TalkAccount) async -> Bool {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return false }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/notify-calls", forAccount: account)
        let parameters: [String: Bool] = ["level": enabled]

        let ocsResponse = try? await apiSessionManager.postOcs(urlString, account: account, parameters: parameters)

        // Older endpoints don't return the room object
        // return NCRoom(dictionary: ocsResponse.dataDict, andAccountId: account.accountId)
        return (ocsResponse != nil)
    }

    @nonobjc
    @MainActor
    @discardableResult
    public func setReadOnlyState(state: NCRoomReadOnlyState, forRoom token: String, forAccount account: TalkAccount) async throws -> OcsResponse {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/read-only", forAccount: account)
        let parameters: [String: Int] = ["state": state.rawValue]

        return try await apiSessionManager.putOcs(urlString, account: account, parameters: parameters)
    }

    @nonobjc
    @MainActor
    @discardableResult
    public func setLobbyState(state: NCRoomLobbyState, withTimer timer: Int, forRoom token: String, forAccount account: TalkAccount) async throws -> OcsResponse {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let endpoint = NCAPIVersion(forType: .conversation, withAccount: account) >= NCAPIVersion.APIv4 ? "room/\(encodedToken)/webinar/lobby" : "room/\(encodedToken)/webinary/lobby"
        let urlString = self.getRequestURL(forConversationEndpoint: endpoint, forAccount: account)
        var parameters: [String: Int] = ["state": state.rawValue]

        if timer > 0 {
            parameters["timer"] = timer
        }

        return try await apiSessionManager.putOcs(urlString, account: account, parameters: parameters)
    }

    @nonobjc
    @MainActor
    @discardableResult
    public func setSIPState(state: NCRoomSIPState, forRoom token: String, forAccount account: TalkAccount) async throws -> OcsResponse {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/webinar/sip", forAccount: account)
        let parameters: [String: Int] = ["state": state.rawValue]

        return try await apiSessionManager.putOcs(urlString, account: account, parameters: parameters)
    }

    @nonobjc
    @MainActor
    @discardableResult
    public func setListableScope(scope: NCRoomListableScope, forRoom token: String, forAccount account: TalkAccount) async throws -> OcsResponse {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/listable", forAccount: account)
        let parameters: [String: Int] = ["scope": scope.rawValue]

        return try await apiSessionManager.putOcs(urlString, account: account, parameters: parameters)
    }

    @nonobjc
    @MainActor
    @discardableResult
    public func setMessageExpiration(messageExpiration: NCMessageExpiration, forRoom token: String, forAccount account: TalkAccount) async throws -> OcsResponse {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/message-expiration", forAccount: account)
        let parameters: [String: Int] = ["seconds": messageExpiration.rawValue]

        return try await apiSessionManager.postOcs(urlString, account: account, parameters: parameters)
    }

    // MARK: - Rooms sorting

    @MainActor
    public func setRoomSortOrder(_ sortOrder: NCRoomSortOrder, forAccount account: TalkAccount) async -> Bool {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return false }

        let value: String = (sortOrder == .alphabetical) ? "alphabetical" : "activity"
        let urlString = "\(account.server)/ocs/v2.php/apps/provisioning_api/api/v1/config/users/spreed/conversations_sort_order"
        let parameters: [String: String] = ["configValue": value]

        let ocsResponse = try? await apiSessionManager.postOcs(urlString, account: account, parameters: parameters)
        return (ocsResponse != nil)
    }

    @MainActor
    public func setRoomGroupMode(_ groupMode: NCRoomGroupMode, forAccount account: TalkAccount) async -> Bool {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return false }

        let value: String
        switch groupMode {
        case .groupFirst: value = "group-first"
        case .privateFirst: value = "private-first"
        default: value = "none"
        }

        let urlString = "\(account.server)/ocs/v2.php/apps/provisioning_api/api/v1/config/users/spreed/conversations_group_mode"
        let parameters: [String: String] = ["configValue": value]

        let ocsResponse = try? await apiSessionManager.postOcs(urlString, account: account, parameters: parameters)
        return (ocsResponse != nil)
    }

    // MARK: - Participants

    @nonobjc
    @MainActor
    @discardableResult
    public func getParticipants(forRoom token: String, forAccount account: TalkAccount) async throws -> [NCRoomParticipant] {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        var urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/participants", forAccount: account)
        let serverCapabilities = NCDatabaseManager.sharedInstance().serverCapabilities(forAccountId: account.accountId)

        if serverCapabilities?.userStatus == true {
            urlString += "?includeStatus=true"
        }

        let response = try await apiSessionManager.getOcs(urlString, account: account)
        guard let dataArrayDict = response.dataArrayDict else { throw ApiControllerError.unexpectedOcsResponse }

        let participants = dataArrayDict.compactMap { NCRoomParticipant(dictionary: $0) }

        return participants.sortedParticipants()
    }

    @MainActor
    @discardableResult
    public func addParticipant(_ participant: String, ofType type: String?, toRoom token: String, forAccount account: TalkAccount) async throws -> OcsResponse {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/participants", forAccount: account)
        var parameters: [String: String] = ["newParticipant": participant]

        if let type {
            parameters["source"] = type
        }

        return try await apiSessionManager.postOcs(urlString, account: account, parameters: parameters)
    }

    @nonobjc
    @MainActor
    @discardableResult
    public func removeAttendee(_ attendeeId: Int, forRoom token: String, forAccount account: TalkAccount) async throws -> OcsResponse {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/attendees", forAccount: account)
        let parameters: [String: Int] = ["attendeeId": attendeeId]

        return try await apiSessionManager.deleteOcs(urlString, account: account, parameters: parameters)
    }

    @MainActor
    @discardableResult
    public func removeSelf(fromRoom token: String, forAccount account: TalkAccount) async throws -> OcsResponse {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/participants/self", forAccount: account)

        return try await apiSessionManager.deleteOcs(urlString, account: account)
    }

    public enum ModeratorPermissionChangeType {
        case promoteToModerator, demoteToParticipant
    }

    @nonobjc
    @MainActor
    @discardableResult
    public func changeModerationPermission(forAttendeeId attendeeId: Int, withType type: ModeratorPermissionChangeType, inRoom token: String, forAccount account: TalkAccount) async throws -> OcsResponse {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/moderators", forAccount: account)
        let parameters = ["attendeeId": attendeeId]

        if type == .promoteToModerator {
            return try await apiSessionManager.postOcs(urlString, account: account, parameters: parameters)
        } else {
            return try await apiSessionManager.deleteOcs(urlString, account: account, parameters: parameters)
        }
    }

    @nonobjc
    @MainActor
    @discardableResult
    public func resendInvitation(toParticipant participant: String?, inRoom token: String, forAccount account: TalkAccount) async throws -> OcsResponse {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/participants/resend-invitations", forAccount: account)
        var parameters: [String: String] = [:]

        if let participant {
            parameters = ["attendeeId": participant]
        }

        return try await apiSessionManager.postOcs(urlString, account: account, parameters: parameters)
    }

    // MARK: - Federation

    public func acceptFederationInvitation(for accountId: String, with invitationId: Int, completionBlock: @escaping (_ success: Bool) -> Void) {
        let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId)!
        let urlString = self.getRequestURL(forEndpoint: "federation/invitation/\(invitationId)", withAPIType: .federation, forAccount: account)

        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else {
            completionBlock(false)
            return
        }

        apiSessionManager.postOcs(urlString, account: account) { _, error in
            completionBlock(error == nil)
        }
    }

    public func rejectFederationInvitation(for accountId: String, with invitationId: Int, completionBlock: @escaping (_ success: Bool) -> Void) {
        let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId)!
        let urlString = self.getRequestURL(forEndpoint: "federation/invitation/\(invitationId)", withAPIType: .federation, forAccount: account)

        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else {
            completionBlock(false)
            return
        }

        apiSessionManager.deleteOcs(urlString, account: account) { _, error in
            completionBlock(error == nil)
        }
    }

    public func getFederationInvitations(for accountId: String, completionBlock: @escaping (_ invitations: [FederationInvitation]?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: accountId),
              let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId)
        else {
            completionBlock(nil)
            return
        }

        let urlString = self.getRequestURL(forEndpoint: "federation/invitation", withAPIType: .federation, forAccount: account)

        apiSessionManager.getOcs(urlString, account: account) { ocs, _ in
            let invitations = ocs?.dataArrayDict?.map { FederationInvitation(dictionary: $0, for: accountId) }
            completionBlock(invitations)
        }
    }

    // MARK: - Room capabilities

    public func getRoomCapabilities(for accountId: String, token: String, completionBlock: @escaping (_ roomCapabilities: [String: AnyObject]?, _ proxyHash: String?) -> Void) {
        guard let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else {
            completionBlock(nil, nil)
            return
        }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/capabilities", forAccount: account)

        apiSessionManager.getOcs(urlString, account: account) { ocs, _ in
            completionBlock(ocs?.dataDict, ocs?.value(forHTTPHeaderField: "x-nextcloud-talk-proxy-hash"))
        }
    }

    // MARK: - Signaling

    @discardableResult
    public func getSignalingSettings(for account: TalkAccount, forRoom roomToken: String?, completionBlock: @escaping (_ signalingSettings: SignalingSettings?, _ error: Error?) -> Void) -> URLSessionDataTask? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else {
            completionBlock(nil, nil)
            return nil
        }

        let urlString = self.getRequestURL(forEndpoint: "signaling/settings", withAPIType: .signaling, forAccount: account)

        var parameters: [String: Any]?

        if let roomToken, let encodedToken = roomToken.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) {
            parameters = [
                "token": encodedToken
            ]
        }

        return apiSessionManager.getOcs(urlString, account: account, parameters: parameters) { ocsResponse, ocsError in
            completionBlock(SignalingSettings(dictionary: ocsResponse?.dataDict), ocsError?.underlyingError)
        }
    }

    @MainActor
    public func sendSignalingMessages(_ messages: String, toRoom token: String, forAccount account: TalkAccount) async throws {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forEndpoint: "signaling/\(encodedToken)", withAPIType: .signaling, forAccount: account)

        try await apiSessionManager.postOcs(urlString, account: account, parameters: ["messages": messages])
    }

    // Use non-async method here to allow cancellation from objc (as we can return a URLSessionDataTask)
    @discardableResult
    public func pullSignalingMessages(fromRoom token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ messages: [[String: AnyObject]]?, _ error: OcsError?) -> Void) -> URLSessionTask? {
        guard let longPollingApiSessionManager = self.getLongPollingAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return nil }

        let urlString = self.getRequestURL(forEndpoint: "signaling/\(encodedToken)", withAPIType: .signaling, forAccount: account)

        return longPollingApiSessionManager.getOcs(urlString, account: account) { ocsResponse, ocsError in
            completionBlock(ocsResponse?.dataArrayDict, ocsError)
        }
    }

    // MARK: - Mentions

    @nonobjc
    public func getMentionSuggestions(for accountId: String, in roomToken: String, with searchString: String, completionBlock: @escaping (_ mentions: [MentionSuggestion]?) -> Void) {
        guard let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = roomToken.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed),
              let serverCapabilities = NCDatabaseManager.sharedInstance().serverCapabilities(forAccountId: account.accountId)
        else {
            completionBlock(nil)
            return
        }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/mentions", withAPIType: .chat, forAccount: account)

        let parameters: [String: Any] = [
            "limit": 20,
            "search": searchString,
            "includeStatus": serverCapabilities.userStatus
        ]

        apiSessionManager.getOcs(urlString, account: account, parameters: parameters) { ocs, _ in
            let mentions = ocs?.dataArrayDict?.map { MentionSuggestion(dictionary: $0) }
            completionBlock(mentions)
        }
    }

    // MARK: - Ban

    @nonobjc
    // swiftlint:disable:next function_parameter_count
    public func banActor(for accountId: String, in roomToken: String, with actorType: String, with actorId: String, with internalNote: String?, completionBlock: @escaping (_ success: Bool) -> Void) {
        guard let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId),
              let encodedToken = roomToken.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else {
            completionBlock(false)
            return
        }

        let urlString = self.getRequestURL(forEndpoint: "ban/\(encodedToken)", withAPIType: .ban, forAccount: account)

        var parameters: [String: Any] = [
            "actorType": actorType,
            "actorId": actorId
        ]

        if let internalNote, !internalNote.isEmpty {
            parameters["internalNote"] = internalNote
        }

        apiSessionManager.post(urlString, parameters: parameters) { _, _ in
            completionBlock(true)
        } failure: { _, _ in
            completionBlock(false)
        }
    }

    @nonobjc
    public func listBans(for accountId: String, in roomToken: String, completionBlock: @escaping (_ bannedActors: [BannedActor]?) -> Void) {
        guard let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId),
              let encodedToken = roomToken.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else {
            completionBlock(nil)
            return
        }

        let urlString = self.getRequestURL(forEndpoint: "ban/\(encodedToken)", withAPIType: .ban, forAccount: account)

        apiSessionManager.getOcs(urlString, account: account) { ocs, _ in
            let actorBans = ocs?.dataArrayDict?.map { BannedActor(dictionary: $0) }
            completionBlock(actorBans)
        }
    }

    @nonobjc
    public func unbanActor(for accountId: String, in roomToken: String, with banId: Int, completionBlock: @escaping (_ success: Bool) -> Void) {
        guard let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId),
              let encodedToken = roomToken.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else {
            completionBlock(false)
            return
        }

        let urlString = self.getRequestURL(forEndpoint: "ban/\(encodedToken)/\(banId)", withAPIType: .ban, forAccount: account)

        apiSessionManager.delete(urlString, parameters: nil) { _, _ in
            completionBlock(true)
        } failure: { _, _ in
            completionBlock(false)
        }
    }

    // MARK: - AI

    public enum SummarizeChatStatus: Int {
        case success = 0
        case noMessagesFound
        case noAiProvider
        case failed
    }

    @nonobjc
    public func summarizeChat(forAccountId accountId: String, inRoom roomToken: String, fromMessageId messageId: Int, completionBlock: @escaping (_ status: SummarizeChatStatus, _ taskId: Int?, _ nextOffset: Int?) -> Void) {
        guard let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = roomToken.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else {
            completionBlock(.failed, nil, nil)
            return
        }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/summarize", withAPIType: .chat, forAccount: account)

        let parameters: [String: Int] = [
            "fromMessageId": messageId
        ]

        apiSessionManager.postOcs(urlString, account: account, parameters: parameters) { ocsResponse, ocsError in
            if ocsResponse?.responseStatusCode == 204 {
                completionBlock(.noMessagesFound, nil, nil)
                return
            }

            if ocsError?.responseStatusCode == 500, let error = ocsError?.dataDict?["error"] as? String, error == "ai-no-provider" {
                completionBlock(.noAiProvider, nil, nil)
                return
            }

            guard let dict = ocsResponse?.dataDict as? [String: Int] else {
                completionBlock(.failed, nil, nil)
                return
            }

            completionBlock(.success, dict["taskId"], dict["nextOffset"])
        }
    }

    public enum AiTaskStatus: Int {
        case unknown = 0
        case scheduled = 1
        case running = 2
        case successful = 3
        case failed = 4
        case cancelled = 5

        init(stringResponse: String) {
            switch stringResponse {
            case "STATUS_SCHEDULED": self = .scheduled
            case "STATUS_RUNNING": self = .running
            case "STATUS_SUCCESSFUL": self = .successful
            case "STATUS_FAILED": self = .failed
            case "STATUS_CANCELLED": self = .cancelled
            default: self = .unknown
            }
        }
    }

    @nonobjc
    public func getAiTaskById(for accountId: String, withTaskId taskId: Int, completionBlock: @escaping (_ status: AiTaskStatus, _ output: String?) -> Void) {
        guard let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else {
            completionBlock(.failed, nil)
            return
        }

        let urlString = "\(account.server)/ocs/v2.php/taskprocessing/task/\(taskId)"

        apiSessionManager.getOcs(urlString, account: account) { ocsResponse, ocsError in
            guard ocsError == nil,
                  let taskDict = ocsResponse?.dataDict?["task"] as? [String: Any],
                  let status = taskDict["status"] as? String
            else {
                completionBlock(.failed, nil)
                return
            }

            let outputDict = taskDict["output"] as? [String: Any]
            completionBlock(AiTaskStatus(stringResponse: status), outputDict?["output"] as? String)
        }
    }

    // MARK: - Out-of-office

    @nonobjc
    public func getCurrentUserAbsence(forAccountId accountId: String, forUserId userId: String, completionBlock: @escaping (_ absenceData: CurrentUserAbsence?) -> Void) {
        guard let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedUserId = userId.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else {
            completionBlock(nil)
            return
        }

        let urlString = "\(account.server)/ocs/v2.php/apps/dav/api/v1/outOfOffice/\(encodedUserId)/now"

        apiSessionManager.getOcs(urlString, account: account) { ocsResponse, _ in
            guard let dataDict = ocsResponse?.dataDict else {
                completionBlock(nil)
                return
            }
            completionBlock(CurrentUserAbsence(dictionary: dataDict))
        }
    }

    @nonobjc
    public func getUserAbsence(forAccountId accountId: String, forUserId userId: String, completionBlock: @escaping (_ absenceData: UserAbsence?) -> Void) {
        guard let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedUserId = userId.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else {
            completionBlock(nil)
            return
        }

        let urlString = "\(account.server)/ocs/v2.php/apps/dav/api/v1/outOfOffice/\(encodedUserId)"

        apiSessionManager.getOcs(urlString, account: account) { ocsResponse, _ in
            guard let dataDict = ocsResponse?.dataDict else {
                completionBlock(nil)
                return
            }
            completionBlock(UserAbsence(dictionary: dataDict))
        }
    }

    @nonobjc
    public func clearUserAbsence(forAccountId accountId: String, forUserId userId: String, completionBlock: @escaping (_ success: Bool) -> Void) {
        guard let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedUserId = userId.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else {
            completionBlock(false)
            return
        }

        let urlString = "\(account.server)/ocs/v2.php/apps/dav/api/v1/outOfOffice/\(encodedUserId)"

        apiSessionManager.deleteOcs(urlString, account: account) { _, ocsError in
            completionBlock(ocsError == nil)
        }
    }

    public enum SetUserAbsenceResponse: Int {
        case unknownError = 0
        case success = 1
        case statusLengthError = 2
        case firstDayError = 3

        init(errorKey: String?) {
            switch errorKey {
            case nil: self = .success
            case "statusLength": self = .statusLengthError
            case "firstDay": self = .firstDayError
            default: self = .unknownError
            }
        }
    }

    @nonobjc
    public func setUserAbsence(forAccountId accountId: String, forUserId userId: String, withAbsence absenceData: UserAbsence, completionBlock: @escaping (_ response: SetUserAbsenceResponse) -> Void) {
        guard let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedUserId = userId.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else {
            completionBlock(.unknownError)
            return
        }

        let urlString = "\(account.server)/ocs/v2.php/apps/dav/api/v1/outOfOffice/\(encodedUserId)"
        let absenceDictionary = absenceData.asDictionary()

        apiSessionManager.postOcs(urlString, account: account, parameters: absenceDictionary) { _, ocsError in
            completionBlock(SetUserAbsenceResponse(errorKey: ocsError?.errorKey))
        }
    }

    // MARK: - Notifications

    // Needs to be of type Int to be usable from objc
    @objc public enum CallNotificationState: Int {
        case unknown, stillCurrent, roomNotFound, missedCall, participantJoined
    }

    @discardableResult
    public func getCallNotificationState(for account: TalkAccount, forRoom roomToken: String, completionBlock: @escaping (_ callNotificationState: CallNotificationState) -> Void) -> URLSessionDataTask? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = roomToken.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else {
            completionBlock(.unknown)
            return nil
        }

        let urlString = self.getRequestURL(forEndpoint: "call/\(encodedToken)/notification-state", withAPIType: .call, forAccount: account)

        return apiSessionManager.getOcs(urlString, account: account) { ocsResponse, ocsError in
            if ocsResponse?.responseStatusCode == 200 {
                completionBlock(.stillCurrent)
            } else if ocsResponse?.responseStatusCode == 201 {
                completionBlock(.missedCall)
            } else if ocsError?.responseStatusCode == 403 {
                completionBlock(.roomNotFound)
            } else if ocsError?.responseStatusCode == 404 {
                completionBlock(.participantJoined)
            } else {
                completionBlock(.unknown)
            }
        }
    }

    // MARK: - Archived conversations

    public func archiveRoom(_ token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ success: Bool) -> Void) {
        guard let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else {
            completionBlock(false)
            return
        }

        let urlString = self.getRequestURL(forEndpoint: "room/\(encodedToken)/archive", withAPIType: .conversation, forAccount: account)

        apiSessionManager.postOcs(urlString, account: account) { _, error in
            completionBlock(error == nil)
        }
    }

    public func unarchiveRoom(_ token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ success: Bool) -> Void) {
        guard let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else {
            completionBlock(false)
            return
        }

        let urlString = self.getRequestURL(forEndpoint: "room/\(encodedToken)/archive", withAPIType: .conversation, forAccount: account)

        apiSessionManager.deleteOcs(urlString, account: account) { _, error in
            completionBlock(error == nil)
        }
    }

    // MARK: - Conversation tags

    public enum ConversationTagError: Error {
        case invalidName
        case tagLimitReached
        case immutableTag

        init?(ocsError: OcsError) {
            switch ocsError.errorKey {
            case "name": self = .invalidName
            case "limit": self = .tagLimitReached
            case "type": self = .immutableTag
            default: return nil
            }
        }
    }

    private func conversationTagError(from ocsError: OcsError) -> Error {
        if let tagError = ConversationTagError(ocsError: ocsError) {
            return tagError
        }

        return ocsError
    }

    public func getConversationTags(forAccount account: TalkAccount, completionBlock: ((_ tags: [NCConversationTag]?, _ error: Error?) -> Void)? = nil) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId) else {
            completionBlock?(nil, ApiControllerError.preconditionError)
            return
        }

        let urlString = self.getRequestURL(forConversationEndpoint: "tags", forAccount: account)
        let accountId = account.accountId

        apiSessionManager.getOcs(urlString, account: account) { ocsResponse, ocsError in
            if let ocsError {
                completionBlock?(nil, ocsError)
                return
            }

            let tags = ocsResponse?.dataArrayDict?.compactMap { NCConversationTag(dictionary: $0, andAccountId: accountId) } ?? []

            NCDatabaseManager.sharedInstance().updateConversationTags(tags, forAccountId: accountId)

            let userInfo: [AnyHashable: Any] = [
                "tags": tags,
                "accountId": accountId
            ]
            NotificationCenter.default.post(name: .NCConversationTagsUpdated, object: self, userInfo: userInfo)

            completionBlock?(tags, nil)
        }
    }

    @MainActor
    public func createConversationTag(_ name: String, forAccount account: TalkAccount) async throws -> NCConversationTag {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forConversationEndpoint: "tags", forAccount: account)

        do {
            let ocsResponse = try await apiSessionManager.postOcs(urlString, account: account, parameters: ["name": name])

            guard let tag = NCConversationTag(dictionary: ocsResponse.dataDict, andAccountId: account.accountId)
            else { throw ApiControllerError.unexpectedOcsResponse }

            return tag
        } catch let error as OcsError {
            throw self.conversationTagError(from: error)
        }
    }

    @MainActor
    public func renameConversationTag(withId tagId: String, to name: String, forAccount account: TalkAccount) async throws -> NCConversationTag {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedTagId = tagId.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forConversationEndpoint: "tags/\(encodedTagId)", forAccount: account)

        do {
            let ocsResponse = try await apiSessionManager.putOcs(urlString, account: account, parameters: ["name": name])

            guard let tag = NCConversationTag(dictionary: ocsResponse.dataDict, andAccountId: account.accountId)
            else { throw ApiControllerError.unexpectedOcsResponse }

            return tag
        } catch let error as OcsError {
            throw self.conversationTagError(from: error)
        }
    }

    @MainActor
    public func deleteConversationTag(withId tagId: String, forAccount account: TalkAccount) async throws {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedTagId = tagId.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forConversationEndpoint: "tags/\(encodedTagId)", forAccount: account)

        do {
            try await apiSessionManager.deleteOcs(urlString, account: account)
        } catch let error as OcsError {
            throw self.conversationTagError(from: error)
        }
    }

    @MainActor
    public func reorderConversationTags(withOrderedIds orderedIds: [String], forAccount account: TalkAccount) async throws -> [NCConversationTag] {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forConversationEndpoint: "tags/reorder", forAccount: account)
        let ocsResponse = try await apiSessionManager.putOcs(urlString, account: account, parameters: ["orderedIds": orderedIds])

        return ocsResponse.dataArrayDict?.compactMap { NCConversationTag(dictionary: $0, andAccountId: account.accountId) } ?? []
    }

    @MainActor
    public func setConversationTags(_ tagIds: [String], forRoom token: String, forAccount account: TalkAccount) async throws -> NCRoom? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forConversationEndpoint: "room/\(encodedToken)/tags", forAccount: account)
        let ocsResponse = try await apiSessionManager.postOcs(urlString, account: account, parameters: ["tagIds": tagIds])

        return NCRoom(dictionary: ocsResponse.dataDict, andAccountId: account.accountId)
    }

    // MARK: - Push notification test

    @nonobjc
    public func testPushnotifications(forAccount account: TalkAccount) async throws -> (message: String, notificationId: Int?) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { throw ApiControllerError.preconditionError }

        let urlString = "\(account.server)/ocs/v2.php/apps/notifications/api/v3/test/self"

        let ocsResponse = try await apiSessionManager.postOcs(urlString, account: account)

        guard let dataDict = ocsResponse.dataDict,
              let message = dataDict["message"] as? String
        else { throw ApiControllerError.unexpectedOcsResponse }

        // notificationId is only returend on Nextcloud >= 32
        return (message, dataDict["nid"] as? Int)
    }

    // MARK: - Upcoming events

    @nonobjc
    func upcomingEvents(_ room: NCRoom, forAccount account: TalkAccount, completionBlock: @escaping (_ events: [CalendarEvent]) -> Void) {
        guard let encodedRoomLink = room.linkURL?.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else {
            completionBlock([])
            return
        }

        let urlString = "\(account.server)/ocs/v2.php/apps/dav/api/v1/events/upcoming?location=\(encodedRoomLink)"

        apiSessionManager.getOcs(urlString, account: account) { ocsResponse, error in
            if error == nil, let events = ocsResponse?.dataDict?["events"] as? [[String: Any]] {
                let calendarEvents = events.map { CalendarEvent(dictionary: $0) }
                completionBlock(calendarEvents)
            } else {
                completionBlock([])
            }
        }
    }

    // MARK: - Groups & Teams

    func getUserGroups(forAccount account: TalkAccount, completionBlock: @escaping (_ groupIds: [String]?, _ error: Error?) -> Void) {
        guard let encodedUserId = account.userId.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else {
            completionBlock(nil, NSError(domain: "", code: 0, userInfo: nil))
            return
        }

        let urlString = "\(account.server)/ocs/v2.php/cloud/users/\(encodedUserId)/groups"

        apiSessionManager.getOcs(urlString, account: account) { ocsResponse, ocsError in
            if ocsError?.underlyingError == nil, let groupdIds = ocsResponse?.dataDict?["groups"] as? [String] {
                completionBlock(groupdIds, nil)
            } else {
                completionBlock(nil, ocsError?.underlyingError)
            }
        }
    }

    func getUserTeams(forAccount account: TalkAccount, completionBlock: @escaping (_ teamIds: [String]?, _ error: Error?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else {
            completionBlock(nil, NSError(domain: "", code: 0, userInfo: nil))
            return
        }

        guard NCDatabaseManager.sharedInstance().serverHasTalkCapability(.circlesSupport, forAccountId: account.accountId)
        else {
            completionBlock([], nil)
            return
        }

        let urlString = "\(account.server)/ocs/v2.php/apps/circles/probecircles"

        apiSessionManager.getOcs(urlString, account: account) { ocsResponse, ocsError in
            if ocsError?.underlyingError == nil, let teamsDicts = ocsResponse?.dataArrayDict {
                let teamIds = teamsDicts.compactMap { $0["id"] as? String }
                completionBlock(teamIds, nil)
            } else {
                completionBlock(nil, ocsError?.underlyingError)
            }
        }
    }

    // MARK: - File operations

    func getFileById(forAccount account: TalkAccount, withFileId fileId: String, completionBlock: @escaping (_ file: NKFile?, _ error: NKError?) -> Void) {
        self.setupNCCommunication(forAccount: account)

        let body = """
            <?xml version=\"1.0\" encoding=\"UTF-8\"?>\
            <d:searchrequest xmlns:d=\"DAV:\" xmlns:oc=\"http://nextcloud.com/ns\">\
            <d:basicsearch>\
            <d:select>\
                <d:prop>\
                    <d:displayname />\
                    <d:getcontenttype />\
                    <d:resourcetype />\
                    <d:getcontentlength />\
                    <d:getlastmodified />\
                    <d:creationdate />\
                    <d:getetag />\
                    <d:quota-used-bytes />\
                    <d:quota-available-bytes />\
                    <oc:fileid xmlns:oc=\"http://owncloud.org/ns\" />\
                    <oc:permissions xmlns:oc=\"http://owncloud.org/ns\" />\
                    <oc:id xmlns:oc=\"http://owncloud.org/ns\" />\
                    <oc:size xmlns:oc=\"http://owncloud.org/ns\" />\
                    <oc:favorite xmlns:oc=\"http://owncloud.org/ns\" />\
                </d:prop>\
            </d:select>\
            <d:from>\
                <d:scope>\
                    <d:href>/files/%@</d:href>\
                    <d:depth>infinity</d:depth>\
                </d:scope>\
            </d:from>\
            <d:where>\
                <d:eq>\
                    <d:prop>\
                        <oc:fileid xmlns:oc=\"http://owncloud.org/ns\" />\
                    </d:prop>\
                    <d:literal>%@</d:literal>\
                </d:eq>\
            </d:where>\
            <d:orderby />\
            </d:basicsearch>\
            </d:searchrequest>
            """

        let bodyRequest = String(format: body, account.userId, fileId)
        let options = NKRequestOptions(timeout: 60, queue: .main)

        NextcloudKit.shared.searchBodyRequest(serverUrl: account.server, requestBody: bodyRequest, showHiddenFiles: true, options: options) { _, files, _, error in
            completionBlock(files.first, error)
        }
    }

    // MARK: - Profile

    @nonobjc
    func getUserProfile(forUserId userId: String, forAccount account: TalkAccount, completionBlock: @escaping (_ info: ProfileInfo?) -> Void) {
        guard let encodedUserId = userId.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else {
            completionBlock(nil)
            return
        }

        let urlString = "\(account.server)/ocs/v2.php/profile/\(encodedUserId)"

        apiSessionManager.getOcs(urlString, account: account) { ocsResponse, _ in
            // Note: HTTP 405 -> Server does not support the endpoint
            guard let dataDict = ocsResponse?.dataDict else {
                completionBlock(nil)
                return
            }

            completionBlock(ProfileInfo(dictionary: dataDict))
        }
    }

    // MARK: - Threads

    @nonobjc
    public func getThreads(for accountId: String, in roomToken: String, withLimit limit: Int = 50, completionBlock: @escaping (_ threads: [NCThread]?) -> Void) {
        guard let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = roomToken.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else {
            completionBlock(nil)
            return
        }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/threads/recent", withAPIType: .chat, forAccount: account)

        let parameters: [String: Any] = [
            "limit": limit
        ]

        apiSessionManager.getOcs(urlString, account: account, parameters: parameters) { ocs, _ in
            if let threads = ocs?.dataArrayDict?.compactMap({ NCThread(dictionary: $0, andAccountId: accountId) }), !threads.isEmpty {
                NCThread.storeOrUpdateThreads(threads)
                completionBlock(threads)
            } else {
                completionBlock(nil)
            }
        }
    }

    public func getSubscribedThreads(for accountId: String, withLimit limit: Int = 100, andOffset offset: Int = 0, completionBlock: @escaping (_ threads: [NCThread]?, _ error: Error?) -> Void) {
        guard let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else {
            completionBlock(nil, NSError(domain: "", code: 0, userInfo: nil))
            return
        }

        let urlString = self.getRequestURL(forEndpoint: "chat/subscribed-threads", withAPIType: .chat, forAccount: account)

        let parameters: [String: Any] = [
            "limit": limit,
            "offset": offset
        ]

        apiSessionManager.getOcs(urlString, account: account, parameters: parameters) { ocsResponse, ocsError in
            if let error = ocsError?.underlyingError {
                completionBlock(nil, error)
            } else if let threads = ocsResponse?.dataArrayDict?.compactMap({ NCThread(dictionary: $0, andAccountId: accountId) }) {
                NCThread.storeOrUpdateThreads(threads)

                NCDatabaseManager.sharedInstance().updateHasThreads(forAccountId: accountId, with: !threads.isEmpty)
                NCDatabaseManager.sharedInstance().updateThreadsLastCheckTimestamp(forAccountId: accountId, with: Int(Date().timeIntervalSince1970))

                let userInfo: [AnyHashable: Any] = [
                    "threads": threads,
                    "accountId": accountId
                ]
                NotificationCenter.default.post(name: .NCUserThreadsUpdated, object: self, userInfo: userInfo)

                completionBlock(threads, nil)
            } else {
                completionBlock(nil, NSError(domain: "", code: 0, userInfo: nil))
            }
        }
    }

    @nonobjc
    public func getThread(for accountId: String, in roomToken: String, threadId: Int, completionBlock: @escaping (_ thread: NCThread?, _ firstMessageDict: [String: Any]?) -> Void) {
        guard let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = roomToken.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else {
            completionBlock(nil, nil)
            return
        }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/threads/\(threadId)", withAPIType: .chat, forAccount: account)

        apiSessionManager.getOcs(urlString, account: account, parameters: nil) { ocs, _ in
            guard let threadDict = ocs?.dataDict as? [String: Any] else {
                completionBlock(nil, nil)
                return
            }

            let thread = NCThread(dictionary: threadDict, andAccountId: accountId)
            NCThread.storeOrUpdateThreads([thread])

            // The thread's `first` field is the thread's original message with the thread fields set. The
            // chat relay omits those fields on the original message, so callers use this to repair it.
            completionBlock(thread, threadDict["first"] as? [String: Any])
        }
    }

    @nonobjc
    public func renameThread(with threadTitle: String, for accountId: String, in roomToken: String, threadId: Int, completionBlock: @escaping (_ thread: NCThread?) -> Void) {
        guard let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = roomToken.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else {
            completionBlock(nil)
            return
        }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/threads/\(threadId)", withAPIType: .chat, forAccount: account)

        let parameters: [String: String] = [
            "threadTitle": threadTitle
        ]

        apiSessionManager.putOcs(urlString, account: account, parameters: parameters) { ocs, _ in
            guard let threadDict = ocs?.dataDict as? [String: Any] else {
                completionBlock(nil)
                return
            }

            let thread = NCThread(dictionary: threadDict, andAccountId: accountId)
            NCThread.storeOrUpdateThreads([thread])
            completionBlock(thread)
        }
    }

    @nonobjc
    public func setNotificationLevelForThread(for accountId: String, in roomToken: String, threadId: Int, level: Int, completionBlock: @escaping (_ thread: NCThread?) -> Void) {
        guard let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: accountId),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = roomToken.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else {
            completionBlock(nil)
            return
        }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/threads/\(threadId)/notify", withAPIType: .chat, forAccount: account)

        let parameters: [String: Int] = [
            "level": level
        ]

        apiSessionManager.postOcs(urlString, account: account, parameters: parameters) { ocs, _ in
            guard let threadDict = ocs?.dataDict as? [String: Any] else {
                completionBlock(nil)
                return
            }

            let thread = NCThread(dictionary: threadDict, andAccountId: accountId)
            NCThread.storeOrUpdateThreads([thread])
            completionBlock(thread)
        }
    }

    // MARK: - Message pinning

    @nonobjc
    @MainActor
    @discardableResult
    public func pinMessage(_ messageId: Int, inRoom token: String, pinUntil until: Int?, forAccount account: TalkAccount) async throws -> NCChatMessage? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/\(messageId)/pin", withAPIType: .chat, forAccount: account)

        var parameters = [String: Int]()

        if let until {
            parameters["pinUntil"] = until
        }

        let ocsResponse = try await apiSessionManager.postOcs(urlString, account: account, parameters: parameters)

        return NCChatMessage(dictionary: ocsResponse.dataDict, andAccountId: account.accountId)
    }

    @nonobjc
    @MainActor
    @discardableResult
    public func unpinMessage(_ messageId: Int, inRoom token: String, forAccount account: TalkAccount) async throws -> NCChatMessage? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/\(messageId)/pin", withAPIType: .chat, forAccount: account)

        let ocsResponse = try await apiSessionManager.deleteOcs(urlString, account: account)

        return NCChatMessage(dictionary: ocsResponse.dataDict, andAccountId: account.accountId)
    }

    @nonobjc
    @MainActor
    @discardableResult
    public func unpinMessageForSelf(_ messageId: Int, inRoom token: String, forAccount account: TalkAccount) async throws -> NCChatMessage? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/\(messageId)/pin/self", withAPIType: .chat, forAccount: account)

        let ocsResponse = try await apiSessionManager.deleteOcs(urlString, account: account)

        return NCChatMessage(dictionary: ocsResponse.dataDict, andAccountId: account.accountId)
    }

    // MARK: - Core

    @nonobjc
    func getAppPassword(forServer server: String, withUsername username: String, andPassword password: String, isOnetimeToken: Bool = false, completionBlock: @escaping (_ permanentAppToken: String?) -> Void) {
        let appPasswordRoute = "\(server)/ocs/v2.php/core/getapppassword\(isOnetimeToken ? "-onetime" : "")"

        let credentialsString = "\(username):\(password)"
        let authHeader = "Basic \(credentialsString.data(using: .utf8)!.base64EncodedString())"

        let configuration = URLSessionConfiguration.default
        let apiSessionManager = NCAPISessionManager(configuration: configuration)
        apiSessionManager.setValue(authHeader, forHTTPHeaderField: "Authorization")
        apiSessionManager.setValue(NCAppBranding.userAgentForLogin(), forHTTPHeaderField: "User-Agent")

        _ = apiSessionManager.get(appPasswordRoute, parameters: nil) { _, result in
            if let resultDict = result as? [String: AnyObject],
               let ocs = resultDict["ocs"] as? [String: AnyObject],
               let data = ocs["data"] as? [String: AnyObject],
               let apppassword = data["apppassword"] as? String {

                completionBlock(apppassword)
            } else {
                completionBlock(nil)
            }
        } failure: { _, _ in
            completionBlock(nil)
        }
    }

    // MARK: - Message scheduling

    @nonobjc
    @MainActor
    public func getScheduledMessages(forRoom token: String, forAccount account: TalkAccount) async throws -> [ScheduledMessage] {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/schedule", withAPIType: .chat, forAccount: account)

        let ocsResponse = try await apiSessionManager.getOcs(urlString, account: account)

        guard let dataArrayDict = ocsResponse.dataArrayDict else { throw ApiControllerError.unexpectedOcsResponse }

        return dataArrayDict.compactMap { ScheduledMessage(dictionary: $0, withAccount: account) }
    }

    @nonobjc
    @MainActor
    @discardableResult
    public func scheduleMessage(_ message: String, inRoom token: String, sendAt: Int, replyTo: Int? = nil, silent: Bool? = nil, threadTitle: String? = nil, threadId: Int? = nil, forAccount account: TalkAccount) async throws -> ScheduledMessage? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/schedule", withAPIType: .chat, forAccount: account)

        let parameters: [String: Any?] = [
            "message": message,
            "sendAt": sendAt,
            "replyTo": replyTo,
            "silent": silent,
            "threadTitle": threadTitle,
            "threadId": threadId
        ]

        let result = try await apiSessionManager.postOcs(urlString, account: account, parameters: parameters.compactMapValues { $0 })
        return ScheduledMessage(dictionary: result.dataDict, withAccount: account)
    }

    @nonobjc
    @MainActor
    public func editScheduledMessage(_ messageId: String, withMessage message: String, inRoom token: String, sendAt: Int, silent: Bool? = nil, threadTitle: String? = nil, forAccount account: TalkAccount) async throws -> ScheduledMessage {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/schedule/\(messageId)", withAPIType: .chat, forAccount: account)

        let parameters: [String: Any?] = [
            "message": message,
            "sendAt": sendAt,
            "silent": silent,
            "threadTitle": threadTitle
        ]

        let result = try await apiSessionManager.postOcs(urlString, account: account, parameters: parameters.compactMapValues { $0 })
        guard let updatedMessage = ScheduledMessage(dictionary: result.dataDict, withAccount: account) else { throw ApiControllerError.unexpectedOcsResponse }

        return updatedMessage
    }

    @nonobjc
    @MainActor
    public func deleteScheduledMessage(_ messageId: String, inRoom token: String, forAccount account: TalkAccount) async throws {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/schedule/\(messageId)", withAPIType: .chat, forAccount: account)

        try await apiSessionManager.deleteOcs(urlString, account: account)
    }

    // MARK: - Password policy

    @nonobjc
    @MainActor
    public func validatePassword(password: String, forAccount account: TalkAccount) async throws -> (passed: Bool, reason: String?) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { throw ApiControllerError.preconditionError }

        // Check capabilities directly, otherwise NCSettingsController introduces new dependencies in NotificationServiceExtension
        guard let serverCapabilities = NCDatabaseManager.sharedInstance().serverCapabilities(forAccountId: account.accountId),
              !serverCapabilities.passwordPolicyValidateAPIEndpoint.isEmpty
        else { return (true, "") }

        let parameters: [String: String] = [
            "password": password,
            "context": "sharing"
        ]

        let ocsResponse = try await apiSessionManager.postOcs(serverCapabilities.passwordPolicyValidateAPIEndpoint, account: account, parameters: parameters)

        guard let dataDict = ocsResponse.dataDict,
        let passed = dataDict["passed"] as? Bool
        else { throw ApiControllerError.unexpectedOcsResponse }

        let reason = dataDict["reason"] as? String

        return (passed, reason)
    }

    // MARK: - Bots

    @nonobjc
    @MainActor
    public func getBots(forRoom token: String, forAccount account: TalkAccount) async throws -> [Bot] {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forEndpoint: "bot/\(encodedToken)", withAPIType: .bots, forAccount: account)

        let ocsResponse = try await apiSessionManager.getOcs(urlString, account: account)

        guard let dataArrayDict = ocsResponse.dataArrayDict else { throw ApiControllerError.unexpectedOcsResponse }

        return dataArrayDict.compactMap { Bot(dictionary: $0) }
    }

    @nonobjc
    @MainActor
    public func enableBot(withId botId: Int, forRoom token: String, forAccount account: TalkAccount) async throws -> Bot? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forEndpoint: "bot/\(encodedToken)/\(botId)", withAPIType: .bots, forAccount: account)

        let result = try await apiSessionManager.postOcs(urlString, account: account)
        return Bot(dictionary: result.dataDict)
    }

    @nonobjc
    @MainActor
    public func disableBot(withId botId: Int, forRoom token: String, forAccount account: TalkAccount) async throws -> Bot? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forEndpoint: "bot/\(encodedToken)/\(botId)", withAPIType: .bots, forAccount: account)

        let result = try await apiSessionManager.deleteOcs(urlString, account: account)
        return Bot(dictionary: result.dataDict)
    }

    // MARK: - Breakout rooms controller

    @MainActor
    public func requestAssistance(inRoom token: String, forAccount account: TalkAccount) async throws {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forEndpoint: "breakout-rooms/\(encodedToken)/request-assistance", withAPIType: .breakoutRooms, forAccount: account)

        try await apiSessionManager.postOcs(urlString, account: account)
    }

    @MainActor
    public func stopRequestingAssistance(inRoom token: String, forAccount account: TalkAccount) async throws {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { throw ApiControllerError.preconditionError }

        let urlString = self.getRequestURL(forEndpoint: "breakout-rooms/\(encodedToken)/request-assistance", withAPIType: .breakoutRooms, forAccount: account)

        try await apiSessionManager.deleteOcs(urlString, account: account)
    }

    // MARK: - Call controller

    @discardableResult
    public func getPeersForCall(inRoom token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ peers: [[String: AnyObject]]?, _ error: OcsError?, _ statusCode: Int) -> Void) -> URLSessionDataTask? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return nil }

        let urlString = self.getRequestURL(forEndpoint: "call/\(encodedToken)", withAPIType: .call, forAccount: account)

        return apiSessionManager.getOcs(urlString, account: account) { ocsResponse, ocsError in
            completionBlock(ocsResponse?.dataArrayDict, ocsError, ocsError?.responseStatusCode ?? 0)
        }
    }

    @discardableResult
    // swiftlint:disable:next function_parameter_count
    public func joinCall(inRoom token: String,
                         withCallFlags flags: CallFlag,
                         joinSilently silently: Bool,
                         joinSilentlyFor silentFor: [String],
                         withRecordingConsent recordingConsent: Bool,
                         forAccount account: TalkAccount,
                         completionBlock: @escaping (_ error: OcsError?, _ statusCode: Int) -> Void) -> URLSessionTask? {

        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return nil }

        let urlString = self.getRequestURL(forEndpoint: "call/\(encodedToken)", withAPIType: .call, forAccount: account)

        var parameters: [String: Any] = [
            "flags": flags.rawValue,
            "recordingConsent": recordingConsent,
            "silent": silently
        ]

        if !silentFor.isEmpty {
            parameters["silentFor"] = silentFor
        }

        return apiSessionManager.postOcs(urlString, account: account, parameters: parameters) { _, ocsError in
            completionBlock(ocsError, ocsError?.responseStatusCode ?? 0)
        }
    }

    @discardableResult
    public func updateCallFlags(inRoom token: String, withCallFlags flags: CallFlag, forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?) -> Void) -> URLSessionDataTask? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return nil }

        let urlString = self.getRequestURL(forEndpoint: "call/\(encodedToken)", withAPIType: .call, forAccount: account)

        return apiSessionManager.putOcs(urlString, account: account, parameters: ["flags": flags.rawValue]) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    @discardableResult
    public func leaveCall(inRoom token: String, forAllParticipants allParticipants: Bool, forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?) -> Void) -> URLSessionDataTask? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return nil }

        let urlString = self.getRequestURL(forEndpoint: "call/\(encodedToken)", withAPIType: .call, forAccount: account)

        return apiSessionManager.deleteOcs(urlString, account: account, parameters: ["all": allParticipants]) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    @nonobjc
    @discardableResult
    public func sendCallNotification(toAttendee attendeeId: String, inRoom token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?) -> Void) -> URLSessionDataTask? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return nil }

        let urlString = self.getRequestURL(forEndpoint: "call/\(encodedToken)/ring/\(attendeeId)", withAPIType: .call, forAccount: account)

        return apiSessionManager.postOcs(urlString, account: account) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    // MARK: - Server capabilities

    @discardableResult
    public func getServerCapabilities(forServer server: String, completionBlock: @escaping (_ serverCapabilities: [AnyHashable: Any]?, _ error: OcsError?) -> Void) -> URLSessionDataTask? {
        let urlString = "\(server)/ocs/v1.php/cloud/capabilities"

        return defaultAPISessionManager.getOcs(urlString, account: nil, parameters: ["format": "json"]) { ocsResponse, ocsError in
            completionBlock(ocsResponse?.dataDict, ocsError)
        }
    }

    @discardableResult
    public func getServerCapabilities(forAccount account: TalkAccount, completionBlock: @escaping (_ serverCapabilities: [AnyHashable: Any]?, _ error: OcsError?) -> Void) -> URLSessionDataTask? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return nil }

        let urlString = "\(account.server)/ocs/v1.php/cloud/capabilities"

        return apiSessionManager.getOcs(urlString, account: account, parameters: ["format": "json"]) { ocsResponse, ocsError in
            completionBlock(ocsResponse?.dataDict, ocsError)
        }
    }

    // MARK: - Server notification

    @nonobjc
    @discardableResult
    public func getServerNotification(withId notificationId: Int, forAccount account: TalkAccount, completionBlock: @escaping (_ notification: NCNotification?, _ dataDict: [String: Any]?, _ error: OcsError?) -> Void) -> URLSessionDataTask? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return nil }

        let urlString = "\(account.server)/ocs/v2.php/apps/notifications/api/v2/notifications/\(notificationId)"

        // TODO: Since we need NSSecureCoding compatibility for the notification, we currently also pass in the dictionary for the NotificationServiceExtension
        return apiSessionManager.getOcs(urlString, account: account) { ocsResponse, ocsError in
            completionBlock(NCNotification(dictionary: ocsResponse?.dataDict), ocsResponse?.dataDict, ocsError)
        }
    }

    @nonobjc
    @MainActor
    public func deleteServerNotification(withId notificationId: Int, forAccount account: TalkAccount) async throws {
        // This method is currently only used in tests
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { throw ApiControllerError.preconditionError }

        let urlString = "\(account.server)/ocs/v2.php/apps/notifications/api/v2/notifications/\(notificationId)"

        try await apiSessionManager.deleteOcs(urlString, account: account)
    }

    public func executeNotificationAction(_ action: NCNotificationAction, forAccount account: TalkAccount, completionBlock: ((_ error: Error?) -> Void)?) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return }

        guard let actionLink = action.actionLink else {
            print("Trying to execute notification action without actionLink")
            completionBlock?(NSError(domain: NSCocoaErrorDomain, code: 0))

            return
        }

        let success = { (_ task: URLSessionDataTask, _ responseObject: Any?) in
            if let completionBlock {
                completionBlock(nil)
            }
        }

        let failure = { (_ task: URLSessionDataTask?, _ error: any Error) in
            if let completionBlock {
                completionBlock(error)
            }
        }

        switch action.actionType {
        case .kNotificationActionTypeGet:
            apiSessionManager.get(actionLink, parameters: nil, success: success, failure: failure)
        case .kNotificationActionTypePut:
            apiSessionManager.put(actionLink, parameters: nil, success: success, failure: failure)
        case .kNotificationActionTypePost:
            apiSessionManager.post(actionLink, parameters: nil, success: success, failure: failure)
        case .kNotificationActionTypeDelete:
            apiSessionManager.delete(actionLink, parameters: nil, success: success, failure: failure)
        default:
            print("Trying to execute non-supported notification action type")
            completionBlock?(NSError(domain: NSCocoaErrorDomain, code: 0))
        }
    }

    @discardableResult
    public func checkNotificationExistance(withIds notificationIds: [Int], forAccount account: TalkAccount, completionBlock: @escaping (_ notification: [Int]?, _ error: OcsError?) -> Void) -> URLSessionDataTask? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return nil }

        let urlString = "\(account.server)/ocs/v2.php/apps/notifications/api/v2/notifications/exists"

        return apiSessionManager.postOcs(urlString, account: account, parameters: ["ids": notificationIds]) { ocsResponse, ocsError in
            if let intArray = ocsResponse?.ocsDict?["data"] as? [Int] {
                completionBlock(intArray, nil)
            } else {
                completionBlock(nil, ocsError)
            }
        }
    }

    // MARK: - Contacts controller

    @discardableResult
    public func searchContacts(forAccount account: TalkAccount, withPhoneNumbers phoneNumbers: [String: [String]], completionBlock: @escaping (_ contacts: [String: String]?, _ error: OcsError?) -> Void) -> URLSessionDataTask? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return nil }

        let urlString = "\(account.server)/ocs/v2.php/cloud/users/search/by-phone"
        let parameters: [String: Any] = [
            "location": Locale.current.region?.identifier ?? "",
            "search": phoneNumbers
        ]

        // Ignore status code for now https://github.com/nextcloud/server/pull/26679
        return apiSessionManager.postOcs(urlString, account: account, parameters: parameters, checkResponseStatusCode: false) { ocsResponse, ocsError in
            if let contactsDict = ocsResponse?.dataDict as? [String: String] {
                completionBlock(contactsDict, ocsError)
            } else {
                completionBlock(nil, ocsError)
            }
        }
    }

    @discardableResult
    public func getContacts(forAccount account: TalkAccount, forRoom room: String?, forGroupRoom groupRoom: Bool, withSearchParam searchParam: String?, completionBlock: @escaping (_ contacts: [NCUser]?, _ error: OcsError?) -> Void) -> URLSessionDataTask? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return nil }

        let urlString = "\(account.server)/ocs/v2.php/core/autocomplete/get"

        var shareTypes = [NCShareType.user.rawValue]
        if groupRoom, NCDatabaseManager.sharedInstance().serverHasTalkCapability(.inviteGroupsAndMails, forAccountId: account.accountId) {
            shareTypes.append(NCShareType.group.rawValue)
            shareTypes.append(NCShareType.email.rawValue)

            if NCDatabaseManager.sharedInstance().serverHasTalkCapability(.circlesSupport, forAccountId: account.accountId) {
                shareTypes.append(NCShareType.circle.rawValue)
            }

            if NCDatabaseManager.sharedInstance().serverCanInviteFederatedUsersforAccountId(account.accountId) {
                shareTypes.append(NCShareType.remote.rawValue)
            }
        }

        let parameters: [String: Any] = [
            "format": "json",
            "search": searchParam ?? "",
            "limit": "50",
            "itemType": "call",
            "itemId": room ?? "new",
            "shareTypes": shareTypes
        ]

        return apiSessionManager.getOcs(urlString, account: account, parameters: parameters) { ocsResponse, ocsError in
            if let contactsDict = ocsResponse?.dataArrayDict {
                let contacts = contactsDict
                    .compactMap( { NCUser(dictionary: $0) })
                    .filter({ !($0.userId == account.userId && $0.source == kParticipantTypeUser) })

                completionBlock(contacts, ocsError)
            } else {
                completionBlock(nil, ocsError)
            }
        }
    }

    // TODO: Can be combined with 'getContacts(forAccount:)' at some point
    @discardableResult
    public func searchUsers(forAccount account: TalkAccount, withSearchParam searchParam: String?, completionBlock: @escaping (_ contacts: [NCUser]?, _ error: OcsError?) -> Void) -> URLSessionDataTask? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return nil }

        let urlString = "\(account.server)/ocs/v2.php/core/autocomplete/get"

        let parameters: [String: Any] = [
            "format": "json",
            "search": searchParam ?? "",
            "limit": "20"
        ]

        return apiSessionManager.getOcs(urlString, account: account, parameters: parameters) { ocsResponse, ocsError in
            if let contactsDict = ocsResponse?.dataArrayDict {
                let contacts = contactsDict
                    .compactMap( { NCUser(dictionary: $0) })
                    .filter({ !($0.userId == account.userId && $0.source == kParticipantTypeUser) })

                completionBlock(contacts, ocsError)
            } else {
                completionBlock(nil, ocsError)
            }
        }
    }

    // MARK: - Translations controller

    @nonobjc
    public func getAvailableTranslations(forAccount account: TalkAccount, completionBlock: @escaping (_ translations: [NCTranslation]?, _ langugageDetection: Bool, _ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return }

        let urlString = "\(account.server)/ocs/v2.php/translation/languages"

        apiSessionManager.getOcs(urlString, account: account) { ocsResponse, ocsError in
            if let translationDict = ocsResponse?.dataDict {
                var availableTranslations: [NCTranslation]?

                if let translations = translationDict["languages"] as? [[String: Any]] {
                    availableTranslations = NCDatabaseManager.sharedInstance().translations(fromTranslationsArray: translations)
                }

                completionBlock(availableTranslations, translationDict["languageDetection"] as? Bool ?? false, ocsError)
            } else {
                completionBlock(nil, false, ocsError)
            }
        }
    }

    @nonobjc
    public func translateMessage(_ message: String, fromLanguage from: String?, toLanguage to: String, forAccount account: TalkAccount, completionBlock: @escaping (_ translationDict: [String: Any]?, _ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return }

        let urlString = "\(account.server)/ocs/v2.php/translation/translate"

        var parameters = [
            "text": message,
            "toLanguage": to
        ]

        if let from, !from.isEmpty {
            parameters["fromLanguage"] = from
        }

        apiSessionManager.postOcs(urlString, account: account, parameters: parameters) { ocsResponse, ocsError in
            completionBlock(ocsResponse?.dataDict ?? ocsError?.dataDict, ocsError)
        }
    }

    // MARK: - Reactions controller

    @nonobjc
    public func addReaction(_ reaction: String, toMessage messageId: Int, inRoom token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ reactionsDict: [String: Any]?, _ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forEndpoint: "reaction/\(encodedToken)/\(messageId)", withAPIType: .reactions, forAccount: account)

        apiSessionManager.postOcs(urlString, account: account, parameters: ["reaction": reaction]) { ocsResponse, ocsError in
            if let ocsResponse {
                // When there are no elements, the server returns an empty array instead of an empty dictionary
                completionBlock(ocsResponse.dataDict ?? [:], nil)
            } else {
                completionBlock(nil, ocsError)
            }
        }
    }

    @nonobjc
    public func removeReaction(_ reaction: String, fromMessage messageId: Int, inRoom token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ reactionsDict: [String: Any]?, _ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forEndpoint: "reaction/\(encodedToken)/\(messageId)", withAPIType: .reactions, forAccount: account)

        apiSessionManager.deleteOcs(urlString, account: account, parameters: ["reaction": reaction]) { ocsResponse, ocsError in
            if let ocsResponse {
                // When there are no elements, the server returns an empty array instead of an empty dictionary
                completionBlock(ocsResponse.dataDict ?? [:], nil)
            } else {
                completionBlock(nil, ocsError)
            }
        }
    }

    @nonobjc
    public func getReactions(_ reaction: String?, fromMessage messageId: Int, inRoom token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ reactionsDict: [String: Any]?, _ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forEndpoint: "reaction/\(encodedToken)/\(messageId)", withAPIType: .reactions, forAccount: account)
        var parameters: [String: Any] = [:]

        if let reaction {
            parameters["reaction"] = reaction
        }

        apiSessionManager.getOcs(urlString, account: account, parameters: parameters) { ocsResponse, ocsError in
            if let ocsResponse {
                // When there are no elements, the server returns an empty array instead of an empty dictionary
                completionBlock(ocsResponse.dataDict ?? [:], nil)
            } else {
                completionBlock(nil, ocsError)
            }
        }
    }

    // MARK: - Reference handling

    public func getReference(forUrlString referenceUrl: String, forAccount account: TalkAccount, completionBlock: @escaping (_ referenceDict: [String: Any]?, _ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return }

        let urlString = "\(account.server)/ocs/v2.php/references/resolve"

        apiSessionManager.getOcs(urlString, account: account, parameters: ["reference": referenceUrl]) { ocsResponse, ocsError in
            if let ocsResponse {
                // When there's no data, the server returns an empty array instead of a dictionary
                completionBlock(ocsResponse.dataDict?["references"] as? [String: [String: AnyObject]] ?? [:], nil)
            } else {
                completionBlock(nil, ocsError)
            }
        }
    }

    public func resolveReferences(forUrlStrings referenceUrls: [String], forAccount account: TalkAccount, completionBlock: @escaping (_ references: [String: [String: Any]]?, _ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return }

        let urlString = "\(account.server)/ocs/v2.php/references/resolve"
        let parameters: [String: Any] = ["references": referenceUrls, "limit": referenceUrls.count]

        apiSessionManager.postOcs(urlString, account: account, parameters: parameters) { ocsResponse, ocsError in
            if let ocsResponse {
                // Links that can't be resolved come back as null
                let references = (ocsResponse.dataDict?["references"] as? [String: Any])?.compactMapValues { $0 as? [String: Any] }
                completionBlock(references ?? [:], nil)
            } else {
                completionBlock(nil, ocsError)
            }
        }
    }

    // MARK: - Recording

    public func startRecording(inRoom token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ error: Error?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forEndpoint: "recording/\(encodedToken)", withAPIType: .recording, forAccount: account)

        // Status 1 -> Video recording
        // Status 2 -> Audio recording (not supported for now)
        let parameters = ["status": 1]

        apiSessionManager.postOcs(urlString, account: account, parameters: parameters) { _, ocsError in
            completionBlock(ocsError?.underlyingError)
        }
    }

    public func stopRecording(inRoom token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ error: Error?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forEndpoint: "recording/\(encodedToken)", withAPIType: .recording, forAccount: account)

        apiSessionManager.deleteOcs(urlString, account: account) { _, ocsError in
            completionBlock(ocsError?.underlyingError)
        }
    }

    public func dismissStoredRecordingNotification(withTimestamp timestamp: String, forRoom token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ error: Error?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forEndpoint: "recording/\(encodedToken)/notification", withAPIType: .recording, forAccount: account)

        apiSessionManager.deleteOcs(urlString, account: account, parameters: ["timestamp": timestamp]) { _, ocsError in
            completionBlock(ocsError?.underlyingError)
        }
    }

    public func shareStoredRecording(withTimestamp timestamp: String, withFileId fileId: String, forRoom token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ error: Error?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forEndpoint: "recording/\(encodedToken)/share-chat", withAPIType: .recording, forAccount: account)
        let parameters = [
            "timestamp": timestamp,
            "fileId": fileId
        ]

        apiSessionManager.postOcs(urlString, account: account, parameters: parameters) { _, ocsError in
            completionBlock(ocsError?.underlyingError)
        }
    }

    // MARK: - Remind me later

    @nonobjc
    public func setReminder(forMessage message: NCChatMessage, withTimestamp timestamp: Int, completionBlock: @escaping (_ error: OcsError?) -> Void) {
        guard let account = message.account,
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = message.token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/\(message.messageId)/reminder", withAPIType: .chat, forAccount: account)

        apiSessionManager.postOcs(urlString, account: account, parameters: ["timestamp": timestamp]) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    @nonobjc
    public func deleteReminder(forMessage message: NCChatMessage, completionBlock: @escaping (_ error: OcsError?) -> Void) {
        guard let account = message.account,
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = message.token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/\(message.messageId)/reminder", withAPIType: .chat, forAccount: account)

        apiSessionManager.deleteOcs(urlString, account: account) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    @nonobjc
    public func getReminder(forMessage message: NCChatMessage, completionBlock: @escaping (_ responseDict: [String: Any]?, _ error: OcsError?) -> Void) {
        guard let account = message.account,
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = message.token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/\(message.messageId)/reminder", withAPIType: .chat, forAccount: account)

        apiSessionManager.getOcs(urlString, account: account) { ocsResponse, ocsError in
            completionBlock(ocsResponse?.dataDict, ocsError)
        }
    }

    // MARK: - Settings

    @nonobjc
    private func setUserSetting(withKey key: String, toValue value: Any, forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return }

        let urlString = self.getRequestURL(forEndpoint: "settings/user", withAPIType: .settings, forAccount: account)
        let parameters: [String: Any] = [
            "key": key,
            "value": value
        ]

        apiSessionManager.postOcs(urlString, account: account, parameters: parameters) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    @nonobjc
    public func setReadStatusPrivacySettingEnabled(_ enabled: Bool, forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?) -> Void) {
        self.setUserSetting(withKey: "read_status_privacy", toValue: enabled, forAccount: account) { error in
            completionBlock(error)
        }
    }

    @nonobjc
    public func setTypingPrivacySettingEnabled(_ enabled: Bool, forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?) -> Void) {
        self.setUserSetting(withKey: "typing_privacy", toValue: enabled, forAccount: account) { error in
            completionBlock(error)
        }
    }

    // MARK: - Push Notifications

    @nonobjc
    public func registerDevice(forAccount account: TalkAccount, withPublicKey publicKey: Data) async throws -> PushDeviceRegistration {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let devicePublicKey = String(data: publicKey, encoding: .utf8)
        else { throw ApiControllerError.preconditionError }

        let urlString = "\(account.server)/ocs/v2.php/apps/notifications/api/v2/push"
        let parameters = [
            "pushTokenHash": NCKeyChainController.sharedInstance().pushTokenSHA512(),
            "devicePublicKey": devicePublicKey,
            "proxyServer": pushNotificationServer
        ]

        let ocsResponse = try await apiSessionManager.postOcs(urlString, account: account, parameters: parameters)

        guard let registration = PushDeviceRegistration(dataDict: ocsResponse.dataDict)
        else { throw ApiControllerError.unexpectedOcsResponse }

        return registration
    }

    @nonobjc
    public func unregisterDevice(forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else {
            completionBlock(OcsError.genericError())
            return
        }

        let urlString = "\(account.server)/ocs/v2.php/apps/notifications/api/v2/push"

        apiSessionManager.deleteOcs(urlString, account: account) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    @nonobjc
    public func registerDevice(_ registration: PushDeviceRegistration, atPushProxyWithPushToken pushToken: String) async throws {
        let urlString = "\(pushNotificationServer)/devices"
        let parameters = [
            "pushToken": pushToken,
            "deviceIdentifier": registration.deviceIdentifier,
            "deviceIdentifierSignature": registration.signature,
            "userPublicKey": registration.userPublicKey
        ]

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            NCPushProxySessionManager.shared.post(urlString, parameters: parameters) { _, _ in
                continuation.resume()
            } failure: { _, error in
                continuation.resume(throwing: error)
            }
        }
    }

    @nonobjc
    public func unregisterDevice(_ registration: PushDeviceRegistration, fromPushProxyWithCompletionBlock completionBlock: @escaping (_ error: Error?) -> Void) {
        let urlString = "\(pushNotificationServer)/devices"
        let parameters = [
            "deviceIdentifier": registration.deviceIdentifier,
            "deviceIdentifierSignature": registration.signature,
            "userPublicKey": registration.userPublicKey
        ]

        NCPushProxySessionManager.shared.delete(urlString, parameters: parameters) { _, _ in
            completionBlock(nil)
        } failure: { _, error in
            completionBlock(error)
        }
    }

    // MARK: - Remote wipe

    public func checkWipeStatus(forAccount account: TalkAccount, completionBlock: @escaping (_ wipe: Bool, _ error: Error?) -> Void) {
        guard let token = NCKeyChainController.sharedInstance().token(forAccountId: account.accountId)
        else {
            completionBlock(false, NSError(domain: NSCocoaErrorDomain, code: 0))
            return
        }

        let urlString = "\(account.server)/index.php/core/wipe/check"

        defaultAPISessionManager.postOcs(urlString, account: account, parameters: ["token": token]) { ocsResponse, ocsError in
            completionBlock(ocsResponse?.responseDict?["wipe"] != nil, ocsError?.underlyingError)
        }
    }

    public func confirmWipe(forAccount account: TalkAccount, completionBlock: ((_ error: Error?) -> Void)?) {
        guard let token = NCKeyChainController.sharedInstance().token(forAccountId: account.accountId)
        else {
            completionBlock?(NSError(domain: NSCocoaErrorDomain, code: 0))
            return
        }

        let urlString = "\(account.server)/index.php/core/wipe/success"

        defaultAPISessionManager.postOcs(urlString, account: account, parameters: ["token": token]) { _, ocsError in
            completionBlock?(ocsError?.underlyingError)
        }
    }

    // MARK: - AppStore info

    public func getAppStoreAppId(withCompletionBlock completionBlock: @escaping (_ appId: String?, _ error: Error?) -> Void) {
        let urlString = "http://itunes.apple.com/lookup?bundleId=\(bundleIdentifier)"

        defaultAPISessionManager.get(urlString, parameters: nil, success: { _, responseObject in
            if let responseDict = responseObject as? [String: Any], let results = responseDict["results"] as? [[String: Any]], let firstResult = results.first {
                if let trackId = firstResult["trackId"] as? Int {
                    completionBlock(String(trackId), nil)
                    return
                }
            }

            completionBlock(nil, NSError(domain: NSCocoaErrorDomain, code: 0))
        }, failure: { _, error in
            completionBlock(nil, error)
        })
    }

    // MARK: - Chat controller

    @discardableResult
    // swiftlint:disable:next function_parameter_count
    public func receiveChatMessages(ofRoom token: String,
                                    fromLastMessageId messageId: Int,
                                    inThread threadId: Int,
                                    history: Bool,
                                    includeLastMessage: Bool,
                                    timeout: Bool,
                                    limit: Int,
                                    lastCommonReadMessage: Int,
                                    setReadMarker: Bool,
                                    markNotificationsAsRead: Bool,
                                    updateStatus: Bool = true,
                                    prefetch: Bool = false,
                                    forAccount account: TalkAccount,
                                    completionBlock: @escaping (_ messages: [[String: Any]]?, _ lastKnownMessage: Int, _ lastCommonReadMessage: Int, _ error: OcsError?, _ statusCode: Int) -> Void) -> URLSessionDataTask? {

        guard let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return nil }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)", withAPIType: .chat, forAccount: account)

        var limitParameter = limit

        if limitParameter <= 0 {
            // Ensure we don't try to request an invalid number of messages (although there's a limit server side)
            limitParameter = kReceivedChatMessagesLimit
        }

        var parameters: [String: Any] = [
            "lookIntoFuture": history ? 0 : 1,
            "limit": min(kReceivedChatMessagesLimit, limitParameter),
            "timeout": timeout ? 30 : 0,
            "lastKnownMessageId": max(0, messageId),
            "lastCommonReadId": max(0, lastCommonReadMessage),
            "setReadMarker": setReadMarker ? 1 : 0,
            "includeLastKnown": includeLastMessage ? 1 : 0,
            "markNotificationsAsRead": markNotificationsAsRead ? 1 : 0,
            "noStatusUpdate": updateStatus ? 0 : 1,
            "threadId": threadId
        ]

        // Ignored by the server, only lets background fetches be told apart in access logs
        if prefetch {
            parameters["prefetch"] = 1
        }

        let apiSessionManager: NCAPISessionManager?

        if timeout {
            apiSessionManager = self.getLongPollingAPISessionManager(forAccountId: account.accountId)
        } else {
            apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        }

        guard let apiSessionManager else { return nil }

        return apiSessionManager.getOcs(urlString, account: account, parameters: parameters) { ocsResponse, ocsError in
            if let ocsResponse, let messageDict = ocsResponse.dataArrayDict {
                // TODO: Directly return NCChatMessage objects
                // let messages = messageDict.compactMap( { NCChatMessage(dictionary: $0, andAccountId: account.accountId) })

                let headerLastKnownMessage = Int(ocsResponse.value(forHTTPHeaderField: "x-chat-last-given")) ?? -1
                let headerLastCommonRead = Int(ocsResponse.value(forHTTPHeaderField: "x-chat-last-common-read")) ?? -1

                completionBlock(messageDict, headerLastKnownMessage, headerLastCommonRead, ocsError, ocsResponse.responseStatusCode)
            } else {
                completionBlock(nil, -1, -1, ocsError, ocsError?.responseStatusCode ?? 0)
            }
        }
    }

    @discardableResult
    // swiftlint:disable:next function_parameter_count
    public func sendChatMessage(_ message: String,
                                toRoom token: String,
                                threadTitle: String?,
                                replyTo: Int,
                                replyToToken: String? = nil,
                                referenceId: String?,
                                silently: Bool,
                                forAccount account: TalkAccount,
                                completionBlock: @escaping (_ error: OcsError?) -> Void) -> URLSessionDataTask? {

        guard let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return nil }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)", withAPIType: .chat, forAccount: account)

        var parameters: [String: Any] = [
            "message": message
        ]

        if replyTo > -1 {
            parameters["replyTo"] = replyTo
        }

        // When set, the parent message lives in another (group) conversation, i.e. this is a private reply
        if let replyToToken, !replyToToken.isEmpty {
            parameters["replyToToken"] = replyToToken
        }

        if let referenceId {
            parameters["referenceId"] = referenceId
        }

        if silently {
            parameters["silent"] = silently
        }

        if let threadTitle {
            parameters["threadTitle"] = threadTitle
        }

        return apiSessionManager.postOcs(urlString, account: account, parameters: parameters) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    @nonobjc
    @discardableResult
    public func deleteChatMessage(inRoom token: String, withMessageId messageId: Int, forAccount account: TalkAccount, completionBlock: @escaping (_ message: [String: Any]?, _ error: OcsError?, _ statusCode: Int) -> Void) -> URLSessionDataTask? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return nil }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/\(messageId)", withAPIType: .chat, forAccount: account)

        return apiSessionManager.deleteOcs(urlString, account: account) { ocsResponse, ocsError in
            completionBlock(ocsResponse?.dataDict, ocsError, ocsResponse?.responseStatusCode ?? ocsError?.responseStatusCode ?? 0)
        }
    }

    @nonobjc
    @discardableResult
    public func editChatMessage(inRoom token: String, withMessageId messageId: Int, withMessage message: String, forAccount account: TalkAccount, completionBlock: @escaping (_ message: [String: Any]?, _ error: OcsError?, _ statusCode: Int) -> Void) -> URLSessionDataTask? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return nil }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/\(messageId)", withAPIType: .chat, forAccount: account)

        return apiSessionManager.putOcs(urlString, account: account, parameters: ["message": message]) { ocsResponse, ocsError in
            completionBlock(ocsResponse?.dataDict, ocsError, ocsResponse?.responseStatusCode ?? ocsError?.responseStatusCode ?? 0)
        }
    }

    @nonobjc
    @discardableResult
    public func clearChatHistory(inRoom token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ message: [String: Any]?, _ error: OcsError?) -> Void) -> URLSessionDataTask? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return nil }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)", withAPIType: .chat, forAccount: account)

        return apiSessionManager.deleteOcs(urlString, account: account) { ocsResponse, ocsError in
            completionBlock(ocsResponse?.dataDict, ocsError)
        }
    }

    @nonobjc
    @discardableResult
    public func shareRichObject(_ richObject: [AnyHashable: Any], inRoom token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?) -> Void) -> URLSessionDataTask? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return nil }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/share", withAPIType: .chat, forAccount: account)

        return apiSessionManager.postOcs(urlString, account: account, parameters: richObject) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    @discardableResult
    public func setChatReadMarker(_ lastReadMessage: Int, inRoom token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?) -> Void) -> URLSessionDataTask? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return nil }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/read", withAPIType: .chat, forAccount: account)

        return apiSessionManager.postOcs(urlString, account: account, parameters: ["lastReadMessage": lastReadMessage]) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    @discardableResult
    public func markChatAsUnread(inRoom token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?) -> Void) -> URLSessionDataTask? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return nil }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/read", withAPIType: .chat, forAccount: account)

        return apiSessionManager.deleteOcs(urlString, account: account) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    @nonobjc
    @discardableResult
    public func getSharedItemsOverview(inRoom token: String, withLimit limit: Int, forAccount account: TalkAccount, completionBlock: @escaping (_ sharedItemsOverview: [String: [NCChatMessage]]?, _ error: OcsError?) -> Void) -> URLSessionDataTask? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return nil }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/share/overview", withAPIType: .chat, forAccount: account)
        var parameters: [String: Any] = [:]

        if limit > -1 {
            parameters["limit"] = limit
        }

        return apiSessionManager.getOcs(urlString, account: account, parameters: parameters) { ocsResponse, ocsError in
            if let dataDict = ocsResponse?.dataDict as? [String: [[String: Any]]] {
                // e.g. ["location": [message1, message2, ...], "audio": ...]
                var result: [String: [NCChatMessage]] = [:]

                for (key, value) in dataDict {
                    result[key] = value.compactMap({ NCChatMessage(dictionary: $0, andAccountId: account.accountId) })
                }

                completionBlock(result, nil)
            } else {
                completionBlock(nil, ocsError)
            }
        }
    }

    @nonobjc
    @discardableResult
    // swiftlint:disable:next function_parameter_count
    public func getSharedItems(ofType type: String, fromLastMessageId messageId: Int, inRoom token: String, withLimit limit: Int, forAccount account: TalkAccount, completionBlock: @escaping (_ sharedItems: [NCChatMessage]?, _ lastKnownMessageId: Int, _ error: OcsError?) -> Void) -> URLSessionDataTask? {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return nil }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/share", withAPIType: .chat, forAccount: account)
        var parameters: [String: Any] = [
            "objectType": type
        ]

        if messageId > -1 {
            parameters["lastKnownMessageId"] = messageId
        }

        if limit > -1 {
            parameters["limit"] = limit
        }

        return apiSessionManager.getOcs(urlString, account: account, parameters: parameters) { ocsResponse, ocsError in
            if let dataDict = ocsResponse?.dataDict as? [String: [String: Any]] {
                let headerLastKnownMessage = Int(ocsResponse?.value(forHTTPHeaderField: "x-chat-last-given")) ?? -1
                completionBlock(dataDict.compactMap({ NCChatMessage(dictionary: $0.value, andAccountId: account.accountId) }), headerLastKnownMessage, nil)
            } else {
                completionBlock(nil, -1, ocsError)
            }
        }
    }

    public func getMessageContext(inRoom token: String, forMessageId messageId: Int, inThread threadId: Int, withLimit limit: Int = 50, forAccount account: TalkAccount, completionBlock: @escaping (_ messages: [NCChatMessage]?, _ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/\(messageId)/context", withAPIType: .chat, forAccount: account)

        var parameters: [String: Any] = [
            "limit": limit
        ]

        if threadId > 0 {
            parameters["threadId"] = threadId
        }

        apiSessionManager.getOcs(urlString, account: account, parameters: parameters) { ocs, ocsError in
            if let dataArrayDict = ocs?.dataArrayDict {
                completionBlock(dataArrayDict.map({ NCChatMessage(dictionary: $0, andAccountId: account.accountId) }), nil)
            } else {
                completionBlock(nil, ocsError)
            }
        }
    }

    // MARK: - Polls controller

    @nonobjc
    // swiftlint:disable:next function_parameter_count
    public func createPoll(withQuestion question: String,
                           withOptions options: [String],
                           withResultMode resultMode: NCPollResultMode,
                           withMaxVotes maxVotes: Int,
                           asDraft draft: Bool,
                           inRoom token: String,
                           forAccount account: TalkAccount,
                           completionBlock: @escaping (_ poll: NCPoll?, _ error: OcsError?) -> Void) {

        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forEndpoint: "poll/\(encodedToken)", withAPIType: .polls, forAccount: account)

        let parameters: [String: Any] = [
            "question": question,
            "options": options,
            "resultMode": resultMode.rawValue,
            "draft": draft,
            "maxVotes": maxVotes
        ]

        apiSessionManager.postOcs(urlString, account: account, parameters: parameters) { ocsResponse, ocsError in
            completionBlock(NCPoll(dict: ocsResponse?.dataDict), ocsError)
        }
    }

    @nonobjc
    public func getPoll(withId pollId: Int, inRoom token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ poll: NCPoll?, _ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forEndpoint: "poll/\(encodedToken)/\(pollId)", withAPIType: .polls, forAccount: account)

        apiSessionManager.getOcs(urlString, account: account) { ocsResponse, ocsError in
            completionBlock(NCPoll(dict: ocsResponse?.dataDict), ocsError)
        }
    }

    @nonobjc
    // swiftlint:disable:next function_parameter_count
    public func editPollDraft(withId draftId: Int,
                              withQuestion question: String,
                              withOptions options: [String],
                              withResultMode resultMode: NCPollResultMode,
                              withMaxVotes maxVotes: Int,
                              inRoom token: String,
                              forAccount account: TalkAccount,
                              completionBlock: @escaping (_ poll: NCPoll?, _ error: OcsError?) -> Void) {

        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forEndpoint: "poll/\(encodedToken)/draft/\(draftId)", withAPIType: .polls, forAccount: account)

        let parameters: [String: Any] = [
            "question": question,
            "options": options,
            "resultMode": resultMode.rawValue,
            "maxVotes": maxVotes
        ]

        apiSessionManager.postOcs(urlString, account: account, parameters: parameters) { ocsResponse, ocsError in
            completionBlock(NCPoll(dict: ocsResponse?.dataDict), ocsError)
        }
    }

    @nonobjc
    public func getPollDrafts(inRoom token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ polls: [NCPoll]?, _ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forEndpoint: "poll/\(encodedToken)/drafts", withAPIType: .polls, forAccount: account)

        apiSessionManager.getOcs(urlString, account: account) { ocsResponse, ocsError in
            let drafts = ocsResponse?.dataArrayDict?.compactMap({ NCPoll(dict: $0) })
            completionBlock(drafts, ocsError)
        }
    }

    @nonobjc
    public func voteOnPoll(withId pollId: Int, inRoom token: String, withOptions options: [Int], forAccount account: TalkAccount, completionBlock: @escaping (_ poll: NCPoll?, _ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forEndpoint: "poll/\(encodedToken)/\(pollId)", withAPIType: .polls, forAccount: account)

        apiSessionManager.postOcs(urlString, account: account, parameters: ["optionIds": options]) { ocsResponse, ocsError in
            completionBlock(NCPoll(dict: ocsResponse?.dataDict), ocsError)
        }
    }

    @nonobjc
    public func closePoll(withId pollId: Int, inRoom token: String, forAccount account: TalkAccount, completionBlock: @escaping (_ poll: NCPoll?, _ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = self.getRequestURL(forEndpoint: "poll/\(encodedToken)/\(pollId)", withAPIType: .polls, forAccount: account)

        apiSessionManager.deleteOcs(urlString, account: account) { ocsResponse, ocsError in
            completionBlock(NCPoll(dict: ocsResponse?.dataDict), ocsError)
        }
    }

    // MARK: Dav client

    internal func serverFilePath(forFileName fileName: String, forAccount account: TalkAccount) -> String? {
        guard let serverCapabilities = NCDatabaseManager.sharedInstance().serverCapabilities(forAccountId: account.accountId)
        else { return nil }

        return "\(serverCapabilities.attachmentsFolder)/\(fileName)"
    }

    internal func serverFileURL(forfilePath filePath: String, forAccount account: TalkAccount) -> String? {
        return "\(account.server)\(self.filesPath(forAccount: account))\(filePath)"
    }

    internal func attachmentFolderServerURL(forAccount account: TalkAccount) -> String? {
        guard let serverCapabilities = NCDatabaseManager.sharedInstance().serverCapabilities(forAccountId: account.accountId)
        else { return nil }

        return "\(account.server)\(self.filesPath(forAccount: account))\(serverCapabilities.attachmentsFolder)"
    }

    internal func alternativeName(forFileName fileName: String, isOriginal: Bool) -> String {
        // TODO: Move to swift foundation methods

        let fileExtension = (fileName as NSString).pathExtension
        let nameWithoutExtension = (fileName as NSString).deletingPathExtension
        var alternativeName = nameWithoutExtension
        var newSuffix = " (1)"

        if !isOriginal {
            // Check if the name ends with ` (n)`
            // swiftlint:disable:next force_try
            let regex = try! NSRegularExpression(pattern: " \\((\\d+)\\)$", options: .caseInsensitive)
            if let match = regex.firstMatch(in: nameWithoutExtension, range: .init(location: 0, length: nameWithoutExtension.count)),
                let fullSuffixRange = Range(match.range(at: 0), in: nameWithoutExtension),
                let numberSuffixRange = Range(match.range(at: 1), in: nameWithoutExtension) {

                let suffixNumber = Int(nameWithoutExtension[numberSuffixRange]) ?? 1
                newSuffix = " (\(suffixNumber + 1))"
                alternativeName = nameWithoutExtension.replacingCharacters(in: fullSuffixRange, with: "")
            }
        }

        alternativeName = "\(alternativeName)\(newSuffix)"

        if !fileExtension.isEmpty {
            alternativeName = "\(alternativeName).\(fileExtension)"
        }

        return alternativeName
    }

    public func readFolder(forAccount account: TalkAccount, atPath path: String?, withDepth depth: String, completionBlock: @escaping (_ items: [NKFile]?, _ error: Error?) -> Void) {
        self.setupNCCommunication(forAccount: account)

        let serverUrlString = "\(account.server)\(self.filesPath(forAccount: account))/\(path ?? "")"

        // We don't need all properties, so we limit the request to the needed ones to reduce size and processing time
        let body = """
<?xml version=\"1.0\" encoding=\"UTF-8\"?>\
        <d:propfind xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\" xmlns:nc=\"http://nextcloud.org/ns\">\
            <d:prop>\
                <d:getlastmodified />\
                <d:getcontenttype />\
                <d:resourcetype />\
                <fileid xmlns=\"http://owncloud.org/ns\"/>\
                <is-encrypted xmlns=\"http://nextcloud.org/ns\"/>\
                <has-preview xmlns=\"http://nextcloud.org/ns\"/>\
            </d:prop>\
        </d:propfind>
"""

        let options = NKRequestOptions(timeout: TimeInterval(60), queue: .main)
        NextcloudKit.shared.readFileOrFolder(serverUrlFileName: serverUrlString, depth: depth, showHiddenFiles: false, includeHiddenFiles: [], requestBody: body.data(using: .utf8), options: options) { _, files, _, error in
            if error.errorCode == 0 {
                completionBlock(files, nil)
            } else {
                completionBlock(nil, NSError(domain: NSURLErrorDomain, code: error.errorCode))
            }
        }
    }

    /// Permissions of a share created through the files sharing API.
    public struct SharePermissions: OptionSet {
        public let rawValue: Int

        public init(rawValue: Int) {
            self.rawValue = rawValue
        }

        public static let read = SharePermissions(rawValue: 1)
        public static let update = SharePermissions(rawValue: 2)
        public static let create = SharePermissions(rawValue: 4)
        public static let delete = SharePermissions(rawValue: 8)
        public static let share = SharePermissions(rawValue: 16)

        public static let all: SharePermissions = [.read, .update, .create, .delete, .share]
    }

    /// - Parameter permissions: Without them the server applies its default share permissions.
    // swiftlint:disable:next function_parameter_count
    public func shareFileOrFolder(forAccount account: TalkAccount, atPath path: String, toRoom token: String, withTalkMetaData talkMetaData: [String: Any]?, withReferenceId referenceId: String?, permissions: SharePermissions? = nil, completionBlock: @escaping (_ error: Error?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else {
            completionBlock(ApiControllerError.preconditionError)
            return
        }

        let urlString = "\(account.server)/ocs/v2.php/apps/files_sharing/api/v1/shares"

        var parameters: [String: Any] = [
            "path": path,
            "shareType": 10,
            "shareWith": token
        ]

        if let referenceId {
            parameters["referenceId"] = referenceId
        }

        if let permissions {
            parameters["permissions"] = permissions.rawValue
        }

        if let talkMetaData, let jsonData = try? JSONSerialization.data(withJSONObject: talkMetaData), let jsonString = String(data: jsonData, encoding: .utf8) {
            parameters["talkMetaData"] = jsonString
        }

        apiSessionManager.postOcs(urlString, account: account, parameters: parameters) { _, ocsError in
            if let ocsError {
                // Do not return error when re-sharing a file or folder.
                if ocsError.responseStatusCode != 403 {
                    completionBlock(ocsError)
                    return
                }
            }

            completionBlock(nil)
        }
    }

    func uniqueNameForFileUpload(withName fileName: String, isOriginalName: Bool, forAccount account: TalkAccount, completionBlock: @escaping (_ fileServerURL: String?, _ fileServerPath: String?, _ errorCode: Int, _ errorDescription: String?) -> Void) {
        self.setupNCCommunication(forAccount: account)

        guard let fileServerPath = self.serverFilePath(forFileName: fileName, forAccount: account),
              let fileServerURL = self.serverFileURL(forfilePath: fileServerPath, forAccount: account)
        else {
            completionBlock(nil, nil, 0, nil)
            return
        }

        let options = NKRequestOptions(timeout: TimeInterval(60), queue: .main)
        NextcloudKit.shared.readFileOrFolder(serverUrlFileName: fileServerURL, depth: "0", showHiddenFiles: true, includeHiddenFiles: [], requestBody: nil, options: options) { _, files, _, error in
            if error.errorCode == 0, files.count == 1 {
                // File already exists
                let alternativeName = self.alternativeName(forFileName: fileName, isOriginal: isOriginalName)
                self.uniqueNameForFileUpload(withName: alternativeName, isOriginalName: false, forAccount: account, completionBlock: completionBlock)
            } else if error.errorCode == 404 {
                // File does not exist
                completionBlock(fileServerURL, fileServerPath, 0, nil)
            } else {
                print("Error checking file name: \(error.errorDescription)")
                completionBlock(nil, nil, error.errorCode, error.errorDescription)
            }
        }
    }

    func checkOrCreateAttachmentFolder(forAccount account: TalkAccount, completionBlock: @escaping (_ created: Bool, _ statusCode: Int) -> Void) {
        self.setupNCCommunication(forAccount: account)

        guard let attachmentFolderServerURL = self.attachmentFolderServerURL(forAccount: account)
        else {
            completionBlock(false, 0)
            return
        }

        let options = NKRequestOptions(timeout: TimeInterval(60), queue: .main)
        NextcloudKit.shared.readFileOrFolder(serverUrlFileName: attachmentFolderServerURL, depth: "0", showHiddenFiles: true, includeHiddenFiles: [], requestBody: nil, options: options) { _, _, _, error in
            if error.errorCode == 404 {
                // Attachment folder does not exist
                NextcloudKit.shared.createFolder(serverUrlFileName: attachmentFolderServerURL, options: options) { _, _, _, error in
                    completionBlock(error.errorCode == 0, error.errorCode)
                }
            } else {
                print("Error checking attachment folder: \(error.errorDescription)")
                completionBlock(false, error.errorCode)
            }
        }
    }

    // MARK: - Conversation attachment folder

    public func probeConversationAttachmentFolder(inRoom token: String,
                                                  withFileNames fileNames: [String],
                                                  allowUpdate: Bool = false,
                                                  forAccount account: TalkAccount,
                                                  completionBlock: @escaping (_ folder: String?, _ renames: [[String: String]]?, _ error: Error?) -> Void) {

        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else {
            completionBlock(nil, nil, ApiControllerError.preconditionError)
            return
        }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/attachment/folder", withAPIType: .chat, forAccount: account)
        let parameters: [String: Any] = [
            "fileNames": fileNames,
            "allowUpdate": allowUpdate
        ]

        apiSessionManager.postOcs(urlString, account: account, parameters: parameters) { ocsResponse, ocsError in
            // The OcsError itself is passed on, callers need its status code to detect a 501
            guard let dataDict = ocsResponse?.dataDict else {
                completionBlock(nil, nil, ocsError)
                return
            }

            let folder = dataDict["folder"] as? String
            let renames = dataDict["renames"] as? [[String: String]]
            completionBlock(folder, renames, ocsError)
        }
    }

    // swiftlint:disable:next function_parameter_count
    public func postConversationAttachment(inRoom token: String,
                                           filePath: String,
                                           fileName: String,
                                           referenceId: String?,
                                           talkMetaData: [String: Any]?,
                                           allowUpdate: Bool = false,
                                           forAccount account: TalkAccount,
                                           completionBlock: @escaping (_ error: Error?) -> Void) {

        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else {
            completionBlock(ApiControllerError.preconditionError)
            return
        }

        let urlString = self.getRequestURL(forEndpoint: "chat/\(encodedToken)/attachment", withAPIType: .chat, forAccount: account)

        var parameters: [String: Any] = [
            "filePath": filePath,
            "fileName": fileName,
            "allowUpdate": allowUpdate
        ]

        // Required by API: missing referenceId results in a 400 response
        parameters["referenceId"] = referenceId ?? "temp-\(Date().timeIntervalSince1970 * 1000)"

        if let talkMetaData,
           let jsonData = try? JSONSerialization.data(withJSONObject: talkMetaData),
           let jsonString = String(data: jsonData, encoding: .utf8) {
            parameters["talkMetaData"] = jsonString
        }

        apiSessionManager.postOcs(urlString, account: account, parameters: parameters) { _, ocsError in
            completionBlock(ocsError?.underlyingError)
        }
    }

    // MARK: - Async/Await wrapper for file uploads

    @MainActor
    // swiftlint:disable:next function_parameter_count
    public func shareFileOrFolder(forAccount account: TalkAccount, atPath path: String, toRoom token: String, withTalkMetaData talkMetaData: [String: Any]?, withReferenceId referenceId: String?, permissions: SharePermissions? = nil) async throws {
        return try await withCheckedThrowingContinuation { continuation in
            shareFileOrFolder(forAccount: account, atPath: path, toRoom: token, withTalkMetaData: talkMetaData, withReferenceId: referenceId, permissions: permissions) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    @MainActor
    func uniqueNameForFileUpload(withName fileName: String, isOriginalName: Bool, forAccount account: TalkAccount) async throws -> (fileServerURL: String, fileServerPath: String) {
        return try await withCheckedThrowingContinuation { continuation in
            uniqueNameForFileUpload(withName: fileName, isOriginalName: isOriginalName, forAccount: account) { fileServerURL, fileServerPath, errorCode, errorDescription in
                guard let fileServerURL, let fileServerPath else {
                    let userInfo = [NSLocalizedDescriptionKey: errorDescription ?? "Could not find a unique name for the file to upload"]
                    continuation.resume(throwing: NSError(domain: NSURLErrorDomain, code: errorCode, userInfo: userInfo))
                    return
                }

                continuation.resume(returning: (fileServerURL, fileServerPath))
            }
        }
    }

    /// Creates the attachment folder when it is missing. Returns whether it had to be created.
    @MainActor
    func checkOrCreateAttachmentFolder(forAccount account: TalkAccount) async -> Bool {
        return await withCheckedContinuation { continuation in
            checkOrCreateAttachmentFolder(forAccount: account) { created, _ in
                continuation.resume(returning: created)
            }
        }
    }

    @MainActor
    public func probeConversationAttachmentFolder(inRoom token: String, withFileNames fileNames: [String], allowUpdate: Bool = false, forAccount account: TalkAccount) async throws -> (folder: String, renames: [[String: String]]) {
        return try await withCheckedThrowingContinuation { continuation in
            probeConversationAttachmentFolder(inRoom: token, withFileNames: fileNames, allowUpdate: allowUpdate, forAccount: account) { folder, renames, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let folder {
                    continuation.resume(returning: (folder, renames ?? []))
                } else {
                    continuation.resume(throwing: ApiControllerError.unexpectedOcsResponse)
                }
            }
        }
    }

    @MainActor
    // swiftlint:disable:next function_parameter_count
    public func postConversationAttachment(inRoom token: String, filePath: String, fileName: String, referenceId: String?, talkMetaData: [String: Any]?, allowUpdate: Bool = false, forAccount account: TalkAccount) async throws {
        return try await withCheckedThrowingContinuation { continuation in
            postConversationAttachment(inRoom: token, filePath: filePath, fileName: fileName, referenceId: referenceId, talkMetaData: talkMetaData, allowUpdate: allowUpdate, forAccount: account) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    // MARK: - User actions

    @nonobjc
    public func getUserActions(forUser userId: String, forAccount account: TalkAccount, completionBlock: @escaping (_ actions: [String: Any]?, _ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedUserId = userId.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = "\(account.server)/ocs/v2.php/hovercard/v1/\(encodedUserId)"

        apiSessionManager.getOcs(urlString, account: account, parameters: ["format": "json"]) { ocsResponse, ocsError in
            completionBlock(ocsResponse?.dataDict, ocsError)
        }
    }

    // MARK: - User profile

    public func getUserProfile(forAccount account: TalkAccount, completionBlock: @escaping (_ userProfile: [String: Any]?, _ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return }

        let urlString = "\(account.server)/ocs/v2.php/cloud/user"

        apiSessionManager.getOcs(urlString, account: account, parameters: ["format": "json"]) { ocsResponse, ocsError in
            completionBlock(ocsResponse?.dataDict, ocsError)
        }
    }

    @nonobjc
    public func getUserProfileEditableFields(forAccount account: TalkAccount, completionBlock: @escaping (_ userProfileEditableFields: [String]?, _ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return }

        let urlString = "\(account.server)/ocs/v2.php/cloud/user/fields"

        apiSessionManager.getOcs(urlString, account: account, parameters: ["format": "json"]) { ocsResponse, ocsError in
            completionBlock(ocsResponse?.ocsDict?["data"] as? [String], ocsError)
        }
    }

    @nonobjc
    public func setUserProfileField(_ field: String, withValue value: String, forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedUserId = account.userId.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        else { return }

        let urlString = "\(account.server)/ocs/v2.php/cloud/users/\(encodedUserId)"
        let parameters = [
            "format": "json",
            "key": field,
            "value": value
        ]

        // Ignore status code for now https://github.com/nextcloud/server/pull/26679
        apiSessionManager.putOcs(urlString, account: account, parameters: parameters, checkResponseStatusCode: false) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    @nonobjc
    public func setUserProfileImage(_ image: UIImage, forAccount account: TalkAccount, completionBlock: @escaping (_ error: Error?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let imageData = image.jpegData(compressionQuality: 0.7)
        else { return }

        let urlString = "\(account.server)/ocs/v2.php/apps/spreed/temp-user-avatar"

        apiSessionManager.post(urlString) { formData in
            formData.appendPart(withFileData: imageData, name: "files[]", fileName: "avatar.jpg", mimeType: "image/jpeg")
        } success: { _, _ in
            completionBlock(nil)
        } failure: { _, error in
            completionBlock(error)
        }
    }

    @nonobjc
    public func removeUserProfileImage(forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return }

        let urlString = "\(account.server)/ocs/v2.php/apps/spreed/temp-user-avatar"

        apiSessionManager.deleteOcs(urlString, account: account) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    internal func getProfileImagePath(forAccount account: TalkAccount, withStyle style: UIUserInterfaceStyle) -> String? {
        let fileManager = FileManager.default

        guard let documentsPath = fileManager.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier)?.path,
              let accountHost = URL(string: account.server)?.host()
        else { return nil }

        let fileName: String

        if style == .dark {
            fileName = "\(account.userId)-\(accountHost)-dark.png"
        } else {
            fileName = "\(account.userId)-\(accountHost).png"
        }

        return (documentsPath as NSString).appendingPathComponent(fileName)
    }

    public func saveProfileImage(forAccount account: TalkAccount) {
        self.getAndStoreProfileImage(forAccount: account, withStyle: .light)
    }

    public func getAndStoreProfileImage(forAccount account: TalkAccount, withStyle style: UIUserInterfaceStyle) {
        var operation: SDWebImageCombinedOperation?

        // When getting our own profile image, we need to ignore any cache to always get the latest version
        operation = self.getUserAvatar(forUser: account.userId, withStyle: style, ignoreCache: true, forAccount: account, completionBlock: { image, _ in
            guard let token = operation?.loaderOperation as? SDWebImageDownloadToken,
                  let response = token.response as? HTTPURLResponse,
                  let image
            else { return }

            var hasCustomAvatar = false

            RLMRealm.writeTransaction { _ in
                let query = NSPredicate(format: "accountId = %@", account.accountId)
                if let customHeader = response.value(forHTTPHeaderField: "X-NC-IsCustomAvatar"),
                   let managedAccount = TalkAccount.objects(with: query).firstObject() as? TalkAccount {

                    hasCustomAvatar = (customHeader == "1")
                    managedAccount.hasCustomAvatar = hasCustomAvatar
                }
            }

            if let pngData = image.pngData(), let filePath = self.getProfileImagePath(forAccount: account, withStyle: style) {
                try? (pngData as NSData).write(toFile: filePath)
            }

            if let serverCapabilities = NCDatabaseManager.sharedInstance().serverCapabilities(forAccountId: account.accountId) {
                // If supported, try to fetch the dark version of the avatar as well
                if style == .light, !hasCustomAvatar, serverCapabilities.versionMajor >= 25 {
                    self.getAndStoreProfileImage(forAccount: account, withStyle: .dark)
                }
            }

            NotificationCenter.default.post(name: .NCUserProfileImageUpdated, object: self)
        })
    }

    public func userProfileImage(forAccount account: TalkAccount, withStyle style: UIUserInterfaceStyle) -> UIImage? {
        guard let serverCapabilities = NCDatabaseManager.sharedInstance().serverCapabilities(forAccountId: account.accountId)
        else { return nil }

        if style == .dark, !account.hasCustomAvatar && serverCapabilities.versionMajor >= 25 {
            if let filePath = self.getProfileImagePath(forAccount: account, withStyle: .dark) {
                return UIImage(contentsOfFile: filePath)
            }
        } else {
            if let filePath = self.getProfileImagePath(forAccount: account, withStyle: .light) {
                return UIImage(contentsOfFile: filePath)
            }
        }

        return nil
    }

    public func removeProfileImage(forAccount account: TalkAccount) {
        let fileManager = FileManager.default

        if let filePathLight = self.getProfileImagePath(forAccount: account, withStyle: .light) {
            try? fileManager.removeItem(atPath: filePathLight)
        }

        if let filePathDark = self.getProfileImagePath(forAccount: account, withStyle: .dark) {
            try? fileManager.removeItem(atPath: filePathDark)
        }
    }

    // MARK: - User avatar

    @nonobjc
    public func getUserAvatar(forUser userId: String, withStyle style: UIUserInterfaceStyle, forAccount account: TalkAccount, completionBlock: @escaping (_ image: UIImage?, _ error: Error?) -> Void) -> SDWebImageCombinedOperation? {
        return self.getUserAvatar(forUser: userId, withStyle: style, ignoreCache: false, forAccount: account, completionBlock: completionBlock)
    }

    @nonobjc
    public func getUserAvatar(forUser userId: String, withStyle style: UIUserInterfaceStyle, ignoreCache: Bool, forAccount account: TalkAccount, completionBlock: @escaping (_ image: UIImage?, _ error: Error?) -> Void) -> SDWebImageCombinedOperation? {
        guard let encodedUserId = userId.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed),
              let requestModifier = self.getRequestModifier(forAccount: account)
        else { return nil }

        // Since https://github.com/nextcloud/server/pull/31010 we can only request avatars in 64px or 512px
        // As we never request lower than 96px, we always get 512px anyway
        let avatarSize = 512

        var urlString = "\(account.server)/index.php/avatar/\(encodedUserId)/\(avatarSize)"

        let serverCapabilities = NCDatabaseManager.sharedInstance().serverCapabilities(forAccountId: account.accountId)
        if style == .dark, let serverCapabilities, serverCapabilities.versionMajor >= 25 {
            urlString = "\(urlString)/dark"
        }

        guard let url = URL(string: urlString) else { return nil }

        var options: SDWebImageOptions

        if ignoreCache {
            // In case we want to ignore our local caches, we can't provide SDWebImageRefreshCached, as this will
            // always use NSURLCache and could still return a cached value here
            options = [.retryFailed, .fromLoaderOnly]
        } else {
            // We want to refresh our cache when the NSURLCache determines that the resource is not fresh anymore
            // see: https://github.com/SDWebImage/SDWebImage/wiki/Common-Problems#handle-image-refresh
            // Could be removed when all conversations have a avatarVersion, see https://github.com/nextcloud/spreed/issues/9320
            options = [.retryFailed, .refreshCached, .queryDiskDataSync]
        }

        let context: [SDWebImageContextOption: Any] = [
            .downloadRequestModifier: requestModifier,
            .imageCache: Self.avatarImageCache
        ]

        return SDWebImageManager.shared.loadImage(with: url, options: options, context: context, progress: nil) { image, _, error, _, _, _ in
            if let error {
                // When the request was cancelled before completing, we expect no completion handler to be called
                if (error as NSError).code != SDWebImageError.cancelled.rawValue {
                    completionBlock(nil, error)
                }
            } else if let image {
                completionBlock(image, nil)
            }
        }
    }

    @nonobjc
    public func getFederatedUserAvatar(forUser userId: String, inRoom token: String?, withStyle style: UIUserInterfaceStyle, forAccount account: TalkAccount, completionBlock: @escaping (_ image: UIImage?, _ error: Error?) -> Void) -> SDWebImageCombinedOperation? {
        guard let encodedUserId = userId.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed),
              let requestModifier = self.getRequestModifier(forAccount: account)
        else { return nil }

        var encodedToken = "new"

        if let token, let tempEncodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) {
            encodedToken = tempEncodedToken
        }

        var endpoint = "proxy/\(encodedToken)/user-avatar/512"

        if style == .dark {
            endpoint = "\(endpoint)/dark"
        }

        endpoint = "\(endpoint)?cloudId=\(encodedUserId)"

        let urlString = self.getRequestURL(forEndpoint: endpoint, withAPIType: .avatar, forAccount: account)
        let url = URL(string: urlString)

        guard let url else { return nil }

        // See getAvatarForRoom for explanation
        let options: SDWebImageOptions = [.retryFailed, .refreshCached, .queryDiskDataSync]

        // Make sure we get at least a 120x120 image when retrieving an SVG with SVGKit
        let context: [SDWebImageContextOption: Any] = [
            .downloadRequestModifier: requestModifier,
            .imageCache: Self.avatarImageCache,
            .imageThumbnailPixelSize: CGSize(width: 120, height: 120)
        ]

        return SDWebImageManager.shared.loadImage(with: url, options: options, context: context, progress: nil) { image, _, error, _, _, _ in
            if let error {
                // When the request was cancelled before completing, we expect no completion handler to be called
                if (error as NSError).code != SDWebImageError.cancelled.rawValue {
                    completionBlock(nil, error)
                }
            } else if let image {
                completionBlock(image, nil)
            }
        }
    }

    // MARK: - Conversation avatars

    public func getAvatar(forRoom room: NCRoom, withStyle style: UIUserInterfaceStyle, completionBlock: @escaping (_ image: UIImage?, _ error: Error?) -> Void) -> SDWebImageCombinedOperation? {
        guard let encodedToken = room.token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed),
              let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: room.accountId),
              let requestModifier = self.getRequestModifier(forAccount: account)
        else { return nil }

        var endpoint = "room/\(encodedToken)/avatar"

        if style == .dark {
            endpoint = "\(endpoint)/dark"
        }

        // For non-one-to-one conversation we do have a valid avatarVersion which we can use to cache the avatar
        // For one-to-one conversations we rely on the caching that is specified by the server via cache-control header
        if room.type != .oneToOne {
            endpoint = "\(endpoint)?avatarVersion=\(room.avatarVersion ?? "")"
        }

        let urlString = self.getRequestURL(forEndpoint: endpoint, withAPIType: .avatar, forAccount: account)
        let url = URL(string: urlString)

        guard let url else { return nil }

        /*
         SDWebImageRetryFailed:         By default SDWebImage blacklists URLs that failed to load and does not try to
                                        load these URLs again, but we want to retry these.
                                        Also see https://github.com/SDWebImage/SDWebImage/wiki/Common-Problems#handle-image-refresh

         SDWebImageRefreshCached:       By default the cache-control header returned by the webserver is ignored and
                                        images are cached forever. With this parameter we let NSURLCache determine
                                        if a resource needs to be reloaded from the server again.
                                        Could be removed if this endpoint returns an avatar version for all calls.
                                        Also see https://github.com/nextcloud/spreed/issues/9320

         SDWebImageQueryDiskDataSync:   SDImage loads data from the disk cache on a separate (async) queue. This leads
                                        to 2 problems: 1. It can cause some flickering on a reload, 2. It causes UIImage methods
                                        being called to leak memory. This is noticeable in NSE with a tight memory constraint.
                                        SVG images rendered to UIImage with SVGKit will leak data and make NSE crash.
         */

        var options: SDWebImageOptions = [.retryFailed, .queryDiskDataSync]

        // Since we do not have a valid avatarVersion for one-to-one conversations, we need to rely on the
        // cache-control header by the server and therefore on NSURLCache
        // Note: There seems to be an issue with NSURLCache to correctly cache URLs that contain a query parameter
        // so it's currently only suiteable for one-to-ones that don't have a correct avatarVersion anyway
        if room.type == .oneToOne {
            options = [.retryFailed, .queryDiskDataSync, .refreshCached]
        }

        // Make sure we get at least a 120x120 image when retrieving an SVG with SVGKit
        let context: [SDWebImageContextOption: Any] = [
            .downloadRequestModifier: requestModifier,
            .imageCache: Self.avatarImageCache,
            .imageThumbnailPixelSize: CGSize(width: 120, height: 120)
        ]

        return SDWebImageManager.shared.loadImage(with: url, options: options, context: context, progress: nil) { image, _, error, _, _, _ in
            if let error {
                // When the request was cancelled before completing, we expect no completion handler to be called
                if (error as NSError).code != SDWebImageError.cancelled.rawValue {
                    completionBlock(nil, error)
                }
            } else if let image {
                completionBlock(image, nil)
            }
        }
    }

    @nonobjc
    public func setAvatar(forRoom token: String, withImage image: UIImage, forAccount account: TalkAccount, completionBlock: @escaping (_ error: Error?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId),
              let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed),
              let imageData = image.jpegData(compressionQuality: 0.7)
        else { return }

        let endpoint = "room/\(encodedToken)/avatar"
        let urlString = self.getRequestURL(forEndpoint: endpoint, withAPIType: .avatar, forAccount: account)

        apiSessionManager.post(urlString) { formData in
            formData.appendPart(withFileData: imageData, name: "file", fileName: "avatar.jpg", mimeType: "image/jpeg")
        } success: { _, _ in
            completionBlock(nil)
        } failure: { _, error in
            completionBlock(error)
        }
    }

    @nonobjc
    public func setEmojiAvatar(forRoom token: String, withEmoji emoji: String, withColor color: String, forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?) -> Void) {
        guard let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return }

        let endpoint = "room/\(encodedToken)/avatar/emoji"
        let urlString = self.getRequestURL(forEndpoint: endpoint, withAPIType: .avatar, forAccount: account)

        var parameters = [
            "emoji": emoji
        ]

        let rawColor = color.replacingOccurrences(of: "#", with: "")

        if !rawColor.isEmpty {
            parameters["color"] = rawColor
        }

        apiSessionManager.postOcs(urlString, account: account, parameters: parameters) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    @nonobjc
    public func removeAvatar(forRoom room: NCRoom, completionBlock: @escaping (_ error: OcsError?) -> Void) {
        guard let encodedToken = room.token.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed),
              let account = NCDatabaseManager.sharedInstance().talkAccount(forAccountId: room.accountId),
              let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else { return }

        let endpoint = "room/\(encodedToken)/avatar"
        let urlString = self.getRequestURL(forEndpoint: endpoint, withAPIType: .avatar, forAccount: account)

        apiSessionManager.deleteOcs(urlString, account: account) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    // MARK: - File previews

    @nonobjc
    @discardableResult
    public func getPreviewForFile(_ fileId: String, width: Int, height: Int, forAccount account: TalkAccount, completionBlock: @escaping (_ image: UIImage?, _ error: Error?) -> Void) -> SDWebImageCombinedOperation? {
        var urlString: String

        if width > 0 {
            urlString = "\(account.server)/index.php/core/preview?fileId=\(fileId)&x=\(width)&y=\(height)&forceIcon=1"
        } else {
            urlString = "\(account.server)/index.php/core/preview?fileId=\(fileId)&x=-1&y=\(height)&a=1&forceIcon=1"
        }

        let url = URL(string: urlString)
        guard let url,
              let requestModifier = self.getRequestModifier(forAccount: account)
        else { return nil }

        let options: SDWebImageOptions = [.retryFailed, .refreshCached]

        let context: [SDWebImageContextOption: Any] = [
            .downloadRequestModifier: requestModifier
        ]

        return SDWebImageManager.shared.loadImage(with: url, options: options, context: context, progress: nil) { image, _, error, _, _, _ in
            if let error {
                // When the request was cancelled before completing, we expect no completion handler to be called
                if (error as NSError).code != SDWebImageError.cancelled.rawValue {
                    completionBlock(nil, error)
                }
            } else if let image {
                completionBlock(image, nil)
            }
        }
    }

    // MARK: - User status

    public func getUserStatus(forAccount account: TalkAccount, completionBlock: @escaping (_ userStatus: NCUserStatus?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else {
            completionBlock(nil)
            return
        }

        let urlString = "\(account.server)/ocs/v2.php/apps/user_status/api/v1/user_status"

        apiSessionManager.getOcs(urlString, account: account) { ocsResponse, _ in
            completionBlock(NCUserStatus(dictionary: ocsResponse?.dataDict))
        }
    }

    @nonobjc
    public func setUserStatus(_ status: String, forAccount account: TalkAccount, completionBlock: @escaping (_ error: OcsError?) -> Void) {
        guard let apiSessionManager = self.getAPISessionManager(forAccountId: account.accountId)
        else {
            completionBlock(nil)
            return
        }

        let urlString = "\(account.server)/ocs/v2.php/apps/user_status/api/v1/user_status/status"

        apiSessionManager.putOcs(urlString, account: account, parameters: ["statusType": status]) { _, ocsError in
            completionBlock(ocsError)
        }
    }

    // MARK: - NKCommon Delegate

    public func authenticationChallenge(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        // The pinning check
        if NCCertificate.shared.checkTrustedChallenge(challenge) {
            completionHandler(.useCredential, URLCredential(trust: challenge.protectionSpace.serverTrust!))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

}
