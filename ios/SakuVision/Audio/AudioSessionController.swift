import AVFoundation
import UIKit

/// One shared audio session for the whole app, in one of two profiles:
/// - listen: record from the glasses' Bluetooth HFP microphone. HFP is the phone-call link, so
///   while it is up EVERYTHING on the glasses sounds like a call.
/// - speak (build 17, Brandon Dec 10): while Claude talks, Bluetooth A2DP (hi-fi output; the mic
///   falls back to the iPhone's own, which still hears "stop"). Meta docs: HFP and A2DP are
///   mutually exclusive, and only HFP gives the glasses' mic.
/// The engine keeps running across the switch (route change -> listener rebuilds its tap).
///
/// DAT note (microphones-and-speakers doc): configure HFP *before* starting a camera
/// stream, and let the route settle first. `GlassesManager` waits for `prepare()`.
@MainActor
final class AudioSessionController {
  static let shared = AudioSessionController()

  /// Fired after an interruption ends or the route changes, so listeners can restart.
  var onRouteOrInterruptionChange: (() -> Void)?
  private(set) var usingGlassesMic = false
  /// Input port of the last route we reacted to. Route-change notifications also fire for
  /// our own category/activation calls and for engine starts; reacting to those restarted the
  /// microphone in a loop (build 13: once a second), so only a real input change counts.
  private var lastInputUID: String?
  private var activated = false

  enum Profile { case listen, speak }
  private(set) var profile: Profile = .listen
  /// Settings: hi-fi while Claude talks.
  var hiFiEnabled = true
  /// Set if switching back to the glasses mic failed with the phone locked: no more switching
  /// in the background this run (being deaf is worse than call-quality audio). Cleared when the
  /// app is on screen again (build 22; before, it stayed set until the app restarted).
  var hiFiBlockedInBackground = false
  /// From the wake word / tap until the conversation ends (build 22). While true, every profile
  /// switch uses an EXCLUSIVE session (no mixWithOthers / duckOthers): other apps (Plexamp) are
  /// paused, iOS sends play/pause commands to us, and music cannot start by itself when the
  /// Bluetooth profile flips (Brandon, Dec 11). Only applied on switches made with the app on
  /// screen; the phone-locked path never changes the session (that made the mic go deaf).
  var inConversation = false
  /// Music was playing when the conversation took the audio: resume it afterwards.
  private var othersWerePlaying = false
  /// The session is currently exclusive.
  private(set) var exclusive = false
  /// The phone locked while Claude's hi-fi answer was set up: stay on hi-fi + iPhone mic until
  /// the app is on screen (switching back to the glasses mic while locked makes the mic deaf).
  private(set) var heldInSpeakWhileLocked = false
  var onBecameActive: (() -> Void)?
  private(set) var lastSwitchAt = Date.distantPast
  var onLog: ((String) -> Void)?

  private init() {
    let nc = NotificationCenter.default
    nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
      Task { @MainActor in self?.becameActive() }
    }
    nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) {
      [weak self] note in
      let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
      Task { @MainActor in
        if raw == AVAudioSession.InterruptionType.ended.rawValue {
          self?.activated = false
          self?.prepare()
          self?.onRouteOrInterruptionChange?()
        }
      }
    }
    nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) {
      [weak self] _ in
      Task { @MainActor in
        guard let self else { return }
        self.refreshRouteState()
        let uid = AVAudioSession.sharedInstance().currentRoute.inputs.first?.uid
        guard uid != self.lastInputUID else { return }
        self.lastInputUID = uid
        self.onRouteOrInterruptionChange?()
      }
    }
    nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) {
      [weak self] _ in
      Task { @MainActor in
        self?.activated = false
        self?.prepare()
        self?.onRouteOrInterruptionChange?()
      }
    }
  }

  /// Safe to call repeatedly.
  @discardableResult
  func prepare() -> Bool {
    let s = AVAudioSession.sharedInstance()
    // listen: no ducking (his music plays normally while it only waits for "Hey Claude");
    // speak: other audio dips while Claude talks.
    let speak = profile == .speak
    // Exclusive (build 22) only during a conversation: no mixing, no ducking.
    var options: AVAudioSession.CategoryOptions = speak
      ? [.allowBluetoothA2DP, .defaultToSpeaker]
      : [.allowBluetoothHFP, .defaultToSpeaker]
    if !exclusive { options.insert(speak ? .duckOthers : .mixWithOthers) }
    let mode: AVAudioSession.Mode = speak ? .default : .voiceChat
    do {
      // Only touch what is not already set: each call makes iOS re-announce the route.
      if s.category != .playAndRecord || s.mode != mode || s.categoryOptions != options {
        try s.setCategory(.playAndRecord, mode: mode, options: options)
        try s.setPreferredIOBufferDuration(0.02)
        activated = false
      }
      if !activated {
        try s.setActive(true)
        activated = true
      }
      if !speak, let hfp = s.availableInputs?.first(where: { $0.portType == .bluetoothHFP }),
        s.preferredInput?.uid != hfp.uid
      {
        try? s.setPreferredInput(hfp)
      }
      refreshRouteState()
      if lastInputUID == nil { lastInputUID = s.currentRoute.inputs.first?.uid }
      return true
    } catch {
      NSLog("[SakuVision] audio session error: \(error.localizedDescription)")
      return false
    }
  }

  /// Before Claude's answer plays: switch to hi-fi and wait (max 2 s) for the A2DP link.
  /// Calls `done` right away when there is nothing to switch (no glasses, setting off).
  func enterSpeakMode(done: @escaping () -> Void) {
    // Build 22: never switch with the phone locked / app in the background. The switch restarts
    // the microphone, and iOS refuses to start it in the background (Dec 11 lock test: ~28 s
    // deaf). Locked answers stay in call quality; hearing him matters more.
    // Build 24 experiment: with the phone locked, switch only if a keep-alive recording is
    // running (MicKeepAlive), so the app never stops recording across the switch. If it cannot
    // start, or a locked switch already left the mic deaf this time, stay in call quality.
    let fg = UIApplication.shared.applicationState == .active
    guard hiFiEnabled, profile == .listen, usingGlassesMic else {
      done()
      return
    }
    if !fg {
      if hiFiBlockedInBackground {
        onLog?("hi-fi skipped: phone locked and a locked switch left the mic deaf earlier")
        done()
        return
      }
      guard MicKeepAlive.shared.start("hi-fi while locked") else {
        onLog?("hi-fi skipped: phone locked and the keep-alive recording did not start")
        done()
        return
      }
      onLog?("hi-fi while locked: switching with the keep-alive recording running")
    }
    profile = .speak
    lastSwitchAt = Date()
    let t0 = Date()
    takeAudioIfInConversation()
    logOthers("before hi-fi switch")
    prepare()
    Task { @MainActor in
      for _ in 0..<20 {
        if AVAudioSession.sharedInstance().currentRoute.outputs.contains(where: { $0.portType == .bluetoothA2DP }) {
          break
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
      }
      let outs = AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
      self.onLog?(String(format: "hi-fi voice: out=[%@] after %.2f s", outs, Date().timeIntervalSince(t0)))
      done()
    }
  }

  /// After the answer (or when interrupted): back to the glasses mic.
  func enterListenMode() {
    guard profile == .speak else { return }
    if UIApplication.shared.applicationState != .active && !MicKeepAlive.shared.start("switch back while locked") {
      // Locked mid-answer: switching back now would restart the mic in the background, which
      // iOS refuses (deaf). Stay on hi-fi + the iPhone mic until he is back on the app.
      if !heldInSpeakWhileLocked { onLog?("phone locked: staying on hi-fi + iPhone mic (switching back would make the mic deaf)") }
      heldInSpeakWhileLocked = true
      return
    }
    if UIApplication.shared.applicationState != .active { onLog?("back to glasses mic while locked (keep-alive running)") }
    heldInSpeakWhileLocked = false
    profile = .listen
    lastSwitchAt = Date()
    takeAudioIfInConversation()
    prepare()
    onLog?("back to glasses mic")
    logOthers("after switch back")
  }

  /// Conversation over (back to waiting for "Hey Claude"): mixable again so his music plays,
  /// and resume the music we paused. Only with the app on screen (changing the session in the
  /// background can stop the mic for good); otherwise done when the app is next on screen.
  /// Returns true if the session was changed (the listener must restart the microphone).
  /// endConversation() would change the session now (the caller stops the mic first: iOS
  /// refuses to deactivate a session whose microphone is running).
  var canEndConversationNow: Bool {
    exclusive && UIApplication.shared.applicationState == .active && profile == .listen
  }

  @discardableResult
  func endConversation() -> Bool {
    inConversation = false
    guard exclusive, UIApplication.shared.applicationState == .active, profile == .listen else { return false }
    exclusive = false
    let s = AVAudioSession.sharedInstance()
    if othersWerePlaying {
      // Let the paused app resume: deactivate with notifyOthersOnDeactivation, then come back mixable.
      do {
        try s.setActive(false, options: .notifyOthersOnDeactivation)
        activated = false
        onLog?("conversation over: handed the audio back (his music may resume)")
      } catch {
        onLog?("conversation over: could not hand the audio back: \(error.localizedDescription)")
      }
    } else {
      onLog?("conversation over: audio mixable again")
    }
    othersWerePlaying = false
    lastSwitchAt = Date()
    prepare()
    logOthers("after conversation")
    return true
  }

  private func takeAudioIfInConversation() {
    guard inConversation, !exclusive else { return }
    othersWerePlaying = AVAudioSession.sharedInstance().isOtherAudioPlaying
    exclusive = true
    onLog?("conversation: taking the audio exclusively (other audio playing: \(othersWerePlaying))")
  }

  func logOthers(_ when: String) {
    let s = AVAudioSession.sharedInstance()
    onLog?("audio \(when): other audio playing=\(s.isOtherAudioPlaying) secondaryHint=\(s.secondaryAudioShouldBeSilencedHint)")
  }

  private func becameActive() {
    if hiFiBlockedInBackground { onLog?("app on screen: hi-fi allowed again") }
    hiFiBlockedInBackground = false
    MicKeepAlive.shared.stop(after: 2, "app on screen")
    onBecameActive?()
  }

  private func refreshRouteState() {
    usingGlassesMic = AVAudioSession.sharedInstance().currentRoute.inputs.contains {
      $0.portType == .bluetoothHFP
    }
  }

  static func requestPermissions() async -> Bool {
    await AVAudioApplication.requestRecordPermission()
  }
}
