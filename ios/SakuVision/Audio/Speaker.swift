import AVFoundation
import Combine

/// Speaks server sentences as they stream in, strictly in `seq` order, through the
/// shared audio session (the glasses speakers when connected).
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

  private let synth = AVSpeechSynthesizer()
  private var answerID: String?
  private var pending: [Int: String] = [:]
  private var nextSeq = 0
  private var inFlight = 0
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
  func enqueue(id: String, seq: Int, text: String) {
    if answerID != id { reset(for: id) }
    pending[seq] = text
    drain()
  }

  /// The server says the answer is complete.
  func markDone(id: String) {
    guard answerID == id else { return }
    answerDone = true
    finishIfIdle()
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
    synth.stopSpeaking(at: .immediate)
    answerID = nil
    spokenText = ""
    pending.removeAll()
    inFlight = 0
    isSpeaking = false
  }

  private func reset(for id: String) {
    synth.stopSpeaking(at: .immediate)
    answerID = id
    spokenText = ""
    pending.removeAll()
    nextSeq = 0
    inFlight = 0
    answerDone = false
  }

  private func drain() {
    while let text = pending.removeValue(forKey: nextSeq) {
      nextSeq += 1
      let u = AVSpeechUtterance(string: text)
      u.voice = voice
      u.rate = rate
      u.prefersAssistiveTechnologySettings = false
      inFlight += 1
      if !isSpeaking { speakingSince = Date() }
      isSpeaking = true
      spokenText += " " + text
      let route = AVAudioSession.sharedInstance().currentRoute.outputs.map { "\($0.portType.rawValue):\($0.portName)" }.joined(separator: ",")
      onLog?("speak seq=\(nextSeq - 1) out=[\(route)] voice=\(voice?.identifier ?? "nil") \"\(text.prefix(60))\"")
      synth.speak(u)
    }
  }

  private func finishIfIdle() {
    guard inFlight == 0, answerDone, let id = answerID else { return }
    isSpeaking = false
    answerID = nil
    onFinished?(id)
  }

  fileprivate func utteranceEnded() {
    inFlight = max(0, inFlight - 1)
    if inFlight == 0 {
      if pending.isEmpty && !answerDone {
        // Waiting for more sentences from the server.
        isSpeaking = false
      }
      finishIfIdle()
    }
  }
}

extension Speaker: AVSpeechSynthesizerDelegate {
  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
    Task { @MainActor in self.onLog?("utterance started") }
  }

  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    Task { @MainActor in
      self.onLog?("utterance finished")
      self.utteranceEnded()
    }
  }

  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
    // stop()/reset() already cleared the counters.
    Task { @MainActor in self.onLog?("utterance cancelled") }
  }
}
