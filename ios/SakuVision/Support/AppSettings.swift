import Foundation

/// Everything the user can change. Stored as one JSON blob in UserDefaults.
struct AppSettings: Codable, Equatable {
  var host: String = "100.77.187.77"
  var port: Int = 18790
  var token: String = ""
  /// false = tap mode (double-tap the glasses / press the button, then talk).
  /// true = always listening, only acts on "hey claude" / "claude" / "jarvis".
  var wakeWordMode: Bool = false
  /// Keep working when the app is closed or the phone is locked: the microphone stays open
  /// (wake word always on). Optional so settings saved by older builds still decode.
  var backgroundMode: Bool? = nil
  var keepsRunning: Bool { backgroundMode ?? false }
  /// Hi-fi Bluetooth (A2DP) while Claude talks; nil (older settings) = on.
  var hiFiVoice: Bool? = nil
  var usesHiFiVoice: Bool { hiFiVoice ?? true }
  /// Thinking sound: "darklofi", "deeppurr", "orb" or "off"; nil = darklofi.
  var thinkingSound: String? = nil
  /// Build 23 (Brandon picked "Dark lo-fi" Dec 11): old choices (pulse/glass/hum) fall back to it.
  static let thinkingSounds = ["darklofi", "deeppurr", "orb", "off"]
  var thinkingSoundName: String {
    let s = thinkingSound ?? "darklofi"
    return AppSettings.thinkingSounds.contains(s) ? s : "darklofi"
  }
  /// Its loudest volume, 0...1; nil = 0.35.
  var thinkingVolume: Double? = nil
  var thinkingSoundVolume: Double { thinkingVolume ?? 0.35 }
  /// Brief greeting + status when the glasses go on after an hour or more off (build 22); nil = on.
  var greetOnWear: Bool? = nil
  var greets: Bool { greetOnWear ?? true }
  /// Listen for the wake word all the time.
  var alwaysListening: Bool { wakeWordMode || keepsRunning }
  /// AVSpeechSynthesisVoice identifier; empty = best available en-US voice.
  var voiceIdentifier: String = ""
  var speechRate: Float = 0.53
  /// Server voice engine ("kokoro", "phonon", "ming", ...) or "iphone" for the on-device voice.
  /// Optional so settings saved by older builds still decode (nil = Kokoro).
  var voiceEngine: String? = nil
  /// Voice id inside that engine; nil = the engine's default voice.
  var serverVoice: String? = nil
  /// Playback speed for server voices (1.0 = normal).
  var serverSpeed: Double? = nil

  var engine: String { (voiceEngine?.isEmpty == false ? voiceEngine : nil) ?? "kokoro" }
  var usesServerVoice: Bool { engine != "iphone" }
  /// Seconds of silence that end an utterance.
  var silenceSeconds: Double = 0.9
  /// Keep the glasses camera streaming this long after the last exchange (camera LED + battery).
  var cameraIdleSeconds: Double = 20
  /// After an answer, keep listening this long for a follow-up without a new tap.
  var followUpSeconds: Double = 8
  /// Attach a camera picture to every question.
  var useCamera: Bool = true
  /// Which camera: "glasses" (default) or "phone" (the iPhone's back camera). Optional so
  /// settings saved by older builds still decode.
  var cameraSource: String? = nil
  /// Expert mode id from the server ("general", "mechanic", ...); nil = general.
  var expertMode: String? = nil

  var usesPhoneCamera: Bool { cameraSource == "phone" }
  var mode: String { expertMode ?? "general" }
  /// Talking over an answer stops it.
  var voiceBargeIn: Bool = true

  static let wakeWords = ["hey claude", "hey, claude", "okay claude", "ok claude", "claude", "jarvis", "hey jarvis"]

  var webSocketURL: URL? {
    var c = URLComponents()
    c.scheme = "ws"
    c.host = host.trimmingCharacters(in: .whitespaces)
    c.port = port
    c.path = "/ws"
    return c.url
  }

  private static let key = "sakuvision.settings.v1"

  static func load() -> AppSettings {
    guard let data = UserDefaults.standard.data(forKey: key),
      let s = try? JSONDecoder().decode(AppSettings.self, from: data)
    else { return AppSettings() }
    return s
  }

  func save() {
    if let data = try? JSONEncoder().encode(self) {
      UserDefaults.standard.set(data, forKey: AppSettings.key)
    }
  }
}
