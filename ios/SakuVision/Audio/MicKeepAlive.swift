import AVFoundation
import Foundation

/// Build 24 EXPERIMENT (Brandon, Dec 11): hi-fi answers with the phone locked.
///
/// iOS will not let a background app START recording; switching the glasses between call audio
/// (HFP) and hi-fi (A2DP) makes iOS stop our microphone engine, and restarting it while locked
/// failed (Dec 11 lock test: ~28 s deaf). Idea: keep a second, throwaway recording running across
/// the switch so the app never stops recording; then the engine restart may be allowed.
/// Unproven: every step is logged so the next lock test shows whether it works. If the keep-alive
/// cannot start, the answer stays in call quality (the build 22 behaviour).
@MainActor
final class MicKeepAlive {
  static let shared = MicKeepAlive()
  var onLog: ((String) -> Void)?
  private var rec: AVAudioRecorder?
  private var stopWork: DispatchWorkItem?
  private var startedAt = Date.distantPast

  var isRecording: Bool { rec?.isRecording ?? false }

  /// Start (or keep) the throwaway recording. Returns true if it is recording.
  @discardableResult
  func start(_ why: String) -> Bool {
    stopWork?.cancel()
    stopWork = nil
    if let r = rec, r.isRecording { return true }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("sakuvision-keepalive.caf")
    try? FileManager.default.removeItem(at: url)
    // 8 kHz 16-bit mono PCM: ~1 MB a minute, deleted when stopped; capped at 30 minutes.
    let settings: [String: Any] = [
      AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 8000.0, AVNumberOfChannelsKey: 1,
      AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
    ]
    do {
      let r = try AVAudioRecorder(url: url, settings: settings)
      let ok = r.record(forDuration: 1800)
      rec = r
      startedAt = Date()
      onLog?("keep-alive recording \(ok ? "started" : "FAILED to start") (\(why))")
      return ok && r.isRecording
    } catch {
      onLog?("keep-alive recording could not be created (\(why)): \(error.localizedDescription)")
      rec = nil
      return false
    }
  }

  /// Stop it after `delay` seconds (unless started again meanwhile) and delete the file.
  func stop(after delay: Double = 0, _ why: String) {
    stopWork?.cancel()
    guard rec != nil else { return }
    let w = DispatchWorkItem { [weak self] in
      Task { @MainActor in
      guard let self, let r = self.rec else { return }
      let was = r.isRecording
      r.stop()
      r.deleteRecording()
      self.rec = nil
      self.onLog?(String(format: "keep-alive recording stopped (%@; was recording: %@, ran %.0f s)",
                         why, was ? "yes" : "no", Date().timeIntervalSince(self.startedAt)))
      }
    }
    stopWork = w
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
  }
}
