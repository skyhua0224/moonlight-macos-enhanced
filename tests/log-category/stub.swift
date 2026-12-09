import Foundation
enum StubLanguage: String { case en, zhHans = "zh-Hans" }
final class LanguageManager {
  static let shared = LanguageManager()
  var currentLanguage: StubLanguage = .en
  func localize(_ key: String) -> String { key }
}
struct LogLevel: Equatable { let raw: Int }
let LOG_D = LogLevel(raw: 0), LOG_I = LogLevel(raw: 1), LOG_W = LogLevel(raw: 2), LOG_E = LogLevel(raw: 3)
/// What the logger hands the viewer (LogBuffer.h): the same fields, filled the way Log() fills them.
final class MLLogEntry {
  let sequence: Int, timestamp: TimeInterval, timestampText: String, level: LogLevel, tag: String?, message: String
  let noiseCategory = 0, isSummary = false
  var fileLine: String { "[\(timestampText)] <INFO> " + message }
  init(sequence: Int, tag: String?, message: String) {
    self.sequence = sequence; self.timestamp = 1; self.timestampText = "2026-12-09 14:26:30.101"
    self.level = LOG_I; self.tag = tag; self.message = message
  }
}
