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

  private init() {
    let nc = NotificationCenter.default
    nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) {
      [weak self] note in
      let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
      Task { @MainActor in
        if raw == AVAudioSession.InterruptionType.ended.rawValue {
          self?.prepare()
          self?.onRouteOrInterruptionChange?()
        }
      }
    }
    nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) {
      [weak self] _ in
      Task { @MainActor in
        self?.refreshRouteState()
        self?.onRouteOrInterruptionChange?()
      }
    }
    nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) {
      [weak self] _ in
      Task { @MainActor in
        self?.prepare()
        self?.onRouteOrInterruptionChange?()
      }
    }
  }

  /// Safe to call repeatedly.
  @discardableResult
  func prepare() -> Bool {
    let s = AVAudioSession.sharedInstance()
    do {
      try s.setCategory(
        .playAndRecord, mode: .voiceChat,
        options: [.allowBluetoothHFP, .defaultToSpeaker, .duckOthers])
      try s.setPreferredIOBufferDuration(0.02)
      try s.setActive(true)
      if let hfp = s.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) {
        try? s.setPreferredInput(hfp)
      }
      refreshRouteState()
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
