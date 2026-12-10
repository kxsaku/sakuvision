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
  /// in the background this run (being deaf is worse than call-quality audio).
  var hiFiBlockedInBackground = false
  private(set) var lastSwitchAt = Date.distantPast
  var onLog: ((String) -> Void)?

  private init() {
    let nc = NotificationCenter.default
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
    let options: AVAudioSession.CategoryOptions = speak
      ? [.allowBluetoothA2DP, .defaultToSpeaker, .duckOthers]
      : [.allowBluetoothHFP, .defaultToSpeaker, .mixWithOthers]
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
    let bg = UIApplication.shared.applicationState == .background
    guard hiFiEnabled, profile == .listen, usingGlassesMic, !(bg && hiFiBlockedInBackground) else {
      done()
      return
    }
    profile = .speak
    lastSwitchAt = Date()
    let t0 = Date()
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
    profile = .listen
    lastSwitchAt = Date()
    prepare()
    onLog?("back to glasses mic")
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
