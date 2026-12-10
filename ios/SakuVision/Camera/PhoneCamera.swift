import AVFoundation
import Combine
import CoreImage
import UIKit

/// The iPhone's back camera as an alternative to the glasses: 1080p video frames for normal
/// questions and a full photo when asked to look. Runs only while selected and the app is on
/// screen (iOS pauses the camera in the background on its own).
@MainActor
final class PhoneCamera: NSObject, ObservableObject {
  @Published private(set) var running = false
  @Published private(set) var authorized = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
  @Published private(set) var lastError: String?

  let session = AVCaptureSession()
  var onLog: ((String) -> Void)?

  private let queue = DispatchQueue(label: "sakuvision.phonecamera")
  private let videoOut = AVCaptureVideoDataOutput()
  private let photoOut = AVCapturePhotoOutput()
  private let sink = FrameSink()
  private var configured = false
  private var photoWaiter: (id: UUID, cont: CheckedContinuation<Data?, Never>)?

  // MARK: - Start / stop

  func start() {
    guard !running else { return }
    Task {
      if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
        _ = await AVCaptureDevice.requestAccess(for: .video)
      }
      authorized = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
      guard authorized else {
        lastError = "iPhone camera is not allowed. Settings > SakuVision > Camera."
        onLog?("phone camera: not authorized")
        return
      }
      if !configured { configure() }
      guard configured else { return }
      let s = session
      queue.async {
        if !s.isRunning { s.startRunning() }
        let ok = s.isRunning
        Task { @MainActor [weak self] in
          self?.running = ok
          self?.onLog?("phone camera: \(ok ? "running" : "failed to start")")
        }
      }
    }
  }

  func stop() {
    let s = session
    queue.async {
      if s.isRunning { s.stopRunning() }
    }
    running = false
  }

  private func configure() {
    session.beginConfiguration()
    defer { session.commitConfiguration() }
    // Never let the camera take over the audio session: the glasses mic and speakers own it.
    session.automaticallyConfiguresApplicationAudioSession = false
    session.sessionPreset = session.canSetSessionPreset(.hd1920x1080) ? .hd1920x1080 : .high
    guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
      let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input)
    else {
      lastError = "iPhone camera unavailable."
      onLog?("phone camera: no back camera input")
      return
    }
    session.addInput(input)
    if (try? device.lockForConfiguration()) != nil {
      if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
      if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
      device.unlockForConfiguration()
    }
    videoOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    videoOut.alwaysDiscardsLateVideoFrames = true
    videoOut.setSampleBufferDelegate(sink, queue: queue)
    if session.canAddOutput(videoOut) { session.addOutput(videoOut) }
    if session.canAddOutput(photoOut) {
      session.addOutput(photoOut)
      photoOut.maxPhotoQualityPrioritization = .balanced
    }
    // Portrait pictures (the phone is held upright).
    for c in [videoOut.connection(with: .video), photoOut.connection(with: .video)].compactMap({ $0 })
    where c.isVideoRotationAngleSupported(90) {
      c.videoRotationAngle = 90
    }
    configured = true
    onLog?("phone camera: configured \(session.sessionPreset.rawValue)")
  }

  // MARK: - Pictures

  /// The newest video frame as JPEG if it is at most `maxAge` seconds old.
  func newestFrame(maxAge: Double = 5) -> (Data, Int, Int)? {
    guard Date().timeIntervalSince(sink.latestAt) <= maxAge else { return nil }
    return sink.latestJPEG(maxSide: 1280, quality: 0.75)
  }

  /// A fresh video frame (starts the camera if needed and waits up to `timeout`).
  func captureFrame(timeout: Double = 2.5) async -> (Data, Int, Int)? {
    let asked = Date()
    if !running { start() }
    while Date().timeIntervalSince(asked) < timeout {
      if sink.latestAt >= asked.addingTimeInterval(-0.5), let f = sink.latestJPEG(maxSide: 1280, quality: 0.75) {
        return f
      }
      try? await Task.sleep(nanoseconds: 50_000_000)
    }
    onLog?("phone camera: no frame after \(timeout) s (running=\(running))")
    return nil
  }

  /// A full still photo, resized to at most `maxSide` px.
  func capturePhotoJPEG(timeout: Double, maxSide: CGFloat = 1568) async -> (Data, Int, Int)? {
    let t0 = Date()
    if !running { start() }
    while !session.isRunning, Date().timeIntervalSince(t0) < 3 {
      try? await Task.sleep(nanoseconds: 50_000_000)
    }
    guard session.isRunning, photoOut.connection(with: .video) != nil else {
      onLog?("phone photo: camera not running")
      return nil
    }
    if let old = photoWaiter {
      photoWaiter = nil
      old.cont.resume(returning: nil)
    }
    let id = UUID()
    let data: Data? = await withCheckedContinuation { c in
      photoWaiter = (id, c)
      let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
      settings.photoQualityPrioritization = .balanced
      photoOut.capturePhoto(with: settings, delegate: self)
      Task { @MainActor [weak self] in
        try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
        guard let self, let w = self.photoWaiter, w.id == id else { return }
        self.photoWaiter = nil
        w.cont.resume(returning: nil)
      }
    }
    guard let data, let image = UIImage(data: data) else {
      onLog?(String(format: "phone photo: nothing after %.1f s", Date().timeIntervalSince(t0)))
      return nil
    }
    let scale = min(1, maxSide / max(image.size.width, image.size.height))
    let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in
      image.draw(in: CGRect(origin: .zero, size: size))
    }
    guard let jpeg = small.jpegData(compressionQuality: 0.85) else { return nil }
    onLog?(String(format: "phone photo ready in %.2f s (original %dx%d -> %dx%d %d B)", Date().timeIntervalSince(t0),
                  Int(image.size.width), Int(image.size.height), Int(size.width), Int(size.height), jpeg.count))
    return (jpeg, Int(size.width), Int(size.height))
  }

  fileprivate func photoFinished(_ data: Data?) {
    guard let w = photoWaiter else { return }
    photoWaiter = nil
    w.cont.resume(returning: data)
  }
}

extension PhoneCamera: AVCapturePhotoCaptureDelegate {
  nonisolated func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto,
                               error: Error?) {
    let data = error == nil ? photo.fileDataRepresentation() : nil
    Task { @MainActor [weak self] in self?.photoFinished(data) }
  }
}

/// Keeps the newest video frame (written on the camera queue, read anywhere).
private final class FrameSink: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
  private let lock = NSLock()
  private var latest: CVPixelBuffer?
  private var at = Date.distantPast
  private let ciContext = CIContext()

  var latestAt: Date {
    lock.lock()
    defer { lock.unlock() }
    return at
  }

  func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                     from connection: AVCaptureConnection) {
    guard let buf = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
    lock.lock()
    latest = buf
    at = Date()
    lock.unlock()
  }

  func latestJPEG(maxSide: CGFloat, quality: CGFloat) -> (Data, Int, Int)? {
    lock.lock()
    let buf = latest
    lock.unlock()
    guard let buf else { return nil }
    var image = CIImage(cvPixelBuffer: buf)
    let scale = min(1, maxSide / max(image.extent.width, image.extent.height))
    if scale < 1 { image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) }
    guard let cg = ciContext.createCGImage(image, from: image.extent),
      let data = UIImage(cgImage: cg).jpegData(compressionQuality: quality)
    else { return nil }
    return (data, cg.width, cg.height)
  }
}
