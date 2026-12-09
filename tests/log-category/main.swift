import Foundation
// The lines Log() writes when the stream ends (StreamViewController+Diagnostics.m) and the neighbours that explain them.
let messages = [
  // the line a real stream wrote when its window was closed (Foundation Sunshine host, 2026-12-09)
  "[diag] Input summary (window-will-close): detail=off · coreHID=(access=denied matched=1 monitored=1 builtIn=0 trackpad=0 noMovementElements=1 delivered=0 silent=0 failed=1) · moves=0 · rel=0 · abs=0 · absDup=0 · coreRaw=0",
  "[diag] Input summary (disconnect-from-stream): mouse moves=1200 · rawDelta=0 · corrections=4",
  "[diag] Input summary (connection-terminated:-1): mouse moves=3",
  "[diag] Input summary (window-closed): mouse moves=3",
  "[inputdiag] mouse-button down button=1",
  "[diag] Stream health summary (begin-stop:window-will-close): payloadSeen=1 noPayloadStreak=0 rf=21 df=21",
  "[diag] Stream health summary (disconnect-from-stream): rx=50",
]
var bad = 0
for (index, message) in messages.enumerated() {
  let entry = DebugLogParser.entries(from: [MLLogEntry(sequence: index + 1, tag: nil, message: message)])[0]
  let isSummary = message.contains("Input summary")
  print("\(entry.category.domainKey) / \(entry.category.categoryKey): \(message.prefix(70))")
  if isSummary && entry.category.domainKey != "input" { bad += 1 }
}
print(bad == 0 ? "PASS: the input summary is in the input category" : "FAIL: \(bad) input summary line(s) are not in the input category")
exit(bad == 0 ? 0 : 1)
