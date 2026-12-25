import AVFoundation

/// Plays silence, because iOS doesn't put an app to sleep while it plays sound. Unlike a background task,
/// this also works when the app was signed under another ID. It mixes with other apps, so music goes on.
@MainActor
final class SilentSound {
    private var player: AVAudioPlayer?

    var isPlaying: Bool { player?.isPlaying ?? false }

    /// Has to be called before the app is in the background.
    func start() -> Bool {
        if isPlaying { return true }
        do {
            let session = AVAudioSession.sharedInstance()
            // An open video has set this up already, and changing it would affect its sound.
            if !AppDelegate.isPlayerOpen { try session.setCategory(.playback, mode: .default, options: .mixWithOthers) }
            try session.setActive(true)
            let player = try AVAudioPlayer(data: Self.silence(seconds: 10))
            player.numberOfLoops = -1
            self.player = player
            return player.play()
        } catch {
            AppLog.write("Background: silent sound failed: \(error)")
            return false
        }
    }

    func stop() {
        guard let player else { return }
        player.stop()
        self.player = nil
        if !AppDelegate.isPlayerOpen { try? AVAudioSession.sharedInstance().setActive(false) }
    }

    /// A WAV file with one channel of nothing.
    nonisolated static func silence(seconds: Int, rate: Int = 8000) -> Data {
        let size = seconds * rate * 2
        var data = Data()
        func add(_ text: String) { data.append(contentsOf: text.utf8) }
        func add(_ value: Int, bytes: Int) { for index in 0..<bytes { data.append(UInt8(value >> (8 * index) & 255)) } }
        add("RIFF"); add(36 + size, bytes: 4); add("WAVE")
        add("fmt "); add(16, bytes: 4); add(1, bytes: 2); add(1, bytes: 2); add(rate, bytes: 4); add(rate * 2, bytes: 4); add(2, bytes: 2); add(16, bytes: 2)
        add("data"); add(size, bytes: 4)
        data.append(Data(count: size))
        return data
    }
}
