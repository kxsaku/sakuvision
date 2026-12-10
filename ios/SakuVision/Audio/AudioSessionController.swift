import AVFoundation

/// One shared audio session for the whole app: record from the glasses' Bluetooth HFP
/// microphone, play speech back through the glasses. Voice-chat mode turns on echo
/// cancellation so the assistant doesn't hear itself.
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
    let options: AVAudioSession.CategoryOptions = [.allowBluetoothHFP, .defaultToSpeaker, .duckOthers]
    do {
      // Only touch what is not already set: each call makes iOS re-announce the route.
      if s.category != .playAndRecord || s.mode != .voiceChat || s.categoryOptions != options {
        try s.setCategory(.playAndRecord, mode: .voiceChat, options: options)
        try s.setPreferredIOBufferDuration(0.02)
        activated = false
      }
      if !activated {
        try s.setActive(true)
        activated = true
      }
      if let hfp = s.availableInputs?.first(where: { $0.portType == .bluetoothHFP }),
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

  private func refreshRouteState() {
    usingGlassesMic = AVAudioSession.sharedInstance().currentRoute.inputs.contains {
      $0.portType == .bluetoothHFP
    }
  }

  static func requestPermissions() async -> Bool {
    await AVAudioApplication.requestRecordPermission()
  }
}
