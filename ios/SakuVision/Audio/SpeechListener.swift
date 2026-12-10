import AVFoundation
import Combine
import Speech
import UIKit

/// On-device speech recognition from whatever input the audio session uses
/// (the glasses' HFP mic when connected).
///
/// - Endpointing (build 17): after a pause, Smart Turn (TurnDetector) judges from his voice
///   whether he finished; if not, it keeps waiting (up to `maxWait`). A loudness check keeps
///   it from ending while he is still making sound. Without the model: timers as before.
/// - Never goes deaf: any error, any final result, or 50 s of runtime restarts the
///   recognizer while `shouldRun` is true.
/// - The microphone (AVAudioEngine) keeps running between utterances; only the recognition
///   request is swapped. iOS suspends a background app the moment its recording stops, and
///   may refuse to start recording again from the background, so the engine stops only in
///   `stop()` or for an audio route change.
///
/// SFSpeechRecognizer is used (not iOS 26 SpeechAnalyzer) because this app is built
/// without a Mac and SFSpeechRecognizer's API is the one that can be written with
/// confidence. On-device recognition has no network latency.
@MainActor
final class SpeechListener: ObservableObject {
  @Published private(set) var isRunning = false
  @Published private(set) var partial = ""
  @Published private(set) var authorized = false

  /// First words of a new utterance were heard (used for barge-in and early frame capture).
  var onSpeechStarted: ((String) -> Void)?
  /// Partial text changed.
  var onPartial: ((String) -> Void)?
  /// A finished utterance.
  var onUtterance: ((String) -> Void)?

  var silenceSeconds: Double = 0.6
  /// Diagnostics.
  var onLog: ((String) -> Void)?

  private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
  private let engine = AVAudioEngine()
  private var request: SFSpeechAudioBufferRecognitionRequest?
  private var task: SFSpeechRecognitionTask?
  private var shouldRun = false
  private var silenceWork: DispatchWorkItem?
  private var recycleWork: DispatchWorkItem?
  private var restartWork: DispatchWorkItem?
  private var heardSomething = false
  /// The one extra wait after unfinished words was used for this utterance.
  private var extendedPause = false
  /// Bumped per recognition task so late callbacks from an old task are dropped.
  private var taskGeneration = 0
  private var tapInstalled = false
  /// The request the always-running microphone tap feeds (read on the audio thread).
  private let sink = RequestSink()
  /// The utterance's audio at 16 kHz for the turn model, and the "still making sound" check.
  private let turnAudio = TurnAudio()
  private var lastWordAt = Date()
  /// Longest pause before he is taken to be done, whatever the model says.
  var maxWait: Double = 2.5

  init() {
    // iOS stops the engine itself when the hardware format changes (e.g. glasses connect).
    NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
    ) { [weak self] _ in
      Task { @MainActor in
        // Only when iOS actually stopped the engine; a running engine needs nothing.
        guard let self, self.shouldRun, !self.engine.isRunning else { return }
        self.onLog?("audio engine stopped by iOS (configuration change): restarting microphone")
        self.routeChanged()
      }
    }
  }

  func requestAuthorization() async -> Bool {
    let status: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { cont in
      SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0) }
    }
    let mic = await AudioSessionController.requestPermissions()
    authorized = status == .authorized && mic
    return authorized
  }

  func start() {
    shouldRun = true
    if !isRunning { begin() }
  }

  func stop() {
    shouldRun = false
    end()
    stopEngine()
  }

  /// Drop whatever is half-heard and start a fresh utterance (e.g. after the assistant spoke).
  func reset() {
    guard shouldRun else { return }
    end()
    scheduleRestart(after: 0.05)
  }

  /// Audio route changed (glasses connected/disconnected): rebuild the engine tap.
  func routeChanged() {
    guard shouldRun else { return }
    end()
    stopEngine()
    scheduleRestart(after: 0.3)
  }

  /// Start the microphone if it is not running. On failure a retry is scheduled.
  private func startEngineIfNeeded() -> Bool {
    if engine.isRunning && tapInstalled { return true }
    AudioSessionController.shared.prepare()
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    guard format.channelCount > 0, format.sampleRate > 0 else {
      // Happens mid route change; try again shortly.
      scheduleRestart(after: 0.5)
      return false
    }
    if tapInstalled { input.removeTap(onBus: 0) }
    let sink = self.sink
    let turnAudio = self.turnAudio
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
      sink.append(buffer)
      turnAudio.append(buffer)
    }
    tapInstalled = true
    engine.prepare()
    do {
      try engine.start()
    } catch {
      let bg = UIApplication.shared.applicationState == .background
      NSLog("[SakuVision] audio engine start failed: \(error.localizedDescription)")
      onLog?("audio engine start failed\(bg ? " (in background)" : ""): \(error.localizedDescription)")
      let asc = AudioSessionController.shared
      if bg, Date().timeIntervalSince(asc.lastSwitchAt) < 8, !asc.hiFiBlockedInBackground {
        asc.hiFiBlockedInBackground = true
        onLog?("hi-fi switching off while locked (the mic could not restart after it)")
        asc.enterListenMode()
      }
      input.removeTap(onBus: 0)
      tapInstalled = false
      scheduleRestart(after: 1)
      return false
    }
    onLog?("microphone started")
    return true
  }

  private func stopEngine() {
    sink.set(nil)
    if engine.isRunning { engine.stop() }
    if tapInstalled {
      engine.inputNode.removeTap(onBus: 0)
      tapInstalled = false
    }
  }

  // MARK: - Internals

  private func begin() {
    guard authorized, let recognizer, recognizer.isAvailable else {
      onLog?("recognizer unavailable (authorized=\(authorized))")
      scheduleRestart(after: 2)
      return
    }
    let req = SFSpeechAudioBufferRecognitionRequest()
    req.shouldReportPartialResults = true
    req.addsPunctuation = true
    req.taskHint = .dictation
    // Names the recognizer got wrong on Dec 10 ("Cohen Claude code" for "the Claude Code").
    req.contextualStrings = ["Claude", "Claude Code", "Hey Claude", "SakuVision", "SakuApps", "Jarvis",
                             "Plex", "Kokoro", "Phonon", "Tailscale", "docker-host", "saku-server"]
    if recognizer.supportsOnDeviceRecognition {
      req.requiresOnDeviceRecognition = true
    }
    request = req

    guard startEngineIfNeeded() else { return }
    sink.set(req)

    taskGeneration += 1
    let gen = taskGeneration
    heardSomething = false
    extendedPause = false
    partial = ""
    turnAudio.reset()
    task = recognizer.recognitionTask(with: req) { [weak self] result, error in
      let text = result?.bestTranscription.formattedString
      let isFinal = result?.isFinal ?? false
      let failed = error != nil
      Task { @MainActor in
        self?.handle(gen: gen, text: text, isFinal: isFinal, failed: failed)
      }
    }
    isRunning = true

    // SFSpeechRecognizer tasks are not meant to run forever; recycle quietly.
    // If words are being heard at that moment, it waits 5 s more and checks again.
    armRecycle(after: 50)
  }

  private func armRecycle(after seconds: Double) {
    recycleWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      Task { @MainActor in
        guard let self, self.isRunning else { return }
        if self.heardSomething {
          self.armRecycle(after: 5)
        } else {
          self.end()
          self.scheduleRestart(after: 0.05)
        }
      }
    }
    recycleWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
  }

  private func handle(gen: Int, text: String?, isFinal: Bool, failed: Bool) {
    guard gen == taskGeneration else { return }
    if let text, !text.isEmpty, text != partial {
      if !heardSomething {
        heardSomething = true
        onSpeechStarted?(text)
      }
      partial = text
      onPartial?(text)
      extendedPause = false   // new words: a later unfinished pause may wait again
      armSilenceTimer()
    }
    if isFinal {
      finishUtterance()
    } else if failed {
      // Recognizer error (often "no speech" timeout): deliver anything heard, then restart.
      if heardSomething {
        finishUtterance()
      } else {
        end()
        scheduleRestart(after: 0.2)
      }
    }
  }

  private func armSilenceTimer() {
    lastWordAt = Date()
    scheduleCheck(after: firstCheck)
  }

  /// First look after the last word. While a photo is being taken the app raises
  /// silenceSeconds (the glasses mic drops out), so nothing ends before that.
  private var firstCheck: Double { silenceSeconds > 1.4 ? silenceSeconds : min(0.55, silenceSeconds) }

  private func scheduleCheck(after seconds: Double) {
    silenceWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      Task { @MainActor in self?.evaluateEnd() }
    }
    silenceWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, seconds), execute: work)
  }

  /// Is he done? Decided in steps so a thinking pause doesn't cut him off.
  private func evaluateEnd() {
    guard isRunning, heardSomething else { return }
    let sinceWord = Date().timeIntervalSince(lastWordAt)
    let sinceVoice = turnAudio.secondsSinceVoice()
    let quiet = min(sinceWord, sinceVoice)
    let unfinished = SpeechListener.looksUnfinished(partial)
    let cap = max(unfinished ? maxWait + 0.5 : maxWait, silenceSeconds + 0.6)
    // Background noise (TV, car) can look like "still making sound": words decide in the end.
    if quiet >= cap || sinceWord >= cap + 1.0 {
      onLog?(String(format: "end: %.1f s without words (limit)", sinceWord))
      finishUtterance()
      return
    }
    if sinceVoice < 0.25 {            // still making sound (words not transcribed yet)
      scheduleCheck(after: 0.25)
      return
    }
    if quiet < firstCheck {
      scheduleCheck(after: firstCheck - quiet)
      return
    }
    guard TurnDetector.shared.isReady else {
      // Old behaviour: silenceSeconds, plus 1.4 s once after unfinished words.
      if quiet >= silenceSeconds && !(unfinished && quiet < silenceSeconds + 1.4) {
        finishUtterance()
      } else {
        scheduleCheck(after: 0.3)
      }
      return
    }
    let gen = taskGeneration
    let wordMark = lastWordAt
    let samples = turnAudio.snapshot()
    TurnDetector.shared.probability(samples) { [weak self] p in
      Task { @MainActor in
        guard let self, gen == self.taskGeneration, self.isRunning, self.lastWordAt == wordMark else { return }
        guard let p else {
          if quiet >= self.silenceSeconds && !unfinished { self.finishUtterance() } else { self.scheduleCheck(after: 0.3) }
          return
        }
        let done = !unfinished && (p >= 0.85 || (p >= 0.5 && quiet >= self.silenceSeconds))
        self.onLog?(String(format: "turn p=%.2f after %.1f s%@ -> %@", p, quiet,
                           unfinished ? " (unfinished words)" : "", done ? "done" : "waiting"))
        if done { self.finishUtterance() } else { self.scheduleCheck(after: 0.35) }
      }
    }
  }

  /// Sentence obviously not finished: a lone word, or it ends on a word that needs more after it.
  static func looksUnfinished(_ text: String) -> Bool {
    let words = text.lowercased()
      .components(separatedBy: CharacterSet.letters.union(CharacterSet(charactersIn: "'\u{2019}")).inverted)
      .filter { !$0.isEmpty }
    guard let last = words.last else { return false }
    if text.trimmingCharacters(in: .whitespaces).hasSuffix("?") || (text.hasSuffix(".") && words.count > 2) {
      return false
    }
    if words.count == 1 && !["yes", "no", "yeah", "nope", "stop", "thanks", "okay", "ok", "cancel", "never"]
      .contains(last) { return true }
    let dangling: Set<String> = [
      "to", "the", "a", "an", "and", "or", "but", "of", "for", "with", "from", "in", "on", "at", "is", "are",
      "was", "can", "could", "would", "should", "will", "do", "does", "did", "my", "your", "if", "so",
      "because", "about", "like", "i", "i'm", "it's", "what's", "how", "what", "where", "when", "why",
      "who", "which", "that's", "um", "uh", "prefer", "want", "need", "think", "maybe", "then", "than",
    ]
    return dangling.contains(last)
  }

  private func finishUtterance() {
    let text = partial.trimmingCharacters(in: .whitespacesAndNewlines)
    if !text.isEmpty { onLog?("heard: \"\(text.prefix(80))\"") }
    end()
    if !text.isEmpty { onUtterance?(text) }
    scheduleRestart(after: 0.05)
  }

  private func end() {
    silenceWork?.cancel()
    silenceWork = nil
    recycleWork?.cancel()
    recycleWork = nil
    taskGeneration += 1
    sink.set(nil)
    task?.cancel()
    task = nil
    request?.endAudio()
    request = nil
    isRunning = false
    heardSomething = false
    partial = ""
  }

  private func scheduleRestart(after seconds: Double) {
    restartWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      Task { @MainActor in
        guard let self, self.shouldRun, !self.isRunning else { return }
        self.begin()
      }
    }
    restartWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
  }
}

/// Hands microphone buffers (audio thread) to the current recognition request (main actor).
private final class RequestSink: @unchecked Sendable {
  private let lock = NSLock()
  private var request: SFSpeechAudioBufferRecognitionRequest?

  func set(_ r: SFSpeechAudioBufferRecognitionRequest?) {
    lock.lock()
    request = r
    lock.unlock()
  }

  func append(_ buffer: AVAudioPCMBuffer) {
    lock.lock()
    let r = request
    lock.unlock()
    r?.append(buffer)
  }
}
