import AVFoundation

/// A soft loop that fills the silence while Claude thinks or works (build 22, Brandon Dec 11).
/// Bundled in the app and played locally, so it starts the moment his message ends, even when
/// the server is slow or unreachable. A different sound (ticks) means "waiting for the
/// connection". AVAudioPlayer, not system sounds (those are muted while recording).
@MainActor
final class ThinkingSound {
  static let shared = ThinkingSound()

  enum Kind: Equatable { case thinking, waiting }

  /// Settings: "darklofi", "deeppurr", "orb" or "off" (build 23).
  var choice = "darklofi"
  /// Settings: 0...1, the loudest it gets.
  var volume: Float = 0.35
  var onLog: ((String) -> Void)?

  private var player: AVAudioPlayer?
  private var playing: Kind?
  private var startedAt = Date()
  private var softenTask: Task<Void, Never>?

  var isPlaying: Bool { playing != nil }

  private func file(for kind: Kind) -> String? {
    switch kind {
    case .waiting: return "waiting"
    case .thinking: return choice == "off" ? nil : "think-\(choice)"
    }
  }

  /// Fade in `kind` (no-op if it is already playing). Waiting is played even when the thinking
  /// sound is off: it tells him the message has not gone out yet.
  func start(_ kind: Kind) {
    guard playing != kind else { return }
    stop(fade: 0.1)
    guard volume > 0.01, let name = file(for: kind),
      let url = Bundle.main.url(forResource: name, withExtension: "wav"),
      let p = try? AVAudioPlayer(contentsOf: url)
    else { return }
    p.numberOfLoops = -1
    p.volume = 0
    p.prepareToPlay()
    guard p.play() else { return }
    p.setVolume(volume, fadeDuration: 0.4)
    player = p
    playing = kind
    startedAt = Date()
    onLog?("\(kind == .waiting ? "waiting" : "thinking") sound on (\(name))")
    // Long jobs: quieter after 20 s, quieter still after 60 s, so it never gets annoying.
    softenTask?.cancel()
    softenTask = Task { @MainActor [weak self] in
      for (after, factor) in [(20.0, Float(0.6)), (60.0, Float(0.35))] {
        guard let self else { return }
        let wait = after - Date().timeIntervalSince(self.startedAt)
        if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
        guard !Task.isCancelled, self.player === p else { return }
        p.setVolume(self.volume * factor, fadeDuration: 2)
      }
    }
  }

  /// Fade out and stop.
  func stop(fade: Double = 0.25) {
    softenTask?.cancel()
    softenTask = nil
    guard let p = player else { return }
    player = nil
    playing = nil
    if fade <= 0.05 {
      p.stop()
      return
    }
    p.setVolume(0, fadeDuration: fade)
    DispatchQueue.main.asyncAfter(deadline: .now() + fade + 0.05) { p.stop() }
  }

  /// Settings preview: four seconds of a sound.
  func preview(_ name: String, volume: Float) {
    stop(fade: 0.05)
    guard name != "off", let url = Bundle.main.url(forResource: "think-\(name)", withExtension: "wav"),
      let p = try? AVAudioPlayer(contentsOf: url)
    else { return }
    p.volume = volume
    p.play()
    player = p
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
      guard let self, self.player === p, self.playing == nil else { return }
      self.stop(fade: 0.4)
    }
  }

  /// One shot: the microphone could not be restarted (he must know it is not listening).
  private var alertPlayer: AVAudioPlayer?
  func micDeafAlert() {
    guard let url = Bundle.main.url(forResource: "mic-deaf", withExtension: "wav"),
      let p = try? AVAudioPlayer(contentsOf: url)
    else { return }
    p.volume = 0.8
    p.play()
    alertPlayer = p
  }
}
