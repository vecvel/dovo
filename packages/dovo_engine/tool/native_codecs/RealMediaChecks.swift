// RealMedia checks of the harness `selfcheck` (docs/v1.2/player/NATIVE_ENGINE.md, RealMedia): RealAudio
// carried in Matroska. Each RealMedia test file's audio packets (the raw interleave rows, read
// straight from its DATA chunk) are written into a synthetic Matroska file the way Matroska
// stores RealAudio (one row per block, the RealAudio header as CodecPrivate); both files must then
// decode to the very same samples. A RealAudio track without a usable header must be refused.

import CoreMedia
import Foundation

enum RealMediaChecks {
  static let media = NSHomeDirectory() + "/Desktop/vecvel/dovo-test-media/real/"
  private static var failures = 0

  private static func check(_ ok: Bool, _ what: String) {
    print((ok ? "ok    " : "FAIL  ") + what)
    if !ok { failures += 1 }
  }

  static func run() -> Int {
    failures = 0
    for (file, what) in [("ra_cook.rm", "Cook stereo"), ("rv30.rm", "Cook mono"), ("sipr_8k5.rm", "Sipro 8.5"),
                         ("sipr_16k.rm", "Sipro 16k"), ("ra_288.rm", "RealAudio 28.8")] {
      matroskaMatches(file, what)
    }
    refusesUnknownGeometry()
    return failures
  }

  // MARK: - Matroska writing

  private static func id(_ v: UInt32) -> [UInt8] {
    var bytes: [UInt8] = []
    var x = v
    while x > 0 {
      bytes.insert(UInt8(x & 0xFF), at: 0)
      x >>= 8
    }
    return bytes
  }

  /// An element with an 8-byte size.
  private static func element(_ v: UInt32, _ body: [UInt8]) -> [UInt8] {
    var size: [UInt8] = [0x01]
    for k in (0..<7).reversed() { size.append(UInt8((body.count >> (8 * k)) & 0xFF)) }
    return id(v) + size + body
  }

  private static func uint(_ v: UInt32, _ value: UInt64) -> [UInt8] {
    element(v, (0..<8).reversed().map { UInt8((value >> UInt64(8 * $0)) & 0xFF) })
  }

  private static func float(_ v: UInt32, _ value: Double) -> [UInt8] {
    let bits = value.bitPattern
    return element(v, (0..<8).reversed().map { UInt8((bits >> UInt64(8 * $0)) & 0xFF) })
  }

  /// A Matroska file with one audio track and one block per row (each in its own cluster).
  static func matroska(codecId: String, codecPrivate: Data?, rate: Double, channels: Int,
                       rows: [(timeMs: Int64, data: [UInt8])]) -> Data {
    let header = element(0x1A45_DFA3, element(0x4282, Array("matroska".utf8)))
    var entry = uint(0xD7, 1) + uint(0x83, 2) + element(0x86, Array(codecId.utf8))
    if let codecPrivate { entry += element(0x63A2, [UInt8](codecPrivate)) }
    entry += element(0xE1, float(0xB5, rate) + uint(0x9F, UInt64(channels)))
    var body = element(0x1549_A966, uint(0x2AD7B1, 1_000_000)) + element(0x1654_AE6B, element(0xAE, entry))
    for row in rows {
      let block: [UInt8] = [0x81, 0, 0, 0x80] + row.data
      body += element(0x1F43_B675, uint(0xE7, UInt64(max(0, row.timeMs))) + element(0xA3, block))
    }
    return Data(header + element(0x1853_8067, body))
  }

  // MARK: - Raw rows

  /// The payloads of [stream]'s packets, straight from a RealMedia file's data chunk.
  private static func rows(_ bytes: [UInt8], stream: Int) -> [(timeMs: Int64, data: [UInt8])] {
    var at = 0
    while at + 4 <= bytes.count, !(bytes[at] == 0x44 && bytes[at + 1] == 0x41 && bytes[at + 2] == 0x54
      && bytes[at + 3] == 0x41) { at += 1 }
    at += 18
    var out: [(Int64, [UInt8])] = []
    while at + 12 <= bytes.count {
      let version = Int(bytes[at]) << 8 | Int(bytes[at + 1]), length = Int(bytes[at + 2]) << 8 | Int(bytes[at + 3])
      guard version == 0, length >= 12, at + length <= bytes.count else { break }
      let number = Int(bytes[at + 4]) << 8 | Int(bytes[at + 5])
      let time = Int64(bytes[at + 6]) << 24 | Int64(bytes[at + 7]) << 16 | Int64(bytes[at + 8]) << 8 | Int64(bytes[at + 9])
      if number == stream { out.append((time, Array(bytes[(at + 12)..<(at + length)]))) }
      at += length
    }
    return out
  }

  // MARK: - Decoding

  /// Every sample of [reader]'s first audio track, and whether it had a decoder.
  private static func decodeAll(_ reader: MediaReader) -> [Float]? {
    guard let track = reader.tracks.first(where: { $0.kind == .audio }), let format = NativeFormats.audio(track),
          let decoder = format.makeDecoder() else { return nil }
    var out: [Float] = []
    while let p = reader.nextPacket() {
      guard p.track == track.number, let s = decoder.decode(p.data, ptsNs: p.ptsNs),
            let block = CMSampleBufferGetDataBuffer(s) else { continue }
      let n = CMBlockBufferGetDataLength(block)
      var floats = [Float](repeating: 0, count: n / 4)
      _ = floats.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: n, destination: $0.baseAddress!) }
      out += floats
    }
    return out
  }

  private static func matroskaMatches(_ file: String, _ what: String) {
    guard let bytes = FileManager.default.contents(atPath: media + file),
          let rm = MediaReaders.open(URL(fileURLWithPath: media + file)),
          let track = rm.tracks.first(where: { $0.kind == .audio }) else {
      check(false, "RealAudio in Matroska (\(what)): the RealMedia sample \(file) opens")
      return
    }
    let raw = rows([UInt8](bytes), stream: track.number)
    let mkv = matroska(codecId: track.codecId, codecPrivate: track.codecPrivate, rate: track.sampleRate,
                       channels: track.channels, rows: raw)
    let path = NSTemporaryDirectory() + "dovo_real_\(file).mkv"
    defer { try? FileManager.default.removeItem(atPath: path) }
    guard (try? mkv.write(to: URL(fileURLWithPath: path))) != nil,
          let reader = MediaReaders.open(URL(fileURLWithPath: path)), reader.container == .matroska else {
      check(false, "RealAudio in Matroska (\(what)): the synthetic file opens as Matroska")
      return
    }
    let fromMatroska = decodeAll(reader)
    let fromRealMedia = decodeAll(rm)
    let ok = fromMatroska != nil && fromMatroska == fromRealMedia && (fromRealMedia?.count ?? 0) > 0
    check(ok, "RealAudio in Matroska (\(what), \(raw.count) rows): the same \(fromRealMedia?.count ?? 0) samples as "
      + "the RealMedia file (got \(fromMatroska?.count ?? -1))")
  }

  private static func refusesUnknownGeometry() {
    let mkv = matroska(codecId: "A_REAL/COOK", codecPrivate: nil, rate: 44100, channels: 2, rows: [(0, [0, 1, 2, 3])])
    let path = NSTemporaryDirectory() + "dovo_real_nogeometry.mkv"
    defer { try? FileManager.default.removeItem(atPath: path) }
    try? mkv.write(to: URL(fileURLWithPath: path))
    let reader = MediaReaders.open(URL(fileURLWithPath: path))
    let track = reader?.tracks.first { $0.kind == .audio }
    check(track?.unsupportedEncoding == true && track.flatMap(NativeFormats.audio) == nil,
          "RealAudio in Matroska without its header is held back, not played as noise")
  }
}
