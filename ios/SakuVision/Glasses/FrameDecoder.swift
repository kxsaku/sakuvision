import CoreImage
import CoreMedia
import UIKit
import VideoToolbox
import os

/// Turns the glasses' compressed HEVC (`.hvc1`) frames into JPEG on demand.
///
/// Why `.hvc1` and not `.raw`: DAT pauses `.raw` streams when the app is backgrounded,
/// while `.hvc1` keeps streaming with the phone locked (CHANGELOG 0.5.0 / issue #55).
/// HEVC frames depend on earlier frames, so every frame is decoded as it arrives and
/// only the newest decoded pixel buffer is kept.
///
/// Software decoding is forced so the session survives backgrounding (iOS tears down
/// hardware decoders in the background) - same approach Meta's CameraAccess sample uses.
final class FrameDecoder: @unchecked Sendable {
  private struct State {
    var session: VTDecompressionSession?
    var format: CMFormatDescription?
    var failures = 0
    var awaitingKeyframe = true
    var latest: CVPixelBuffer?
    var latestAt: Date = .distantPast
    // Diagnostics.
    var framesIn = 0
    var keyframes = 0
    var decoded = 0
    var skippedWaitingKey = 0
    var lastCreateStatus: OSStatus = 0
    var lastDecodeStatus: OSStatus = 0
    var softwareOnly = true
    var mediaSubtype = ""
  }

  private let lock = OSAllocatedUnfairLock(uncheckedState: State())
  private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

  /// Decode one frame (call from the SDK's frame callback thread).
  func decode(_ sample: CMSampleBuffer) {
    // Some SDK builds may hand over already-decoded frames: use them directly.
    if let image = CMSampleBufferGetImageBuffer(sample) {
      lock.withLockUnchecked { s in
        s.framesIn += 1
        s.decoded += 1
        s.mediaSubtype = "pixelbuffer"
        s.latest = image
        s.latestAt = Date()
      }
      return
    }
    guard CMSampleBufferGetDataBuffer(sample) != nil,
      let format = CMSampleBufferGetFormatDescription(sample)
    else {
      lock.withLockUnchecked { $0.framesIn += 1; $0.mediaSubtype = "no-data" }
      return
    }
    let keyframe = FrameDecoder.isKeyframe(sample)

    let session: VTDecompressionSession? = lock.withLockUnchecked { s in
      s.framesIn += 1
      if keyframe { s.keyframes += 1 }
      if s.mediaSubtype.isEmpty || s.mediaSubtype == "no-data" {
        s.mediaSubtype = FrameDecoder.fourCC(CMFormatDescriptionGetMediaSubType(format))
      }
      if let current = s.format, !CMFormatDescriptionEqual(current, otherFormatDescription: format) {
        if let old = s.session { VTDecompressionSessionInvalidate(old) }
        s.session = nil
        s.format = nil
        s.awaitingKeyframe = true
      }
      if s.session == nil {
        // Software first (survives backgrounding); if that decoder doesn't exist for this
        // format, fall back to the default (hardware) decoder.
        let spec: [String: Any] = s.softwareOnly
          ? [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String: false]
          : [:]
        let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
          allocator: kCFAllocatorDefault,
          formatDescription: format,
          decoderSpecification: spec as CFDictionary,
          imageBufferAttributes: attrs as CFDictionary,
          outputCallback: nil,
          decompressionSessionOut: &created)
        s.lastCreateStatus = status
        if status == noErr {
          s.session = created
          s.format = format
          s.awaitingKeyframe = true
        } else if s.softwareOnly {
          s.softwareOnly = false  // next frame retries with the default decoder
        }
      }
      // Wait for a keyframe, but never forever (keyframe detection could be wrong).
      if s.awaitingKeyframe && !keyframe && s.skippedWaitingKey < 30 {
        s.skippedWaitingKey += 1
        return nil
      }
      return s.session
    }
    guard let session else { return }

    // flags: [] = synchronous; the handler runs on this thread before DecodeFrame returns.
    // Same pattern as Meta's sample: the handler is synchronous with flags [], so this
    // by-reference capture is safe.
    nonisolated(unsafe) var output: CVPixelBuffer?
    let status = VTDecompressionSessionDecodeFrame(
      session, sampleBuffer: sample, flags: [], infoFlagsOut: nil
    ) { status, _, imageBuffer, _, _ in
      if status == noErr, let imageBuffer { output = imageBuffer }
    }

    lock.withLockUnchecked { s in
      s.lastDecodeStatus = status
      if status != noErr {
        s.failures += 1
        if s.failures >= 3 {
          if let old = s.session { VTDecompressionSessionInvalidate(old) }
          s.session = nil
          s.format = nil
          s.failures = 0
          s.awaitingKeyframe = true
        }
        return
      }
      s.failures = 0
      if keyframe { s.awaitingKeyframe = false }
      if let output {
        s.decoded += 1
        s.latest = output
        s.latestAt = Date()
      }
    }
  }

  /// One line for the server log.
  func stats() -> String {
    lock.withLockUnchecked { s in
      "in=\(s.framesIn) key=\(s.keyframes) decoded=\(s.decoded) waitKey=\(s.skippedWaitingKey) "
        + "fmt=\(s.mediaSubtype) create=\(s.lastCreateStatus) decode=\(s.lastDecodeStatus) "
        + "sw=\(s.softwareOnly) session=\(s.session != nil)"
    }
  }

  static func fourCC(_ code: FourCharCode) -> String {
    let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
    return String(bytes: bytes, encoding: .ascii) ?? "\(code)"
  }

  /// Newest decoded frame time.
  var latestAt: Date { lock.withLockUnchecked { $0.latestAt } }

  func reset() {
    lock.withLockUnchecked { s in
      if let old = s.session { VTDecompressionSessionInvalidate(old) }
      s = State()
    }
  }

  /// The newest frame as an image, longest side scaled to `maxSide` (live view + JPEG).
  func latestImage(maxSide: CGFloat = 720) -> CGImage? {
    guard let buffer = lock.withLockUnchecked({ $0.latest }) else { return nil }
    var image = CIImage(cvPixelBuffer: buffer)
    let w = image.extent.width
    let h = image.extent.height
    let scale = min(1, maxSide / max(w, h))
    if scale < 1 {
      image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    }
    return ciContext.createCGImage(image, from: image.extent)
  }

  /// JPEG of the newest frame, longest side scaled to `maxSide`.
  func latestJPEG(maxSide: CGFloat = 720, quality: CGFloat = 0.7) -> (Data, Int, Int)? {
    guard let cg = latestImage(maxSide: maxSide) else { return nil }
    let ui = UIImage(cgImage: cg)
    guard let data = ui.jpegData(compressionQuality: quality) else { return nil }
    return (data, cg.width, cg.height)
  }

  /// HEVC keyframe NAL types: BLA (16-18), IDR (19-20), CRA (21). HVCC = 4-byte length prefix.
  static func isKeyframe(_ sample: CMSampleBuffer) -> Bool {
    guard let block = CMSampleBufferGetDataBuffer(sample) else { return false }
    let total = CMBlockBufferGetDataLength(block)
    var offset = 0
    while offset + 4 < total {
      var lengthBE: UInt32 = 0
      guard CMBlockBufferCopyDataBytes(block, atOffset: offset, dataLength: 4, destination: &lengthBE)
        == kCMBlockBufferNoErr
      else { break }
      let length = Int(UInt32(bigEndian: lengthBE))
      offset += 4
      guard length > 0, offset + length <= total else { break }
      var header: UInt8 = 0
      guard CMBlockBufferCopyDataBytes(block, atOffset: offset, dataLength: 1, destination: &header)
        == kCMBlockBufferNoErr
      else { break }
      let type = (header >> 1) & 0x3F
      if type >= 16 && type <= 21 { return true }
      offset += length
    }
    return false
  }
}
