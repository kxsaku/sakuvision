import AVFoundation
import AudioToolbox
import Foundation
import Combine
import MediaPlayer
import UIKit

/// The conversation loop:
///   wake (glasses tap / capture button / wake word / in-app button / headset tap)
///   -> camera frame is grabbed and uploaded while you are still talking
///   -> on-device speech recognition ends the utterance after a short silence
///   -> `ask` goes to the server; sentences stream back and are spoken as they arrive
///   -> follow-up window: keep talking without another tap.
@MainActor
final class AppModel: ObservableObject {
  enum Phase: String {
    case idle = "Ready"
    case listening = "Listening"
    case thinking = "Thinking"
    case speaking = "Speaking"
  }

  /// A voice engine on the SakuVoice server (saku-server GPU).
  struct VoiceEngine: Identifiable, Equatable {
    struct Voice: Identifiable, Equatable {
      let id: String
      let name: String
    }
    let id: String
    let name: String
    let device: String
    let voices: [Voice]
    let running: Bool
  }

  /// An expert mode from the server (modes.json): extra instructions + suggested questions.
  struct ExpertMode: Identifiable, Equatable {
    let id: String
    let name: String
    let quick: [String]
  }

  struct Line: Identifiable {
    let id = UUID()
    let fromUser: Bool
    var text: String
    /// Pictures Claude looked at for this question (shown under it; tap to view).
    var images: [SeenImage] = []
    /// Delivery note under one of his messages ("Waiting to send", "Not sent"); nil once delivered.
    var status: String? = nil
  }

  struct SeenImage: Identifiable, Equatable {
    let id = UUID()
    let data: Data
    let label: String
  }

  @Published var settings: AppSettings {
    didSet {
      guard settings != oldValue else { return }
      settings.save()
      applySettings()
    }
  }
  @Published private(set) var phase: Phase = .idle
  @Published private(set) var transcript: [Line] = []
  @Published private(set) var lastLatency: String = ""
  @Published private(set) var profileDaysLeft: Int? = ProvisioningInfo.daysLeft()
  /// Server voices (filled by `requestVoices()`); empty until the server answers.
  @Published private(set) var voiceEngines: [VoiceEngine] = []
  /// Shown under the voice pickers ("Loading Ming...", errors).
  @Published private(set) var voiceStatus = ""
  /// Expert modes (Mechanic, HVAC, ...), sent by the server on connect.
  @Published private(set) var modes: [ExpertMode] = []
  private var previewReq = ""
  private var selectedEngine = ""

  let server: ServerLink
  let glasses = GlassesManager()
  let phoneCamera = PhoneCamera()
  let listener = SpeechListener()
  let speaker = Speaker()
  let live = LiveFeed()

  /// Accepting an utterance without a wake word until this time.
  private var armedUntil = Date.distantPast
  /// The listening ping already played for the wake word in this utterance.
  private var wakeChimed = false
  private var wakeChimeTask: Task<Void, Never>?
  private var currentAskID: String?
  /// The question waiting for the server's receipt (build 21). Kept until "ack" arrives and
  /// resent after every reconnect, with the same id, so the server never answers it twice.
  private struct Outgoing {
    let id: String
    var text: String
    var lineIDs: [UUID]
    let createdAt: Date
    var useFrame: Bool
    var toldOffline = false
  }
  private var outgoing: Outgoing?
  /// Sentences of the current answer already received (a replay after a reconnect may repeat some).
  private var receivedSeqs: Set<Int> = []
  private var answerComplete = false
  /// Log lines made while the link was down; sent once it is back (the Dec 10 outage lost them).
  private var pendingLogs: [String] = []
  /// He interrupted with "Hey Claude": his question is what follows the phrase, and the glasses
  /// stay on the iPhone mic until he finishes it (switching back would cut him off).
  private var wakeBarge = false
  private var wakeBargeTask: Task<Void, Never>?
  private var askSentAt = Date()
  /// Build 22 stitching: the text of the question in progress, when he started speaking last,
  /// whether Claude already started a tool, and words he added while a tool was running.
  private var currentAskText = ""
  private var speechStartedAt = Date.distantPast
  /// When the live partial last changed (a stale partial means he is not mid-sentence: used to
  /// decide a background report may play even while the phase is still .listening).
  private var lastPartialAt = Date.distantPast
  private var toolStarted = false
  private var addendum = ""
  private var gapCheckScheduled = false
  /// No thinking sound while Claude prepares a greeting he did not ask for.
  private var quietThinking = false
  /// Item 8 (Dec 11): Claude's reports after background work that arrived while he was busy;
  /// claimed as soon as he is not talking.
  private var pendingUpdates: [String] = []
  /// Build 28 (Dec 18): streamed parts (say/done/working/error) of a background report that has
  /// NOT been claimed yet are kept here by id instead of being dropped as "id mismatch". When the
  /// report is claimed they are played in order; a reconnect-safe resume then fills any gap.
  private var reportBuffer: [String: [[String: Any]]] = [:]
  /// When the oldest waiting report started waiting (for the escape hatch + self-heal timers).
  private var reportWaitStart: Date?
  /// One retry chain for claimPendingUpdate at a time (several call sites must not stack timers).
  private var reportRetryScheduled = false
  /// Item 8: he cut in while Claude was WORKING (tool running). The work is not stopped: what he
  /// says is added to it ("add"), unless it means stop. Messages for that turn wait meanwhile.
  private var softBargeID: String?
  private var heldMessages: [[String: Any]] = []
  private var watchdog: DispatchWorkItem?
  private var stateTimer: Timer?
  private var frameSentForWake = false
  private var frameInFlight = false
  /// A full-resolution still photo is being taken / when the last one was sent.
  private var photoInFlight = false
  private var lastPhotoAt = Date.distantPast
  private var photoUnused = false   // the server holds a photo no question has used yet
  private var started = false

  init() {
    var s = AppSettings.load()
    if s.silenceSeconds < 0.85 {   // 0.6 (old default) ended sentences at natural pauses
      s.silenceSeconds = 0.9
      s.save()
    }
    settings = s
    server = ServerLink(settings: s)
  }

  // MARK: - Startup

  func start() {
    guard !started else { return }
    started = true
    applySettings()
    AudioSessionController.shared.prepare()
    wire()
    glasses.start()
    server.start()
    setupRemoteCommands()
    Task {
      if await listener.requestAuthorization() {
        refreshListening()
        LocationService.shared.requestAuthorizationIfNeeded()
      } else {
        speaker.sayLocal("Microphone or speech permission is off. Turn it on in Settings.")
      }
    }
    stateTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
      Task { @MainActor in
        self?.profileDaysLeft = ProvisioningInfo.daysLeft()
        self?.sendState()
      }
    }
  }

  private func applySettings() {
    listener.silenceSeconds = settings.silenceSeconds
    AudioSessionController.shared.hiFiEnabled = settings.usesHiFiVoice
    ThinkingSound.shared.choice = settings.thinkingSoundName
    ThinkingSound.shared.volume = Float(settings.thinkingSoundVolume)
    ThinkingSound.shared.cuesEnabled = settings.activityCuesOn
    speaker.configure(voiceIdentifier: settings.voiceIdentifier, rate: settings.speechRate)
    server.update(settings: settings)
    refreshListening()
    selectEngineIfNeeded()
    applyCameraSource()
  }

  /// The iPhone camera runs only while it is the chosen camera (and the app is on screen).
  private func applyCameraSource() {
    guard started else { return }
    if settings.useCamera && settings.usesPhoneCamera && !inBackground {
      glasses.stopCamera()
      phoneCamera.start()
    } else if phoneCamera.running {
      phoneCamera.stop()
    }
  }

  /// Live view of the glasses camera on the phone screen (nothing is sent anywhere).
  func setLiveView(_ on: Bool) {
    guard live.on != on else { return }
    trace("live view \(on ? "on" : "off")")
    if on {
      glasses.holdCamera = true
      glasses.warmCamera()
      live.start { [weak self] in self?.glasses.decoder.latestImage(maxSide: 900) }
    } else {
      live.stop()
      glasses.holdCamera = false
      if phase == .idle { glasses.scheduleCameraStop(after: 3) }
    }
  }

  func setCameraSource(_ src: String) {
    guard (settings.cameraSource ?? "glasses") != src else { return }
    trace("camera source -> \(src)")
    settings.cameraSource = src
  }

  func setMode(_ id: String) {
    guard settings.mode != id else { return }
    trace("mode -> \(id)")
    settings.expertMode = id
  }

  var currentMode: ExpertMode? { modes.first { $0.id == settings.mode } }

  /// A suggested question tapped on screen: always with a full photo.
  func quickAsk(_ text: String) {
    if phase == .speaking || phase == .thinking { interrupt() }
    earcon()
    ask(text, forcePhoto: true)
  }

  // MARK: - Camera (glasses or iPhone)

  /// The app is closed / the phone is locked (only reachable with background mode on, or
  /// briefly while iOS lets the app finish).
  private var inBackground: Bool { UIApplication.shared.applicationState == .background }

  /// The iPhone camera only runs while the app is on screen; in the background the glasses
  /// camera is used instead.
  private var phoneCam: Bool { settings.usesPhoneCamera && !inBackground }
  private var cameraLabel: String { phoneCam ? "phone" : "glasses" }

  private func cameraFrame() async -> (Data, Int, Int)? {
    if phoneCam { return await phoneCamera.captureFrame() }
    return await glasses.captureFrame()
  }

  private func cameraPhoto(timeout: Double) async -> (Data, Int, Int)? {
    if phoneCam { return await phoneCamera.capturePhotoJPEG(timeout: timeout) }
    return await glasses.capturePhotoJPEG(timeout: timeout)
  }

  private func cameraNewest(maxAge: Double) -> (Data, Int, Int)? {
    phoneCam ? phoneCamera.newestFrame(maxAge: maxAge) : glasses.newestFrame(maxAge: maxAge)
  }

  // MARK: - App closed / reopened

  /// Called when the app leaves or returns to the screen.
  func sceneChanged(onScreen: Bool) {
    guard started else { return }
    trace(onScreen ? "app on screen" : "app closed / phone locked (keep working: \(settings.keepsRunning))")
    if onScreen {
      // A background (hvc1) glasses stream is no use on screen; the next question starts a fresh one.
      glasses.stopCamera()
      applyCameraSource()
    } else {
      // iOS pauses the iPhone camera and the glasses video stream anyway.
      if live.on { setLiveView(false) }
      if phoneCamera.running { phoneCamera.stop() }
      glasses.stopCamera()
    }
    refreshListening()
    sendState()
  }

  /// Keep the chosen engine loaded on the server (it unloads every other engine).
  private func selectEngineIfNeeded(force: Bool = false) {
    guard settings.usesServerVoice, server.isConnected, force || selectedEngine != settings.engine else { return }
    selectedEngine = settings.engine
    trace("selectVoice \(settings.engine)")
    server.send(["t": "selectVoice", "engine": settings.engine])
  }

  /// What the server should speak with (NSNull = the phone speaks the text itself).
  private var voicePayload: Any {
    guard settings.usesServerVoice else { return NSNull() }
    return ["engine": settings.engine, "voice": settings.serverVoice ?? "", "speed": settings.serverSpeed ?? 1.0]
  }

  // MARK: - Voices (Settings screen)

  func requestVoices() {
    server.send(["t": "voices"])
  }

  /// Settings closed (saved or cancelled): make sure the saved engine is the loaded one again.
  func settingsClosed() {
    selectEngineIfNeeded()
  }

  /// Play a sample of a server voice. Loading an engine can take up to a minute the first time.
  func previewServerVoice(engine: String, voice: String, speed: Double) {
    let name = voiceEngines.first { $0.id == engine }?.name ?? engine
    guard server.isConnected else {
      voiceStatus = "Not connected to the server."
      return
    }
    previewReq = UUID().uuidString
    speaker.stop()
    selectedEngine = engine
    voiceStatus = "Loading \(name)..."
    trace("preview \(engine)/\(voice) speed=\(speed)")
    server.send(["t": "preview", "reqId": previewReq, "engine": engine, "voice": voice, "speed": speed])
  }

  /// Diagnostics: mirrored to the server log (journalctl --user -u sakuvision).
  func trace(_ msg: String) {
    NSLog("[SakuVision] \(msg)")
    guard server.isConnected else {
      let f = DateFormatter()
      f.dateFormat = "HH:mm:ss"
      f.timeZone = TimeZone(identifier: "UTC")
      pendingLogs.append("[offline \(f.string(from: Date())) UTC] \(msg)")
      if pendingLogs.count > 400 { pendingLogs.removeFirst(pendingLogs.count - 400) }
      return
    }
    server.send(["t": "log", "msg": msg, "phase": phase.rawValue])
  }

  private func flushPendingLogs() {
    guard server.isConnected, !pendingLogs.isEmpty else { return }
    let lines = pendingLogs
    pendingLogs.removeAll()
    for l in lines { server.send(["t": "log", "msg": l, "phase": phase.rawValue]) }
  }

  private func wire() {
    speaker.onLog = { [weak self] in self?.trace($0) }
    AudioSessionController.shared.onLog = { [weak self] in self?.trace($0) }
    ThinkingSound.shared.onLog = { [weak self] in self?.trace($0) }
    LocationService.shared.onLog = { [weak self] in self?.trace($0) }
    AudioSessionController.shared.onBecameActive = { [weak self] in self?.appBecameActive() }
    speaker.beforeSpeaking = { done in AudioSessionController.shared.enterSpeakMode(done: done) }
    MicKeepAlive.shared.onLog = { [weak self] m in self?.trace(m) }
    listener.onLog = { [weak self] in self?.trace($0) }
    TurnDetector.shared.preload { [weak self] msg in
      Task { @MainActor in self?.trace(msg) }
    }
    glasses.onLog = { [weak self] in self?.trace($0) }
    phoneCamera.onLog = { [weak self] in self?.trace($0) }
    glasses.onTrigger = { [weak self] trig in
      self?.trace("trigger \(trig)")
      self?.wake()
    }
    glasses.onStateChange = { [weak self] in self?.sendState() }

    listener.onSpeechStarted = { [weak self] text in self?.speechStarted(text) }
    listener.onPartial = { [weak self] text in self?.partialHeard(text) }
    listener.onUtterance = { [weak self] text in self?.utterance(text) }

    speaker.onFinished = { [weak self] id in self?.answerSpoken(id) }

    server.onMessage = { [weak self] msg in self?.serverMessage(msg) }
    server.onConnected = { [weak self] in
      guard let self else { return }
      self.flushPendingLogs()
      self.sendState()
      self.selectEngineIfNeeded(force: true)
      self.deliverAfterReconnect()
    }
    listener.isAddressed = { AppModel.stripWakeWord($0) != nil }
    AudioSessionController.shared.onRouteOrInterruptionChange = { [weak self] in
      guard let self else { return }
      self.listener.routeChanged()
      self.speaker.routeChanged()
      let s = AVAudioSession.sharedInstance()
      self.trace("audio route in=[\(s.currentRoute.inputs.map { $0.portName }.joined(separator: ","))] "
        + "out=[\(s.currentRoute.outputs.map { "\($0.portType.rawValue):\($0.portName)" }.joined(separator: ","))]")
    }
  }

  // MARK: - Listening policy

  /// The recognizer runs when we might act on speech: always in wake-word mode,
  /// otherwise only while armed (after a tap / during the follow-up window) or while
  /// speaking (so the user can talk over an answer).
  private func refreshListening() {
    guard listener.authorized else { return }
    let wantListening: Bool
    switch phase {
    case .listening: wantListening = true
    case .speaking: wantListening = settings.voiceBargeIn || settings.alwaysListening
    case .thinking: wantListening = true   // build 22: he may keep talking (stitching)
    case .idle: wantListening = settings.alwaysListening || Date() < armedUntil
    }
    if wantListening { listener.start() } else { listener.stop() }
  }

  /// Thinking sound (build 22): while Claude thinks, or works between spoken lines; the
  /// "waiting" ticks while the question is not delivered; silent while he is talking.
  private func updateThinkingSound() {
    let ts = ThinkingSound.shared
    if reportWaitingDeadAir {
      // Item 3: a background report is queued but cannot play yet, and no one is talking.
      // A soft "waiting" cue so there is never dead air; it stops the moment the report plays.
      ts.start(.waiting)
      return
    }
    if listener.heardSomething && (phase == .thinking || phase == .listening) {
      ts.stop(fade: 0.15)   // he is talking (stitching): keep the mic clear
      return
    }
    switch phase {
    case .thinking:
      if quietThinking {
        ts.stop(fade: 0.1)
        return
      }
      let waiting = (outgoing != nil && !server.isConnected) || outgoing?.toldOffline == true
      ts.start(waiting ? .waiting : .thinking)
    case .speaking:
      // Between spoken lines while a tool runs: back after 1.5 s of silence.
      if !answerComplete, !speaker.isPlayingItem, Date().timeIntervalSince(speaker.lastItemEndedAt) > 1.5 {
        ts.start(.thinking)
      } else if speaker.isPlayingItem || answerComplete {
        ts.stop(fade: 0.2)
      }
      if !answerComplete, !gapCheckScheduled {
        gapCheckScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
          guard let self else { return }
          self.gapCheckScheduled = false
          if self.phase == .speaking { self.updateThinkingSound() }
        }
      }
    default:
      ts.stop(fade: 0.25)
    }
  }

  private func appBecameActive() {
    let asc = AudioSessionController.shared
    if asc.heldInSpeakWhileLocked && phase != .speaking {
      asc.enterListenMode()
    }
    if phase == .idle { finishConversation() }
  }

  /// Back to waiting for "Hey Claude": hand the audio back (music may resume). The mic stops for
  /// a moment because iOS will not release a session whose microphone is running.
  private func finishConversation() {
    let asc = AudioSessionController.shared
    guard asc.canEndConversationNow else {
      asc.inConversation = false
      return
    }
    listener.pauseForSessionChange()
    asc.endConversation()
    listener.routeChanged()
  }

  private func set(_ p: Phase) {
    phase = p
    if p != .listening { wakeBarge = false }
    // Hi-fi only while Claude talks; any other phase needs the glasses mic back. Exception: he
    // just interrupted with "Hey Claude" and is still saying his question; switching now would
    // restart the mic and drop his words. The switch happens when the question is done.
    if p != .speaking && !(p == .listening && wakeBarge) { AudioSessionController.shared.enterListenMode() }
    // Word log only while he talks to Claude (see SpeechListener.logWords).
    listener.logWords = p != .idle
    // Conversation (build 22): exclusive audio from the first hi-fi switch until back to idle.
    if p == .idle {
      finishConversation()
      if !pendingUpdates.isEmpty {
        Task { @MainActor [weak self] in
          try? await Task.sleep(nanoseconds: 300_000_000)
          self?.claimPendingUpdate()
        }
      }
    } else {
      AudioSessionController.shared.inConversation = true
    }
    updateThinkingSound()
    refreshListening()
    sendState()
  }

  // MARK: - Wake

  /// Push-to-talk from any source. Tapping while it talks or thinks stops it.
  func wake() {
    switch phase {
    case .speaking, .thinking:
      if !softInterrupt() { interrupt() }
      arm(for: 10)
    case .listening:
      // Second tap while listening: cancel.
      armedUntil = .distantPast
      set(.idle)
      return
    case .idle:
      arm(for: 10)
    }
    earcon()
    sendFrameEarly()
  }

  private func arm(for seconds: Double) {
    AudioSessionController.shared.inConversation = true
    armedUntil = Date().addingTimeInterval(seconds)
    listener.reset()
    set(.listening)
    // Drop back to idle if nothing is said.
    let deadline = armedUntil
    Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000) + 200_000_000)
      guard let self, self.phase == .listening, self.armedUntil == deadline, self.listener.partial.isEmpty
      else { return }
      if self.softBargeID != nil {
        self.finishSoftBarge(nil)
        return
      }
      self.set(.idle)
    }
  }

  /// Grab a camera frame now and upload it while the user is still talking.
  private func sendFrameEarly() {
    // In the background the glasses send no video frames (build 6 test); only photos work there.
    guard settings.useCamera, server.isConnected, !inBackground else { return }
    frameSentForWake = true
    frameInFlight = true
    let started = Date()
    Task {
      defer { frameInFlight = false }
      let src = cameraLabel
      guard let frame = await cameraFrame() else { return }
      // never replace a sharper photo that was sent meanwhile
      guard lastPhotoAt < started else { return }
      trace("frame sent (\(src)) \(frame.0.count) bytes")
      server.send([
        "t": "frame", "jpeg": frame.0.base64EncodedString(), "src": src, "w": frame.1, "h": frame.2,
      ])
    }
  }

  // MARK: - Speech events

  /// Take a full still photo now and upload it while he is still talking.
  private func takePhoto(_ reason: String) {
    guard settings.useCamera, server.isConnected, !photoInFlight else { return }
    photoInFlight = true
    trace("photo: taking (\(reason))")
    // Taking the photo briefly interrupts the glasses mic; don't treat that gap as the end of
    // his sentence (it cut him off mid-sentence in build 9).
    let phone = phoneCam
    if !phone { listener.silenceSeconds = settings.silenceSeconds + 1.5 }
    Task { @MainActor in
      defer {
        photoInFlight = false
        listener.silenceSeconds = settings.silenceSeconds
      }
      // Photos took 2-7 s in the Dec 10 test; 5 s was too short.
      guard let p = await cameraPhoto(timeout: 9) else { return }
      lastPhotoAt = Date()
      photoUnused = true
      server.send(["t": "frame", "jpeg": p.0.base64EncodedString(), "src": phone ? "phone-photo" : "photo",
                   "w": p.1, "h": p.2])
      trace("photo sent (\(phone ? "phone" : "glasses")) \(p.0.count) bytes \(p.1)x\(p.2)")
    }
  }

  private func speechStarted(_ text: String) {
    speechStartedAt = Date()
    updateThinkingSound()
    bargeInIfNeeded(text)

    // A follow-up question (no new tap) also gets a fresh picture.
    if phase == .listening, !frameSentForWake, !frameInFlight {
      trace("follow-up: grabbing a frame")
      sendFrameEarly()
    }
  }

  /// While Claude speaks, only "Hey Claude" (or a tap) stops it (build 21, Brandon's choice).
  /// The phone mic hears Claude's own voice from the glasses, and the recognizer mishears it
  /// ("your" -> "you're", "recognition starts" -> "Cognition start" cut two answers on Dec 10),
  /// so plain talking no longer interrupts. Guards: whole words, still there 0.35 s later, and
  /// not while Claude's own sentence says "Claude".
  private func bargeInIfNeeded(_ text: String) {
    guard phase == .speaking, settings.voiceBargeIn, wakeBargeTask == nil,
      AppModel.textAfterInterruptPhrase(text) != nil
    else { return }
    if speaker.mentionsClaudeNow {
      trace("\"Hey Claude\" heard while my own sentence says Claude: ignored (tap to stop)")
      return
    }
    wakeBargeTask = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 350_000_000)
      guard let self else { return }
      self.wakeBargeTask = nil
      guard self.phase == .speaking, AppModel.textAfterInterruptPhrase(self.listener.partial) != nil else {
        self.trace("\"Hey Claude\" guess did not hold: not interrupting")
        return
      }
      guard !self.speaker.mentionsClaudeNow else {
        self.trace("\"Hey Claude\" heard while my own sentence says Claude: ignored (tap to stop)")
        return
      }
      self.trace("barge-in by \"Hey Claude\"")
      if !self.softInterrupt() { self.interrupt() }
      self.earcon()
      self.wakeBarge = true
      self.armedUntil = Date().addingTimeInterval(10)
      self.set(.listening)
    }
  }

  static let interruptPhrases = ["hey claude", "hey, claude", "okay claude", "okay, claude", "ok claude", "ok, claude"]

  /// The words after the LAST "Hey Claude" anywhere in the text (whole words), or nil if the
  /// phrase is not there. Echo of Claude's answer often comes before it in the same text.
  static func textAfterInterruptPhrase(_ text: String) -> String? {
    var best: Range<String.Index>?
    for p in interruptPhrases {
      var searchEnd = text.endIndex
      while let r = text.range(of: p, options: [.caseInsensitive, .backwards], range: text.startIndex..<searchEnd) {
        let beforeOK = r.lowerBound == text.startIndex || !text[text.index(before: r.lowerBound)].isLetter
        let afterOK = r.upperBound == text.endIndex
          || !(text[r.upperBound].isLetter || text[r.upperBound] == "'" || text[r.upperBound] == "\u{2019}")
        if beforeOK && afterOK {
          if best == nil || r.lowerBound > best!.lowerBound { best = r }
          break
        }
        searchEnd = r.lowerBound
      }
    }
    guard let best else { return nil }
    return String(text[best.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: " ,.!?").union(.whitespaces))
  }

  private func partialHeard(_ text: String) {
    lastPartialAt = Date()
    bargeInIfNeeded(text)
    // No photos from words any more (build 15): Claude decides from the conversation and asks the
    // server, which sends takePhoto / grabFrame (see serverMessage).
    // Wake-word mode: start the camera as soon as the wake word is heard.
    if settings.alwaysListening, phase == .idle, AppModel.stripWakeWord(text) != nil {
      listener.logWords = true   // he is talking to Claude from here on
      // Ping once the wake word is really there: the recognizer's first guesses are biased to
      // "Hey Claude" (contextual strings), so a guess must hold for a moment before the ping
      // (build 17 pinged on nearly anything starting with "hey").
      if !wakeChimed, wakeChimeTask == nil {
        wakeChimeTask = Task { @MainActor [weak self] in
          try? await Task.sleep(nanoseconds: 350_000_000)
          guard let self, !Task.isCancelled else { return }
          self.wakeChimeTask = nil
          guard !self.wakeChimed, self.phase == .idle, AppModel.stripWakeWord(self.listener.partial) != nil
          else { return }
          self.wakeChimed = true
          self.earcon()
        }
      }
      if !frameSentForWake { sendFrameEarly() }
    }
  }

  private func utterance(_ raw: String) {
    wakeChimeTask?.cancel()
    wakeChimeTask = nil
    let chimed = wakeChimed
    wakeChimed = false
    var text = raw
    defer { updateThinkingSound() }
    if phase == .thinking, stitchIfStillThinking(raw) { return }
    if softBargeID != nil {
      wakeBarge = false
      let words = AppModel.textAfterInterruptPhrase(raw) ?? AppModel.stripWakeWord(raw) ?? raw
      if words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, raw.lowercased().contains("claude") {
        arm(for: 10)   // just "Hey Claude": wait for what he wants to say (the work keeps running)
        return
      }
      finishSoftBarge(words)
      return
    }
    if wakeBarge {
      // Interrupted with "Hey Claude": the question is what he said after it.
      wakeBarge = false
      let after = AppModel.textAfterInterruptPhrase(raw) ?? raw
      trace("question after \"Hey Claude\": \"\(after)\"")
      if after.isEmpty {
        arm(for: 10)   // just "Hey Claude": listen for the question (glasses mic again)
        return
      }
      ask(after)
      return
    }
    let armed = Date() < armedUntil || phase == .listening
    if !armed {
      guard settings.alwaysListening, let stripped = AppModel.stripWakeWord(raw) else {
        if phase == .idle { listener.logWords = false }
        return
      }
      text = stripped
      if text.isEmpty {
        // Just "hey claude": arm and wait for the question.
        if !chimed { earcon() }
        if !frameSentForWake { sendFrameEarly() }
        arm(for: 10)
        return
      }
    } else if let stripped = AppModel.stripWakeWord(raw), !stripped.isEmpty {
      text = stripped
    }
    ask(text)
  }

  /// Does this question ask about what he is looking at / pointing at (full photo), rather
  /// than something where a live video frame is enough?
  static func wantsPhoto(_ text: String) -> Bool {
    let t = text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
    let patterns = [
      #"what (am|are) (i|we) (looking|pointing|holding|seeing)"#,
      #"what('s| is) (this|that|it|here|in front)"#,
      #"\b(look|looking) at\b"#, #"\bcheck (out )?(what|this|that|it)\b"#,
      #"what do you see"#, #"(can|do) you see"#, #"what can you see"#,
      #"take a (picture|photo|pic|shot)"#, #"(picture|photo) of"#,
      #"\bread (this|that|it|the)\b"#, #"what does (this|that|it) say"#,
      #"in front of me"#, #"\bidentify\b"#, #"what (kind|type|brand|model|colou?r) (of |is )?"#,
      #"how many .* (are there|do you see|here)"#, #"\bzoom\b"#,
      // added after the Dec 10 test ("Can you read what it says on the back?", "Check now",
      // "Can you tell me what this is?" got only blurry video frames)
      // (narrow on purpose: "check the weather" / "read my email" must NOT take a photo)
      #"\bread (this|that|it|these|those|what|the (back|front|side|label|sign|text|screen))\b"#,
      #"\bcheck (now|again|this|that|it|these|those|what)\b"#, #"what does .* say"#, #"\blabel\b"#,
      #"\bsee (this|that|it|these|those|what|now)\b"#,
      #"what (this|that|these|those|it) (is|are|says)"#, #"\b(is|are) (this|that|these|those)\b"#,
      #"\b(how|what) about (now|this|that|these)\b"#, #"^(and |ok |okay )?(now|again|try again)\W*$"#,
      #"\b(this|that) (one|thing|thingy|item|object|sign|screen|text|tin|can|box|bottle)\b"#,
    ]
    return patterns.contains { t.range(of: $0, options: .regularExpression) != nil }
  }

  static func stripWakeWord(_ text: String) -> String? {
    let lower = text.lowercased()
    for w in AppSettings.wakeWords where lower.hasPrefix(w) {
      // whole words only ("claudette", "jarvis's" are not the wake word)
      if let next = lower.dropFirst(w.count).first, next.isLetter || next == "'" || next == "\u{2019}" { continue }
      let rest = text.dropFirst(w.count)
      return rest.trimmingCharacters(in: CharacterSet(charactersIn: " ,.!?").union(.whitespaces))
    }
    return nil
  }

  // MARK: - Ask / answer

  /// Sends words already shown in the chat (build 22 addendum) as a new message.
  private func askWithoutBubble(_ text: String) { ask(text, bubble: false) }

  func ask(_ text: String, forcePhoto: Bool = false, bubble: Bool = true) {
    // Lost-words audit (build 28): the exact, untruncated text going to the server for this turn.
    // Pair it with SpeechListener's "wordaudit captured" line (one grep) to prove no words were
    // lost between what was heard and what was asked. Pure logging.
    trace("wordaudit sent: \"\(text)\"")
    let line = Line(fromUser: true, text: text)
    if bubble {
      transcript.append(line)
      trimTranscript()
    }
    // Not delivered yet (offline): join it to the waiting question, sent as one under a new id.
    if let waiting = outgoing {
      server.send(["t": "cancel", "id": waiting.id])
      let merged = Outgoing(id: UUID().uuidString, text: waiting.text + " " + text,
                            lineIDs: waiting.lineIDs + [line.id], createdAt: waiting.createdAt,
                            useFrame: waiting.useFrame, toldOffline: waiting.toldOffline)
      outgoing = merged
      currentAskID = merged.id
      currentAskText = merged.text
      trace("ask joined to the undelivered one (\(merged.lineIDs.count) messages): \"\(text)\"")
      setStatus(merged.lineIDs, "Waiting to send")
      sendOutgoing()
      return
    }
    if let old = currentAskID { server.send(["t": "cancel", "id": old]) }
    let id = UUID().uuidString
    currentAskID = id
    askSentAt = Date()
    currentAskText = text
    toolStarted = false
    quietThinking = false
    receivedSeqs = []
    answerComplete = false
    let useFrame = settings.useCamera
    outgoing = Outgoing(id: id, text: text, lineIDs: [line.id], createdAt: Date(), useFrame: useFrame)
    trace("ask frameInFlight=\(frameInFlight) photoInFlight=\(photoInFlight) useFrame=\(useFrame): \"\(text.prefix(80))\"")
    if useFrame, !photoInFlight, !photoUnused, forcePhoto {
      takePhoto("quick question")
    }
    Task { @MainActor [weak self] in
      // Wait for the photo (up to 8 s: he asked to look, so a sharp picture is worth it)
      // or the first video frame (up to 4 s) that is on its way.
      let deadline = Date().addingTimeInterval(self?.photoInFlight == true ? 8 : 4)
      while let self, self.frameInFlight || self.photoInFlight, Date() < deadline {
        try? await Task.sleep(nanoseconds: 50_000_000)
      }
      guard let self, self.currentAskID == id else { return }
      if useFrame {
        let photoAge = Date().timeIntervalSince(self.lastPhotoAt)
        if self.photoUnused && photoAge < 10 {
          self.photoUnused = false
          self.trace(String(format: "ask uses photo (%.1f s old)", photoAge))
        } else if let f = self.cameraNewest(maxAge: 5) {
          // no photo: the newest video frame, taken as he finishes asking
          self.trace("ask uses \(self.cameraLabel) video frame \(f.0.count) bytes \(f.1)x\(f.2)")
          self.server.send(["t": "frame", "jpeg": f.0.base64EncodedString(), "src": self.cameraLabel,
                            "w": f.1, "h": f.2])
        } else {
          self.trace("ask has no picture")
        }
      }
      self.sendOutgoing()
    }
    frameSentForWake = false
    armedUntil = .distantPast
    set(.thinking)
    // The 20 s "no answer" timer starts when the server confirms it has the question.
  }

  // MARK: - Stitching (build 22)

  /// He kept talking after his message was sent, before Claude's answer started: join the new
  /// words to it (one chat bubble) and ask again as one message, cancelling the first (its id is
  /// cancelled on the server, so it is never answered). If Claude already started a tool, the
  /// turn is NOT cancelled (no half-done actions); the words go in right after the answer.
  /// Guards against background talk: 2+ words, started within 6 s of sending, no wake word.
  private func stitchIfStillThinking(_ raw: String) -> Bool {
    if quietThinking, receivedSeqs.isEmpty {
      // He spoke while Claude was preparing a greeting: his words win (the greeting is cancelled).
      let words = AppModel.stripWakeWord(raw) ?? raw
      guard words.split(separator: " ").count >= 2 else { return false }
      trace("he spoke before the greeting: asking his question instead")
      ask(words)
      return true
    }
    guard let id = currentAskID, receivedSeqs.isEmpty, AppModel.stripWakeWord(raw) == nil else { return false }
    let extra = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let gap = speechStartedAt.timeIntervalSince(askSentAt)
    guard extra.split(separator: " ").count >= 2, gap < 6 else {
      trace(String(format: "words while thinking not added (%d words, started %.1f s after sending): \"%@\"",
                   extra.split(separator: " ").count, gap, extra))
      return false
    }
    if let i = transcript.lastIndex(where: { $0.fromUser }) { transcript[i].text += " " + extra }
    if toolStarted {
      addendum = addendum.isEmpty ? extra : addendum + " " + extra
      trace("words while Claude works: kept for right after the answer: \"\(extra)\"")
      return true
    }
    let joined = currentAskText + " " + extra
    trace("stitched: added to the message still being thought about: \"\(extra)\"")
    server.send(["t": "cancel", "id": id])
    let newID = UUID().uuidString
    currentAskID = newID
    currentAskText = joined
    receivedSeqs = []
    answerComplete = false
    let lineIDs = outgoing?.lineIDs ?? transcript.last(where: { $0.fromUser }).map { [$0.id] } ?? []
    outgoing = Outgoing(id: newID, text: joined, lineIDs: lineIDs, createdAt: outgoing?.createdAt ?? askSentAt,
                        useFrame: false, toldOffline: outgoing?.toldOffline ?? false)
    sendOutgoing()
    return true
  }

  // MARK: - Delivery (build 21)

  /// Send the waiting question (again). Without a receipt within 3 s the link is taken as dead:
  /// reconnect at once; the question goes out again as soon as the link is back.
  private func sendOutgoing() {
    guard let o = outgoing else { return }
    let age = Int(Date().timeIntervalSince(o.createdAt))
    if server.isConnected {
      server.send(["t": "ask", "id": o.id, "text": o.text, "useFrame": o.useFrame && age < 10,
                   "voice": voicePayload, "mode": settings.mode, "age": age, "have": receivedSeqs.max() ?? -1])
    }
    let id = o.id
    Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 3_000_000_000)
      guard let self, let o = self.outgoing, o.id == id else { return }
      self.trace("no receipt for the question after 3 s: reconnecting (it stays queued)")
      self.setStatus(o.lineIDs, "Waiting to send")
      if !o.toldOffline {
        self.outgoing?.toldOffline = true
        self.speaker.sayLocal("I lost the connection. I'll send it when it's back.")
      }
      self.updateThinkingSound()
      self.server.forceReconnect(reason: "No receipt from the server")
    }
  }

  private func deliverAfterReconnect() {
    if let o = outgoing {
      trace("connection back: sending the waiting question (\(Int(Date().timeIntervalSince(o.createdAt))) s old)")
      sendOutgoing()
    } else if let id = currentAskID, !answerComplete, phase == .thinking || phase == .speaking {
      let have = receivedSeqs.max() ?? -1
      trace("connection back mid-answer: asking for the rest after sentence \(have)")
      server.send(["t": "resume", "id": id, "have": have])
    }
  }

  private func setStatus(_ ids: [UUID], _ status: String?) {
    for i in transcript.indices where ids.contains(transcript[i].id) { transcript[i].status = status }
  }

  func interrupt() {
    trace("interrupt")
    addendum = ""
    ThinkingSound.shared.stop(fade: 0.1)
    if let id = currentAskID { server.send(["t": "cancel", "id": id]) }
    if let o = outgoing {
      // He stopped it before it was delivered: it will not be sent.
      setStatus(o.lineIDs, "Not sent")
      trace("undelivered question dropped (he interrupted)")
      outgoing = nil
    }
    currentAskID = nil
    watchdog?.cancel()
    speaker.stop()
  }

  private func startWatchdog(seconds: Double) {
    watchdog?.cancel()
    let id = currentAskID
    let work = DispatchWorkItem { [weak self] in
      Task { @MainActor in
        guard let self, self.currentAskID == id, self.phase == .thinking else { return }
        if !self.server.isConnected || self.outgoing != nil {
          // Link down: the answer is replayed after the reconnect; keep waiting.
          self.startWatchdog(seconds: 20)
          return
        }
        if self.quietThinking {
          // A greeting he did not ask for: give up silently.
          self.currentAskID = nil
          self.quietThinking = false
          self.trace("greeting: no answer in time, dropped silently")
          self.set(.idle)
          return
        }
        self.currentAskID = nil
        self.speaker.sayLocal("No answer from the server.")
        self.set(.idle)
      }
    }
    watchdog = work
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
  }

  private func serverMessage(_ m: [String: Any]) {
    guard let t = m["t"] as? String else { return }
    let id = m["id"] as? String
    if let sb = softBargeID, id == sb, ["say", "done", "error", "working"].contains(t) {
      heldMessages.append(m)   // he is talking over Claude's work: play it once he is done
      return
    }
    // Build 28: a background report we have queued but not yet claimed. Its streamed parts used to
    // be dropped here as "id mismatch" and only recovered by a resume scramble (often stranded in
    // pure silence). Keep them instead; claimPendingUpdate() plays them in order.
    if let id, id != currentAskID, reportBuffer[id] != nil, ["say", "done", "error", "working"].contains(t) {
      reportBuffer[id, default: []].append(m)
      return
    }
    switch t {
    case "ready", "modes":
      if let list = m["modes"] as? [[String: Any]] {
        modes = list.compactMap { d in
          guard let mid = d["id"] as? String else { return nil }
          return ExpertMode(id: mid, name: (d["name"] as? String) ?? mid, quick: (d["quick"] as? [String]) ?? [])
        }
        if !modes.contains(where: { $0.id == settings.mode }) && !modes.isEmpty { settings.expertMode = nil }
      }
      // Build 29: the server tells us which ambient bed to play; fetch + cache it, then hand the
      // local URL to ThinkingSound so the bed plays (and pause/resumes) from disk.
      if let bed = m["bed"] as? [String: Any],
        let name = bed["name"] as? String, let ver = bed["ver"] as? String,
        let base = settings.httpBaseURL {
        let token = settings.token
        Task { @MainActor in
          if let url = await BedSound.ensureCached(name: name, ver: ver, base: base, token: token) {
            ThinkingSound.shared.bedURL = url
          }
        }
      }
      // Build 30: the server also advertises the four per-activity cues (type/read/search/run);
      // fetch + cache each the same way, then hand the local URLs to ThinkingSound.
      if let cues = m["cues"] as? [String: Any], let base = settings.httpBaseURL {
        let token = settings.token
        Task { @MainActor in
          for (act, v) in cues {
            guard let d = v as? [String: Any],
              let name = d["name"] as? String, let ver = d["ver"] as? String else { continue }
            if let url = await BedSound.ensureCached(name: name, ver: ver, base: base, token: token) {
              ThinkingSound.shared.cueURLs[act] = url
            }
          }
        }
      }
    case "image":
      // A picture Claude looked at: attach it to the question it is answering.
      guard let b64 = m["jpeg"] as? String, let data = Data(base64Encoded: b64) else { return }
      let src = (m["src"] as? String) ?? "glasses"
      let label = ["glasses": "Glasses video frame", "photo": "Glasses photo",
                   "phone": "iPhone camera frame", "phone-photo": "iPhone photo"][src] ?? src
      let seen = SeenImage(data: data, label: label)
      if let i = transcript.lastIndex(where: { $0.fromUser }) {
        transcript[i].images.append(seen)
      } else {
        transcript.append(Line(fromUser: true, text: "", images: [seen]))
      }
      trace("picture Claude looked at shown in app (\(label), \(data.count) bytes)")
    case "takePhoto":
      // Claude decided it needs a sharp picture (fine print etc.).
      trace("Claude asked for a photo")
      takePhoto("Claude asked")
    case "grabFrame":
      // Claude wants to look and the server has no fresh frame.
      trace("Claude asked for a frame")
      Task { @MainActor in
        let src = cameraLabel
        guard let f = await cameraFrame() else {
          trace("grabFrame: no frame")
          return
        }
        server.send(["t": "frame", "jpeg": f.0.base64EncodedString(), "src": src, "w": f.1, "h": f.2])
        trace("frame sent on request (\(src)) \(f.0.count) bytes")
      }
    case "announce":
      // A message typed on the PC dashboard: spoken right away, interrupting whatever is playing.
      guard let id, let text = m["text"] as? String else { return }
      interrupt()
      currentAskID = id
      receivedSeqs = []
      answerComplete = false
      transcript.append(Line(fromUser: false, text: "From your PC: " + text))
      trimTranscript()
      trace("announce from PC: \"\(text.prefix(60))\"")
      set(.speaking)
      speaker.enqueue(id: id, seq: 0, text: text, audio: (m["audio"] as? String).flatMap { Data(base64Encoded: $0) })
      speaker.markDone(id: id)
    case "remoteAsk":
      // A question typed on the PC dashboard: its answer arrives like a spoken question's.
      guard let id, let text = m["text"] as? String else { return }
      if phase == .speaking || phase == .thinking { interrupt() }
      currentAskID = id
      askSentAt = Date()
      receivedSeqs = []
      answerComplete = false
      transcript.append(Line(fromUser: true, text: "(PC) " + text))
      trimTranscript()
      trace("question from PC: \"\(text.prefix(60))\"")
      armedUntil = .distantPast
      set(.thinking)
      startWatchdog(seconds: 20)
    case "ack":
      guard let id, let o = outgoing, o.id == id else { return }
      outgoing = nil
      setStatus(o.lineIDs, nil)
      trace(String(format: "question delivered (receipt after %.1f s)", Date().timeIntervalSince(o.createdAt)))
      updateThinkingSound()
      if phase == .thinking { startWatchdog(seconds: 20) }
    case "say":
      guard let id, id == currentAskID, let text = m["text"] as? String else {
        trace("say dropped (id mismatch: got \(id ?? "nil"), current \(currentAskID ?? "nil"))")
        return
      }
      let seq = (m["seq"] as? Int) ?? (m["seq"] as? NSNumber)?.intValue ?? 0
      guard !receivedSeqs.contains(seq) else { return }   // replayed after a reconnect
      receivedSeqs.insert(seq)
      ThinkingSound.shared.stop(fade: 0.15)
      watchdog?.cancel()
      if seq == 0 {
        lastLatency = String(format: "%.1f s to first word", Date().timeIntervalSince(askSentAt))
        transcript.append(Line(fromUser: false, text: text))
      } else if let last = transcript.indices.last, !transcript[last].fromUser {
        transcript[last].text += " " + text
      }
      if phase != .speaking { set(.speaking) }
      let audio = (m["audio"] as? String).flatMap { Data(base64Encoded: $0) }
      if audio == nil && settings.usesServerVoice { trace("say seq=\(seq) came without server audio") }
      speaker.enqueue(id: id, seq: seq, text: text, audio: audio)
    case "autoTurn":
      // Claude speaks first (build 22: greeting when the glasses go on). Only when idle: never
      // over a conversation; otherwise the server's turn is cancelled.
      guard let id else { return }
      if (m["why"] as? String) == "update" {
        // Item 8: Claude reporting back on its own (a background job finished). Never dropped:
        // spoken now if he is not talking, otherwise buffered and spoken as soon as he is free.
        if id == currentAskID {
          // The server re-notified a report we are already playing: resume carries it, ignore.
          trace("report \(id) re-notified; already playing it")
          return
        }
        if !pendingUpdates.contains(id) { pendingUpdates.append(id) }
        if reportBuffer[id] == nil { reportBuffer[id] = [] }   // start keeping its streamed parts
        trace("Claude is reporting back on its own (\(id)): \(canTakeUpdateNow ? "speaking it now" : "buffering until he is free")")
        claimPendingUpdate()
        return
      }
      guard phase == .idle, currentAskID == nil, outgoing == nil else {
        trace("greeting skipped: busy (\(phase.rawValue))")
        server.send(["t": "cancel", "id": id])
        return
      }
      trace("greeting from Claude (\((m["why"] as? String) ?? "auto"))")
      currentAskID = id
      askSentAt = Date()
      currentAskText = ""
      receivedSeqs = []
      answerComplete = false
      toolStarted = false
      quietThinking = true
      armedUntil = .distantPast
      set(.thinking)
      startWatchdog(seconds: 30)
    case "addAsked":
      // Item 8: the turn he added to had already ended; his words were asked as a new question.
      guard let id, id == currentAskID, let nid = m["newId"] as? String else { return }
      currentAskID = nid
      receivedSeqs = []
      answerComplete = false
      toolStarted = false
      askSentAt = Date()
      trace("his added words became a new question (the work had finished)")
    case "phoneRequest":
      // The voice Claude's location tool (build 22): GPS + Apple Maps on this phone.
      guard let rid = m["reqId"] as? String else { return }
      let kind = (m["kind"] as? String) ?? "?"
      trace("location request: \(kind) \((m["query"] as? String) ?? (m["destination"] as? String) ?? "")")
      Task { @MainActor in
        var r = await LocationService.shared.handle(m)
        r["t"] = "phoneReply"
        r["reqId"] = rid
        self.server.send(r)
        self.trace("location \(kind): ok=\((r["ok"] as? Bool) == true)\((r["error"] as? String).map { " (" + $0 + ")" } ?? "")")
      }
    case "working":
      guard id == currentAskID else { return }
      toolStarted = true
      // Build 30: a short cue for what I'm doing (type/read/search/run), under the bed. Not while
      // I'm speaking a line (it would clash with my voice); the cue is debounced inside playCue.
      if let act = m["act"] as? String, !speaker.isPlayingItem {
        ThinkingSound.shared.playCue(act)
      }
      updateThinkingSound()
      startWatchdog(seconds: 180)  // tool work can take a while
    case "done":
      trace("done \(id ?? "nil") phase=\(phase.rawValue)")
      guard let id, id == currentAskID else { return }
      answerComplete = true
      updateThinkingSound()
      watchdog?.cancel()
      speaker.markDone(id: id)
      if phase == .thinking {
        // Answer with no speakable text.
        if id.hasPrefix("bg-") {
          // Build 28: a background report with nothing to say still has to be acked, or the
          // server keeps re-notifying it (it only counts a report done once the phone plays it).
          server.send(["t": "played", "id": id])
          trace("report \(id) had nothing to say; acked to the server")
        }
        currentAskID = nil
        followUp()
      }
    case "error":
      if id == nil || id == currentAskID {
        watchdog?.cancel()
        currentAskID = nil
        let text = (m["text"] as? String) ?? "Something went wrong."
        transcript.append(Line(fromUser: false, text: text))
        speaker.sayLocal(text)
        set(.speaking)
      }
    case "voices":
      let list = (m["engines"] as? [[String: Any]]) ?? []
      voiceEngines = list.compactMap { e in
        guard let id = e["id"] as? String else { return nil }
        let voices = ((e["voices"] as? [[String: Any]]) ?? []).compactMap { v -> VoiceEngine.Voice? in
          guard let vid = v["id"] as? String else { return nil }
          return VoiceEngine.Voice(id: vid, name: (v["name"] as? String) ?? vid)
        }
        return VoiceEngine(id: id, name: (e["name"] as? String) ?? id, device: (e["device"] as? String) ?? "",
                           voices: voices, running: (e["state"] as? String) == "running")
      }
      if (m["ok"] as? Bool) == false { voiceStatus = "Voice server (saku-server) is not reachable." }
      trace("voices: \(voiceEngines.map { $0.id + ($0.running ? "*" : "") }.joined(separator: ","))")
    case "voiceSelected":
      let ok = (m["ok"] as? Bool) ?? false
      trace("voiceSelected \(m["engine"] as? String ?? "?") ok=\(ok) \(ok ? "" : (m["error"] as? String ?? ""))")
      if !ok { voiceStatus = "Couldn't load \(m["engine"] as? String ?? "voice"): \(m["error"] as? String ?? "")" }
    case "preview":
      guard (m["reqId"] as? String) == previewReq else { return }
      if let b64 = m["audio"] as? String, let data = Data(base64Encoded: b64) {
        voiceStatus = ""
        speaker.previewAudio(data)
      } else {
        voiceStatus = "That voice didn't load. Check the server log."
        trace("preview failed")
      }
    default:
      break
    }
  }

  private func answerSpoken(_ id: String) {
    // Build 28: a background report finished playing. Tell the server (it only counts a report as
    // heard once the phone acks it played; otherwise it re-delivers it). This is also what lets the
    // delete-guard record what he actually heard, so a stranded report can't confirm a deletion.
    if id.hasPrefix("bg-") {
      server.send(["t": "played", "id": id])
      trace("report \(id) finished playing; told the server")
    }
    // A local notice ("I lost the connection...") while a question waits is not the answer.
    if id.hasPrefix("local-"), outgoing != nil || (currentAskID != nil && phase == .thinking) {
      if phase != .speaking { AudioSessionController.shared.enterListenMode() }
      return
    }
    currentAskID = nil
    if !addendum.isEmpty {
      // Words he added while Claude was working: send them now as the next message.
      let extra = addendum
      addendum = ""
      trace("sending the words he added while Claude worked")
      askWithoutBubble("(He added this while you were working on his last message:) " + extra)
      return
    }
    followUp()
  }

  // MARK: - Item 8: background reports and talking while Claude works

  private var canTakeUpdateNow: Bool {
    guard currentAskID == nil, outgoing == nil, softBargeID == nil else { return false }
    if phase == .idle { return true }
    return phase == .listening && listener.partial.isEmpty && !wakeBarge
  }

  /// A background report is waiting and nothing is playing or being said: a short cue so there is
  /// never dead air (item 3). The sound is kept by updateThinkingSound while this stays true.
  private var reportWaitingDeadAir: Bool {
    guard !pendingUpdates.isEmpty else { return false }
    if speaker.isPlayingItem || listener.heardSomething { return false }
    switch phase {
    case .listening:
      // He left a stale partial (otherwise it would be claimable): no one is talking.
      return !listener.partial.isEmpty && Date().timeIntervalSince(lastPartialAt) >= 1.5
    case .speaking:
      // Wedged after the answer finished: nothing has played for a moment and the move back to
      // idle did not happen. (A turn still working keeps its normal thinking sound in the gaps.)
      return answerComplete && Date().timeIntervalSince(speaker.lastItemEndedAt) >= 2
    case .thinking, .idle:
      return false   // a turn is being answered, or the report is about to be claimed
    }
  }

  /// Play the oldest waiting background report if he is free; otherwise keep an audible cue going
  /// (item 3) and check again shortly, with two escape hatches so a report is never stranded:
  ///  - item 2: he left a stale partial (listening, no new words ~2 s) -> he is not mid-sentence.
  ///  - item 4 (self-heal): the phase is wedged past a timeout -> reset and play it.
  private func claimPendingUpdate() {
    guard let id = pendingUpdates.first else {
      reportWaitStart = nil
      updateThinkingSound()   // no report waiting: let the cue stop
      return
    }
    if canTakeUpdateNow { claimReport(id); return }

    if reportWaitStart == nil { reportWaitStart = Date() }
    let waited = Date().timeIntervalSince(reportWaitStart ?? Date())

    // Item 2 escape hatch: a stale partial means he stopped talking. Play the report (never while
    // he is still speaking: the partial must be unchanged for ~2 s).
    if waited >= 4, phase == .listening, currentAskID == nil, outgoing == nil, softBargeID == nil,
       !wakeBarge, !listener.partial.isEmpty, Date().timeIntervalSince(lastPartialAt) >= 2 {
      trace(String(format: "report %@ waited %.0f s; stale partial %.0f s old: playing it now",
                   id, waited, Date().timeIntervalSince(lastPartialAt)))
      armedUntil = .distantPast
      listener.reset()
      claimReport(id)
      return
    }
    // Item 4 self-heal: the turn says it is done but we are still stuck in .speaking with nothing
    // playing (the move back to idle never happened). Drop the stuck turn and play the report.
    // Gated on answerComplete so a turn that is legitimately mid-work is never cut off.
    if waited >= 6, phase == .speaking, answerComplete, !speaker.isPlayingItem,
       Date().timeIntervalSince(speaker.lastItemEndedAt) >= 2 {
      trace(String(format: "report %@ waited %.0f s; speaking wedged after done: resetting to play it", id, waited))
      interrupt()
      claimReport(id)
      return
    }

    updateThinkingSound()   // item 3: keep the "waiting" cue on if it is dead air
    guard !reportRetryScheduled else { return }
    reportRetryScheduled = true
    Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 1_000_000_000)
      guard let self else { return }
      self.reportRetryScheduled = false
      self.claimPendingUpdate()
    }
  }

  /// Take the report: become its turn and play it. Anything buffered for it while we waited is
  /// played in order; a reconnect-safe resume then asks the server for any part we are missing.
  private func claimReport(_ id: String) {
    pendingUpdates.removeAll { $0 == id }
    reportWaitStart = nil
    trace("speaking Claude's report \(id)")
    currentAskID = id
    askSentAt = Date()
    currentAskText = ""
    receivedSeqs = []
    answerComplete = false
    toolStarted = false
    quietThinking = true
    armedUntil = .distantPast
    set(.thinking)   // stops the waiting cue (quietThinking: silent until a sentence arrives)
    startWatchdog(seconds: 120)
    let buffered = reportBuffer.removeValue(forKey: id) ?? []
    if !buffered.isEmpty {
      trace("playing \(buffered.count) buffered part(s) of report \(id)")
      for msg in buffered { serverMessage(msg) }
    }
    // Ask only for what we do not already have (the phone de-dups say by seq, so a resume that
    // repeats a buffered part is harmless).
    server.send(["t": "resume", "id": id, "have": receivedSeqs.max() ?? -1])
  }

  /// He cut in while Claude was working: stop the voice, keep the work running, listen.
  private func softInterrupt() -> Bool {
    guard let id = currentAskID, toolStarted, !answerComplete, outgoing == nil else { return false }
    trace("he cut in while Claude works: voice stopped, the work keeps running")
    softBargeID = id
    heldMessages = []
    addendum = ""
    ThinkingSound.shared.stop(fade: 0.1)
    watchdog?.cancel()
    speaker.stop()
    return true
  }

  static let stopPhrases = ["stop", "cancel", "never mind", "nevermind", "forget it", "abort", "stop that",
                            "stop it", "stop working", "quit", "hold on stop", "that's enough", "enough"]

  static func meansStop(_ text: String) -> Bool {
    let t = text.lowercased().filter { $0.isLetter || $0 == " " || $0 == "'" }
      .trimmingCharacters(in: .whitespaces)
    guard !t.isEmpty, t.split(separator: " ").count <= 5 else { return false }
    return stopPhrases.contains { t == $0 || t.hasPrefix($0 + " ") || t.hasSuffix(" " + $0) }
  }

  /// His words after a soft cut-in: stop the work only if they mean stop; otherwise add them.
  private func finishSoftBarge(_ words: String?) {
    guard let id = softBargeID else { return }
    softBargeID = nil
    let held = heldMessages
    heldMessages = []
    let text = (words ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if !text.isEmpty, AppModel.meansStop(text) {
      trace("he said stop (\"\(text)\"): stopping the work")
      currentAskID = id
      interrupt()
      set(.idle)
      return
    }
    if !text.isEmpty {
      transcript.append(Line(fromUser: true, text: text))
      trimTranscript()
      server.send(["t": "add", "id": id, "text": text, "newId": UUID().uuidString,
                   "voice": voicePayload, "mode": settings.mode])
      trace("added his words to the running work: \"\(text)\"")
    } else {
      trace("nothing said after the cut-in: back to Claude's work")
    }
    currentAskID = id
    set(.thinking)
    startWatchdog(seconds: 180)
    for msg in held { serverMessage(msg) }
  }

  private func followUp() {
    if !phoneCam { glasses.scheduleCameraStop(after: settings.cameraIdleSeconds) }
    armedUntil = Date().addingTimeInterval(settings.followUpSeconds)
    listener.reset()
    set(settings.followUpSeconds > 0 ? .listening : .idle)  // follow-up without a new tap
    let deadline = armedUntil
    Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: UInt64(max(0, deadline.timeIntervalSinceNow) * 1_000_000_000) + 200_000_000)
      guard let self, self.armedUntil == deadline, self.phase == .listening, self.listener.partial.isEmpty
      else { return }
      self.set(.idle)
    }
  }

  private func trimTranscript() {
    if transcript.count > 40 { transcript.removeFirst(transcript.count - 40) }
  }

  // MARK: - State reporting

  func sendState() {
    guard server.isConnected else { return }
    server.send([
      "t": "state",
      "glasses": glasses.snapshot(),
      "app": [
        "listening": listener.isRunning,
        "mode": settings.alwaysListening ? "wake" : "tap",
        "keepRunning": settings.keepsRunning,
        "phase": phase.rawValue,
        "glassesMic": AudioSessionController.shared.usingGlassesMic,
        "profileDaysLeft": profileDaysLeft.map { $0 as Any } ?? NSNull(),
        "background": UIApplication.shared.applicationState == .background,
        "camera": settings.usesPhoneCamera ? "phone" : "glasses",
        "phoneCameraRunning": phoneCamera.running,
        "expertMode": settings.mode,
        "voice": voicePayload,
        "build": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?",
        "greeting": settings.greets,
      ],
    ])
  }

  // MARK: - Feedback and fallback triggers

  private func earcon() {
    // Played through our own audio session (system sounds are muted while the mic records).
    Chime.shared.play()
  }

  /// Fallback trigger: when no DAT session holds the touchpad, a tap on the glasses acts
  /// like a headset play/pause button. Not guaranteed to reach a non-media app; harmless if not.
  private func setupRemoteCommands() {
    let c = MPRemoteCommandCenter.shared()
    for command in [c.togglePlayPauseCommand, c.playCommand, c.pauseCommand] {
      command.isEnabled = true
      let name = command === c.togglePlayPauseCommand ? "togglePlayPause" : command === c.playCommand ? "play" : "pause"
      command.addTarget { [weak self] _ in
        Task { @MainActor in
          guard let self else { return }
          self.trace("remote command \(name) (other audio playing=\(AVAudioSession.sharedInstance().isOtherAudioPlaying))")
          // Switching hi-fi <-> glasses mic makes iOS send "pause" (like headphones unplugged);
          // build 18 took that for a tap and cancelled the follow-up listening. Ignore it.
          // Item 8 (Dec 11 17:41): a "play" came 2.7 s after the hi-fi switch, was taken for a tap
          // and stopped his running job. Real taps don't come this way (2 days of logs): wider window.
          let since = min(Date().timeIntervalSince(AudioSessionController.shared.lastSwitchAt),
                          Date().timeIntervalSince(self.lastRouteChangeAt))
          if since < 6 {
            self.trace(String(format: "remote command ignored (%.1f s after an audio switch)", since))
            return
          }
          self.trace("remote command -> tap")
          self.wake()
        }
        return .success
      }
    }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = [MPMediaItemPropertyTitle: "SakuVision"]
    NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil,
                                           queue: .main) { [weak self] _ in
      Task { @MainActor in self?.lastRouteChangeAt = Date() }
    }
  }
  private var lastRouteChangeAt = Date.distantPast
}
