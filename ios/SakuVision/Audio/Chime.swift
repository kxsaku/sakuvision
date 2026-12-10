import AVFoundation

/// The "I'm listening" ping (two soft rising notes, ~0.2 s), played through the app's own audio
/// session so it reaches the glasses. The old AudioServicesPlaySystemSound tone was never heard:
/// iOS mutes system sounds while the microphone is recording, and here it always is.
@MainActor
final class Chime {
  static let shared = Chime()
  private var player: AVAudioPlayer?
  private lazy var wav: Data = Chime.makeWav()

  func play() {
    do {
      let p = try AVAudioPlayer(data: wav, fileTypeHint: AVFileType.wav.rawValue)
      p.volume = 0.7
      p.prepareToPlay()
      p.play()
      player = p
    } catch {
      NSLog("[SakuVision] chime failed: \(error.localizedDescription)")
    }
  }

  private static func makeWav() -> Data {
    let sr = 24_000.0
    var pcm: [Int16] = []
    func note(_ hz: Double, _ dur: Double, _ amp: Double) {
      let n = Int(sr * dur)
      for i in 0..<n {
        let t = Double(i) / sr
        let attack = min(1, t / 0.006)
        let release = exp(-3.2 * t / dur)
        let v = (sin(2 * .pi * hz * t) + 0.18 * sin(4 * .pi * hz * t)) * attack * release * amp
        pcm.append(Int16(max(-1, min(1, v)) * 32_000))
      }
    }
    note(784, 0.075, 0.32)                                     // G5
    pcm.append(contentsOf: [Int16](repeating: 0, count: Int(sr * 0.018)))
    note(1175, 0.14, 0.30)                                     // D6
    pcm.append(contentsOf: [Int16](repeating: 0, count: Int(sr * 0.03)))

    var d = Data()
    func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    let bytes = UInt32(pcm.count * 2)
    d.append(contentsOf: Array("RIFF".utf8)); u32(36 + bytes)
    d.append(contentsOf: Array("WAVEfmt ".utf8)); u32(16); u16(1); u16(1)
    u32(UInt32(sr)); u32(UInt32(sr) * 2); u16(2); u16(16)
    d.append(contentsOf: Array("data".utf8)); u32(bytes)
    pcm.withUnsafeBytes { d.append(contentsOf: $0) }
    return d
  }
}
