import Foundation
import Combine
import MWDATCamera
import MWDATCore
import MWDATInputs
import UIKit

/// Everything that talks to the Meta glasses through the Device Access Toolkit (DAT 1.1.1):
/// registration with Meta AI, a long-lived DeviceSession, Inputs (tap / capture button
/// as push-to-talk), and an on-demand camera stream whose newest frame is turned into JPEG.
///
/// Every DAT symbol used here is listed with its interface location in ios/API_NOTES.md.
@MainActor
final class GlassesManager: ObservableObject {
  enum Trigger: String { case tap, captureButton, actionButton }

  @Published private(set) var registration: RegistrationState
  @Published private(set) var deviceAvailable = false
  @Published private(set) var deviceName = ""
  @Published private(set) var sessionState: DeviceSessionState = .idle
  @Published private(set) var streamState: StreamState = .stopped
  @Published private(set) var inputsActive = false
  @Published private(set) var battery: Int?
  @Published private(set) var thermal: ThermalLevel = .unknown
  @Published private(set) var donned: Bool?
  @Published private(set) var cameraPermission: PermissionStatus?
  @Published private(set) var needsGlassesUpdate = false
  @Published private(set) var lastError: String? {
    didSet { if let e = lastError, e != oldValue { onLog?("glasses error: \(e)") } }
  }
  /// Diagnostics.
  var onLog: ((String) -> Void)?

  /// Push-to-talk from the glasses.
  var onTrigger: ((Trigger) -> Void)?
  /// Anything worth reporting to the server changed.
  var onStateChange: (() -> Void)?

  /// Camera stream settings: medium (504x896) at 7 fps over Bluetooth Classic is the
  /// combination one user ran for 10 min without errors (issue #376).
  var streamResolution: StreamingResolution = .high  // build 7 medium raw = 360x640, too small to read
  var streamFrameRate: UInt = 7

  let decoder = FrameDecoder()
  /// Codec of the running stream (for logs).
  private var streamCodec = "?"
  /// Waiting for a still photo from `capturePhoto` (id guards against a stale timeout).
  private var photoWaiter: (id: UUID, cont: CheckedContinuation<Data?, Never>)?

  private let wearables: any WearablesInterface = Wearables.shared
  private let selector: AutoDeviceSelector
  private var session: DeviceSession?
  private var camera: MWDATCamera.Camera?
  private var inputs: Inputs?
  private var inputsTask: Task<Void, Never>?
  private var watchTasks: [Task<Void, Never>] = []
  private let sessionBag = ListenerTokenBag()
  private let streamBag = ListenerTokenBag()
  private let inputsBag = ListenerTokenBag()
  private let deviceBag = ListenerTokenBag()
  private var watchedDeviceID: DeviceIdentifier?
  private var sessionRetryWork: DispatchWorkItem?
  private var cameraIdleWork: DispatchWorkItem?
  private var lastTriggerAt = Date.distantPast
  /// Live view on screen: keep the camera running (no idle stop).
  var holdCamera = false

  init() {
    registration = Wearables.shared.registrationState
    selector = AutoDeviceSelector(wearables: Wearables.shared)
  }

  // MARK: - Lifecycle

  func start() {
    guard watchTasks.isEmpty else { return }
    watchTasks.append(
      Task { [weak self] in
        guard let stream = self?.wearables.registrationStateStream() else { return }
        for await state in stream {
          guard let self else { return }
          self.registration = state
          self.onStateChange?()
          self.evaluate()
        }
      })
    watchTasks.append(
      Task { [weak self] in
        guard let stream = self?.selector.activeDeviceStream() else { return }
        for await id in stream {
          guard let self else { return }
          self.deviceAvailable = id != nil
          self.watchDevice(id)
          self.onStateChange?()
          self.evaluate()
        }
      })
    evaluate()
  }

  /// Start a session whenever we are registered and a device is around.
  private func evaluate() {
    guard registration == .registered, deviceAvailable else { return }
    if cameraPermission == nil { Task { await refreshCameraPermission() } }
    if session == nil { startSession() }
  }

  // MARK: - Registration and permissions

  func register() async {
    guard registration != .registering else { return }
    do {
      try await wearables.startRegistration()
    } catch {
      if let e = error as? RegistrationError, e == .alreadyRegistered { return }  // already done = success
      lastError = "Registration: \(error.localizedDescription)"
    }
  }

  func unregister() async {
    do { try await wearables.startUnregistration() } catch {
      lastError = "Unregister: \(error.localizedDescription)"
    }
  }

  /// Callback from the Meta AI app after registration / permission prompts.
  func handle(url: URL) {
    guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
      c.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true
    else { return }
    Task {
      do { _ = try await wearables.handleUrl(url) } catch {
        lastError = "Meta AI callback: \(error.localizedDescription)"
      }
      await refreshCameraPermission()
    }
  }

  func refreshCameraPermission() async {
    guard registration == .registered else { return }
    do {
      cameraPermission = try await wearables.checkPermissionStatus(.camera)
    } catch {
      // No device connected yet etc. Try again on the next evaluate().
      cameraPermission = nil
    }
    onStateChange?()
  }

  /// Opens the Meta AI app to grant camera access (one time).
  func requestCameraPermission() async {
    do {
      cameraPermission = try await wearables.requestPermission(.camera)
    } catch {
      lastError = "Camera permission: \(error.localizedDescription)"
    }
    onStateChange?()
  }

  func openGlassesUpdate() async {
    do { try await wearables.openFirmwareUpdate() } catch { lastError = error.localizedDescription }
  }

  // MARK: - Device state

  private func watchDevice(_ id: DeviceIdentifier?) {
    guard id != watchedDeviceID else { return }
    watchedDeviceID = id
    deviceBag.clear()
    guard let id, let device = wearables.deviceForIdentifier(id) else {
      deviceName = ""
      battery = nil
      donned = nil
      return
    }
    deviceName = device.nameOrId()
    battery = device.batteryLevel
    thermal = device.thermalLevel
    donned = device.donState == .unknown ? nil : device.donState == .donned
    needsGlassesUpdate = device.compatibility() == .deviceUpdateRequired
    device.addDeviceStateListener { [weak self] state in
      Task { @MainActor in self?.deviceStateChanged(state) }
    }.store(in: deviceBag)
  }

  private func deviceStateChanged(_ state: DeviceState) {
    battery = state.batteryLevel
    thermal = state.thermalLevel
    needsGlassesUpdate = state.compatibility == .deviceUpdateRequired
    let wasDonned = donned
    donned = state.donState == .unknown ? nil : state.donState == .donned
    // Known DAT bug: inputs stop after the glasses are taken off and put back on.
    if wasDonned == false, donned == true { reattachInputs() }
    onStateChange?()
  }

  // MARK: - Session

  private func startSession() {
    sessionRetryWork?.cancel()
    do {
      let s = try wearables.createSession(deviceSelector: selector)
      session = s
      observe(session: s)  // subscribe before start() so no transition is missed
      sessionState = .starting
      try s.start()
    } catch {
      sessionError(error)
      cleanupSession()
      scheduleSessionRetry()
    }
  }

  private func observe(session s: DeviceSession) {
    let sid = ObjectIdentifier(s)
    s.statePublisher.listen { [weak self] state in
      Task { @MainActor in self?.sessionStateChanged(state, sid: sid) }
    }.store(in: sessionBag)
    s.errorPublisher.listen { [weak self] error in
      Task { @MainActor in self?.sessionError(error) }
    }.store(in: sessionBag)
  }

  private func sessionStateChanged(_ state: DeviceSessionState, sid: ObjectIdentifier) {
    guard let s = session, ObjectIdentifier(s) == sid else { return }
    sessionState = state
    switch state {
    case .started:
      lastError = nil
      addInputs()
    case .paused:
      // A single tap on the glasses pauses the session (reserved by the glasses).
      // Resume so push-to-talk keeps working.
      Task { @MainActor [weak self] in
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        guard let self, let s = self.session, s.state == .paused else { return }
        s.resume()
      }
    case .stopped:
      cleanupSession()
      scheduleSessionRetry()
    default:
      break
    }
    onStateChange?()
  }

  private func sessionError(_ error: Error) {
    if let e = error as? DeviceSessionError {
      switch e {
      case .datAppOnTheGlassesUpdateRequired, .insufficientSDKVersion:
        needsGlassesUpdate = true
      case .notRegistered:
        // Developer Mode switched off (e.g. after a firmware update) or app unregistered.
        lastError = "Glasses say this app is not registered. Turn Developer Mode back on in Meta AI."
        onStateChange?()
        return
      default:
        break
      }
    }
    lastError = "Glasses: \(error.localizedDescription)"
    onStateChange?()
  }

  private func cleanupSession() {
    inputsTask?.cancel()
    inputsTask = nil
    inputsBag.clear()
    inputs = nil
    inputsActive = false
    streamBag.clear()
    camera = nil
    streamState = .stopped
    decoder.reset()
    sessionBag.clear()
    session = nil
  }

  private func scheduleSessionRetry() {
    sessionRetryWork?.cancel()
    // Meta advises >= 2 s between session restarts (issue #231).
    let work = DispatchWorkItem { [weak self] in
      Task { @MainActor in
        guard let self, self.session == nil else { return }
        self.evaluate()
        if self.session == nil, self.registration == .registered { self.scheduleSessionRetry() }
      }
    }
    sessionRetryWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
  }

  // MARK: - Inputs (push-to-talk)

  private func addInputs() {
    guard let s = session, s.state == .started, inputs == nil else { return }
    do {
      guard let i = try s.addInputs(configuration: InputsConfiguration()) else { return }
      inputs = i
      i.statePublisher.listen { [weak self] state in
        Task { @MainActor in
          self?.inputsActive = state == .active
          self?.onStateChange?()
        }
      }.store(in: inputsBag)
      i.errorPublisher.listen { [weak self] error in
        Task { @MainActor in self?.lastError = "Glasses buttons: \(error.localizedDescription)" }
      }.store(in: inputsBag)
      let events = i.events
      inputsTask = Task { [weak self] in
        for await event in events {
          self?.handle(event)
        }
      }
    } catch {
      // Inputs is experimental; without it the app still works with the wake word,
      // the in-app button, or a headset tap.
      lastError = "Glasses buttons unavailable: \(error.localizedDescription)"
    }
  }

  private func reattachInputs() {
    guard let s = session, s.state == .started else { return }
    inputsTask?.cancel()
    inputsTask = nil
    inputsBag.clear()
    inputs = nil
    inputsActive = false
    try? s.removeInputs()
    Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 500_000_000)
      self?.addInputs()
    }
  }

  private func handle(_ event: InputEvent) {
    let trigger: Trigger?
    switch event {
    case .select(let source, _):
      // A double tap on the touchpad arrives as select(captouch) (issue #312).
      trigger = source == .captouch ? .tap : nil
    case .capture(let press, _, _):
      trigger = press == .shortPress || press == .doublePress ? .captureButton : nil
    case .button(let type, _, _):
      trigger = type == .action ? .actionButton : nil
    default:
      trigger = nil
    }
    guard let trigger else { return }
    // One physical gesture can produce two events; debounce.
    guard Date().timeIntervalSince(lastTriggerAt) > 0.4 else { return }
    lastTriggerAt = Date()
    onTrigger?(trigger)
  }

  // MARK: - Camera

  /// True if a camera stream is (or can be) running.
  var cameraUsable: Bool { session?.state == .started && cameraPermission == .granted }

  /// Start the stream if needed (cheap if it is already running).
  func warmCamera() {
    cameraIdleWork?.cancel()
    guard camera == nil, let s = session, s.state == .started, cameraPermission == .granted else { return }
    // .raw while the app is on screen (frames come decoded by the SDK); .hvc1 only in the
    // background, where .raw pauses. Build 6 test: .hvc1 reached "streaming" but delivered 0 frames.
    let background = UIApplication.shared.applicationState == .background
    let codec: VideoCodec = background ? .hvc1 : .raw
    streamCodec = background ? "hvc1" : "raw"
    let config = StreamConfiguration(videoCodec: codec, resolution: streamResolution, frameRate: streamFrameRate)
    onLog?("camera: starting \(streamCodec) stream \(String(describing: streamResolution)) \(streamFrameRate) fps")
    do {
      guard let cam = try s.addCamera(config: config) else { return }
      camera = cam
      let stream = cam.stream
      let decoder = self.decoder
      stream.statePublisher.listen { [weak self] state in
        Task { @MainActor in self?.streamStateChanged(state) }
      }.store(in: streamBag)
      stream.videoFramePublisher.listen { frame in
        decoder.decode(frame.sampleBuffer)  // off the main actor, every frame (HEVC needs them all)
      }.store(in: streamBag)
      stream.photoDataPublisher.listen { [weak self] photo in
        let data = photo.data
        Task { @MainActor in self?.photoArrived(data) }
      }.store(in: streamBag)
      stream.errorPublisher.listen { [weak self] error in
        Task { @MainActor in self?.cameraErrored(error.localizedDescription) }
      }.store(in: streamBag)
      streamState = .starting
      stream.start()
    } catch {
      lastError = "Camera: \(error.localizedDescription)"
    }
  }

  /// Newest frame as JPEG. Waits up to `timeout` for a frame newer than `notBefore`.
  func captureFrame(timeout: Double = 2.5) async -> (Data, Int, Int)? {
    let asked = Date()
    warmCamera()
    // A frame from the last half second is "now" for a question about what you see.
    let freshness = asked.addingTimeInterval(-0.5)
    let deadline = asked.addingTimeInterval(timeout)
    onLog?("captureFrame: camera=\(camera != nil) usable=\(cameraUsable) stream=\(String(describing: streamState))")
    while Date() < deadline {
      if decoder.latestAt >= freshness, let jpeg = decoder.latestJPEG() {
        onLog?(String(format: "frame ready in %.2f s (%d bytes %dx%d)", Date().timeIntervalSince(asked), jpeg.0.count, jpeg.1, jpeg.2))
        return jpeg
      }
      if camera == nil && !cameraUsable {
        onLog?("captureFrame: camera not usable (session=\(session.map { String(describing: $0.state) } ?? "nil") perm=\(String(describing: cameraPermission)))")
        return nil
      }
      try? await Task.sleep(nanoseconds: 50_000_000)
    }
    onLog?("captureFrame: no video frame after \(timeout) s (\(streamCodec), stream=\(String(describing: streamState))) decoder: \(decoder.stats())")
    return nil   // AppModel takes a full still photo separately (the better picture anyway)
  }

  private func photoArrived(_ data: Data) {
    guard let w = photoWaiter else {
      onLog?("photo arrived late (\(data.count) B), ignored")
      return
    }
    photoWaiter = nil
    w.cont.resume(returning: data)
  }

  /// Ask the glasses for a full still photo (far sharper than video frames, which the
  /// glasses shrink to fit Bluetooth). Returns a JPEG of at most `maxSide` px.
  func capturePhotoJPEG(timeout: Double, maxSide: CGFloat = 1568) async -> (Data, Int, Int)? {
    let t0 = Date()
    warmCamera()
    // capturePhoto needs a running stream: wait for it (camera may be just starting).
    while streamState != .streaming, cameraUsable || camera != nil, Date().timeIntervalSince(t0) < 3 {
      try? await Task.sleep(nanoseconds: 50_000_000)
    }
    guard let stream = camera?.stream, streamState == .streaming else {
      onLog?("photo: camera stream not running (\(String(describing: streamState)))")
      return nil
    }
    guard stream.capturePhoto(format: .jpeg) else {
      onLog?("photo: capturePhoto refused (stream=\(String(describing: streamState)))")
      return nil
    }
    let id = UUID()
    if let old = photoWaiter {
      photoWaiter = nil
      old.cont.resume(returning: nil)
    }
    let data: Data? = await withCheckedContinuation { c in
      photoWaiter = (id, c)
      Task { @MainActor [weak self] in
        try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
        guard let self, let w = self.photoWaiter, w.id == id else { return }
        self.photoWaiter = nil
        w.cont.resume(returning: nil)
      }
    }
    guard let data, let image = UIImage(data: data) else {
      onLog?(String(format: "photo: nothing after %.1f s", Date().timeIntervalSince(t0)))
      return nil
    }
    let original = "\(Int(image.size.width))x\(Int(image.size.height))"
    let scale = min(1, maxSide / max(image.size.width, image.size.height))
    let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in
      image.draw(in: CGRect(origin: .zero, size: size))
    }
    guard let jpeg = small.jpegData(compressionQuality: 0.85) else { return nil }
    onLog?(String(format: "photo ready in %.2f s (original %@ %d B -> sent %dx%d %d B)", Date().timeIntervalSince(t0),
                  original, data.count, Int(size.width), Int(size.height), jpeg.count))
    return (jpeg, Int(size.width), Int(size.height))
  }

  /// The newest streamed frame if it is at most `maxAge` seconds old (no waiting).
  func newestFrame(maxAge: Double = 0.6) -> (Data, Int, Int)? {
    guard Date().timeIntervalSince(decoder.latestAt) <= maxAge else { return nil }
    return decoder.latestJPEG(maxSide: 1280, quality: 0.75)
  }

  /// Stop the camera after `seconds` of no use (camera LED + glasses battery).
  func scheduleCameraStop(after seconds: Double) {
    cameraIdleWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      Task { @MainActor in
        guard let self, !self.holdCamera else { return }
        self.stopCamera()
      }
    }
    cameraIdleWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
  }

  /// Build 22 (Brandon, Dec 11): "Camera: Critical error, the stream should end" stayed on screen
  /// for 20 min after the phone locked, while the camera worked fine again. Errors from a stop the
  /// app expected (it stopped the camera, or the phone locked / app left the screen) are only
  /// logged; a real error is shown in plain words and cleared once the stream works again.
  private var lastExpectedStopAt = Date.distantPast

  private func cameraErrored(_ detail: String) {
    let expected = streamState == .stopping || Date().timeIntervalSince(lastExpectedStopAt) < 3
      || UIApplication.shared.applicationState != .active
    if expected {
      onLog?("camera stopped (expected: app stopped it or phone locked): \(detail)")
      return
    }
    lastError = "Glasses camera stopped unexpectedly (\(detail)). It restarts on the next question."
  }

  private func clearCameraError(_ why: String) {
    guard let e = lastError, e.hasPrefix("Camera") || e.hasPrefix("Glasses camera") else { return }
    lastError = nil
    onLog?("camera error cleared (\(why))")
  }

  func stopCamera() {
    cameraIdleWork?.cancel()
    lastExpectedStopAt = Date()
    guard let cam = camera else { return }
    streamState = .stopping
    cam.stop()  // cascades to the stream; .stopped clears the rest
  }

  private func streamStateChanged(_ state: StreamState) {
    streamState = state
    onLog?("camera stream: \(String(describing: state))")
    if state == .streaming {
      clearCameraError("stream is working again")
      // Report whether frames actually flow (build 6: "streaming" with 0 frames).
      Task { @MainActor [weak self] in
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        guard let self, self.streamState == .streaming else { return }
        self.onLog?("camera 3 s into \(self.streamCodec) stream: \(self.decoder.stats())")
      }
    }
    if state == .stopped {
      if Date().timeIntervalSince(lastExpectedStopAt) < 5 || UIApplication.shared.applicationState != .active {
        clearCameraError("camera stopped normally")
      }
      streamBag.clear()
      camera?.stop()
      camera = nil
      decoder.reset()
    }
    onStateChange?()
  }

  // MARK: - Telemetry

  func snapshot() -> [String: Any] {
    [
      "connected": deviceAvailable,
      "registered": registration == .registered,
      "battery": battery.map { $0 as Any } ?? NSNull(),
      "streaming": streamState == .streaming,
      "thermal": String(describing: thermal),
      "session": sessionState.description,
      "inputs": inputsActive,
      "donned": donned.map { $0 as Any } ?? NSNull(),
      "cameraPermission": cameraPermission.map { $0 == .granted ? "granted" : "denied" } ?? "unknown",
      "needsUpdate": needsGlassesUpdate,
      "error": lastError ?? NSNull(),
    ]
  }
}
