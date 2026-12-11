import Foundation

/// Pure text rules for the speech listener (no audio, so CI can test them; ios/Tests/main.swift).
enum TranscriptRules {
  /// Did the recognizer start a new transcription (dropping the earlier words) rather than
  /// correct its current one?
  ///
  /// Item 9 (Dec 11 18:05:02 UTC): 60+ words became "You" and were lost. The timestamp test said
  /// "not a restart" (the new segment's time did not move forward), so nothing was kept. Rule now:
  /// a transcript never shrinks to less than half of a 4+ word text unless the new text is the
  /// start of the old one: such a shrink is ALWAYS a restart and the old words are kept.
  static func isRestart(old: String, new: String, oldStart: TimeInterval, newStart: TimeInterval) -> Bool {
    let o = words(old), n = words(new)
    guard !o.isEmpty, !n.isEmpty else { return false }
    if o.count >= 4, n.count * 2 < o.count, !o.starts(with: n) {
      return true
    }
    if oldStart > 0, newStart > 0 {
      if newStart > oldStart + 0.5 { return true }
      // The recognizer's clock went back (its own restart) and the opening word changed.
      if newStart + 0.5 < oldStart, n.first != o.first { return true }
      return false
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
}
