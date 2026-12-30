//
// SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//

import WebRTC

@objcMembers
public class NCAudioController: NSObject, RTCAudioSessionDelegate {

    public static let shared = NCAudioController()

    public var rtcAudioSession: RTCAudioSession
    public var isSpeakerActive: Bool = false
    public var numberOfAvailableInputs: Int = 0

    public var isAudioRouteChangeable: Bool {
        if self.numberOfAvailableInputs > 1 {
            return true
        }

        if UIDevice.current.userInterfaceIdiom == .phone {
            // A phone always supports a speaker and earpiece output
            return true
        }

        return false
    }

    public override init() {
        let configuration = RTCAudioSessionConfiguration.webRTC()
        configuration.category = AVAudioSession.Category.playAndRecord.rawValue
        configuration.mode = AVAudioSession.Mode.voiceChat.rawValue
        RTCAudioSessionConfiguration.setWebRTC(configuration)

        self.rtcAudioSession = RTCAudioSession.sharedInstance()
        self.rtcAudioSession.lockForConfiguration()

        do {
            try self.rtcAudioSession.setConfiguration(configuration)
        } catch {
            NCLog.log("Error setting initial audio configuration: \(error as NSError)")
        }

        self.rtcAudioSession.unlockForConfiguration()

        if CallKitManager.isCallKitAvailable() {
            self.rtcAudioSession.useManualAudio = true
        }

        super.init()

        self.rtcAudioSession.add(self)
        NotificationCenter.default.addObserver(self, selector: #selector(audioSessionInterrupted(notification:)), name: AVAudioSession.interruptionNotification, object: nil)

        self.updateRouteInformation()
    }

    // MARK: - Audio session configuration

    public func setAudioSessionToVoiceChatMode() {
        self.changeAudioSessionConfiguration(toMode: .voiceChat)
    }

    public func setAudioSessionToVideoChatMode() {
        self.changeAudioSessionConfiguration(toMode: .videoChat)
    }

    private func changeAudioSessionConfiguration(toMode newMode: AVAudioSession.Mode) {
        WebRTCCommon.shared.assertQueue()

        let configuration = RTCAudioSessionConfiguration.webRTC()
        configuration.category = AVAudioSession.Category.playAndRecord.rawValue
        configuration.mode = newMode.rawValue

        self.rtcAudioSession.lockForConfiguration()

        do {
            if self.rtcAudioSession.isActive {
                try self.rtcAudioSession.setConfiguration(configuration)
            } else {
                try self.rtcAudioSession.setConfiguration(configuration, active: true)
            }
        } catch {
            self.logAudioSessionError(error)
        }

        self.rtcAudioSession.unlockForConfiguration()

        self.updateRouteInformation()
    }

    public func disableAudioSession() {
        WebRTCCommon.shared.assertQueue()

        // A session activated by CallKit is also deactivated by CallKit, doing it here as well would unbalance the activation count of WebRTC
        let isActivatedByCallKit = self.rtcAudioSession.useManualAudio && self.rtcAudioSession.isAudioEnabled
        guard self.rtcAudioSession.isActive, !isActivatedByCallKit else { return }

        self.rtcAudioSession.lockForConfiguration()

        do {
            try self.rtcAudioSession.setActive(false)
        } catch {
            self.logAudioSessionError(error)
        }

        self.rtcAudioSession.unlockForConfiguration()
    }

    private func updateRouteInformation() {
        let audioSession = self.rtcAudioSession.session
        let currentOutput = audioSession.currentRoute.outputs.first

        self.numberOfAvailableInputs = audioSession.availableInputs?.count ?? 0

        if self.rtcAudioSession.mode == AVAudioSession.Mode.videoChat.rawValue || currentOutput?.portType == .builtInSpeaker {
            self.isSpeakerActive = true
        } else {
            self.isSpeakerActive = false
        }

        NotificationCenter.default.post(name: .AudioSessionDidChangeRoutingInformation, object: self)
    }

    public func providerDidActivate(audioSession: AVAudioSession) {
        WebRTCCommon.shared.assertQueue()

        self.rtcAudioSession.audioSessionDidActivate(audioSession)
        self.rtcAudioSession.isAudioEnabled = true
        NCLog.log("Audio session activated by CallKit (\(self.audioSessionState))")

        NotificationCenter.default.post(name: .AudioSessionWasActivatedByProvider, object: self)
    }

    public func providerDidDeactivate(audioSession: AVAudioSession) {
        WebRTCCommon.shared.assertQueue()

        self.rtcAudioSession.audioSessionDidDeactivate(audioSession)
        self.rtcAudioSession.isAudioEnabled = false
        NCLog.log("Audio session deactivated by CallKit (\(self.audioSessionState))")
    }

    // MARK: - Logging

    private var audioSessionState: String {
        return "active: \(self.rtcAudioSession.isActive), audio enabled: \(self.rtcAudioSession.isAudioEnabled)"
    }

    private func logAudioSessionError(_ error: Error) {
        let error = error as NSError
        let state = self.audioSessionState

        // The application state is only accessible on the main thread
        DispatchQueue.main.async {
            let applicationState = UIApplication.shared.applicationState.rawValue
            NCLog.log("Error setting audio configuration: \(error.localizedDescription) (domain: \(error.domain), code: \(error.code), \(state), application state: \(applicationState))")
        }
    }

    func audioSessionInterrupted(notification: Notification) {
        let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
        let reason = notification.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
        let event = type == AVAudioSession.InterruptionType.began.rawValue ? "began" : "ended"

        NCLog.log("Audio session interruption \(event) (reason: \(reason.map { "\($0)" } ?? "none"), \(self.audioSessionState))")
    }

    // MARK: RTCAudioSessionDelegate

    public func audioSessionDidChangeRoute(_ session: RTCAudioSession, reason: AVAudioSession.RouteChangeReason, previousRoute: AVAudioSessionRouteDescription) {
        self.updateRouteInformation()

        NotificationCenter.default.post(name: .AudioSessionDidChangeRoute, object: self)
    }

}
