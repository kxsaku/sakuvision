import AVFoundation
import CoreML
import Foundation

/// "Has he finished his turn?" from the sound of his voice, not just silence.
///
/// Smart Turn v3.2 (Pipecat, BSD-2-Clause; CoreML conversion aufklarer/Smart-Turn-v3.2-CoreML),
/// a Whisper-tiny audio classifier: input = the last 8 s of the turn as 16 kHz mono float32
/// (zeros at the front), output = probability the turn is complete (> 0.5 = complete).
/// Measured Dec 10 2026 with the ONNX original: trailing silence pushes it toward "complete",
/// so it is given the turn only up to ~0.2 s after his last sound (TurnAudio.snapshot).
/// The model file is downloaded by CI (not in git); without it the app falls back to timers.
final class TurnDetector: @unchecked Sendable {
  static let shared = TurnDetector()
  static let window = 128_000

  private let queue = DispatchQueue(label: "sakuvision.turn", qos: .userInitiated)
  private var model: MLModel?
  private var loaded = false
  private let readyLock = NSLock()
  private var ready = false

  /// Non-blocking (loading takes ~1 s at startup on the model queue).
  var isReady: Bool {
    readyLock.lock()
    defer { readyLock.unlock() }
    return ready
  }

  /// Load in the background at startup.
  func preload(log: @escaping (String) -> Void) {
    queue.async {
      guard !self.loaded else { return }
      self.loaded = true
      guard let url = Bundle.main.url(forResource: "smart_turn", withExtension: "mlmodelc") else {
        log("turn model missing from the app (timers only)")
        return
      }
      do {
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .cpuAndNeuralEngine
        let t0 = Date()
        self.model = try MLModel(contentsOf: url, configuration: cfg)
        self.readyLock.lock()
        self.ready = true
        self.readyLock.unlock()
        log(String(format: "turn model loaded in %.2f s", Date().timeIntervalSince(t0)))
      } catch {
        log("turn model failed to load: \(error.localizedDescription)")
      }
    }
  }

  /// Probability (0...1) that the turn is complete; nil if the model is not available.
  func probability(_ samples: [Float], done: @escaping (Float?) -> Void) {
    queue.async {
      guard let model = self.model, !samples.isEmpty else { return done(nil) }
      do {
        let arr = try MLMultiArray(shape: [1, NSNumber(value: TurnDetector.window)], dataType: .float32)
        let ptr = arr.dataPointer.bindMemory(to: Float.self, capacity: TurnDetector.window)
        let tail = samples.suffix(TurnDetector.window)
        let offset = TurnDetector.window - tail.count
        for i in 0..<offset { ptr[i] = 0 }
        var j = offset
        for s in tail {
          ptr[j] = s
          j += 1
        }
        let out = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["audio": arr]))
        guard let p = out.featureValue(for: "probability")?.multiArrayValue else { return done(nil) }
        done(p[0].floatValue)
      } catch {
        done(nil)
      }
    }
  }
}

/// The current utterance's audio at 16 kHz mono (fed from the microphone tap on the audio
/// thread), plus a simple adaptive loudness check: "is he still making sound?".
final class TurnAudio: @unchecked Sendable {
  private let lock = NSLock()
  private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1,
                                        interleaved: false)!
  private var converter: AVAudioConverter?
  private var inFormat: AVAudioFormat?
  private var samples: [Float] = []
  private var lastVoiceIndex = 0
  private var lastVoiceAt = Date.distantPast
  private var noiseFloor: Float = 0.004
  private let keep = 160_000          // 10 s

  func reset() {
    lock.lock()
    samples.removeAll(keepingCapacity: true)
    lastVoiceIndex = 0
    lock.unlock()
  }

  /// Seconds since the microphone last heard voice-level sound.
  func secondsSinceVoice() -> Double {
    lock.lock()
    defer { lock.unlock() }
    return Date().timeIntervalSince(lastVoiceAt)
  }

  /// The turn up to 0.2 s after his last sound (the model reads long silence as "done").
  func snapshot() -> [Float] {
    lock.lock()
    defer { lock.unlock() }
    let end = min(samples.count, max(lastVoiceIndex + 3_200, min(samples.count, 8_000)))
    return Array(samples[max(0, end - TurnDetector.window)..<end])
  }

  /// Audio thread.
  func append(_ buffer: AVAudioPCMBuffer) {
    let fmt = buffer.format
    if inFormat == nil || inFormat! != fmt {
      inFormat = fmt
      converter = AVAudioConverter(from: fmt, to: outFormat)
      converter?.downmix = true
    }
    guard let converter, buffer.frameLength > 0 else { return }
    let cap = AVAudioFrameCount(Double(buffer.frameLength) * 16_000 / fmt.sampleRate + 64)
    guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return }
    var fed = false
    var err: NSError?
    converter.convert(to: out, error: &err) { _, status in
      if fed {
        status.pointee = .noDataNow
        return nil
      }
      fed = true
      status.pointee = .haveData
      return buffer
    }
    let n = Int(out.frameLength)
    guard err == nil, n > 0, let ch = out.floatChannelData?[0] else { return }

    var sum: Float = 0
    for i in 0..<n { sum += ch[i] * ch[i] }
    let rms = (sum / Float(n)).squareRoot()

    lock.lock()
    samples.append(contentsOf: UnsafeBufferPointer(start: ch, count: n))
    if samples.count > keep {
      let drop = samples.count - keep
      samples.removeFirst(drop)
      lastVoiceIndex = max(0, lastVoiceIndex - drop)
    }
    // Adaptive noise floor: follows quiet stretches quickly, loud ones very slowly.
    if rms < noiseFloor * 2 {
      noiseFloor = noiseFloor * 0.9 + rms * 0.1
    } else {
      noiseFloor *= 1.001
    }
    noiseFloor = max(noiseFloor, 0.0005)
    if rms > max(noiseFloor * 3.5, 0.003) {
      lastVoiceAt = Date()
      lastVoiceIndex = samples.count
    }
    lock.unlock()
  }
}
