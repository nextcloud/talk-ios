//
// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//

import AVFoundation
import UIKit

@MainActor
final class VoiceMessagePlayback: NSObject, AVAudioPlayerDelegate {
    static let shared = VoiceMessagePlayback()
    static let didChange = Notification.Name("VoiceMessagePlaybackDidChange")

    struct Source: Equatable {
        let roomId: String
        let fileId: String
        let path: String?
    }

    private let managesAudioSession: Bool
    private var timer: Timer?
    private var pendingRequest: UUID?
    private var monitoringProximity = false
    private(set) var source: Source?
    private(set) var title = ""
    private(set) var player: AVAudioPlayer?
    private(set) var rate: Float = 1

    init(managesAudioSession: Bool = true) {
        self.managesAudioSession = managesAudioSession
        super.init()

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(interrupted), name: AVAudioSession.interruptionNotification, object: nil)
        center.addObserver(self, selector: #selector(routeChanged), name: AVAudioSession.routeChangeNotification, object: nil)
        if managesAudioSession {
            center.addObserver(self, selector: #selector(proximityChanged), name: UIDevice.proximityStateDidChangeNotification, object: nil)
        }
    }

    // Only the most recent play request may start playback after a download.
    func beginRequest() -> UUID {
        let request = UUID()
        pendingRequest = request
        return request
    }

    func start(_ request: UUID, source: Source, title: String, file: NCChatFileStatus) {
        guard pendingRequest == request else { return }
        pendingRequest = nil
        guard let path = file.fileLocalPath,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let next = try? AVAudioPlayer(data: data)
        else { return }

        player?.stop()
        player = next
        self.source = source
        self.title = title
        next.delegate = self
        next.enableRate = true
        next.rate = rate
        play()
    }

    func play() {
        pendingRequest = nil
        guard let player, !player.isPlaying else { return }
        if player.currentTime >= player.duration { player.currentTime = 0 }

        if managesAudioSession {
            setAudioRoute(near: false)
            monitoringProximity = true
            UIDevice.current.isProximityMonitoringEnabled = true
            if UIDevice.current.proximityState {
                setAudioRoute(near: true)
            }
        }

        guard player.play() else {
            stop()
            return
        }

        timer?.invalidate()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.notifyViews() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        notifyViews()
    }

    func pause() {
        pendingRequest = nil
        player?.pause()
        endMonitoring()
        notifyViews()
    }

    func stop() {
        pendingRequest = nil
        clearPlayer()
    }

    // Finishing the current clip must not cancel a newer download.
    private func clearPlayer() {
        guard let player else { return }
        player.delegate = nil
        player.stop()
        self.player = nil
        source = nil
        title = ""
        endMonitoring()
        notifyViews()
    }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        player.currentTime = min(max(0, time), player.duration)
        notifyViews()
    }

    func cycleRate() {
        switch rate {
        case 1: rate = 1.5
        case 1.5: rate = 2
        default: rate = 1
        }
        player?.rate = rate
        notifyViews()
    }

    deinit {
        timer?.invalidate()
    }

    private func notifyViews() {
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    private func endMonitoring() {
        timer?.invalidate()
        timer = nil
        if monitoringProximity {
            monitoringProximity = false
            UIDevice.current.isProximityMonitoringEnabled = false
        }
    }

    private func setAudioRoute(near: Bool) {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(near ? .playAndRecord : .playback, mode: near ? .voiceChat : .default)
        try? session.setActive(true)
    }

    @objc private func proximityChanged() {
        guard monitoringProximity else { return }
        if UIDevice.current.proximityState {
            setAudioRoute(near: true)
        } else {
            pause()
            setAudioRoute(near: false)
        }
    }

    @objc nonisolated private func interrupted(_ notification: Notification) {
        guard notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue else { return }
        DispatchQueue.main.async { [weak self] in
            self?.pause()
        }
    }

    @objc nonisolated private func routeChanged(_ notification: Notification) {
        guard notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
        DispatchQueue.main.async { [weak self] in
            self?.pause()
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        if player === self.player { clearPlayer() }
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        if player === self.player { clearPlayer() }
    }
}
