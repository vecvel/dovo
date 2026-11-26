// OWNER: NAT-03
//
// Timed text inside MP4 / 3GP files (docs/v1.2/player/NATIVE_ENGINE.md, step 2), as the SRT-style
// text with ASS tags the engine's text tracks carry:
//
// - 3GPP timed text (`tx3g`, 3GPP TS 26.245; MPEG-4 Part 17): the sample entry's default style
//   (bold, italic, underline, colour) and vertical justification, then each sample's `styl` box,
//   whose runs restyle character ranges (counted in Unicode characters).
// - WebVTT in ISO BMFF (ISO/IEC 14496-30): a `vttc` box per cue with its payload (`payl`) and
//   settings (`sttg`); `vtte` samples are gaps.
// - TTML (`stpp`) goes through SubtitleTtml.
//
// Foundation only, so the Mac harness compiles it.

import Foundation

enum SubtitleMp4Text {
  /// A `tx3g` sample entry's defaults.
  struct Tx3gDefaults {
    var bold = false
    var italic = false
    var underline = false
    /// 0xRRGGBB; nil for white.
    var colour: UInt32?
    /// Vertical justification: text at the top of its box.
    var top = false
  }

  /// The defaults of a `tx3g` sample entry from its body ([body] starts after the box header).
  static func tx3gDefaults(_ b: [UInt8], body: Range<Int>) -> Tx3gDefaults? {
    let i = body.lowerBound
    guard body.count >= 38, i + 38 <= b.count else { return nil }
    var d = Tx3gDefaults()
    // reserved(6) data_reference_index(2) displayFlags(4) horizontal(1) vertical(1) background(4) box(8) style(12)
    d.top = Int8(bitPattern: b[i + 13]) == 0
    let flags = b[i + 32]
    d.bold = flags & 1 != 0
    d.italic = flags & 2 != 0
    d.underline = flags & 4 != 0
    let rgb = UInt32(b[i + 34]) << 16 | UInt32(b[i + 35]) << 8 | UInt32(b[i + 36])
    d.colour = rgb == 0xFFFFFF ? nil : rgb
    return d
  }

  /// One `tx3g` sample: its text with the default style and the `styl` runs as tags.
  static func tx3g(_ b: [UInt8], defaults: Tx3gDefaults?) -> String {
    guard b.count >= 2 else { return "" }
    let length = min(Int(b[0]) << 8 | Int(b[1]), b.count - 2)
    guard length > 0 else { return "" }
    let body = Array(b[2..<(2 + length)])
    let text: String
    if body.starts(with: [0xFE, 0xFF]) {
      text = String(data: Data(body.dropFirst(2)), encoding: .utf16BigEndian) ?? ""
    } else if body.starts(with: [0xFF, 0xFE]) {
      text = String(data: Data(body.dropFirst(2)), encoding: .utf16LittleEndian) ?? ""
    } else {
      text = String(decoding: body, as: UTF8.self)
    }
    // Style runs from the `styl` box after the text.
    var runs: [(start: Int, end: Int, flags: UInt8, colour: UInt32)] = []
    var at = 2 + length
    var boxes = 0
    while at + 8 <= b.count, boxes < 64 {
      boxes += 1
      let size = Int(b[at]) << 24 | Int(b[at + 1]) << 16 | Int(b[at + 2]) << 8 | Int(b[at + 3])
      guard size >= 8, at + size <= b.count else { break }
      if b[at + 4] == 0x73, b[at + 5] == 0x74, b[at + 6] == 0x79, b[at + 7] == 0x6C, size >= 10 { // "styl"
        let count = Int(b[at + 8]) << 8 | Int(b[at + 9])
        var e = at + 10
        for _ in 0..<count where e + 12 <= at + size {
          let start = Int(b[e]) << 8 | Int(b[e + 1]), end = Int(b[e + 2]) << 8 | Int(b[e + 3])
          let rgb = UInt32(b[e + 8]) << 16 | UInt32(b[e + 9]) << 8 | UInt32(b[e + 10])
          if end > start { runs.append((start, end, b[e + 6], rgb)) }
          e += 12
        }
      }
      at += size
    }
    let base = defaults ?? Tx3gDefaults()
    var out = base.top ? "{\\an8}" : ""
    var state = (bold: false, italic: false, underline: false, colour: UInt32?.none)
    func apply(_ want: (bold: Bool, italic: Bool, underline: Bool, colour: UInt32?)) {
      var tags = ""
      if want.bold != state.bold { tags += want.bold ? "\\b1" : "\\b0" }
      if want.italic != state.italic { tags += want.italic ? "\\i1" : "\\i0" }
      if want.underline != state.underline { tags += want.underline ? "\\u1" : "\\u0" }
      if want.colour != state.colour { tags += want.colour.map { "\\c\(SubtitleColour.ass($0))" } ?? "\\c" }
      if !tags.isEmpty { out += "{\(tags)}" }
      state = want
    }
    for (k, scalar) in text.unicodeScalars.enumerated() {
      let run = runs.last { $0.start <= k && k < $0.end }
      if let run {
        apply((run.flags & 1 != 0, run.flags & 2 != 0, run.flags & 4 != 0, run.colour == 0xFFFFFF ? nil : run.colour))
      } else {
        apply((base.bold, base.italic, base.underline, base.colour))
      }
      switch scalar {
      case "\r", "\n", "\u{2028}": out += "\\N"
      case "{": out += "("
      case "}": out += ")"
      default: out.unicodeScalars.append(scalar)
      }
    }
    return out
  }

  /// The cues of one WebVTT-in-MP4 sample (a `vttc` box each: payload and settings).
  static func wvtt(_ b: [UInt8]) -> [String] {
    var cues: [String] = []
    for cue in boxes(b, 0..<b.count) where cue.type == "vttc" {
      var payload = "", settings = ""
      for child in boxes(b, cue.body) {
        let text = String(decoding: b[child.body], as: UTF8.self)
        if child.type == "payl" { payload = text }
        if child.type == "sttg" { settings = text }
      }
      let markup = SubtitleFiles.vttText(payload: payload, settings: settings)
      if !markup.isEmpty { cues.append(markup) }
    }
    return cues
  }

  private static func boxes(_ b: [UInt8], _ range: Range<Int>) -> [(type: String, body: Range<Int>)] {
    var out: [(String, Range<Int>)] = []
    var i = range.lowerBound
    while i + 8 <= range.upperBound, out.count < 4096 {
      let size = Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3])
      guard size >= 8, i + size <= range.upperBound else { break }
      out.append((String(decoding: b[(i + 4)..<(i + 8)], as: UTF8.self), (i + 8)..<(i + size)))
      i += size
    }
    return out
  }
}
