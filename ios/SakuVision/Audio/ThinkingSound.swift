import AVFoundation

/// A soft loop that fills the silence while Claude thinks or works (build 22, Brandon Dec 11).
/// Bundled sounds start the moment his message ends, even when the server is slow or unreachable.
///
/// The default is the "dreamscape" **bed** (build 29, Brandon Dec 18): one long ambient track,
/// fetched from the server and cached on the phone, played on a PERSISTENT playhead. While I work
/// he hears it; when I stop it PAUSES (it does not reset); next time it RESUMES where it left off,
/// so he never hears the same opening over and over. The short bundled loops (darklofi/deeppurr/orb)
/// stay selectable and keep their old restart-on-start behaviour.
/// AVAudioPlayer, not system sounds (those are muted while recording).
@MainActor
final class ThinkingSound {
  static let shared = ThinkingSound()

  enum Kind: Equatable { case thinking, waiting }

  /// Choices that are long server-hosted "beds" (persistent playhead, pause/resume).
  static let bedChoices: Set<String> = ["dreamscape"]

  /// Settings: "dreamscape" (default bed), "darklofi", "deeppurr", "orb" or "off".
  var choice = "dreamscape"
  /// Settings: 0...1, the loudest it gets.
  var volume: Float = 0.35
  var onLog: ((String) -> Void)?
  /// Local cached file for the current bed, set by AppModel once it has downloaded from the server.
  var bedURL: URL?

  // ---- Per-activity cues (build 30, Brandon Dec 19) ----
  // A short earcon the moment the activity changes (type/read/search/run), layered over the bed so
  // he can tell what I'm doing by ear. Server-hosted + cached (AppModel fills cueURLs). Each sound's
  // own level carries Brandon's chosen balance (reading is a whisper, radar louder), so we play at
  // unity and let the files speak. Debounced so a burst of edits is one cue, not twenty.
  /// Whether activity cues play at all (Settings; default on).
  var cuesEnabled = true
  /// activity ("type"/"read"/"search"/"run") -> cached local file, set by AppModel after download.
  var cueURLs: [String: URL] = [:]
  private var cuePlayers: [String: AVAudioPlayer] = [:]
  private var lastCueAct: String?
  private var lastCueAt = Date.distantPast
  /// Minimum gap before the SAME activity cues again (a run of edits = one cue).
  private let cueSameGap: TimeInterval = 5
  /// Minimum gap between ANY two cues (avoid rapid-fire when activities alternate fast).
  private let cueAnyGap: TimeInterval = 0.6

  /// Play the cue for `act` once, respecting the debounce. Caller suppresses it while I'm speaking.
  func playCue(_ act: String) {
    guard cuesEnabled, let url = cueURLs[act] else { return }
    let now = Date()
    if act == lastCueAct, now.timeIntervalSince(lastCueAt) < cueSameGap { return }
    if now.timeIntervalSince(lastCueAt) < cueAnyGap { return }
    let p: AVAudioPlayer
    if let existing = cuePlayers[act] {
      p = existing
    } else {
      guard let np = try? AVAudioPlayer(contentsOf: url) else { return }
      np.numberOfLoops = 0
      np.prepareToPlay()
      cuePlayers[act] = np
      p = np
    }
    p.volume = 1
    p.currentTime = 0
    guard p.play() else { return }
    lastCueAct = act
    lastCueAt = now
    onLog?("cue \(act)")
  }

  /// Preview one activity cue (Settings).
  func previewCue(_ act: String) {
    guard let url = cueURLs[act], let p = try? AVAudioPlayer(contentsOf: url) else { return }
    cuePlayers[act] = p
    p.volume = 1
    p.play()
  }

  private var player: AVAudioPlayer?
  private var playing: Kind?
  private var startedAt = Date()
  private var softenTask: Task<Void, Never>?

  // The bed lives in its own long-lived player so its playhead survives pause/resume.
  private var bedPlayer: AVAudioPlayer?
  private var bedActive = false

  var isPlaying: Bool { playing != nil }
  private var bedSelected: Bool { ThinkingSound.bedChoices.contains(choice) }

  private func file(for kind: Kind) -> String? {
    switch kind {
    case .waiting: return "waiting"
    case .thinking: return choice == "off" ? nil : "think-\(choice)"
    }
  }

  /// Fade in `kind` (no-op if it is already playing). Waiting is played even when the thinking
  /// sound is off: it tells him the message has not gone out yet.
  func start(_ kind: Kind) {
    // Bed mode: one ambient track for every "I'm working" moment; resume, never restart.
    if bedSelected, bedURL != nil {
      startBed()
      return
    }
    guard playing != kind else { return }
    stop(fade: 0.1)
    // A bed is chosen but not cached yet (first launch, server slow): stand in with a bundled loop
    // so there is never silence; the real bed takes over the next time it starts.
    let name: String? = bedSelected ? "think-darklofi" : file(for: kind)
    guard volume > 0.01, let name,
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

  /// Resume (never restart) the ambient bed and fade it in.
  private func startBed() {
    guard volume > 0.01, let url = bedURL else { return }
    // Any bundled loop that was standing in before the bed cached: fade it out first.
    if player != nil { stop(fade: 0.15) }
    softenTask?.cancel()
    softenTask = nil
    if bedPlayer == nil {
      guard let p = try? AVAudioPlayer(contentsOf: url) else { return }
      p.numberOfLoops = -1          // wraps at the end; the playhead persists across pauses
      p.volume = 0
      p.prepareToPlay()
      bedPlayer = p
    }
    guard let p = bedPlayer else { return }
    if !p.isPlaying {
      guard p.play() else { return }   // resumes from p.currentTime, not from 0
    }
    p.setVolume(volume, fadeDuration: 0.4)
    bedActive = true
    playing = .thinking               // mark active; the bed ignores the kind distinction
    onLog?("bed resume @\(Int(p.currentTime))s")
  }

  /// Fade out and stop. For the bed this PAUSES (keeps the playhead) instead of stopping.
  func stop(fade: Double = 0.25) {
    if bedActive, let p = bedPlayer {
      bedActive = false
      playing = nil
      softenTask?.cancel()
      softenTask = nil
      onLog?("bed pause @\(Int(p.currentTime))s")
      if fade <= 0.05 { p.pause(); return }
      p.setVolume(0, fadeDuration: fade)
      DispatchQueue.main.asyncAfter(deadline: .now() + fade + 0.05) { [weak self] in
        guard let self, self.bedPlayer === p, !self.bedActive else { return }
        p.pause()                     // pause, not stop -> currentTime is kept for next resume
      }
      return
    }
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
    let url: URL?
    if ThinkingSound.bedChoices.contains(name) {
      url = bedURL                    // the bed is not bundled; preview the cached file if we have it
    } else if name != "off" {
      url = Bundle.main.url(forResource: "think-\(name)", withExtension: "wav")
    } else {
      url = nil
    }
    guard let url, let p = try? AVAudioPlayer(contentsOf: url) else { return }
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
