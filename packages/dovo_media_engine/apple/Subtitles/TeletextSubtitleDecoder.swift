// OWNER: NAT-07
//
// Dovo's own teletext subtitle decoder for MPEG-TS (ETSI EN 300 472 for the PES carriage, ETS 300 706
// for teletext itself). The transport stream reader hands it each teletext PES; it hands back the
// subtitle pages that came complete, as plain text with SRT-style colour tags, so the subtitle
// pipeline draws them as it draws SRT (track codec id `S_TELETEXT`: each packet shows until the
// next one of its track, an empty one clears).
//
// - Data units (EN 300 472 §4): EBU teletext (sub)title units of 44 bytes, each one teletext packet:
//   clock run-in and framing code, then the magazine / row address (Hamming 8/4) and 40 data bytes,
//   all sent least significant bit first.
// - Page header (row 0): page number, the erase (C4), subtitle (C6), serial mode (C11) and national
//   option (C12–C14) control bits. A page ends when the next header of its magazine arrives (any
//   header in serial mode).
// - Rows 1–23: odd-parity 7-bit characters of the G0 Latin set with its national option
//   subsets; subtitle text sits in boxes (Start Box / End Box), the alpha colour codes colour it.

import Foundation

final class TeletextSubtitleDecoder {
  /// The codec id of teletext subtitle tracks (decoded to text by the reader).
  static let codecId = "S_TELETEXT"

  /// One page a teletext descriptor lists.
  struct PageAddress {
    /// 1–8.
    let magazine: Int
    /// Two BCD digits (0x00–0x99).
    let page: Int
    var language: String?
    var hearingImpaired = false
  }

  private struct Collecting {
    var rows = [[UInt8]](repeating: [], count: 24)
    var startNs: Int64 = 0
    var charset = 0
    var active = false
  }

  private let pages: [PageAddress]
  private var collecting: [Collecting]
  /// The page being transmitted in each magazine (index into [pages], or -1 for another page).
  private var current = [Int](repeating: -1, count: 9)
  private var lastText: [String?]
  private var lastStartNs: [Int64]

  init(pages: [PageAddress]) {
    self.pages = pages
    collecting = Array(repeating: Collecting(), count: pages.count)
    lastText = Array(repeating: nil, count: pages.count)
    lastStartNs = Array(repeating: 0, count: pages.count)
  }

  func reset() {
    collecting = Array(repeating: Collecting(), count: pages.count)
    current = [Int](repeating: -1, count: 9)
    lastText = Array(repeating: nil, count: pages.count)
  }

  /// The pages one PES payload (data_identifier first) completes: their index in the descriptor's
  /// list, their text ("" clears the screen) and the time their header arrived.
  func decode(_ payload: UnsafeRawBufferPointer, ptsNs: Int64) -> [(index: Int, text: String, ptsNs: Int64)] {
    guard payload.count > 1, (0x10...0x1F).contains(payload[0]) else { return [] }
    var out: [(Int, String, Int64)] = []
    var i = 1
    while i + 2 <= payload.count {
      let id = payload[i], length = Int(payload[i + 1])
      i += 2
      guard i + length <= payload.count else { break }
      if (id == 0x02 || id == 0x03), length == 44, payload[i + 1] == 0xE4 {
        var packet = [UInt8](repeating: 0, count: 42)
        for k in 0..<42 { packet[k] = Self.reversed[Int(payload[i + 2 + k])] }
        handle(packet, ptsNs: ptsNs, into: &out)
      }
      i += length
    }
    return out
  }

  // MARK: - Packets

  private func handle(_ p: [UInt8], ptsNs: Int64, into out: inout [(Int, String, Int64)]) {
    let a = Self.hamming[Int(p[0])], b = Self.hamming[Int(p[1])]
    guard a != 0xFF, b != 0xFF else { return }
    let magazine = Int(a & 7) == 0 ? 8 : Int(a & 7)
    let row = Int(a >> 3) | Int(b) << 1
    if row == 0 {
      header(p, magazine: magazine, ptsNs: ptsNs, into: &out)
    } else if row <= 23 {
      let index = current[magazine]
      guard index >= 0, collecting[index].active else { return }
      collecting[index].rows[row] = p[2..<42].map { $0 & 0x7F }
    }
  }

  private func header(_ p: [UInt8], magazine: Int, ptsNs: Int64, into out: inout [(Int, String, Int64)]) {
    var nibbles = [UInt8](repeating: 0, count: 8)
    for k in 0..<8 {
      let v = Self.hamming[Int(p[2 + k])]
      guard v != 0xFF else { return }
      nibbles[k] = v
    }
    let page = Int(nibbles[1]) << 4 | Int(nibbles[0])
    let erase = nibbles[3] & 8 != 0
    let serial = nibbles[7] & 1 != 0
    // C12 C13 C14 (national option) with C12 as the high bit.
    let charset = Int(nibbles[7] >> 1 & 1) << 2 | Int(nibbles[7] >> 2 & 1) << 1 | Int(nibbles[7] >> 3 & 1)
    // The header ends the page in transmission: in its magazine, or in every one in serial mode.
    for m in (serial ? Array(1...8) : [magazine]) where current[m] >= 0 {
      finish(current[m], into: &out)
      current[m] = -1
    }
    guard page != 0xFF, let index = pages.firstIndex(where: { $0.magazine == magazine && $0.page == page }) else { return }
    current[magazine] = index
    if erase || !collecting[index].active { collecting[index].rows = [[UInt8]](repeating: [], count: 24) }
    collecting[index].active = true
    collecting[index].startNs = ptsNs
    collecting[index].charset = charset
  }

  private func finish(_ index: Int, into out: inout [(Int, String, Int64)]) {
    let c = collecting[index]
    guard c.active else { return }
    let text = Self.text(c.rows, charset: c.charset)
    // A page sent again unchanged keeps showing; it is handed out again only after a while, so the
    // subtitle's display limit doesn't cut a long one short.
    if text == lastText[index], c.startNs - lastStartNs[index] < 8_000_000_000 { return }
    lastText[index] = text
    lastStartNs[index] = c.startNs
    out.append((index, text, c.startNs))
  }

  // MARK: - Text

  /// The page's boxed text (or all of it when nothing is boxed), row by row.
  private static func text(_ rows: [[UInt8]], charset: Int) -> String {
    let boxed = rows.contains { $0.contains(0x0B) }
    var lines: [String] = []
    var skipNext = false
    for row in rows.dropFirst() where !row.isEmpty {
      if skipNext {
        skipNext = false
        continue
      }
      var line = ""
      var open = !boxed
      var colour = 7
      var tagOpen = false
      var pendingSpace = false
      for code in row {
        switch code {
        case 0x00...0x07:
          if colour != Int(code), tagOpen {
            line += "</font>"
            tagOpen = false
          }
          colour = Int(code)
          pendingSpace = true
        case 0x0B:
          open = true
          pendingSpace = false
        case 0x0A:
          if boxed { open = false }
        case 0x0D:
          // Double height: the next row repeats this one's lower half.
          skipNext = true
          pendingSpace = true
        case 0x00...0x1F:
          pendingSpace = true
        default:
          guard open else { continue }
          if pendingSpace, !line.isEmpty { line += " " }
          pendingSpace = false
          if colour != 7, !tagOpen {
            line += "<font color=\"\(colours[colour])\">"
            tagOpen = true
          }
          line.append(character(code, charset: charset))
        }
      }
      if tagOpen { line += "</font>" }
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if !trimmed.isEmpty, trimmed != "</font>" { lines.append(trimmed) }
    }
    return lines.joined(separator: "\n")
  }

  private static let colours = ["#000000", "#FF0000", "#00FF00", "#FFFF00", "#0000FF", "#FF00FF", "#00FFFF", "#FFFFFF"]

  /// The G0 Latin positions a national option subset replaces (ETS 300 706 table 36).
  private static let nationalPositions: [UInt8] = [0x23, 0x24, 0x40, 0x5B, 0x5C, 0x5D, 0x5E, 0x5F, 0x60, 0x7B, 0x7C, 0x7D, 0x7E]

  /// By C12 C13 C14: English, German, Swedish / Finnish / Hungarian, Italian, French,
  /// Portuguese / Spanish, Czech / Slovak.
  private static let nationalSubsets: [[Character]] = [
    Array("£$@←½→↑#―¼‖¾÷"), Array("#$§ÄÖÜ^_°äöüß"), Array("#¤ÉÄÖÅÜ_éäöåü"), Array("£$é°ç→↑#ùàòèì"),
    Array("éïàëêùî#èâôûç"), Array("ç$¡áéíóú¿üñèà"), Array("#ůčťžýířéáěúš"),
  ]

  private static func character(_ code: UInt8, charset: Int) -> Character {
    if code == 0x7F { return "■" }
    if charset < nationalSubsets.count, let k = nationalPositions.firstIndex(of: code) { return nationalSubsets[charset][k] }
    return Character(Unicode.Scalar(code))
  }

  // MARK: - Tables

  /// Bytes with their bit order reversed (teletext is sent least significant bit first).
  private static let reversed: [UInt8] = (0..<256).map { v in
    var r: UInt8 = 0
    for k in 0..<8 where v & (1 << k) != 0 { r |= 0x80 >> k }
    return r
  }

  /// Hamming 8/4 decoding with single-bit correction (0xFF: two or more bits wrong). Bits in
  /// transmission order: P1 D1 P2 D2 P3 D3 P4 D4, from bit 0.
  private static let hamming: [UInt8] = {
    func encode(_ d: Int) -> Int {
      let d1 = d & 1, d2 = d >> 1 & 1, d3 = d >> 2 & 1, d4 = d >> 3 & 1
      let p1 = 1 ^ d1 ^ d3 ^ d4, p2 = 1 ^ d1 ^ d2 ^ d4, p3 = 1 ^ d1 ^ d2 ^ d3
      let p4 = 1 ^ p1 ^ d1 ^ p2 ^ d2 ^ p3 ^ d3 ^ d4
      return p1 | d1 << 1 | p2 << 2 | d2 << 3 | p3 << 4 | d3 << 5 | p4 << 6 | d4 << 7
    }
    let codes = (0..<16).map(encode)
    return (0..<256).map { byte in
      for (value, code) in codes.enumerated() where (byte ^ code).nonzeroBitCount <= 1 { return UInt8(value) }
      return 0xFF
    }
  }()
}
