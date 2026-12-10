import AVFoundation
import Combine

/// Speaks server sentences as they stream in, strictly in `seq` order, through the
/// shared audio session (the glasses speakers when connected). A sentence that comes with
/// server audio (MP3 from the SakuVoice GPU voices) is played as-is; one without audio is
/// spoken with the on-device iPhone voice. One sentence plays at a time.
@MainActor
final class Speaker: NSObject, ObservableObject {
  @Published private(set) var isSpeaking = false

  /// All queued sentences for the current answer have been spoken.
  var onFinished: ((String) -> Void)?
  /// Diagnostics.
  var onLog: ((String) -> Void)?
  /// Text of the answer currently being spoken (for echo detection).
  private(set) var spokenText = ""
  private(set) var speakingSince = Date.distantPast

  private struct Item {
    let text: String
    let audio: Data?
  }

  private let synth = AVSpeechSynthesizer()
  private var player: AVAudioPlayer?
  private var utterance: AVSpeechUtterance?
  private var answerID: String?
  private var pending: [Int: Item] = [:]
  private var nextSeq = 0
  private var busy = false
  private var answerDone = false
  private var voice: AVSpeechSynthesisVoice?
  private var rate: Float = AVSpeechUtteranceDefaultSpeechRate

  override init() {
    super.init()
    synth.delegate = self
    synth.usesApplicationAudioSession = true
  }

  func configure(voiceIdentifier: String, rate: Float) {
    self.rate = max(AVSpeechUtteranceMinimumSpeechRate, min(rate, AVSpeechUtteranceMaximumSpeechRate))
    if !voiceIdentifier.isEmpty, let v = AVSpeechSynthesisVoice(identifier: voiceIdentifier) {
      voice = v
    } else {
      voice = Speaker.bestVoice()
    }
  }

  static func bestVoice() -> AVSpeechSynthesisVoice? {
    let english = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == "en-US" }
    func rank(_ v: AVSpeechSynthesisVoice) -> Int {
      switch v.quality {
      case .premium: return 3
      case .enhanced: return 2
      default: return 1
      }
    }
    return english.max { rank($0) < rank($1) } ?? AVSpeechSynthesisVoice(language: "en-US")
  }

  static func availableVoices() -> [AVSpeechSynthesisVoice] {
    AVSpeechSynthesisVoice.speechVoices()
      .filter { $0.language.hasPrefix("en") }
      .sorted { ($0.quality.rawValue, $0.name) > ($1.quality.rawValue, $1.name) }
  }

  /// A sentence for answer `id`. A new id drops whatever was playing.
  func enqueue(id: String, seq: Int, text: String, audio: Data? = nil) {
    if answerID != id { reset(for: id) }
    pending[seq] = Item(text: text, audio: audio)
    drain()
  }

  /// The server says the answer is complete.
  func markDone(id: String) {
    guard answerID == id else { return }
    answerDone = true
    finishIfIdle()
  }

  /// Settings screen: play a server-voice sample (MP3), cutting off any earlier sample.
  func previewAudio(_ data: Data) {
    reset(for: "preview-\(UUID().uuidString)")
    pending[0] = Item(text: "(voice sample)", audio: data)
    drain()
  }

  /// Settings screen: play a short sample in a given voice, cutting off any earlier sample.
  func preview(voiceIdentifier: String, rate: Float) {
    reset(for: "preview-\(UUID().uuidString)")
    let u = AVSpeechUtterance(string: "Hi, I'm your SakuVision voice. This is how I'll sound in your glasses.")
    u.voice = voiceIdentifier.isEmpty ? Speaker.bestVoice() : AVSpeechSynthesisVoice(identifier: voiceIdentifier)
    u.rate = max(AVSpeechUtteranceMinimumSpeechRate, min(rate, AVSpeechUtteranceMaximumSpeechRate))
    u.prefersAssistiveTechnologySettings = false
    synth.speak(u)
  }

  /// Speak something local (errors, status) as its own answer.
  func sayLocal(_ text: String) {
    let id = "local-\(UUID().uuidString)"
    enqueue(id: id, seq: 0, text: text)
    markDone(id: id)
  }

  func stop() {
    if isSpeaking { onLog?("speaker stop()") }
    halt()
    answerID = nil
    spokenText = ""
    pending.removeAll()
    isSpeaking = false
  }

  private func halt() {
    utterance = nil
    synth.stopSpeaking(at: .immediate)
    player?.stop()
    player = nil
    busy = false
  }

  private func reset(for id: String) {
    halt()
    answerID = id
    spokenText = ""
    pending.removeAll()
    nextSeq = 0
    answerDone = false
  }

  private func drain() {
    guard !busy, let item = pending.removeValue(forKey: nextSeq) else { return }
    let seq = nextSeq
    nextSeq += 1
    busy = true
    if !isSpeaking { speakingSince = Date() }
    isSpeaking = true
    spokenText += " " + item.text
    let route = AVAudioSession.sharedInstance().currentRoute.outputs.map { "\($0.portType.rawValue):\($0.portName)" }
      .joined(separator: ",")
    if let audio = item.audio {
      do {
        let p = try AVAudioPlayer(data: audio, fileTypeHint: AVFileType.mp3.rawValue)
        p.delegate = self
        p.prepareToPlay()
        player = p
        if p.play() {
          onLog?(String(format: "play seq=%d out=[%@] server audio %d B %.1fs \"%@\"", seq, route, audio.count,
                        p.duration, String(item.text.prefix(80))))
          return
        }
        onLog?("play seq=\(seq) failed to start (\(audio.count) B), using iPhone voice")
      } catch {
        onLog?("play seq=\(seq) decode failed: \(error.localizedDescription), using iPhone voice")
      }
      player = nil
    }
    let u = AVSpeechUtterance(string: item.text)
    u.voice = voice
    u.rate = rate
    u.prefersAssistiveTechnologySettings = false
    utterance = u
    onLog?("speak seq=\(seq) out=[\(route)] iPhone voice=\(voice?.identifier ?? "nil") \"\(item.text.prefix(80))\"")
    synth.speak(u)
  }

  private func finishIfIdle() {
    guard !busy, pending.isEmpty, answerDone, let id = answerID else { return }
    isSpeaking = false
    answerID = nil
    onFinished?(id)
  }

  fileprivate func itemEnded() {
    busy = false
    utterance = nil
    player = nil
    drain()
    if !busy {
      if pending.isEmpty && !answerDone {
        // Waiting for more sentences from the server.
        isSpeaking = false
      }
      finishIfIdle()
    }
  }
}

extension Speaker: AVAudioPlayerDelegate {
  nonisolated func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully flag: Bool) {
    Task { @MainActor in
      guard p === self.player else { return }
      if !flag { self.onLog?("server audio ended unsuccessfully") }
      self.itemEnded()
    }
  }

  nonisolated func audioPlayerDecodeErrorDidOccur(_ p: AVAudioPlayer, error: Error?) {
    Task { @MainActor in
      guard p === self.player else { return }
      self.onLog?("server audio decode error: \(error?.localizedDescription ?? "?")")
      self.itemEnded()
    }
  }
}

extension Speaker: AVSpeechSynthesizerDelegate {
  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
    // (no log: "speak seq=" already marks the start)
  }

  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    Task { @MainActor in
      // previews are spoken outside the queue; only queued sentences advance it
      guard utterance === self.utterance else { return }
      self.itemEnded()
    }
  }

  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
    // stop()/reset() already cleared the counters.
    // (stop()/reset() already logged and cleared the queue)
  }
}
