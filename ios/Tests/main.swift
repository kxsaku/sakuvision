import Foundation
// Tests for TranscriptRules (run in CI before the app build: swiftc + run; any failure stops the build).
var failures = 0
func check(_ ok: Bool, _ name: String) {
  print((ok ? "PASS " : "FAIL ") + name)
  if !ok { failures += 1 }
}
let long = "Another thing that I wanted to put on the table as a potential project, I wanted to look into possibly making all Claude Code team sessions survive reboot I don't like that when my servers have updates and they reboot that all of my teamwork sessions die and I essentially miss I lose out on all of that contacts and all of those chats and I have to restart. I don't like that."

// Item 9: the exact Dec 11 18:05:02 sequence. The long text (ending with ".") became "You".
for (os, ns) in [(0.0, 0.0), (1.2, 0.3), (1.2, 1.2), (1.2, 1.5), (0.0, 0.8), (31.0, 0.2)] {
  check(TranscriptRules.isRestart(old: long, new: "You", oldStart: os, newStart: ns),
        "18:05:02 long -> \"You\" is a restart (starts \(os) -> \(ns))")
  check(TranscriptRules.isRestart(old: long, new: "You could facilitate", oldStart: os, newStart: ns),
        "18:05:03 long -> \"You could facilitate\" is a restart (starts \(os) -> \(ns))")
}
// What the listener does with it: the kept words + the new ones.
check(TranscriptRules.join(long, "You could facilitate another teamwork session") == long + " You could facilitate another teamwork session",
      "earlier words are kept in front of the new ones")

// Corrections must NOT count as restarts (they would duplicate words).
check(!TranscriptRules.isRestart(old: "Hey Claude what time", new: "Hey Claude what time is it", oldStart: 0.4, newStart: 0.4),
      "growing text is not a restart")
check(!TranscriptRules.isRestart(old: "what is the weather like today", new: "what is the", oldStart: 0.3, newStart: 0.3),
      "shrinking to the start of the same text is not a restart")
check(!TranscriptRules.isRestart(old: "turn on the recognition", new: "turn on the cognition", oldStart: 0.5, newStart: 0.5),
      "a one-word correction is not a restart")
check(!TranscriptRules.isRestart(old: "your going to the store", new: "you're going to the store", oldStart: 0, newStart: 0),
      "your/you're correction is not a restart")
check(!TranscriptRules.isRestart(old: long, new: long + " And", oldStart: 1.2, newStart: 1.2),
      "the long text growing is not a restart")
check(!TranscriptRules.isRestart(old: long, new: long.replacingOccurrences(of: "contacts", with: "context"), oldStart: 1.2, newStart: 1.2),
      "the long text with one word fixed is not a restart")

// Older behaviour kept.
check(TranscriptRules.isRestart(old: "send it to the team", new: "and then", oldStart: 0.4, newStart: 2.0),
      "a later start time is a restart")
check(!TranscriptRules.isRestart(old: "", new: "hello", oldStart: 0, newStart: 0), "nothing before is not a restart")

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
