//
// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//

import UIKit

final class VoiceMessageBar: UIView {
    static let height: CGFloat = 60

    private var isPlaying: Bool?
    private var displayedRate: Float?
    private let toggle = UIButton(type: .system)
    private let title = UILabel()
    private let elapsed = UILabel()
    private let slider = UISlider()
    private let speed = UIButton(type: .system)
    private let close = UIButton(type: .system)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .secondarySystemBackground

        toggle.addAction(for: .touchUpInside) {
            let playback = VoiceMessagePlayback.shared
            if playback.player?.isPlaying == true {
                playback.pause()
            } else {
                playback.play()
            }
        }

        close.setImage(UIImage(systemName: "xmark"), for: .normal)
        close.accessibilityLabel = NSLocalizedString("Close", comment: "")
        close.addAction(for: .touchUpInside) {
            VoiceMessagePlayback.shared.stop()
        }

        speed.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
        speed.accessibilityLabel = NSLocalizedString("Playback speed", comment: "Voice message playback speed")
        speed.addAction(for: .touchUpInside) {
            VoiceMessagePlayback.shared.cycleRate()
        }

        title.font = .systemFont(ofSize: 14, weight: .semibold)
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        elapsed.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        elapsed.textColor = .secondaryLabel
        elapsed.setContentCompressionResistancePriority(.required, for: .horizontal)

        slider.semanticContentAttribute = .forceLeftToRight
        slider.setThumbImage(UIImage(systemName: "circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12)), for: .normal)
        slider.addAction(for: .valueChanged) { [weak self] in
            guard let self else { return }
            VoiceMessagePlayback.shared.seek(to: TimeInterval(self.slider.value))
        }

        let labels = UIStackView(arrangedSubviews: [title, elapsed])
        labels.spacing = 6
        let details = UIStackView(arrangedSubviews: [labels, slider])
        details.axis = .vertical
        let controls = UIStackView(arrangedSubviews: [toggle, details, speed, close])
        controls.alignment = .center
        controls.translatesAutoresizingMaskIntoConstraints = false
        addSubview(controls)

        for button in [toggle, speed, close] {
            button.widthAnchor.constraint(equalToConstant: 44).isActive = true
            button.heightAnchor.constraint(equalToConstant: 44).isActive = true
        }
        NSLayoutConstraint.activate([
            controls.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
            controls.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor),
            controls.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(from playback: VoiceMessagePlayback) {
        guard let player = playback.player else { return }
        if isPlaying != player.isPlaying {
            isPlaying = player.isPlaying
            let symbol = player.isPlaying ? "pause.fill" : "play.fill"
            toggle.setImage(UIImage(systemName: symbol), for: .normal)
        }

        title.text = playback.title
        slider.accessibilityLabel = playback.title
        if !slider.isTracking {
            slider.maximumValue = Float(player.duration)
            slider.value = Float(player.currentTime)
        }
        let seconds = Int(player.currentTime)
        elapsed.text = String(format: "%d:%02d", seconds / 60, seconds % 60)
        guard displayedRate != playback.rate else { return }
        displayedRate = playback.rate
        let rate = playback.rate.formatted() + "×"
        speed.setTitle(rate, for: .normal)
        speed.accessibilityValue = rate
    }
}
