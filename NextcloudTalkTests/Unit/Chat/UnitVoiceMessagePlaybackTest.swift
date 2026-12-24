//
// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//

import AVFoundation
import UIKit
import XCTest
@testable import NextcloudTalk

final class UnitVoiceMessagePlaybackTest: XCTestCase {
    private let source = VoiceMessagePlayback.Source(roomId: "account@room", fileId: "42", path: "clip.wav")

    private func silentFile() throws -> NCChatFileStatus {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 40000))
        buffer.frameLength = buffer.frameCapacity
        let channel = try XCTUnwrap(buffer.floatChannelData)
        channel[0].update(repeating: 0, count: Int(buffer.frameLength))
        try file.write(from: buffer)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return NCChatFileStatus(fileId: "42", fileName: "clip.wav", filePath: "clip.wav", fileLocalPath: url.path)
    }

    @MainActor
    func testBarSurvivesDetailReplacementAndRestoresInsetsWhenClosed() async throws {
        let playback = VoiceMessagePlayback.shared
        defer { playback.stop() }
        let split = NCSplitViewController(style: .doubleColumn)
        split.setViewController(UINavigationController(rootViewController: UIViewController()), for: .primary)
        split.setViewController(UIViewController(), for: .secondary)
        split.loadViewIfNeeded()
        let original = split.additionalSafeAreaInsets.top
        playback.start(playback.beginRequest(), source: source, title: "Alice", file: try silentFile())
        let player = try XCTUnwrap(playback.player)
        let bar = try XCTUnwrap(split.view.subviews.first { $0 is VoiceMessageBar })

        split.setViewController(UIViewController(), for: .secondary)
        XCTAssertTrue(playback.player === player)
        XCTAssertTrue(player.isPlaying)
        playback.pause()
        XCTAssertTrue(bar.superview === split.view)
        XCTAssertEqual(split.additionalSafeAreaInsets.top, original + VoiceMessageBar.height)

        playback.stop()
        XCTAssertNil(bar.superview)
        XCTAssertEqual(split.additionalSafeAreaInsets.top, original)
    }

    @MainActor
    func testPauseSeekAndResumeKeepTheSamePlayer() async throws {
        let playback = VoiceMessagePlayback(managesAudioSession: false)
        defer { playback.stop() }
        playback.start(playback.beginRequest(), source: source, title: "Alice", file: try silentFile())
        let player = try XCTUnwrap(playback.player)
        playback.pause()
        playback.seek(to: 2)
        playback.cycleRate()
        XCTAssertEqual(player.currentTime, 2, accuracy: 0.1)
        XCTAssertEqual(player.rate, 1.5)
        XCTAssertFalse(player.isPlaying)
        playback.play()
        XCTAssertTrue(playback.player === player)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(playback.source, source)
        playback.stop()
        XCTAssertNil(playback.player)
        XCTAssertNil(playback.source)
        XCTAssertTrue(playback.title.isEmpty)
    }

    @MainActor
    func testStaleAndCancelledDownloadsCannotStartPlayback() async throws {
        let playback = VoiceMessagePlayback(managesAudioSession: false)
        defer { playback.stop() }
        let file = try silentFile()
        let stale = playback.beginRequest()
        let latest = playback.beginRequest()
        playback.start(stale, source: source, title: "Old", file: file)
        XCTAssertNil(playback.player)
        playback.stop()
        playback.start(latest, source: source, title: "Cancelled", file: file)
        XCTAssertNil(playback.player)
    }

    @MainActor
    func testFinishingDoesNotCancelNextMessageOrClearItsReplacement() async throws {
        let playback = VoiceMessagePlayback(managesAudioSession: false)
        defer { playback.stop() }
        let file = try silentFile()
        playback.start(playback.beginRequest(), source: source, title: "Alice", file: file)
        let first = try XCTUnwrap(playback.player)
        let request = playback.beginRequest()
        playback.audioPlayerDidFinishPlaying(first, successfully: true)
        XCTAssertNil(playback.player)

        let other = VoiceMessagePlayback.Source(roomId: "account@other", fileId: "42", path: "clip.wav")
        playback.start(request, source: other, title: "Bob", file: file)
        playback.audioPlayerDidFinishPlaying(first, successfully: true)
        XCTAssertNotEqual(playback.source, source)
        XCTAssertEqual(playback.source, other)
        XCTAssertEqual(playback.title, "Bob")
    }
}
