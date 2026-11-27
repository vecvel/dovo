// A developer trace of the engine's decisions, off unless the app is launched with
// DOVO_ENGINE_TRACE=1 (from the Mac: `xcrun devicectl device process launch --console
// --environment-variables '{"DOVO_ENGINE_TRACE":"1"}' …`). It writes codec facts only to standard
// error: track kinds, sizes, codec ids, configuration bytes, timestamps, decoder statuses. Never a
// path, a URL, a title or a track name (rule 30).

import Foundation

enum NativeTrace {
  static let on = ProcessInfo.processInfo.environment["DOVO_ENGINE_TRACE"] == "1"

  static func log(_ message: @autoclosure () -> String) {
    guard on else { return }
    FileHandle.standardError.write(Data(("[dovo] " + message() + "\n").utf8))
  }

  /// A four-character code as text.
  static func fourCC(_ code: UInt32) -> String {
    let bytes = [24, 16, 8, 0].map { UInt8((code >> UInt32($0)) & 0xFF) }
    return String(bytes: bytes, encoding: .ascii) ?? String(code)
  }

  /// The first [count] bytes of [data] in hex, and its length.
  static func hex(_ data: Data?, _ count: Int = 24) -> String {
    guard let data else { return "nil" }
    let head = data.prefix(count).map { String(format: "%02x", $0) }.joined(separator: " ")
    return "\(data.count)B [\(head)\(data.count > count ? " …" : "")]"
  }
}
