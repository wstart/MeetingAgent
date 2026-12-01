import AVFoundation
import Combine
import Foundation

@MainActor
final class AudioPlaybackController: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var isPlaying: Bool = false
    @Published var currentTime: TimeInterval = 0
    @Published var duration: TimeInterval = 0
    @Published var playbackRate: Float = 1.0
    @Published var loadedFilePath: String?

    private var player: AVAudioPlayer?
    private var progressTimer: Timer?

    override init() {
        super.init()
    }

    func loadIfNeeded(path: String?) {
        guard let rawPath = path?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPath.isEmpty,
              FileManager.default.fileExists(atPath: rawPath) else {
            stop()
            player = nil
            loadedFilePath = nil
            duration = 0
            return
        }

        if loadedFilePath == rawPath, player != nil {
            return
        }

        stop()
        do {
            let audioPlayer = try AVAudioPlayer(contentsOf: URL(fileURLWithPath: rawPath))
            audioPlayer.delegate = self
            audioPlayer.enableRate = true
            audioPlayer.rate = playbackRate
            player = audioPlayer
            loadedFilePath = rawPath
            duration = max(0, audioPlayer.duration)
            currentTime = 0
            isPlaying = false
        } catch {
            player = nil
            loadedFilePath = nil
            duration = 0
            currentTime = 0
            isPlaying = false
        }
    }

    func togglePlayPause(path: String? = nil) {
        let targetPath = path ?? loadedFilePath
        if targetPath != nil {
            loadIfNeeded(path: targetPath)
        }
        guard let player else { return }

        if player.isPlaying || isPlaying {
            player.pause()
            isPlaying = false
            currentTime = player.currentTime
            stopProgressTimer()
        } else {
            if duration > 0, player.currentTime >= duration - 0.05 {
                player.currentTime = 0
                currentTime = 0
            }
            player.enableRate = true
            player.rate = playbackRate
            player.prepareToPlay()
            if player.play() {
                isPlaying = true
                duration = max(0, player.duration)
                startProgressTimer()
            }
        }
    }

    func seek(to seconds: TimeInterval, path: String? = nil, autoPlay: Bool = true) {
        if let path {
            loadIfNeeded(path: path)
        } else if player == nil, let loadedFilePath {
            loadIfNeeded(path: loadedFilePath)
        }
        guard let player else { return }

        let upperBound = max(0, player.duration)
        let clamped = min(max(0, seconds), upperBound > 0 ? upperBound : max(0, seconds))
        player.currentTime = clamped
        currentTime = clamped
        duration = upperBound

        if autoPlay {
            player.enableRate = true
            player.rate = playbackRate
            if !player.isPlaying {
                player.prepareToPlay()
                _ = player.play()
            }
            isPlaying = player.isPlaying
            if isPlaying {
                startProgressTimer()
            }
        }
    }

    func setRate(_ rate: Float) {
        let supported: [Float] = [1.0, 1.25, 1.5, 2.0]
        let resolved = supported.contains(rate) ? rate : max(0.5, min(2.0, rate))
        playbackRate = resolved
        if let player {
            player.enableRate = true
            player.rate = resolved
        }
    }

    func stop() {
        stopProgressTimer()
        player?.stop()
        player?.currentTime = 0
        isPlaying = false
        currentTime = 0
    }

    // MARK: - AVAudioPlayerDelegate

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.stopProgressTimer()
            self.isPlaying = false
            self.currentTime = 0
            self.player?.currentTime = 0
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.stopProgressTimer()
            self.isPlaying = false
            self.currentTime = 0
        }
    }

    // MARK: - Private Timer

    private func startProgressTimer() {
        stopProgressTimer()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPlaybackProgress()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        progressTimer = timer
    }

    private func stopProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    private func refreshPlaybackProgress() {
        guard let player else {
            stopProgressTimer()
            isPlaying = false
            return
        }
        if player.isPlaying {
            currentTime = player.currentTime
            duration = max(0, player.duration)
        } else if isPlaying {
            stopProgressTimer()
            isPlaying = false
            currentTime = 0
            player.currentTime = 0
        }
    }
}
