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
  /// Log his words as they come (build 21). The app turns this on only while he is talking to
  /// Claude (after a tap or the wake word, or during an answer), never for idle chatter that the
  /// wake-word mic happens to hear.
  var logWords = false
  /// Is this text addressed to Claude (starts with the wake word)? Used to decide whether a
  /// finished utterance heard while idle may be logged in full.
  var isAddressed: ((String) -> Bool)?

  /// Words kept from before the recognizer restarted (build 21). After a pause of ~1.5-2 s the
  /// iPhone recognizer starts a new transcription that leaves out everything said before the
  /// pause (seen in the Dec 10 log; known iOS 17+ behaviour), so the app keeps them itself.
  private var committed = ""
  /// The recognizer's own current text and where its first word sits in the audio.
  private var segmentText = ""
  private var segmentStart: TimeInterval = 0
  /// What the word log has already written for this utterance.
  private var loggedText = ""
  private var wordLogWork: DispatchWorkItem?

  private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
  /// Replaced with a fresh one after every route change (build 18): reusing the old engine
  /// after the glasses switched HFP -> A2DP crashed the app (build 17, Dec 10) while
  /// installing the tap with a stale format.
  private var engine = AVAudioEngine()
  private var configObserver: NSObjectProtocol?
  private var request: SFSpeechAudioBufferRecognitionRequest?
  private var task: SFSpeechRecognitionTask?
  private var shouldRun = false
  private var silenceWork: DispatchWorkItem?
  private var recycleWork: DispatchWorkItem?
  private var restartWork: DispatchWorkItem?
  private(set) var heardSomething = false
  /// The one extra wait after unfinished words was used for this utterance.
  private var extendedPause = false
  /// Bumped per recognition task so late callbacks from an old task are dropped.
  private var taskGeneration = 0
  private var tapInstalled = false
  private var formatRetries = 0
  /// The microphone has failed to start since this moment (build 22: a deaf mic is announced
  /// with a sound; on Dec 11 it was silently deaf for ~28 s with the phone locked).
  private var deafSince: Date?
  private var deafAlertAt = Date.distantPast
  /// The request the always-running microphone tap feeds (read on the audio thread).
  private let sink = RequestSink()
  /// The utterance's audio at 16 kHz for the turn model, and the "still making sound" check.
  private let turnAudio = TurnAudio()
  private var lastWordAt = Date()
  /// Longest pause before he is taken to be done, whatever the model says.
  var maxWait: Double = 2.5

  init() {
    observeEngine()
  }

  private func observeEngine() {
    if let o = configObserver { NotificationCenter.default.removeObserver(o) }
    let current = engine
    // iOS stops the engine itself when the hardware format changes (e.g. glasses connect).
    configObserver = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange, object: current, queue: .main
    ) { [weak self] _ in
      Task { @MainActor in
        // Only when iOS actually stopped the engine; a running engine needs nothing.
        guard let self, self.shouldRun, self.engine === current, !current.isRunning else { return }
        self.onLog?("audio engine stopped by iOS (configuration change): restarting microphone"
                    + (MicKeepAlive.shared.isRecording ? " [keep-alive still recording]" : ""))
        self.routeChanged()
      }
    }
  }

  /// Throw the old engine away and make a new one (its input node then reads the current
  /// hardware format instead of a cached one).
  private func renewEngine() {
    stopEngine()
    engine = AVAudioEngine()
    observeEngine()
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

  /// Stop the microphone for an audio-session change (build 22); routeChanged() restarts it.
  func pauseForSessionChange() {
    end()
    stopEngine()
  }

  /// Audio route changed (glasses connected/disconnected): rebuild the engine tap.
  func routeChanged() {
    guard shouldRun else { return }
    end()
    renewEngine()
    scheduleRestart(after: 0.5)
  }

  /// Start the microphone if it is not running. On failure a retry is scheduled.
  private func startEngineIfNeeded() -> Bool {
    if engine.isRunning && tapInstalled { return true }
    AudioSessionController.shared.prepare()
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    let hw = input.inputFormat(forBus: 0)
    let sessionRate = AVAudioSession.sharedInstance().sampleRate
    // Installing a tap whose format doesn't match the hardware raises an exception that
    // kills the app. Mid route change these disagree: wait for them to settle.
    guard format.channelCount > 0, format.sampleRate > 0, hw.sampleRate > 0,
      format.sampleRate == hw.sampleRate, format.channelCount == hw.channelCount
    else {
      formatRetries += 1
      onLog?(String(format: "microphone format not settled (tap %.0f Hz, hw %.0f Hz, session %.0f Hz): retry",
                    format.sampleRate, hw.sampleRate, sessionRate))
      if formatRetries % 3 == 0 { renewEngine() }
      scheduleRestart(after: 0.4)
      return false
    }
    formatRetries = 0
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
      onLog?("audio engine start failed\(bg ? " (in background)" : ""): \(error.localizedDescription)"
             + (bg ? " [keep-alive recording: \(MicKeepAlive.shared.isRecording ? "yes" : "no")]" : ""))
      let asc = AudioSessionController.shared
      if bg, Date().timeIntervalSince(asc.lastSwitchAt) < 8, !asc.hiFiBlockedInBackground {
        asc.hiFiBlockedInBackground = true
        onLog?("hi-fi switching off while locked (the mic could not restart after it)")
      }
      input.removeTap(onBus: 0)
      tapInstalled = false
      if deafSince == nil { deafSince = Date() }
      var retry = 1.0
      if let since = deafSince, Date().timeIntervalSince(since) > 2, Date().timeIntervalSince(deafAlertAt) > 20 {
        // Tell him (a falling two-tone) and retry while it plays: iOS may allow starting the
        // microphone in the background while the app is playing audio (unproven; logged).
        deafAlertAt = Date()
        ThinkingSound.shared.micDeafAlert()
        onLog?(String(format: "MICROPHONE DEAF for %.0f s%@: alert sound played, retrying during it",
                      Date().timeIntervalSince(since), bg ? " (phone locked; it comes back when the app is on screen)" : ""))
        retry = 0.2
      }
      scheduleRestart(after: retry)
      return false
    }
    if let since = deafSince {
      onLog?(String(format: "microphone back after %.1f s deaf%@", Date().timeIntervalSince(since),
                    Date().timeIntervalSince(deafAlertAt) < 1 ? " (restarted while the alert played)" : ""))
      deafSince = nil
    }
    onLog?("microphone started")
    if UIApplication.shared.applicationState != .active, MicKeepAlive.shared.isRecording {
      onLog?("microphone restarted while locked with the keep-alive running")
      // Back on the glasses mic and running: the keep-alive is no longer needed.
      if AudioSessionController.shared.profile == .listen { MicKeepAlive.shared.stop(after: 3, "mic back on glasses") }
    }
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
    committed = ""
    segmentText = ""
    segmentStart = 0
    loggedText = ""
    turnAudio.reset()
    task = recognizer.recognitionTask(with: req) { [weak self] result, error in
      let text = result?.bestTranscription.formattedString
      let start = result?.bestTranscription.segments.first?.timestamp ?? 0
      let isFinal = result?.isFinal ?? false
      let failed = error != nil
      Task { @MainActor in
        self?.handle(gen: gen, text: text, start: start, isFinal: isFinal, failed: failed)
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

  private func handle(gen: Int, text: String?, start: TimeInterval, isFinal: Bool, failed: Bool) {
    guard gen == taskGeneration else { return }
    if let text, !text.isEmpty, text != segmentText {
      // Only while he is talking to Claude: idle wake-word listening relies on the recognizer
      // starting fresh, so "Hey Claude" after unrelated talk still begins the text.
      if logWords, SpeechListener.isRestart(old: segmentText, new: text, oldStart: segmentStart, newStart: start) {
        committed = SpeechListener.join(committed, segmentText)
        onLog?("recognizer restarted after a pause; kept the earlier words: \"\(segmentText)\" "
               + "(new text starts: \"\(text.prefix(60))\")")
      }
      segmentText = text
      segmentStart = start
      let full = SpeechListener.join(committed, text)
      if full != partial {
        if !heardSomething {
          heardSomething = true
          onSpeechStarted?(full)
        }
        partial = full
        onPartial?(full)
        scheduleWordLog()
        extendedPause = false   // new words: a later unfinished pause may wait again
        armSilenceTimer()
      }
    }
    if isFinal {
      finishUtterance(reason: "recognizer finished")
    } else if failed {
      // Recognizer error (often "no speech" timeout): deliver anything heard, then restart.
      if heardSomething {
        finishUtterance(reason: "recognizer stopped")
      } else {
        end()
        scheduleRestart(after: 0.2)
      }
    }
  }

  /// Did the recognizer start a new transcription (dropping the earlier words) rather than
  /// correct its current one? Audio timestamps decide when the recognizer gives them; otherwise
  /// the text does: a restart shares no opening word and is mostly new words.
  static func isRestart(old: String, new: String, oldStart: TimeInterval, newStart: TimeInterval) -> Bool {
    let o = words(old), n = words(new)
    guard !o.isEmpty, !n.isEmpty else { return false }
    if oldStart > 0, newStart > 0 {
      return newStart > oldStart + 0.5
    }
    if n.first == o.first { return false }
    // A restart's text is new speech; a correction keeps most of the old words.
    let oldSet = Set(o)
    let shared = n.filter { oldSet.contains($0) }.count
    if Double(shared) >= Double(n.count) * 0.5 { return false }
    // A correction usually keeps the length; a restart after several words is shorter.
    return n.count < o.count || o.count >= 2
  }

  static func words(_ s: String) -> [String] {
    s.lowercased().components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'\u{2019}")).inverted)
      .filter { !$0.isEmpty }
  }

  static func join(_ a: String, _ b: String) -> String {
    let a = a.trimmingCharacters(in: .whitespaces), b = b.trimmingCharacters(in: .whitespaces)
    if a.isEmpty { return b }
    if b.isEmpty { return a }
    return a + " " + b
  }

  /// Word log (build 21): at most every 0.5 s, only the words added since the last line
  /// ("+") or the whole text when the recognizer changed earlier words ("~").
  private func scheduleWordLog() {
    guard logWords, wordLogWork == nil else { return }
    let work = DispatchWorkItem { [weak self] in
      Task { @MainActor in
        guard let self else { return }
        self.wordLogWork = nil
        self.flushWordLog()
      }
    }
    wordLogWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
  }

  private func flushWordLog() {
    wordLogWork?.cancel()
    wordLogWork = nil
    guard logWords, !partial.isEmpty, partial != loggedText else { return }
    if !loggedText.isEmpty, partial.hasPrefix(loggedText) {
      onLog?("words + \"\(partial.dropFirst(loggedText.count).trimmingCharacters(in: .whitespaces))\"")
    } else {
      onLog?("words ~ \"\(partial)\"")
    }
    loggedText = partial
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
      finishUtterance(reason: String(format: "%.1f s without words", sinceWord))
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
        finishUtterance(reason: "pause (no turn model)")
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
          if quiet >= self.silenceSeconds && !unfinished {
            self.finishUtterance(reason: "pause (turn model failed)")
          } else {
            self.scheduleCheck(after: 0.3)
          }
          return
        }
        let done = !unfinished && (p >= 0.85 || (p >= 0.5 && quiet >= self.silenceSeconds))
        self.onLog?(String(format: "turn p=%.2f after %.1f s%@ -> %@", p, quiet,
                           unfinished ? " (unfinished words)" : "", done ? "done" : "waiting"))
        if done {
          self.finishUtterance(reason: String(format: "turn model %.2f", p))
        } else {
          self.scheduleCheck(after: 0.35)
        }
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

  private func finishUtterance(reason: String) {
    let text = partial.trimmingCharacters(in: .whitespacesAndNewlines)
    if !text.isEmpty {
      // Whole text (build 21; was the first 80 characters), but only when it was meant for Claude.
      if logWords || isAddressed?(text) == true {
        flushWordLog()
        onLog?("heard (\(reason)): \"\(text)\"")
      } else {
        onLog?("heard (\(reason)): \(SpeechListener.words(text).count) words, not for Claude (not logged)")
      }
    }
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
    committed = ""
    segmentText = ""
    segmentStart = 0
    loggedText = ""
    wordLogWork?.cancel()
    wordLogWork = nil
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
